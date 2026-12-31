import Foundation
import IMDatabase
import Logging
import IMessageCore
import PlatformSDK

private let messagePageLimit = 20
private let platformLog = Logger(imessageLabel: "platform-api")
private let messageSendTimeout: TimeInterval = 45
private let reactionSendTimeout: TimeInterval = 5
private let loadAttachmentTimeout: TimeInterval = 60
private let readReceiptLandTimeout: TimeInterval = 3
private let messageDeleteLandTimeout: TimeInterval = 3

/// Process-wide PlatformAPI facade.
///
/// `IMessageHost` owns singleton process state, so callers should create only one
/// PlatformAPI instance per process and share it across wrapper surfaces.
public final class PlatformAPI {
    private static let activeInstance = Protected<ObjectIdentifier?>()

    public typealias EventCallback = @Sendable ([ServerEvent]) async throws -> Void
    public typealias ReportErrorMessage = @Sendable (_ message: String) throws -> Void

    public enum AssetResult: Sendable {
        case url(String)
        case data(Data)
    }

    private let accountID: String
    let errorMessageReporter: ReportErrorMessage?

    private let database = PlatformAPIDatabase()
    private let currentUserCache = Protected<PlatformSDK.CurrentUser?>()
    private let dndUserIDs = Protected(Set<String>())
    private typealias QueuedReadReceipt = (id: UUID, task: Task<Void, Error>)
    private let queuedReadReceipts = Protected<[String: QueuedReadReceipt]>([:])

    private static let selectedThreadActivityState = Protected(SelectedThreadActivitySelection())
    let hasBeenDisposed = Protected(false)

    public init(accountID: String, reportErrorMessage: ReportErrorMessage? = nil, enforceSingleton: Bool = true) throws {
        self.accountID = accountID
        self.errorMessageReporter = reportErrorMessage
        if enforceSingleton {
            try Self.claimActiveInstance(ObjectIdentifier(self))
        }
    }

    private static func claimActiveInstance(_ owner: ObjectIdentifier) throws {
        try activeInstance.withLock { activeInstance in
            guard activeInstance == nil else {
                throw ErrorMessage("iMessage PlatformAPI is a singleton and can only be constructed once in this process")
            }
            activeInstance = owner
        }
    }

    private static func releaseActiveInstance(_ owner: ObjectIdentifier) {
        activeInstance.withLock { activeInstance in
            guard activeInstance == owner else { return }
            activeInstance = nil
        }
    }

    /// Runs a DB query off the caller actor with the cached current user resolved.
    /// Captures `accountID`, `database`, and `currentUserCache` before crossing
    /// into the @Sendable closure so `self` doesn't need to.
    func runDBQuery<T>(
        _ work: @escaping @Sendable (IMDatabase, PlatformSDK.CurrentUser, String /*accountID*/) throws -> T
    ) async throws -> T {
        let accountID = accountID
        let database = database
        let currentUserCache = currentUserCache
        return try await Task.detached(priority: .userInitiated) {
            try database.withDatabase { db in
                let currentUser = try Self.currentUser(db: db, cache: currentUserCache)
                return try work(db, currentUser, accountID)
            }
        }.value
    }

    nonisolated private static func currentUser(db: IMDatabase, cache: Protected<PlatformSDK.CurrentUser?>) throws -> PlatformSDK.CurrentUser {
        try cache.withLock { cachedUser in
            if let cachedUser {
                return cachedUser
            }

            let currentUser = try PlatformSDK.CurrentUser.fetch(from: db)
            cachedUser = currentUser
            return currentUser
        }
    }

    public func getCurrentUser() async throws -> PlatformSDK.CurrentUser {
        let database = database
        let currentUserCache = currentUserCache
        return try await Task.detached(priority: .userInitiated) {
            try database.withDatabase { db in
                try Self.currentUser(db: db, cache: currentUserCache).hashed()
            }
        }.value
    }

    public func subscribeToEvents(_ onEvent: @escaping EventCallback) {
        EventWatcherLifecycle.shared.subscribeToEvents(
            onEvent,
            accountID: accountID,
            reportErrorMessage: errorMessageReporter
        )
    }

    public func startEventWatchingFromCurrentState() async throws {
        let database = database
        let currentUserCache = currentUserCache
        let snapshot = try await Task.detached(priority: .userInitiated) {
            try database.withDatabase { db in
                (
                    cursor: try db.messageUpdateCursorSnapshot(),
                    currentUserID: try Self.currentUser(db: db, cache: currentUserCache).id
                )
            }
        }.value
        try EventWatcherLifecycle.shared.startEventWatchingFromCurrentState(
            cursor: snapshot.cursor,
            currentUserID: snapshot.currentUserID
        )
    }

    public func searchMessages(
        typed: String,
        threadID: String?,
        mediaOnly: Bool?,
        sender: String?,
        pagination: PlatformSDK.PaginationArg? = nil,
        limit: Int? = nil
    ) async throws -> PlatformSDK.PaginatedWithCursors<PlatformSDK.Message> {
        try await runDBQuery { db, currentUser, accountID in
            try Self.searchMessages(
                db: db,
                query: typed,
                threadID: threadID,
                mediaOnly: mediaOnly ?? false,
                sender: sender,
                currentUserID: currentUser.id,
                accountID: accountID,
                pagination: pagination,
                limit: limit
            )
        }
    }

    public func getThreads(folderName: String, pagination: PlatformSDK.PaginationArg?) async throws -> PlatformSDK.PaginatedWithCursors<PlatformSDK.Thread> {
        try await runDBQuery { db, currentUser, accountID in
            try Self.getThreads(
                db: db,
                folderName: folderName,
                pagination: pagination,
                currentUser: currentUser,
                accountID: accountID
            )
        }
    }

    public func getMessages(threadID: String, pagination: PlatformSDK.PaginationArg?) async throws -> PlatformSDK.Paginated<PlatformSDK.Message> {
        try await runDBQuery { db, currentUser, accountID in
            try Self.getMessages(
                db: db,
                threadID: threadID,
                pagination: pagination,
                currentUserID: currentUser.id,
                accountID: accountID
            )
        }
    }

    public func getThread(threadID: String) async throws -> PlatformSDK.Thread? {
        try await runDBQuery { db, currentUser, accountID in
            try Self.getThread(
                db: db,
                threadID: threadID,
                currentUser: currentUser,
                accountID: accountID
            )
        }
    }

    public func getThreadIDs() async throws -> [String] {
        try await runDBQuery { db, _, _ in
            try db.allThreadGUIDs().map { Hasher.thread.tokenizeRemembering(pii: $0) }
        }
    }

    public func getMessage(threadID: String, messageID: String) async throws -> PlatformSDK.Message? {
        try await runDBQuery { db, currentUser, accountID in
            try Self.getMessage(
                db: db,
                threadID: threadID,
                messageID: messageID,
                currentUserID: currentUser.id,
                accountID: accountID
            )
        }
    }

