import Collections
import CryptoKit
import Foundation
import IMDatabase
import IMessageCore
import Logging
import PlatformSDK

private let log = Logger(imessageLabel: "event-watcher.updates")
// The cursor already advanced past these messages. After the initial polling
// window, give delayed joins a chance on later ticks without keeping a timer.
private let pendingChatJoinPollWindow: TimeInterval = 10
private let pendingChatJoinTimeout: TimeInterval = 24 * 60 * 60
private let maxDelayedChatJoins = 512
private let pendingMessageHydrationTimeout: TimeInterval = 2 * 60
let pendingSendStatusTimeout: TimeInterval = 24 * 60 * 60
private let maxPendingSendStatusCandidates = 500
private let maxPendingMessageHydrationCandidates = 500
// How soon to re-tick when resolution work is outstanding and the database is
// otherwise idle. New-message chat joins normally settle within a second, so we
// poll them tightly; previews and attachments can take longer, so we reuse the
// existing lazy hydration wake for both.
private let pendingNewMessageWakeInterval: TimeInterval = 0.5
private let pendingMessageHydrationWakeInterval: TimeInterval = 5

private func traceMessageUpdates(_ message: @autoclosure () -> Logger.Message) {
    guard Defaults.eventWatcherTraceMessageUpdates else { return }
    log.debug(message())
}

private enum PendingMessage {
    case reactionAction(
            threadID: PlatformSDK.ThreadID,
            row: MappedMessageRow,
            reaction: AssociatedReaction,
            target: AssociatedMessageTarget
         )
    case normal(threadID: PlatformSDK.ThreadID, row: MappedMessageRow, change: UpdatedMessageChange)

    var row: MappedMessageRow {
        switch self {
        case let .reactionAction(_, row, _, _),
             let .normal(_, row, _):
            return row
        }
    }
}

private struct MessageUpdateEventContext {
    let events: [ServerEvent]
    let mappedMessagesByRowID: [Int: [PlatformSDK.Message]]
}

extension EventWatcher {
    static func messageUpdateEvents(
        changes: [UpdatedMessageChange],
        messageRowsByRowID: [Int: MappedMessageRow],
        attachmentRows: [MappedAttachmentRow],
        reactionRows: [MappedReactionMessageRow],
        currentUserID: String,
        accountID: String
    ) throws -> [ServerEvent] {
        let mappedMessagesByRowID = try PlatformAPI.mapAndHashMessagesByRowID(
            messageRows: Array(messageRowsByRowID.values),
            attachmentRows: attachmentRows,
            reactionRows: reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        )
        return try messageUpdateEventContext(
            changes: changes,
            messageRowsByRowID: messageRowsByRowID,
            mappedMessagesByRowID: mappedMessagesByRowID,
            currentUserID: currentUserID,
            accountID: accountID
        ).events
    }