    public func createThread(userIDs publicUserIDs: [String], title: String?, messageText: String?) async throws -> PlatformSDK.CreateThreadResult {
        guard !publicUserIDs.isEmpty else {
            return .boolean(false)
        }
        let userIDs = try publicUserIDs.map(Self.originalParticipantID)

        guard let messageText, !messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ErrorMessage("no message")
        }

        if userIDs.count == 1 {
            let existingThreadID = "\(isTahoeOrUp ? "any" : "iMessage");-;\(userIDs[0])"
            let existingThread = try await runDBQuery { db, currentUser, accountID in
                try Self.getThread(
                    db: db,
                    threadID: existingThreadID,
                    currentUser: currentUser,
                    accountID: accountID
                )
            }

            if let existingThread {
                try await withMessageSendLock {
                    try await withMessagesController { controller in
                        try await controller.sendMessage(
                            threadID: existingThreadID,
                            addresses: nil,
                            text: messageText,
                            filePath: nil,
                            quotedMessage: nil
                        )
                    }
                }
                return .thread(existingThread)
            }
        }

        try await withMessageSendLock {
            try await withMessagesController { controller in
                try await controller.sendMessage(
                    threadID: nil,
                    addresses: userIDs,
                    text: messageText,
                    filePath: nil,
                    quotedMessage: nil
                )
            }
        }
        return .boolean(true)
    }

    public func updateThread(threadID publicThreadID: String, muted: Bool) async throws {
        let database = database
        let (threadID, dndKey) = try await Task.detached(priority: .userInitiated) {
            try database.withDatabase { db -> (String, String?) in
                let threadID = try Self.originalThreadID(db: db, publicThreadID)
                let chat = try db.mappedThreadRow(guid: threadID)
                return (threadID, chat?.roomName?.isEmpty == false ? chat?.groupID : chat?.chatIdentifier)
            }
        }.value
        let key = try dndKey.orThrow(ErrorMessage("chat not found"))
        try await withMessagesController {
            guard Self.permanentDNDThreadIDs().contains(key) != muted else { return }
            try await $0.toggleHideAlerts(threadID: threadID)
            try await retry(withTimeout: 5, interval: 0.1) {
                guard Self.permanentDNDThreadIDs().contains(key) == muted else {
                    throw ErrorMessage("Hide Alerts didn't change this chat")
                }
            }
        }
    }

    public func deleteThread(threadID publicThreadID: String) async throws {
        let threadID = try originalThreadID(for: publicThreadID)
        try await withMessagesController { try await $0.deleteThread(threadID: threadID) }
    }

    public func sendMessage(threadID publicThreadID: String, text: String?, filePath: String?, quotedMessageID: String?) async throws -> PlatformSDK.MessageSendResult {
        if let filePath, !FileManager.default.fileExists(atPath: filePath) {
            throw ErrorMessage("File does not exist: \(filePath)")
        }

        let threadID = try originalThreadID(for: publicThreadID)

        if threadID.hasPrefix("SMS;-;"), threadID.contains("@") {
            throw ErrorMessage("Cannot send message to email address over SMS")
        }

        return try await withMessageSendLock {
            let lastRowID = try await performControllerOperation(
                name: "sendMessage",
                retries: quotedMessageID == nil ? 1 : 2,
                prepareAttempt: { try await self.lastMessageRowID() }
            ) { controller in
                try await controller.sendMessage(
                    threadID: threadID,
                    text: text,
                    filePath: filePath,
                    quotedMessageID: quotedMessageID
                )
            }

            return try await waitForMessageSend(
                threadID: threadID,
                expectedLinkedMessageID: quotedMessageID,
                text: text,
                lastRowID: lastRowID,
                timeout: messageSendTimeout
            )
        }
    }

    public func sendFileFromBuffer(threadID publicThreadID: String, fileBuffer: Data, fileName: String?, quotedMessageID: String?) async throws -> PlatformSDK.MessageSendResult {
        let filePath = try await Task.detached(priority: .userInitiated) {
            try Self.writeTemporaryAttachmentFile(data: fileBuffer, fileName: fileName)
        }.value
        return try await sendMessage(threadID: publicThreadID, text: nil, filePath: filePath, quotedMessageID: quotedMessageID)
    }

    public func editMessage(threadID publicThreadID: String, messageID: String, content text: String?) async throws {
        guard isVenturaOrUp else {
            throw ErrorMessage("Only supported on macOS Ventura or later")
        }

        guard let text, !text.isEmpty else {
            throw ErrorMessage("Tried to edit message to have empty content")
        }

        let threadID = try originalThreadID(for: publicThreadID)
        try await withMessagesController { try await $0.editMessage(threadID: threadID, messageID: messageID, newText: text) }
    }

    public func sendActivityIndicator(type: String, threadID publicThreadID: String?) async throws {
        guard let publicThreadID, !publicThreadID.isEmpty else {
            platformLog.error("ignoring request to send an activity indicator, no thread id provided")
            return
        }

        guard type == "typing" || type == "none" else {
            return
        }

        let threadID = try originalThreadID(for: publicThreadID)

        // Group chat typing indicators require Tahoe+.
        guard isTahoeOrUp || singleParticipantAddress(threadID) != nil else {
            return
        }

        try await withMessagesController { controller in
            if type == "typing" {
                try await controller.sendTypingStatus(threadID: threadID)
            } else {
                try await controller.clearTypingStatus()
            }
        }
    }

    public func deleteMessage(threadID publicThreadID: String, messageID: String, forEveryone: Bool = true) async throws {
        let threadID = try originalThreadID(for: publicThreadID)
        let (guid, partIndex) = messageIDParts(fromID: messageID)
        if let partIndex, partIndex < 0 {
            throw ErrorMessage("Cannot delete message part \(messageID)")
        }
        enum DeleteTarget {
            case alreadyDeleted
            case live(row: MappedMessageRow, beforeMappedIDs: [String], targetPartIndex: Int?, controllerMessageID: String)
        }
        let target = try await runDBQuery { db, currentUser, accountID -> DeleteTarget in
            guard let row = try db.mappedMessageRow(guid: guid, inChat: threadID) else {
                if !forEveryone,
                   let anyRow = try db.mappedMessageRow(guid: guid),
                   anyRow.threadID == nil {
                    return .alreadyDeleted
                }
                throw ErrorMessage("Could not find message \(messageID)")
            }
            let beforeMessages = try Self.mappedMessages(
                db: db,
                messageRow: row,
                threadID: threadID,
                currentUserID: currentUser.id,
                accountID: accountID
            )
            guard let beforeMessage = beforeMessages.first(where: { $0.id == messageID }) else {
                throw ErrorMessage("Could not find message \(messageID)")
            }
            guard beforeMessage.isAction != true else {
                throw ErrorMessage("Cannot delete action message \(messageID)")
            }
            let dbParts = try db.message(with: GUID<Message>(stringLiteral: guid), withAttachments: false)?.message.parts ?? []
            let mapper = Mapper(
                messageRow: row,
                attachmentRows: [],
                reactionRows: [],
                currentUserID: currentUser.id,
                accountID: accountID
            )
            let decodedParts = mapper.decodeAttributedMessageParts(summaryInfo: mapper.parseSummaryInfo())
            if !forEveryone || row.error != 0,
               decodedParts.contains(where: \.isUnsent),
               dbParts.count > 1 {
                throw ErrorMessage("Cannot locally delete individual parts of a partially unsent message \(messageID)")
            }
            let targetPartIndex: Int?
            if !decodedParts.isEmpty {
                let matchedPart = decodedParts.first { part in
                    let id = part.index == 0 ? guid : "\(guid)_\(part.index)"
                    return id == messageID
                }
                if let originalPart = matchedPart?.originalPart {
                    let sharingCount = decodedParts.filter { $0.originalPart == originalPart }.count
                    guard sharingCount == 1 else {
                        throw ErrorMessage("Cannot delete split message part \(messageID)")
                    }
                    guard dbParts.contains(where: { $0.index.rawValue == originalPart }) else {
                        throw ErrorMessage("Could not find message part \(messageID)")
                    }
                    targetPartIndex = originalPart
                } else if dbParts.count == 1 {
                    targetPartIndex = dbParts[0].index.rawValue
                } else if let partIndex {
                    guard dbParts.contains(where: { $0.index.rawValue == partIndex }) else {
                        throw ErrorMessage("Could not find message part \(messageID)")
                    }
                    targetPartIndex = partIndex
                } else {
                    targetPartIndex = dbParts.first(where: { $0.index.rawValue == 0 })?.index.rawValue
                }
            } else if dbParts.isEmpty {
                targetPartIndex = nil
            } else if let partIndex {
                guard dbParts.contains(where: { $0.index.rawValue == partIndex }) else {
                    throw ErrorMessage("Could not find message part \(messageID)")
                }
                targetPartIndex = partIndex
            } else {
                targetPartIndex = dbParts.count == 1 ? dbParts[0].index.rawValue : dbParts.first(where: { $0.index.rawValue == 0 })?.index.rawValue
            }
            let controllerMessageID: String
            if dbParts.count > 1, let targetPartIndex {
                controllerMessageID = targetPartIndex == 0 ? guid : "\(guid)_\(targetPartIndex)"
            } else {
                controllerMessageID = guid
            }
            return .live(row: row, beforeMappedIDs: beforeMessages.map(\.id), targetPartIndex: targetPartIndex, controllerMessageID: controllerMessageID)
        }

        guard case let .live(row, beforeMappedIDs, targetPartIndex, controllerMessageID) = target else {
            try await EventWatcherLifecycle.shared.sendEvents([
                .deleteMessages(threadID: publicThreadID, ids: [messageID])
            ])
            return
        }

        if forEveryone, row.error == 0 {
            guard row.isFromMe != 0 else {
                throw ErrorMessage("Can only unsend your own messages")
            }
            if row.service.map(Chat.ServiceName.init(rawValue:))?.isSMS == true {
                throw ErrorMessage("Can only unsend iMessages")
            }
            try await withMessagesController { try await $0.undoSend(threadID: threadID, messageID: controllerMessageID) }
            return
        }

        try await withMessagesController { try await $0.deleteMessage(threadID: threadID, messageID: controllerMessageID) }
        let removedWholeMessage: Bool = try await retry(withTimeout: messageDeleteLandTimeout, interval: 0.1) {
            try await self.runDBQuery { db, _, _ in
                guard try db.mappedMessageRow(guid: guid, inChat: threadID) != nil else {
                    return true
                }
                if let targetPartIndex {
                    let afterParts = try db.message(with: GUID<Message>(stringLiteral: guid), withAttachments: false)?.message.parts ?? []
                    if !afterParts.contains(where: { $0.index.rawValue == targetPartIndex }) {
                        return false
                    }
                }
                throw ErrorMessage("Messages didn't delete \(messageID)")
            }
        }

        let removedIDs = removedWholeMessage && !beforeMappedIDs.isEmpty ? beforeMappedIDs : [messageID]
        try await EventWatcherLifecycle.shared.sendEvents([
            .deleteMessages(threadID: publicThreadID, ids: removedIDs)
        ])
    }

    public func sendReadReceipt(threadID publicThreadID: String) async throws {
        let database = database
        let (threadID, isRead) = try await Task.detached(priority: .userInitiated) {
            try database.withDatabase { db in
                let threadID = try Self.originalThreadID(db: db, publicThreadID)
                return (threadID, try db.isThreadRead(chatGUID: threadID))
            }
        }.value
        guard !isRead else {
            return
        }

        let queuedReadReceipts = queuedReadReceipts
        let task = queuedReadReceipts.withLock { queued in
            if let receipt = queued[threadID] { return receipt.task }
            let id = UUID()
            let task = MessagesControllerAutomationLane.escapingTask {
                defer { Self.dequeueReadReceipt(queuedReadReceipts, threadID: threadID, id: id) }
                try await self.markThreadRead(threadID: threadID, publicThreadID: publicThreadID) {
                    Self.dequeueReadReceipt(queuedReadReceipts, threadID: threadID, id: id)
                }
            }
            queued[threadID] = (id, task)
            return task
        }
        try await task.value
    }

    private static func dequeueReadReceipt(_ queued: Protected<[String: QueuedReadReceipt]>, threadID: String, id: UUID) {
        queued.withLock { queued in
            if queued[threadID]?.id == id { queued[threadID] = nil }
        }
    }

    private func markThreadRead(
        threadID: String,
        publicThreadID: String,
        onStart: @escaping @Sendable () -> Void
    ) async throws {
        let database = database
        let readNow: @Sendable () async throws -> Bool = {
            try await Task.detached(priority: .userInitiated) {
                try database.withDatabase { try $0.isThreadRead(chatGUID: threadID) }
            }.value
        }
        try await retry(retries: 1, interval: 1) { attempt in
            if attempt > 0, try await readNow() { return }
            let path: String = try await withMessagesController { controller in
                onStart()
                guard try await !readNow() else { return "already-read" }
                return try await controller.toggleThreadRead(threadID: threadID, read: true, isAlreadyDone: readNow)
            }
            try await retry(withTimeout: readReceiptLandTimeout, interval: 0.1) {
                guard try await readNow() else {
                    throw ErrorMessage("Messages didn't mark \(publicThreadID) read (\(path))")
                }
            }
        } shouldRetry: {
            !($0 is MessagesControlPermissionError)
        } onError: { _, retriesLeft, error in
            platformLog.error("sendReadReceipt failed, retries left: \(retriesLeft): \(error)")
            self.reportErrorMessage("imessage sendReadReceipt failed: \(error)")
        }
    }

    public func addReaction(threadID publicThreadID: String, messageID: String, reactionKey: String) async throws {
        try await setReaction(threadID: publicThreadID, messageID: messageID, reaction: reactionKey, on: true)
    }

    public func removeReaction(threadID publicThreadID: String, messageID: String, reactionKey: String) async throws {
        try await setReaction(threadID: publicThreadID, messageID: messageID, reaction: reactionKey, on: false)
    }

    public func loadAttachment(messageID: String) async throws {
        guard let reference = try await resolveMessageReference(messageID: messageID) else {
            throw ErrorMessage("Could not find message \(messageID)")
        }

        if let existingMessage = try await getMessage(threadID: reference.threadID, messageID: reference.messageID) {
            let attachments = existingMessage.attachments ?? []
            guard !attachments.isEmpty else {
                throw ErrorMessage("Message \(messageID) has no attachments")
            }
        }

        let threadID = try originalThreadID(for: reference.threadID)
        try await withMessagesController { try await $0.loadAttachment(threadID: threadID, messageID: reference.messageID) }

        let loadedMessage = try await waitForLoadedAttachment(
            threadID: reference.threadID,
            messageID: reference.messageID,
            timeout: loadAttachmentTimeout
        )
        try await EventWatcherLifecycle.shared.sendEvents([
            .updateMessages(threadID: reference.threadID, patches: [loadedMessage.jsonObject])
        ])
    }

    private func waitForLoadedAttachment(
        threadID: String,
        messageID: String,
        timeout: TimeInterval
    ) async throws -> PlatformSDK.Message {
        let changes = try database.changeTopic()
        return try await DatabaseTickWaits.loadedAttachment(
            messageID: messageID,
            timeout: timeout,
            changes: changes,
            loadMessage: {
                try await self.getMessage(threadID: threadID, messageID: messageID)
            },
            terminalAttachmentFailureState: {
                try await self.terminalAttachmentFailureState(messageID: messageID)
            }
        )
    }

    /// Returns the first attachment state on `messageID` that is terminal failure
    /// (error / recoverableError / rejected), or `nil` if none have failed.
    private func terminalAttachmentFailureState(messageID: String) async throws -> Attachment.IMFileTransferState? {
        try await runDBQuery { db, _, _ -> Attachment.IMFileTransferState? in
            let guid = messageGUID(fromID: messageID)
            guard let msgRow = try db.mappedMessageRow(guid: guid) else { return nil }

            return try db.mappedAttachmentRows(messageRowIDs: [msgRow.rowID])
                .compactMap(\.transferStateValue)
                .first { $0.isTerminalFailure }
        }
    }

    private func setReaction(threadID publicThreadID: String, messageID: String, reaction: String, on: Bool) async throws {
        if reaction == "sticker" {
            throw ErrorMessage(on ? "Adding sticker reactions isn't supported" : "Removing sticker reactions isn't supported")
        }

        let threadID = try originalThreadID(for: publicThreadID)

        try await retryReactionOperation(threadID: threadID, messageID: messageID, reaction: reaction, on: on)
    }

    public func markAsUnread(threadID publicThreadID: String) async throws {
        let threadID = try originalThreadID(for: publicThreadID)
        try await withMessagesController { try await $0.toggleThreadRead(threadID: threadID, read: false) }
    }

    public func notifyAnyway(threadID publicThreadID: String) async throws {
        let threadID = try originalThreadID(for: publicThreadID)
        try await withMessagesController { try await $0.notifyAnyway(threadID: threadID) }
    }

    public func getThreadActivityStatus(threadID publicThreadID: String) async throws -> ThreadActivityObservation {
        let threadID = try originalThreadID(for: publicThreadID)
        return try await withMessagesController { try await $0.activityStatus(threadID: threadID) }
    }

    public func onThreadSelected(
        threadID publicThreadID: String?,
        sendEvents: @escaping EventCallback
    ) async throws {
        let requestID = try hasBeenDisposed.withLock { disposed in
            guard !disposed else { throw ErrorMessage("PlatformAPI has been disposed") }
            return Self.selectedThreadActivityState.withLock { $0.begin(owner: ObjectIdentifier(self)) }
        }
        guard let publicThreadID, !publicThreadID.isEmpty else {
            return
        }

        guard Defaults.watchThreadActivity,
              !Preferences.enabledExperiments.contains("no_watch_thread") else { return }

        let threadID = try originalThreadID(for: publicThreadID)

        let singleParticipantID = singleParticipantAddress(threadID)
        let hashedThreadID = Hasher.thread.tokenizeRemembering(pii: threadID)
        let selectedThread = SelectedThreadActivitySelection.Thread(
            requestID: requestID,
            threadID: threadID
        ) { [dndUserIDs] status in
            platformLog.debug("activity/\(publicThreadID): received \(status)")

            guard let singleParticipantID else {
                platformLog.debug("activity/\(publicThreadID): NOT syncing; not a single participant \(status)")
                return
            }

            let hashedParticipantID = Hasher.participant.tokenizeRemembering(pii: singleParticipantID)
            let hadDNDStatus = dndUserIDs.withLock { $0.contains(singleParticipantID) }
            var events: [ServerEvent] = [
                .userActivity(
                    activityType: status.activityType,
                    threadID: hashedThreadID,
                    participantID: hashedParticipantID,
                    durationMilliseconds: 120_000,
                    customLabel: nil
                )
            ]

            if let presenceStatus = status.presenceStatus {
                dndUserIDs.withLock {
                    _ = $0.insert(singleParticipantID)
                }
                events.append(
                    .userPresenceUpdated(
                        PlatformSDK.UserPresence(
                            userID: hashedParticipantID,
                            status: presenceStatus
                        )
                    )
                )
            } else if status.didObservePresence, hadDNDStatus {
                dndUserIDs.withLock {
                    _ = $0.remove(singleParticipantID)
                }
                events.append(
                    .userPresenceUpdated(
                        PlatformSDK.UserPresence(
                            userID: hashedParticipantID,
                            status: .idle
                        )
                    )
                )
            } else if status.didObservePresence {
                dndUserIDs.withLock {
                    _ = $0.remove(singleParticipantID)
                }
            }

            do {
                try await sendEvents(events)
            } catch {
                platformLog.error("failed to send activity status: \(String(reflecting: error))")
            }
        }
        try await withMessagesController { controller in
            let readActivity = try Self.threadSupportsActivityObservation(threadID: threadID, controller: controller)
            guard readActivity else { return }
            guard Self.selectedThreadActivityState.withLock({ $0.install(selectedThread) }) else { return }
            platformLog.debug("activity/\(publicThreadID): watching")
            await Self.observeSelectedThreadActivity(
                selectedThread,
                using: controller,
                readActivity: readActivity
            )
        }
    }

    public func getOriginalObject(objName: String, objectID: String) async throws -> String {
        try await runDBQuery { db, currentUser, _ in
            try Self.getOriginalObject(
                db: db,
                objName: objName,
                objectID: objectID,
                currentUserID: currentUser.id
            )
        }
    }

    public func getAsset(pathHex: String, methodName: String?) async throws -> AssetResult {
        let database = database
        return try await Task.detached(priority: .userInitiated) {
            try await Self.getAsset(db: database, pathHex: pathHex, methodName: methodName ?? "")
        }.value
    }

    public func dispose() async throws {
        defer {
            // Also wipes the `plugin-payload-assets/` subdir written by HW/DT renderers; no separate sweeper needed.
            try? FileManager.default.removeItem(at: MessagesPaths.temporaryPlatformAttachmentDirectory)
        }
        defer {
            Self.releaseActiveInstance(ObjectIdentifier(self))
        }

        hasBeenDisposed.withLock { $0 = true }
        clearSelectedThreadActivityIfOwned()
        // Clear cached state so logout/relogin in Messages.app while Beeper
        // restarts the account doesn't reuse stale state.
        currentUserCache.withLock { $0 = nil }
        await SystemSettingsOnboarding.stop()
        EventWatcherLifecycle.shared.cancelWatchingIfNecessary(clearEventCallback: true)
        database.stopListeningAndReset()
        try await disposeCachedMessagesController()
    }

    private func originalThreadID(for publicThreadID: String) throws -> String {
        try database.withDatabase { db in
            try Self.originalThreadID(db: db, publicThreadID)
        }
    }

    private func clearSelectedThreadActivityIfOwned() {
        let owner = ObjectIdentifier(self)
        Self.selectedThreadActivityState.withLock { $0.clear(ifOwnedBy: owner) }
    }

    private static func threadSupportsActivityObservation(threadID: String, controller: MessagesController) throws -> Bool {
        // only watch thread activity for iMessage/RCS chats
        // TODO: implement this for groups
        if threadID.hasPrefix("iMessage;-;") || threadID.hasPrefix("RCS;-;") {
            return true
        }

        guard threadID.hasPrefix("any;-;") else {
            // only bother checking the database if the GUID can't tell us what service the chat is for
            // (can happen seemingly since macOS 26, which can use "any" as a universal GUID prefix)
            #if DEBUG
            platformLog.debug("chat isn't an iMessage 1:1 DM, not watching for activity")
            #endif
            return false
        }

        let chat = try controller.db.chat(withGUID: threadID)
        guard let chat else {
            platformLog.error("onThreadSelected: couldn't locate the chat to watch in the database")
            return false
        }

        let service = try controller.db.latestMessageService(chatRowID: chat.id) ?? chat.serviceName
        guard service == .imessage || service == .rcs else {
            #if DEBUG
            platformLog.debug("chat definitely isn't an iMessage/RCS 1:1 DM, not watching for activity")
            #endif
            return false
        }

        return true
    }

    static func observeSelectedThreadActivity(using controller: MessagesController, readActivity: Bool = true) async {
        guard let selectedThread = selectedThreadActivityState.read().thread else {
            return
        }

        await observeSelectedThreadActivity(
            selectedThread,
            using: controller,
            readActivity: readActivity
        )
    }

    private static func observeSelectedThreadActivity(
        _ selectedThread: SelectedThreadActivitySelection.Thread,
        using controller: MessagesController,
        readActivity: Bool
    ) async {
        @Sendable func sendStatus(_ status: ThreadActivityObservation) {
            MessagesControllerAutomationLane.escapingTask {
                guard selectedThreadActivityState.read().thread?.requestID == selectedThread.requestID else {
                    return
                }
                await selectedThread.sendStatus(status)
            }
        }

        do {
            try await controller.observeIdleActivity(
                requestID: selectedThread.requestID,
                threadID: selectedThread.threadID,
                readActivity: readActivity,
                statusSender: sendStatus
            )
        } catch {
            platformLog.error("failed to observe activity: \(error)")
        }
    }

    @discardableResult
    private func performControllerOperation<AttemptContext>(
        name: String,
        retries: Int,
        prepareAttempt: @escaping @Sendable () async throws -> AttemptContext,
        shouldRetry: ((Error) -> Bool)? = nil,
        _ action: @escaping @Sendable (MessagesController) async throws -> Void,
        afterAttempt: (@Sendable (AttemptContext) async throws -> Void)? = nil
    ) async throws -> AttemptContext {
        return try await retry(retries: retries, { _ in
            let context = try await prepareAttempt()
            try await withMessagesController { controller in
                try await action(controller)
            }
            try await afterAttempt?(context)
            return context
        }, shouldRetry: { !($0 is MessagesControlPermissionError) && shouldRetry?($0) ?? true }, onError: { _, retriesLeft, error in
            platformLog.error("\(name) failed, retries left: \(retriesLeft): \(error)")
            self.reportErrorMessage("imessage \(name) failed: \(error)")
        })
    }

    private func retryReactionOperation(threadID: String, messageID: String, reaction: String, on: Bool) async throws {
        let removalPressed = Protected(false)
        try await withMessageSendLock {
            try await performControllerOperation(
                name: on ? "addReaction" : "removeReaction",
                retries: 2,
                prepareAttempt: { try await self.lastMessageRowID() },
                shouldRetry: { shouldRetryReaction(after: $0, removalPressed: removalPressed.read()) }
            ) { controller in
                try await controller.setReaction(
                    threadID: threadID,
                    messageID: messageID,
                    reactionName: reaction,
                    on: on,
                    willPressRemoval: { removalPressed.withLock { $0 = true } }
                )
            } afterAttempt: { lastRowID in
                do {
                    _ = try await self.waitForMessageSend(
                        threadID: threadID,
                        expectedLinkedMessageID: messageID,
                        text: nil,
                        lastRowID: lastRowID,
                        timeout: reactionSendTimeout,
                        reactionsOnly: true
                    )
                } catch {
                    if !(error is CancellationError) {
                        try? await self.withMessagesController { controller in
                            await controller.closeReactionPickersIfOpen()
                        }
                    }
                    throw error
                }
            }
        }
    }

    private func lastMessageRowID() async throws -> Int {
        let database = database
        return try await Task.detached(priority: .userInitiated) {
            try database.withDatabase { db in
                try db.lastMessageRowID()
            }
        }.value
    }

    private func waitForMessageSend(
        threadID: String,
        expectedLinkedMessageID: String?,
        text: String?,
        lastRowID: Int,
        timeout: TimeInterval,
        reactionsOnly: Bool = false
    ) async throws -> PlatformSDK.MessageSendResult {
        let sentMessageIDs = try await waitForSentMessageIDs(
            threadID: threadID,
            since: lastRowID,
            text: text,
            timeout: timeout,
            reactionsOnly: reactionsOnly
        )
        let messages = try await sentMessages(sentMessageIDs)
        validateLinkedMessageIDs(messages, expectedLinkedMessageID: expectedLinkedMessageID)
        return .messages(messages)
    }

    private func waitForSentMessageIDs(
        threadID: String,
        since lastRowID: Int,
        text: String?,
        timeout: TimeInterval,
        reactionsOnly: Bool = false
    ) async throws -> [(rowID: Int, guid: String)] {
        let database = database
        let changes = try database.changeTopic()
        let conversationMatches = Protected<[String: Bool]>([:])
        // Not via Task.detached, so caller cancellation propagates and the wait
        // stops promptly instead of running to its own timeout.
        return try await DatabaseTickWaits.sentMessageIDs(
            text: text,
            timeout: timeout,
            changes: changes
        ) {
            let rows = try database.withDatabase { db in
                try db.sentMessageIDs(since: lastRowID, reactionsOnly: reactionsOnly)
            }
            var conversationRows = [(rowID: Int, guid: String)]()
            for row in rows {
                guard let sentThreadID = row.threadID else { continue }
                if try await self.isSameConversation(threadID, sentThreadID, cache: conversationMatches) {
                    conversationRows.append((row.rowID, row.guid))
                }
            }
            return text == nil ? Array(conversationRows.prefix(1)) : conversationRows
        }
    }

    private func isSameConversation(_ threadID: String, _ sentThreadID: String, cache: Protected<[String: Bool]>) async throws -> Bool {
        if sentThreadID == threadID {
            return true
        }
        guard !threadIDIsForGroup(threadID), !threadIDIsForGroup(sentThreadID) else {
            return false
        }
        if let cached = cache.read()[sentThreadID] {
            return cached
        }
        let address = threadIDToAddress(threadID)
        let sentAddress = threadIDToAddress(sentThreadID)
        let isSame = try await withMessagesController { controller in
            controller.isSameContact(address, sentAddress)
        }
        cache.withLock { $0[sentThreadID] = isSame }
        return isSame
    }

    private func sentMessages(_ sentMessageIDs: [(rowID: Int, guid: String)]) async throws -> [PlatformSDK.Message] {
        try await runDBQuery { db, currentUser, accountID in
            var messages = [PlatformSDK.Message]()
            for sentMessageID in sentMessageIDs {
                guard let row = try db.mappedMessageRow(guid: sentMessageID.guid) else {
                    continue
                }
                let mapped = try Self.mappedMessages(
                    db: db,
                    messageRow: row,
                    threadID: row.threadID ?? "",
                    currentUserID: currentUser.id,
                    accountID: accountID
                )
                if let message = mapped.first(where: { $0.id == sentMessageID.guid }) ?? mapped.first {
                    messages.append(message)
                }
            }
            return messages
        }
    }

    private func validateLinkedMessageIDs(_ messages: [PlatformSDK.Message], expectedLinkedMessageID: String?) {
        for message in messages where message.isHidden != true {
            let actual = message.linkedMessageID
            guard expectedLinkedMessageID != actual else {
                continue
            }
            platformLog.error("imsg: sent message with incorrect quoted message, intended: \(String(describing: expectedLinkedMessageID)), actual: \(String(describing: actual))")
            reportErrorMessage("imessage sent message with incorrect quoted message, intended=\(expectedLinkedMessageID != nil) actual=\(actual != nil)")
        }
    }

    private func reportErrorMessage(_ message: String) {
        try? errorMessageReporter?(message)
    }

    nonisolated static func getThreads(
        db: IMDatabase,
        folderName: String,
        pagination: PlatformSDK.PaginationArg?,
        currentUser: PlatformSDK.CurrentUser,
        accountID: String
    ) throws -> PlatformSDK.PaginatedWithCursors<PlatformSDK.Thread> {
        guard folderName == "normal" else {
            return PlatformSDK.PaginatedWithCursors(items: [], hasMore: false, oldestCursor: "0")
        }

        let pageDirection = pagination.map { MappedPageDirection(rawValue: $0.direction.rawValue)! }
        let chatRows = try db.mappedThreadRows(cursor: pagination?.cursor, direction: pageDirection)
        let context = try threadMapperContext(db: db, chatRows: chatRows, currentUser: currentUser, accountID: accountID)
        let threads = try chatRows.map { try ThreadMapper.mapThread($0, context: context) }
        return PlatformSDK.PaginatedWithCursors(
            items: threads,
            hasMore: chatRows.count == mappedThreadsLimit,
            oldestCursor: chatRows.last?.msgDate.map(String.init)
        )
    }

    nonisolated static func getThread(
        db: IMDatabase,
        threadID publicThreadID: String,
        currentUser: PlatformSDK.CurrentUser,
        accountID: String
    ) throws -> PlatformSDK.Thread? {
        let threadID = try originalThreadID(db: db, publicThreadID)
        guard let chatRow = try db.mappedThreadRow(guid: threadID) else {
            return nil
        }
        let context = try threadMapperContext(db: db, chatRows: [chatRow], currentUser: currentUser, accountID: accountID)
        return try ThreadMapper.mapThread(chatRow, context: context)
    }

    nonisolated static func getMessages(
        db: IMDatabase,
        threadID publicThreadID: String,
        pagination: PlatformSDK.PaginationArg?,
        currentUserID: String,
        accountID: String,
        limit: Int? = nil
    ) throws -> PlatformSDK.Paginated<PlatformSDK.Message> {
        let threadID = try originalThreadID(db: db, publicThreadID)
        let pageDirection = pagination.map { MappedPageDirection(rawValue: $0.direction.rawValue)! }
        let effectiveLimit = limit ?? messagePageLimit
        var messageRows = try db.mappedMessageRows(
            in: threadID,
            cursor: pagination?.cursor,
            direction: pageDirection,
            limit: effectiveLimit
        )
        if pageDirection != .after {
            messageRows.reverse()
        }

        let payloadRows = try messagePayloadRows(db: db, messageRows: messageRows, threadID: threadID)
        let messages = try mapAndHashMessages(
            messageRows: messageRows,
            attachmentRows: payloadRows.attachmentRows,
            reactionRows: payloadRows.reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        )
        return PlatformSDK.Paginated(
            items: messages,
            hasMore: messageRows.count == effectiveLimit
        )
    }

    nonisolated static func getMessage(
        db: IMDatabase,
        threadID publicThreadID: String,
        messageID: String,
        currentUserID: String,
        accountID: String
    ) throws -> PlatformSDK.Message? {
        try messageObject(
            db: db,
            threadID: publicThreadID,
            messageID: messageID,
            currentUserID: currentUserID,
            accountID: accountID
        )
    }

    nonisolated static func mappedMessages(
        db: IMDatabase,
        messageRow: MappedMessageRow,
        threadID: String,
        currentUserID: String,
        accountID: String
    ) throws -> [PlatformSDK.Message] {
        let payloadRows = try messagePayloadRows(db: db, messageRows: [messageRow], threadID: threadID)
        return try mapAndHashMessages(
            messageRows: [messageRow],
            attachmentRows: payloadRows.attachmentRows,
            reactionRows: payloadRows.reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        )
    }

    nonisolated static func messageObject(
        db: IMDatabase,
        threadID publicThreadID: String?,
        messageID: String,
        currentUserID: String,
        accountID: String
    ) throws -> PlatformSDK.Message? {
        let threadID = try publicThreadID.map { try originalThreadID(db: db, $0) }
        let messageGUID = messageGUID(fromID: messageID)
        let messageRow: MappedMessageRow?
        if let threadID {
            messageRow = try db.mappedMessageRow(guid: messageGUID, inChat: threadID)
        } else {
            messageRow = try db.mappedMessageRow(guid: messageGUID)
        }
        guard let messageRow else {
            return nil
        }

        let messages = try mappedMessages(
            db: db,
            messageRow: messageRow,
            threadID: threadID ?? "",
            currentUserID: currentUserID,
            accountID: accountID
        )
        return messages.first { $0.id == messageID }
    }

    nonisolated static func searchMessages(
        db: IMDatabase,
        query: String,
        threadID publicThreadID: String?,
        mediaOnly: Bool,
        sender: String?,
        currentUserID: String,
        accountID: String,
        pagination: PlatformSDK.PaginationArg? = nil,
        limit: Int? = nil
    ) throws -> PlatformSDK.PaginatedWithCursors<PlatformSDK.Message> {
        let threadID = try publicThreadID.map { try originalThreadID(db: db, $0) }
        let effectiveLimit = limit ?? messagePageLimit
        let pageDirection = pagination.map { MappedPageDirection(rawValue: $0.direction.rawValue)! }
        let searchResult = try db.searchMessageRowIDs(
            query: query,
            chatGUID: threadID,
            mediaOnly: mediaOnly,
            sender: sender,
            cursor: pagination?.cursor,
            direction: pageDirection,
            limit: effectiveLimit
        )
        let matchingRowIDs = searchResult.rowIDs
        guard !matchingRowIDs.isEmpty else {
            // An empty page can still be a cap-hit continuation: preserve hasMore and
            // the search-provided continuation cursor so the client can page deeper.
            return PlatformSDK.PaginatedWithCursors(
                items: [],
                hasMore: searchResult.hasMore,
                oldestCursor: searchResult.oldestCursor ?? "",
                newestCursor: searchResult.newestCursor
            )
        }

        let messageRows = try db.mappedMessageRows(rowIDs: matchingRowIDs)
        let attachmentRows = decorateAttachments(try db.mappedAttachmentRows(messageRowIDs: messageRows.map(\.rowID)))
        let messageGUIDs = messageRows.map(\.guid)
        let reactionRows = try threadID.map { try db.mappedReactionRows(messageGUIDs: messageGUIDs, chatGUID: $0) } ?? []
        let messages = try mapAndHashMessages(
            messageRows: messageRows,
            attachmentRows: attachmentRows,
            reactionRows: reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        )
        // Cursors come from search (compound "date,rowID") rather than the displayed
        // rows: the boundary may be a scanned-but-not-returned candidate on a cap-hit,
        // and the search direction (not the always-DESC display order) defines them.
        return PlatformSDK.PaginatedWithCursors(
            items: messages,
            hasMore: searchResult.hasMore,
            oldestCursor: searchResult.oldestCursor ?? "",
            newestCursor: searchResult.newestCursor
        )
    }
}

extension PlatformAPI {
    struct MessagePayloadRows {
        var attachmentRows: [MappedAttachmentRow]
        var reactionRows: [MappedReactionMessageRow]
    }

    nonisolated static func latestThreadMessageRowsByChatGUID(db: IMDatabase, chatRows: [MappedChatRow]) throws -> [String: MappedMessageRow] {
        try db.mappedLatestMessageRows(chatRowIDs: chatRows.map(\.rowID))
    }

    nonisolated static func threadMapperContext(
        db: IMDatabase,
        chatRows: [MappedChatRow],
        currentUser: PlatformSDK.CurrentUser,
        accountID: String
    ) throws -> ThreadMapper.Context {
        let chatRowIDs = chatRows.map(\.rowID)
        let latestMessageRowsByChatGUID = try latestThreadMessageRowsByChatGUID(db: db, chatRows: chatRows)
        return ThreadMapper.Context(
            handleRowsByChatRowID: try db.mappedThreadParticipantRows(chatRowIDs: chatRowIDs),
            latestMessagesByChatGUID: try latestThreadMessagesByChatGUID(
                db: db,
                latestMessageRowsByChatGUID,
                currentUserID: currentUser.id,
                accountID: accountID
            ),
            latestMessageServicesByChatGUID: latestMessageRowsByChatGUID.compactMapValues { $0.service?.nonEmpty },
            unreadCounts: try db.mappedUnreadCounts(chatRowIDs: chatRowIDs),
            dndState: permanentDNDThreadIDs(),
            currentUser: currentUser,
            accountID: accountID
        )
    }