    private static func messageUpdateEventContext(
        changes: [UpdatedMessageChange],
        messageRowsByRowID: [Int: MappedMessageRow],
        mappedMessagesByRowID: [Int: [PlatformSDK.Message]],
        currentUserID: String,
        accountID: String
    ) throws -> MessageUpdateEventContext {
        guard !changes.isEmpty else {
            traceMessageUpdates("no messages updated this time around")
            return MessageUpdateEventContext(events: [], mappedMessagesByRowID: [:])
        }

        let mergedChanges = mergedChangesByRowID(changes)
        var pendingByRowID = OrderedDictionary<Int, PendingMessage>()

        for change in mergedChanges {
            guard let messageRow = messageRowsByRowID[change.rowID] else {
                log.error("message update row \(change.rowID) couldn't be mapped, dropping")
                continue
            }
            let threadID = messageRow.threadID ?? change.chatGUID

            if let associatedGUID = messageRow.associatedMessageGUID?.nonEmpty {
                if let reaction = Self.reaction(for: messageRow) {
                    let target = parseAssociatedMessageTarget(associatedGUID)
                    guard !target.messageID.isEmpty else {
                        log.error("message row \(messageRow.rowID) is a reaction but doesn't point at a message, dropping reaction state sync")
                        continue
                    }

                    if change.isNew {
                        pendingByRowID[messageRow.rowID] = .reactionAction(
                            threadID: threadID,
                            row: messageRow,
                            reaction: reaction,
                            target: target
                        )
                    }

                    continue
                }

                traceMessageUpdates("message row \(messageRow.rowID) is associated but not a reaction; treating as a message state sync")
            }

            pendingByRowID[messageRow.rowID] = .normal(
                threadID: threadID,
                row: messageRow,
                change: change
            )
        }

        var events = [ServerEvent]()
        for pending in pendingByRowID.values {
            let mappedMessages = mappedMessagesByRowID[pending.row.rowID] ?? []
            switch pending {
            case let .reactionAction(threadID, row, reaction, target):
                let hashedThreadID = Hasher.thread.tokenizeRemembering(pii: threadID)
                switch reaction.action {
                case .reacted:
                    let messageReaction = mapMessageReaction(
                        row: row,
                        reaction: reaction,
                        currentUserID: currentUserID,
                        accountID: accountID
                    )
                    events.append(.upsertMessageReactions(
                        threadID: hashedThreadID,
                        messageID: target.messageID,
                        reactions: [PlatformAPI.hashReaction(messageReaction)]
                    ))
                case .unreacted:
                    let participantID = Hasher.participant.tokenizeRemembering(
                        pii: messageSenderID(for: row, currentUserID: currentUserID)
                    )
                    let reactionKey = reaction.platformReactionKey(emoji: row.associatedMessageEmoji) ?? ""
                    events.append(.deleteMessageReactions(
                        threadID: hashedThreadID,
                        messageID: target.messageID,
                        ids: [messageReactionID(participantID: participantID, reactionKey: reactionKey)]
                    ))
                }
                if !mappedMessages.isEmpty {
                    events.append(.upsertMessages(threadID: hashedThreadID, messages: mappedMessages))
                }
            case let .normal(threadID, row, change):
                let hashedThreadID = Hasher.thread.tokenizeRemembering(pii: threadID)
                if change.isNew {
                    if let participant = addedParticipant(row) {
                        events.append(.upsertParticipants(threadID: hashedThreadID, participants: [participant]))
                    }
                    if !mappedMessages.isEmpty {
                        events.append(.upsertMessages(threadID: hashedThreadID, messages: mappedMessages))
                    }
                    continue
                }
                guard let kind = MessageUpdateKind(change) else { continue }
                let patches = mappedMessages.compactMap { kind.patch(for: $0) }
                if !patches.isEmpty {
                    events.append(.updateMessages(threadID: hashedThreadID, patches: patches))
                }
            }
        }

        return MessageUpdateEventContext(
            events: events,
            mappedMessagesByRowID: mappedMessagesByRowID
        )
    }

    func collectMessageUpdateEvents() async throws -> [ServerEvent] {
        // Re-arm the wake on every exit, including a thrown tick. Pending work
        // must keep being re-poked when the DB goes quiet, regardless of a
        // mid-tick failure — otherwise a single throw strands pending rows until
        // an unrelated filesystem change happens to tick again.
        defer { schedulePendingWakeIfNeeded() }

        newMessageRowIDsAwaitingSendCommit.removeAll(keepingCapacity: true)
        messageHydrationRowIDsAwaitingSendCommit.removeAll(keepingCapacity: true)
        linkPreviewCommitsAwaitingSend.removeAll(keepingCapacity: true)
        sendStatusRowStatesAwaitingSendCommit.removeAll(keepingCapacity: true)

        let queryResult = try db.messages(since: updatesCursor)
        traceMessageUpdates(
            "updated messages query returned \(queryResult.updatedMessages.count) updated message(s) and \(queryResult.unresolvedNewMessageRowIDs.count) unresolved new message(s)"
        )

        var changes = try resolvePendingNewMessageChanges()
        let hydrationChanges = try resolvePendingMessageHydrationChanges()
        let sendStatusChanges = try resolvePendingSendStatusChanges()
        rememberPendingNewMessages(rowIDs: queryResult.unresolvedNewMessageRowIDs)

        changes.append(contentsOf: queryResult.updatedMessages)
        changes.append(contentsOf: hydrationChanges)
        changes.append(contentsOf: sendStatusChanges)

        let events = try messageUpdateEvents(for: changes)
        traceMessageUpdates("done computing message state syncs, updating the messages updates cursor to: \(queryResult.nextCursor)")
        updatesCursor = queryResult.nextCursor
        return events
    }