    nonisolated static func latestThreadMessagesByChatGUID(
        db: IMDatabase,
        _ latestMessageRowsByChatGUID: [String: MappedMessageRow],
        currentUserID: String,
        accountID: String
    ) throws -> [String: [PlatformSDK.Message]] {
        let messageRows = Array(latestMessageRowsByChatGUID.values)
        let payloadRows = try messagePayloadRows(db: db, messageRows: messageRows, threadID: "")
        let messagesByRowID = try mapAndHashMessagesByRowID(
            messageRows: messageRows,
            attachmentRows: payloadRows.attachmentRows,
            reactionRows: payloadRows.reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        )

        var latestMessagesByChatGUID = [String: [PlatformSDK.Message]]()
        for (guid, messageRow) in latestMessageRowsByChatGUID {
            latestMessagesByChatGUID[guid] = messagesByRowID[messageRow.rowID] ?? []
        }
        return latestMessagesByChatGUID
    }

    nonisolated static func permanentDNDThreadIDs() -> Set<String> {
        Set((Defaults.getDNDList() ?? [:]).compactMap { key, value in
            value == Int(Date.distantFuture.timeIntervalSince1970) ? key : nil
        })
    }

    nonisolated private static func writeTemporaryAttachmentFile(data: Data, fileName: String?) throws -> String {
        let directoryURL = MessagesPaths.temporaryPlatformAttachmentDirectory
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let effectiveFileName: String
        if let fileName, !fileName.isEmpty {
            effectiveFileName = fileName
        } else {
            effectiveFileName = UUID().uuidString
        }
        let fileURL = directoryURL.appendingPathComponent(effectiveFileName)
        try data.write(to: fileURL)
        return fileURL.path
    }

    nonisolated static func messagePayloadRows(
        db: IMDatabase,
        messageRows: [MappedMessageRow],
        threadID: String
    ) throws -> MessagePayloadRows {
        guard !messageRows.isEmpty else {
            return MessagePayloadRows(attachmentRows: [], reactionRows: [])
        }

        let messageRowIDs = messageRows.map(\.rowID)
        let messageGUIDs = messageRows.map(\.guid)
        let chatRowIDs = Array(Set(messageRows.compactMap(\.chatRowID)))
        let reactionRows: [MappedReactionMessageRow]
        if !chatRowIDs.isEmpty {
            reactionRows = try db.mappedReactionRows(messageGUIDs: messageGUIDs, chatRowIDs: chatRowIDs)
        } else {
            reactionRows = try db.mappedReactionRows(messageGUIDs: messageGUIDs, chatGUID: threadID)
        }
        return MessagePayloadRows(
            attachmentRows: decorateAttachments(try db.mappedAttachmentRows(messageRowIDs: messageRowIDs)),
            reactionRows: reactionRows
        )
    }

    nonisolated static func shouldKeepForAPI(_ message: PlatformSDK.Message) -> Bool {
        !message.id.isEmpty
    }

    nonisolated static func decorateAttachments(_ attachmentRows: [MappedAttachmentRow]) -> [MappedAttachmentRow] {
        attachmentRows.map { attachmentRow in
            let rawFilePath = attachmentRow.filename
            let filePath = rawFilePath.map(replaceTilde)
            let transferName = attachmentRow.transferName
            let base = filePath.map { ($0 as NSString).lastPathComponent } ?? transferName ?? ""
            let ext = filePath.map { ($0 as NSString).pathExtension.lowercased() } ?? ""
            var size: [String: Int]?

            if let filePath,
               imageExtensions.contains(ext) || ext == "pluginpayloadattachment",
               let metadataSize = ImageMetadataReader.cachedRead(from: filePath, byteCount: attachmentRow.totalBytes) {
                size = [
                    "width": metadataSize.width,
                    "height": metadataSize.height,
                ]
            }
            return MappedAttachmentRow(
                msgRowID: attachmentRow.msgRowID,
                filename: attachmentRow.filename,
                transferName: attachmentRow.transferName,
                totalBytes: attachmentRow.totalBytes,
                isSticker: attachmentRow.isSticker,
                attachmentID: attachmentRow.attachmentID,
                transferState: attachmentRow.transferState,
                ext: ext,
                fileName: transferName?.isEmpty == false ? transferName! : base,
                filePath: filePath,
                size: size
            )
        }
    }