    /// Clear the rows resolved this tick from the pending maps once their events
    /// have been sent (or there was nothing to send). Re-evaluates the wake so it
    /// reflects the now-smaller pending set. Called by `watchForever` after a
    /// successful send; on a send failure it is skipped so the rows stay pending.
    func commitPendingSends() {
        for rowID in newMessageRowIDsAwaitingSendCommit {
            pendingUnresolvedNewMessageRowIDs.removeValue(forKey: rowID)
        }
        for rowID in messageHydrationRowIDsAwaitingSendCommit {
            pendingMessageHydrationCandidates.removeValue(forKey: rowID)
        }
        for (rowID, action) in linkPreviewCommitsAwaitingSend {
            switch action {
            case let .keep(mappedFingerprint, emittedPreviewDigest):
                pendingMessageHydrationCandidates[rowID]?.mappedFingerprint = mappedFingerprint
                pendingMessageHydrationCandidates[rowID]?.emittedPreviewDigest = emittedPreviewDigest
            case .convertToAttachmentLoad:
                pendingMessageHydrationCandidates[rowID]?.kind = .attachmentLoad
                pendingMessageHydrationCandidates[rowID]?.mappedFingerprint = nil
                pendingMessageHydrationCandidates[rowID]?.emittedPreviewDigest = nil
            }
        }
        for (rowID, state) in sendStatusRowStatesAwaitingSendCommit {
            if state.isFinished {
                pendingSendStatusCandidates.removeValue(forKey: rowID)
            } else {
                pendingSendStatusCandidates[rowID]?.isErrored = state.isErrored
                pendingSendStatusCandidates[rowID]?.isSent = state.isSent
            }
        }
        newMessageRowIDsAwaitingSendCommit.removeAll(keepingCapacity: true)
        messageHydrationRowIDsAwaitingSendCommit.removeAll(keepingCapacity: true)
        linkPreviewCommitsAwaitingSend.removeAll(keepingCapacity: true)
        sendStatusRowStatesAwaitingSendCommit.removeAll(keepingCapacity: true)
        schedulePendingWakeIfNeeded()
    }

    /// Resolution of pending new messages and hydration only happens when
    /// `collectMessageUpdateEvents` runs, which is otherwise driven solely by
    /// filesystem-change ticks. If the database goes quiet, arm a one-shot wake
    /// so outstanding work still resolves (or expires) within its budget. The
    /// task only pokes the change topic; all watcher state stays owned by the
    /// single `watchForever` consumer loop, so there's no cross-task mutation.
    private func schedulePendingWakeIfNeeded() {
        pendingWakeTask?.cancel()

        let interval: TimeInterval?
        let cutoff = Date().addingTimeInterval(-pendingChatJoinPollWindow)
        if pendingUnresolvedNewMessageRowIDs.values.contains(where: { $0 > cutoff }) {
            interval = pendingNewMessageWakeInterval
        } else if !pendingMessageHydrationCandidates.isEmpty || !newMessageRowIDsAwaitingSendCommit.isEmpty {
            interval = pendingMessageHydrationWakeInterval
        } else {
            interval = nil
        }

        guard let interval else {
            pendingWakeTask = nil
            return
        }

        let changes = db.changes
        pendingWakeTask = Task {
            try? await Task.sleep(forTimeInterval: interval)
            guard !Task.isCancelled else { return }
            changes.broadcast(())
        }
    }