    // Cleanup: lives under `temporaryPlatformAttachmentDirectory`, which `dispose()` wipes.
    nonisolated private static func pluginPayloadAssetOutputURL(route: PluginPayloadAssetRoute) -> URL {
        MessagesPaths.temporaryPlatformAttachmentDirectory
            .appendingPathComponent("plugin-payload-assets", isDirectory: true)
            .appendingPathComponent(route.kind.rawValue, isDirectory: true)
            .appendingPathComponent(route.fileName)
    }

    nonisolated private static func getHandwritingAsset(
        db database: PlatformAPIDatabase,
        methodName: String
    ) async throws -> AssetResult {
        let route = try PluginPayloadAssetRoute(kind: .handwriting, methodName: methodName)
        #if IMESSAGE_DISABLE_PRIVATE_SPI_ASSETS
        return try await withLegacyPluginPayloadAssetFallback(route: route) {
            throw ErrorMessage("Handwriting private SPI rendering is disabled")
        }
        #else
        guard let payload = try database.withDatabase({ db in
            try db.handwritingPayload(rowID: route.rowID)
        }) else {
            throw ErrorMessage("Couldn't fetch handwriting asset")
        }
        return try await withLegacyPluginPayloadAssetFallback(route: route) {
            let renderedURL = try await HandwritingAssetRenderer.render(
                payloadData: payload.payloadData,
                messageGUID: payload.messageGUID,
                isFromMe: payload.isFromMe,
                destinationURL: pluginPayloadAssetOutputURL(route: route)
            )
            return .url(fileURLString(renderedURL.path))
        }
        #endif
    }