    private func messageUpdateEvents(for changes: [UpdatedMessageChange]) throws -> [ServerEvent] {
        guard !changes.isEmpty else {
            traceMessageUpdates("no messages updated this time around")
            return []
        }

        // `mappedMessageRows` deduplicates the row IDs internally before querying.
        let fetchedRows = try db.mappedMessageRows(rowIDs: changes.map(\.rowID))
        // `messageJoins` LEFT JOINs `chat_message_join`, so a message in multiple
        // chats yields multiple rows with the same ROWID. Keep first.
        let messageRowsByRowID = Dictionary(fetchedRows.map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
        let messageRows = Array(messageRowsByRowID.values)

        // `resolvePendingMessageHydrationChanges` already fetched+mapped these
        // rows to decide whether a preview or attachment surfaced, but it's a
        // cold path (the >=5s hydration wake), so we just re-fetch+remap here
        // rather than thread a precomputed cache through the call graph.
        let payloadRows = try PlatformAPI.messagePayloadRows(db: db, messageRows: messageRows, threadID: "")
        let attachmentRowsByMessageRowID = Dictionary(grouping: payloadRows.attachmentRows, by: \.msgRowID)
        var initialLinkPreviewFingerprints: [Int: SHA256.Digest] = [:]
        for change in changes where change.isNew {
            guard let row = messageRowsByRowID[change.rowID],
                  row.balloonBundleID == BalloonBundleKind.url.rawValue,
                  initialLinkPreviewFingerprints[row.rowID] == nil else {
                continue
            }
            initialLinkPreviewFingerprints[row.rowID] = Self.hydrationFingerprint(
                row: row,
                attachmentRows: attachmentRowsByMessageRowID[row.rowID] ?? []
            )
        }
        let mappedByRowID = try PlatformAPI.mapAndHashMessagesWithHydrationByRowID(
            messageRows: messageRows,
            attachmentRows: payloadRows.attachmentRows,
            reactionRows: payloadRows.reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        )
        let mappedMessagesByRowID = mappedByRowID.mapValues(\.messages)

        let context = try Self.messageUpdateEventContext(
            changes: changes,
            messageRowsByRowID: messageRowsByRowID,
            mappedMessagesByRowID: mappedMessagesByRowID,
            currentUserID: currentUserID,
            accountID: accountID
        )
        trackPendingMessageHydrationCandidates(
            changes: changes,
            messageRowsByRowID: messageRowsByRowID,
            mappedByRowID: mappedByRowID,
            attachmentRowsByMessageRowID: attachmentRowsByMessageRowID,
            initialLinkPreviewFingerprints: initialLinkPreviewFingerprints
        )
        trackPendingSendStatusCandidates(changes: changes, messageRowsByRowID: messageRowsByRowID)
        return context.events
    }

    private enum MessageUpdateKind {
        case full, read

        init?(_ change: UpdatedMessageChange) {
            // Full patches dominate read receipts: a same-tick edit/hydration+read
            // replaces stale merged message state in one update event.
            if change.wasEdited || change.isHydrationUpdate {
                self = .full
            } else if change.wasRead {
                self = .read
            } else {
                return nil
            }
        }

        func patch(for message: PlatformSDK.Message) -> JSONObject? {
            switch self {
            case .full:
                var patch = message.jsonObject
                if message.isSender == true, message.sendStatus == nil {
                    patch["sendStatus"] = NSNull()
                }
                return patch
            case .read:
                var patch = compactDictionary([
                    "seen": message.seen?.jsonValue,
                    "behavior": message.behavior?.rawValue,
                    "isDelivered": message.isDelivered,
                    "isErrored": message.isErrored,
                ])
                guard !patch.isEmpty else { return nil }
                patch["id"] = message.id
                return patch
            }
        }
    }

    private static func addedParticipant(_ messageRow: MappedMessageRow) -> PlatformSDK.Participant? {
        guard messageRow.itemType == 1, messageRow.groupActionType == 0 else {
            return nil
        }
        return ThreadMapper.mapParticipant(
            MappedHandleRow(chatID: messageRow.chatRowID, participantID: messageRow.otherID, uncanonicalizedID: nil),
            chatDisplayName: nil
        )
    }

    private static func reaction(for messageRow: MappedMessageRow) -> AssociatedReaction? {
        guard let associatedMessageType = associatedMessageTypes[messageRow.associatedMessageType],
              case let .reaction(reaction) = associatedMessageType else {
            return nil
        }
        return reaction
    }

    private static func mergedChangesByRowID(_ changes: [UpdatedMessageChange]) -> [UpdatedMessageChange] {
        var changesByRowID = OrderedDictionary<Int, UpdatedMessageChange>()
        for change in changes {
            if let existing = changesByRowID[change.rowID] {
                changesByRowID[change.rowID] = existing.merging(change)
            } else {
                changesByRowID[change.rowID] = change
            }
        }
        return Array(changesByRowID.values)
    }

    private func rememberPendingNewMessages(rowIDs: [Int]) {
        let now = Date()
        for rowID in rowIDs where pendingUnresolvedNewMessageRowIDs[rowID] == nil {
            pendingUnresolvedNewMessageRowIDs[rowID] = now
        }
    }

    private func resolvePendingNewMessageChanges() throws -> [UpdatedMessageChange] {
        guard !pendingUnresolvedNewMessageRowIDs.isEmpty else {
            return []
        }

        let now = Date()
        var resolvedChanges: [UpdatedMessageChange] = []
        var timedOutRowIDs: [Int] = []

        let threadIDByRowID = try db.threadIDs(forMessageRowIDs: Array(pendingUnresolvedNewMessageRowIDs.keys))
        var delayedRowIDs: [Int] = []

        for (rowID, firstSeen) in pendingUnresolvedNewMessageRowIDs {
            if let chatGUID = threadIDByRowID[rowID] {
                resolvedChanges.append(UpdatedMessageChange(
                    rowID: rowID,
                    chatGUID: chatGUID,
                    isNew: true,
                    wasRead: false,
                    wasEdited: false
                ))
                // Keep the row pending until its event is sent (commitPendingSends).
                // The main-query cursor already advanced past it, so pending is the
                // only recovery path if the send fails.
                newMessageRowIDsAwaitingSendCommit.append(rowID)
                continue
            }

            if now.timeIntervalSince(firstSeen) >= pendingChatJoinTimeout {
                log.error("couldn't join message \(rowID) to chat after deferred ticks, dropping")
                timedOutRowIDs.append(rowID)
            } else if now.timeIntervalSince(firstSeen) >= pendingChatJoinPollWindow {
                delayedRowIDs.append(rowID)
            }
        }

        // Keep the most recently observed delayed joins. Never evict fresh
        // messages or a resolved row whose callback hasn't committed yet.
        for rowID in delayedRowIDs.dropLast(maxDelayedChatJoins) {
            pendingUnresolvedNewMessageRowIDs.removeValue(forKey: rowID)
        }

        // Timed-out rows produce no event, so drop them now regardless of send.
        for rowID in timedOutRowIDs {
            pendingUnresolvedNewMessageRowIDs.removeValue(forKey: rowID)
        }

        return resolvedChanges
    }

    private func resolvePendingMessageHydrationChanges() throws -> [UpdatedMessageChange] {
        guard !pendingMessageHydrationCandidates.isEmpty else {
            return []
        }

        expirePendingMessageHydrationCandidates()
        guard !pendingMessageHydrationCandidates.isEmpty else {
            return []
        }

        let rowIDs = Array(pendingMessageHydrationCandidates.keys)
        let fetchedMessageRows = try db.mappedMessageRows(rowIDs: rowIDs)
        let messageRowsByRowID = Dictionary(fetchedMessageRows.map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
        let messageRows = Array(messageRowsByRowID.values)

        // Candidates whose row has vanished produce no event and have no fallible
        // work left, so drop them now regardless of what the payload pass finds.
        for rowID in rowIDs where messageRowsByRowID[rowID] == nil {
            pendingMessageHydrationCandidates.removeValue(forKey: rowID)
        }

        // Cheap gate before the expensive payload fetch + map/hash. A link preview
        // lives in `payload_data`, so rows whose payload hasn't landed stay pending
        // for just the join cost. Attachment readiness lives in the `attachment`
        // table, so read those rows' transfer_state directly: rows with every
        // attachment finished graduate to the payload pass; terminally-failed (or
        // attachment-less) rows are dropped now since they'll never resolve;
        // still-transferring rows stay pending.
        let payloadLandedMessageRowIDs = messageRows.compactMap { row -> Int? in
            switch pendingMessageHydrationCandidates[row.rowID]?.kind {
            case .attachmentLoad: return row.rowID
            case .linkPreview: return row.payloadData?.isEmpty == false ? row.rowID : nil
            case nil: return nil
            }
        }
        let attachmentRowsByMessageRowID = try attachmentRows(forMessageRowIDs: payloadLandedMessageRowIDs)

        var hydratableRows: [MappedMessageRow] = []
        var fingerprints: [Int: SHA256.Digest] = [:]
        for row in messageRows {
            let candidate = pendingMessageHydrationCandidates[row.rowID]
            switch candidate?.kind {
            case .linkPreview:
                guard row.payloadData?.isEmpty == false else { break }
                let fingerprint = Self.hydrationFingerprint(
                    row: row,
                    attachmentRows: attachmentRowsByMessageRowID[row.rowID] ?? []
                )
                if fingerprint != candidate?.mappedFingerprint {
                    fingerprints[row.rowID] = fingerprint
                    hydratableRows.append(row)
                }
            case .attachmentLoad:
                let rows = attachmentRowsByMessageRowID[row.rowID] ?? []
                let states = rows.compactMap(\.transferStateValue)
                if states.isEmpty || states.contains(where: \.isTerminalFailure) {
                    pendingMessageHydrationCandidates.removeValue(forKey: row.rowID)
                } else if row.balloonBundleID == BalloonBundleKind.url.rawValue {
                    let regularStates = rows
                        .filter { !Self.isPluginPayloadAttachmentRow($0) }
                        .compactMap(\.transferStateValue)
                    let payloadStates = rows
                        .filter { Self.isPluginPayloadAttachmentRow($0) }
                        .compactMap(\.transferStateValue)
                    if regularStates.allSatisfy({ $0 == .finished })
                        && !payloadStates.contains(where: \.isTransferring) {
                        hydratableRows.append(row)
                    }
                } else if states.allSatisfy({ $0 == .finished }) {
                    hydratableRows.append(row)
                }
            case nil:
                break
            }
        }
        guard !hydratableRows.isEmpty else {
            return []
        }

        let payloadRows = try PlatformAPI.messagePayloadRows(db: db, messageRows: hydratableRows, threadID: "")
        let mappedByRowID = try PlatformAPI.mapAndHashMessagesWithHydrationByRowID(
            messageRows: hydratableRows,
            attachmentRows: payloadRows.attachmentRows,
            reactionRows: payloadRows.reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        )

        var changes: [UpdatedMessageChange] = []
        for row in hydratableRows {
            guard let candidate = pendingMessageHydrationCandidates[row.rowID] else {
                continue
            }

            if candidate.kind == .linkPreview {
                let mapped = mappedByRowID[row.rowID]
                let mappedMessages = mapped?.messages ?? []
                let awaitsRichLinkAttachments = mapped?.awaitsRichLinkAttachments ?? false
                let containsPreview = Self.mappedMessagesContainPreview(mappedMessages)
                let digest = Self.previewDigest(for: mappedMessages)
                let fingerprint = fingerprints[row.rowID]

                if !containsPreview || digest == candidate.emittedPreviewDigest {
                    if containsPreview && !awaitsRichLinkAttachments {
                        if Self.mappedMessagesContainLoadingAttachments(mappedMessages) {
                            pendingMessageHydrationCandidates[row.rowID]?.kind = .attachmentLoad
                            pendingMessageHydrationCandidates[row.rowID]?.mappedFingerprint = nil
                            pendingMessageHydrationCandidates[row.rowID]?.emittedPreviewDigest = nil
                        } else {
                            pendingMessageHydrationCandidates.removeValue(forKey: row.rowID)
                        }
                    } else {
                        pendingMessageHydrationCandidates[row.rowID]?.mappedFingerprint = fingerprint
                    }
                    continue
                }

                changes.append(UpdatedMessageChange(
                    rowID: row.rowID,
                    chatGUID: row.threadID ?? candidate.chatGUID,
                    isNew: false,
                    wasRead: false,
                    wasEdited: false,
                    isHydrationUpdate: true
                ))
                if let fingerprint, awaitsRichLinkAttachments {
                    linkPreviewCommitsAwaitingSend[row.rowID] = .keep(
                        mappedFingerprint: fingerprint,
                        emittedPreviewDigest: digest
                    )
                } else if Self.mappedMessagesContainLoadingAttachments(mappedMessages) {
                    linkPreviewCommitsAwaitingSend[row.rowID] = .convertToAttachmentLoad
                } else {
                    messageHydrationRowIDsAwaitingSendCommit.append(row.rowID)
                }
                continue
            }

            changes.append(UpdatedMessageChange(
                rowID: row.rowID,
                chatGUID: row.threadID ?? candidate.chatGUID,
                isNew: false,
                wasRead: false,
                wasEdited: false,
                isHydrationUpdate: true
            ))
            // Keep the candidate pending until its hydration event is sent
            // (commitPendingSends); a send failure then retries it next tick.
            messageHydrationRowIDsAwaitingSendCommit.append(row.rowID)
        }

        return changes
    }

    private func resolvePendingSendStatusChanges() throws -> [UpdatedMessageChange] {
        guard !pendingSendStatusCandidates.isEmpty else {
            return []
        }

        let now = Date()
        let messageRows = try db.mappedMessageRows(rowIDs: Array(pendingSendStatusCandidates.keys))
        let messageRowsByRowID = Dictionary(messageRows.map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })

        var changes: [UpdatedMessageChange] = []
        var finishedRowIDs: [Int] = []
        for (rowID, candidate) in pendingSendStatusCandidates {
            guard let row = messageRowsByRowID[rowID] else {
                finishedRowIDs.append(rowID)
                continue
            }

            let isErrored = row.error != 0
            let isSent = row.isSent != 0
            let isExpired = now.timeIntervalSince(candidate.firstSeen) >= pendingSendStatusTimeout
            guard isErrored != candidate.isErrored || isSent != candidate.isSent || isExpired else {
                continue
            }
            changes.append(UpdatedMessageChange(
                rowID: rowID,
                chatGUID: row.threadID ?? candidate.chatGUID,
                isNew: false,
                wasRead: false,
                wasEdited: false,
                isHydrationUpdate: true
            ))
            sendStatusRowStatesAwaitingSendCommit[rowID] = PendingSendStatusRowState(
                isErrored: isErrored,
                isSent: isSent,
                isFinished: (isSent && !isErrored) || isExpired
            )
        }

        for rowID in finishedRowIDs {
            pendingSendStatusCandidates.removeValue(forKey: rowID)
        }
        return changes
    }

    private func attachmentRows(forMessageRowIDs messageRowIDs: [Int]) throws -> [Int: [MappedAttachmentRow]] {
        guard !messageRowIDs.isEmpty else { return [:] }
        return Dictionary(grouping: try db.mappedAttachmentRows(messageRowIDs: messageRowIDs), by: \.msgRowID)
    }

    private static func isPluginPayloadAttachmentRow(_ row: MappedAttachmentRow) -> Bool {
        let name = row.transferName?.isEmpty == false ? row.transferName : row.filename
        return name?.lowercased().hasSuffix(".pluginpayloadattachment") == true
    }

    private static func hydrationFingerprint(row: MappedMessageRow, attachmentRows: [MappedAttachmentRow]) -> SHA256.Digest {
        var hasher = SHA256()
        let payload = row.payloadData ?? Data()
        hasher.update(data: Data("\(payload.count):".utf8))
        hasher.update(data: payload)
        for attachment in attachmentRows.sorted(by: { ($0.attachmentID ?? "") < ($1.attachmentID ?? "") }) {
            guard let attachmentID = attachment.attachmentID else { continue }
            let hasFilename = attachment.filename?.isEmpty == false
            let isAvailable = attachment.transferStateValue == .finished
                && (attachment.filename.map { FileManager.default.fileExists(atPath: replaceTilde($0)) } ?? false)
            let isFailed = attachment.transferStateValue?.isTerminalFailure == true
            hasher.update(data: Data("\(attachmentID):\(hasFilename):\(isAvailable):\(isFailed);".utf8))
        }
        return hasher.finalize()
    }

    private static func previewDigest(for messages: [PlatformSDK.Message]) -> SHA256.Digest {
        var hasher = SHA256()
        func feed(_ value: String?) {
            if let value {
                hasher.update(data: Data("\(value.utf8.count):".utf8))
                hasher.update(data: Data(value.utf8))
            } else {
                hasher.update(data: Data("nil;".utf8))
            }
        }
        func feedAttachment(_ attachment: PlatformSDK.Attachment) {
            feed(attachment.id)
            feed(attachment.srcURL)
            feed(attachment.loading.map(String.init))
            feed(attachment.size.map { "\($0.width)x\($0.height)" })
        }
        for message in messages {
            feed(message.id)
            feed(message.iframeURL)
            hasher.update(data: Data("L".utf8))
            for link in message.links ?? [] {
                feed(link.url)
                feed(link.favicon)
                feed(link.img)
                feed(link.imgSize.map { "\($0.width)x\($0.height)" })
                feed(link.title)
                feed(link.summary)
            }
            hasher.update(data: Data("T".utf8))
            for tweet in message.tweets ?? [] {
                feed(tweet.id)
                feed(tweet.user.imgURL)
                feed(tweet.user.name)
                feed(tweet.user.username)
                feed(tweet.text)
                feed(tweet.url)
                for attachment in tweet.attachments ?? [] {
                    feedAttachment(attachment)
                }
            }
            hasher.update(data: Data("A".utf8))
            for attachment in message.attachments ?? [] {
                feedAttachment(attachment)
            }
            hasher.update(data: Data("|".utf8))
        }
        return hasher.finalize()
    }

    private func expirePendingMessageHydrationCandidates() {
        let now = Date()
        let expiredRowIDs = pendingMessageHydrationCandidates.compactMap { element -> Int? in
            let (rowID, candidate) = element
            return now.timeIntervalSince(candidate.firstSeen) >= pendingMessageHydrationTimeout ? rowID : nil
        }
        for rowID in expiredRowIDs {
            pendingMessageHydrationCandidates.removeValue(forKey: rowID)
        }
    }

    // Some message content hydrates after the row is first written, so we track
    // the row and emit a follow-up `isHydrationUpdate` once it lands. Two kinds:
    //
    //  - Link preview: Messages writes the row, then populates `payload_data`
    //    with the rich preview a moment later. Outgoing rows get it once the
    //    local fetch finishes; incoming rows can arrive as a placeholder (or with
    //    no payload) and get the sender's follow-up payload a few seconds later.
    //    Tracked for URL balloon rows in both directions. Re-mapped only when the
    //    payload or its attachments change, and resolved once every payload
    //    attachment the preview references is on disk.
    //  - Attachment load: an attachment row starts at a transferring state and
    //    flips to `finished` once the file lands. Tracked for ANY direction
    //    (incoming downloads and outgoing uploads alike) whenever a mapped
    //    attachment is still `loading`. Resolved when every attachment finishes;
    //    a terminal `transfer_state` failure drops the candidate without an event.
    //
    // Known gaps (accepted, see plan-eng-review):
    //  - Both kinds rely on the row appearing in `changes` while still un-hydrated.
    //    The polling query only watches ROWID/date_read/date_edited, so if Messages
    //    flips `balloon_bundle_id`/`transfer_state` without bumping those columns,
    //    or the watcher restarts between insert and hydration, the follow-up is
    //    missed.
    //  - A terminally-failed attachment is dropped silently: we stop polling but
    //    don't emit a corrective event, so the last-sent `loading` state sticks in
    //    the consumer (tracked separately — surface a failed attachment state).
    private func trackPendingMessageHydrationCandidates(
        changes: [UpdatedMessageChange],
        messageRowsByRowID: [Int: MappedMessageRow],
        mappedByRowID: [Int: PlatformAPI.MappedRowMessages],
        attachmentRowsByMessageRowID: [Int: [MappedAttachmentRow]],
        initialLinkPreviewFingerprints: [Int: SHA256.Digest]
    ) {
        let now = Date()
        let rowsAwaitingSend = Set(messageHydrationRowIDsAwaitingSendCommit)
        for change in changes where !rowsAwaitingSend.contains(change.rowID) {
            guard let row = messageRowsByRowID[change.rowID] else {
                continue
            }

            let mapped = mappedByRowID[row.rowID]
            let mappedMessages = mapped?.messages ?? []
            let awaitsRichLinkAttachments = mapped?.awaitsRichLinkAttachments ?? false
            let attachmentRows = attachmentRowsByMessageRowID[row.rowID] ?? []
            if change.isNew,
               (row.balloonBundleID == BalloonBundleKind.url.rawValue && !Self.mappedMessagesContainPreview(mappedMessages))
                   || awaitsRichLinkAttachments {
                rememberPendingMessageHydrationCandidate(
                    row: row,
                    chatGUID: change.chatGUID,
                    firstSeen: now,
                    kind: .linkPreview,
                    mappedFingerprint: initialLinkPreviewFingerprints[row.rowID]
                        ?? Self.hydrationFingerprint(row: row, attachmentRows: attachmentRows),
                    emittedPreviewDigest: Self.previewDigest(for: mappedMessages)
                )
            } else if Self.mappedMessagesContainLoadingAttachments(mappedMessages)
                || (!change.isNew
                    && row.balloonBundleID == BalloonBundleKind.url.rawValue
                    && attachmentRows.contains { $0.transferStateValue?.isTransferring == true }) {
                rememberPendingMessageHydrationCandidate(
                    row: row,
                    chatGUID: change.chatGUID,
                    firstSeen: now,
                    kind: .attachmentLoad
                )
            } else if pendingMessageHydrationCandidates[row.rowID]?.kind == .attachmentLoad {
                pendingMessageHydrationCandidates.removeValue(forKey: row.rowID)
            }
        }
    }

    func seedPendingSendStatusCandidates() throws {
        let now = Date()
        let since = Int64((now.timeIntervalSinceReferenceDate - pendingSendStatusTimeout) * 1_000_000_000)
        let recentRowIDs = try db.sentMessageIDs(since: try db.lastMessageRowID() - maxPendingSendStatusCandidates).map(\.rowID)
        for row in try db.mappedMessageRows(rowIDs: recentRowIDs).reversed()
            where row.isOutgoingSendCandidate && row.isSent == 0 && row.error == 0 && pendingSendStatusCandidates[row.rowID] == nil {
            guard let chatGUID = row.threadID, let date = row.date, Int64(date) > since else {
                continue
            }
            if pendingSendStatusCandidates.count >= maxPendingSendStatusCandidates {
                pendingSendStatusCandidates.removeFirst()
            }
            pendingSendStatusCandidates[row.rowID] = PendingSendStatusCandidate(
                firstSeen: now,
                chatGUID: chatGUID,
                isErrored: false,
                isSent: false
            )
        }
    }

    private func trackPendingSendStatusCandidates(
        changes: [UpdatedMessageChange],
        messageRowsByRowID: [Int: MappedMessageRow]
    ) {
        let now = Date()
        for change in changes where change.isNew && pendingSendStatusCandidates[change.rowID] == nil {
            guard let row = messageRowsByRowID[change.rowID],
                  row.isOutgoingSendCandidate,
                  row.isSent == 0 || row.error != 0 else {
                continue
            }
            if pendingSendStatusCandidates.count >= maxPendingSendStatusCandidates {
                pendingSendStatusCandidates.removeFirst()
            }
            pendingSendStatusCandidates[row.rowID] = PendingSendStatusCandidate(
                firstSeen: now,
                chatGUID: row.threadID ?? change.chatGUID,
                isErrored: row.error != 0,
                isSent: row.isSent != 0
            )
        }
    }

    private func rememberPendingMessageHydrationCandidate(
        row: MappedMessageRow,
        chatGUID: String,
        firstSeen: Date,
        kind: PendingMessageHydrationKind,
        mappedFingerprint: SHA256.Digest? = nil,
        emittedPreviewDigest: SHA256.Digest? = nil
    ) {
        guard pendingMessageHydrationCandidates[row.rowID] == nil else {
            return
        }
        if kind == .linkPreview {
            let linkPreviewCount = pendingMessageHydrationCandidates.values.filter { $0.kind == .linkPreview }.count
            if linkPreviewCount >= maxPendingMessageHydrationCandidates,
               let oldestLinkPreviewID = pendingMessageHydrationCandidates.first(where: { $0.value.kind == .linkPreview })?.key {
                pendingMessageHydrationCandidates.removeValue(forKey: oldestLinkPreviewID)
            }
        }
        pendingMessageHydrationCandidates[row.rowID] = PendingMessageHydrationCandidate(
            firstSeen: firstSeen,
            chatGUID: row.threadID ?? chatGUID,
            kind: kind,
            mappedFingerprint: mappedFingerprint,
            emittedPreviewDigest: emittedPreviewDigest
        )
    }

    private static func mappedMessagesContainPreview(_ messages: [PlatformSDK.Message]) -> Bool {
        messages.contains { message in
            message.links?.isEmpty == false
                || message.tweets?.isEmpty == false
                || message.iframeURL?.isEmpty == false
        }
    }

    private static func mappedMessagesContainLoadingAttachments(_ messages: [PlatformSDK.Message]) -> Bool {
        messages.contains { message in
            message.attachments?.contains { $0.loading == true } == true
        }
    }
}