    nonisolated private static func getDigitalTouchAsset(
        db database: PlatformAPIDatabase,
        methodName: String
    ) async throws -> AssetResult {
        let route = try PluginPayloadAssetRoute(kind: .digitalTouch, methodName: methodName)
        #if IMESSAGE_DISABLE_PRIVATE_SPI_ASSETS
        return try await withLegacyPluginPayloadAssetFallback(route: route) {
            throw ErrorMessage("Digital Touch private SPI rendering is disabled")
        }
        #else
        guard let payload = try database.withDatabase({ db in
            try db.digitalTouchPayload(rowID: route.rowID)
        }) else {
            throw ErrorMessage("Couldn't fetch digital touch asset")
        }
        return try await withLegacyPluginPayloadAssetFallback(route: route) {
            let renderedURL = try await DigitalTouchAssetRenderer.render(
                payloadData: payload.payloadData,
                uuid: route.uuid,
                isFromMe: payload.isFromMe,
                destinationURL: pluginPayloadAssetOutputURL(route: route)
            )
            return .url(fileURLString(renderedURL.path))
        }
        #endif
    }

    nonisolated private static func getAsset(db database: PlatformAPIDatabase, pathHex: String, methodName: String) async throws -> AssetResult {
        switch pathHex {
        case "hw":
            return try await getHandwritingAsset(db: database, methodName: methodName)

        case "dt":
            return try await getDigitalTouchAsset(db: database, methodName: methodName)

        case "reaction-sticker":
            let rowIDString = methodName.split(separator: ".", maxSplits: 1).first.map(String.init) ?? methodName
            guard let rowID = Int(rowIDString) else {
                throw ErrorMessage("invalid reaction sticker row ID")
            }
            let filePath = try database.withDatabase { db in
                try db.attachmentFilename(messageRowID: rowID).map(replaceTilde)
            }
            guard let filePath else {
                throw ErrorMessage("couldn't resolve sticker attachment for reaction row")
            }
            return .url(fileURLString(filePath))

        case "thread-image":
            let filePath = try database.withDatabase { db in
                try db.attachmentFilename(guid: methodName).map(replaceTilde)
            }
            guard let filePath else {
                throw ErrorMessage("couldn't resolve chat image attachment")
            }
            return .url(fileURLString(filePath))

        default:
            let filePath = try String(
                data: Data([UInt8](hexString: pathHex)),
                encoding: .utf8
            ).orThrow(ErrorMessage("couldn't decode asset path"))
            guard let pngData = try CgBIPNG.convertedDataForAsset(at: URL(fileURLWithPath: filePath)) else {
                return .url(fileURLString(filePath))
            }
            return .data(pngData)
        }
    }
}
