import IMDatabase
import IMessageCore
import PlatformSDK

private let platformAPIHasWarmedThreadHasher = Protected(false)

extension PlatformAPI {
    nonisolated static func rawOriginalThreadID(db: IMDatabase, _ threadID: String) throws -> String {
        guard threadID.hasPrefix("imsg") else {
            return threadID
        }
        do {
            return try Hasher.thread.recoverOriginal(fromToken: threadID)
        } catch {
            let shouldWarm = platformAPIHasWarmedThreadHasher.withLock { hasWarmed in
                guard !hasWarmed else { return false }
                hasWarmed = true
                return true
            }
            if shouldWarm {
                for guid in try db.allThreadGUIDs() {
                    _ = Hasher.thread.tokenizeHashRemembering(pii: guid)
                }
            }
            return try Hasher.thread.recoverOriginal(fromToken: threadID)
        }
    }

    nonisolated static func originalThreadID(db: IMDatabase, _ threadID: String) throws -> String {
        let raw = try rawOriginalThreadID(db: db, threadID)
        return try db.canonicalChatGUID(for: raw)
    }

    nonisolated static func originalParticipantID(_ userID: String) throws -> String {
        guard userID.hasPrefix("imsg##participant:") else {
            return userID
        }
        return try Hasher.participant.recoverOriginal(fromToken: userID)
    }

    nonisolated static func mapAndHashMessages(
        messageRows: [MappedMessageRow],
        attachmentRows: [MappedAttachmentRow],
        reactionRows: [MappedReactionMessageRow],
        currentUserID: String,
        accountID: String
    ) throws -> [PlatformSDK.Message] {
        guard !messageRows.isEmpty else {
            return []
        }

        let attachmentRowsByMessageID = Dictionary(grouping: attachmentRows, by: \.msgRowID)
        let reactionRowsByMessageGUID = Dictionary(grouping: reactionRows, by: { parseAssociatedMessageTarget($0.associatedMessageGUID).messageGUID })

        return try messageRows.flatMap { messageRow -> [PlatformSDK.Message] in
            try mapAndHashMessage(
                messageRow: messageRow,
                attachmentRows: attachmentRowsByMessageID[messageRow.rowID] ?? [],
                reactionRows: reactionRowsByMessageGUID[messageRow.guid] ?? [],
                currentUserID: currentUserID,
                accountID: accountID
            )
        }
    }

    struct MappedRowMessages {
        let messages: [PlatformSDK.Message]
        let awaitsRichLinkAttachments: Bool
    }

    nonisolated static func mapAndHashMessagesByRowID(
        messageRows: [MappedMessageRow],
        attachmentRows: [MappedAttachmentRow],
        reactionRows: [MappedReactionMessageRow],
        currentUserID: String,
        accountID: String
    ) throws -> [Int: [PlatformSDK.Message]] {
        try mapAndHashMessagesWithHydrationByRowID(
            messageRows: messageRows,
            attachmentRows: attachmentRows,
            reactionRows: reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        ).mapValues(\.messages)
    }

    nonisolated static func mapAndHashMessagesWithHydrationByRowID(
        messageRows: [MappedMessageRow],
        attachmentRows: [MappedAttachmentRow],
        reactionRows: [MappedReactionMessageRow],
        currentUserID: String,
        accountID: String
    ) throws -> [Int: MappedRowMessages] {
        guard !messageRows.isEmpty else {
            return [:]
        }

        let attachmentRowsByMessageID = Dictionary(grouping: attachmentRows, by: \.msgRowID)
        let reactionRowsByMessageGUID = Dictionary(grouping: reactionRows, by: { parseAssociatedMessageTarget($0.associatedMessageGUID).messageGUID })

        var resultsByRowID = [Int: MappedRowMessages]()
        for messageRow in messageRows {
            var awaitsRichLinkAttachments = false
            let messages = try mapAndHashMessage(
                messageRow: messageRow,
                attachmentRows: attachmentRowsByMessageID[messageRow.rowID] ?? [],
                reactionRows: reactionRowsByMessageGUID[messageRow.guid] ?? [],
                currentUserID: currentUserID,
                accountID: accountID,
                awaitsRichLinkAttachments: &awaitsRichLinkAttachments
            )
            resultsByRowID[messageRow.rowID] = MappedRowMessages(
                messages: messages,
                awaitsRichLinkAttachments: awaitsRichLinkAttachments
            )
        }
        return resultsByRowID
    }

    nonisolated static func mapAndHashMessage(
        messageRow: MappedMessageRow,
        attachmentRows: [MappedAttachmentRow],
        reactionRows: [MappedReactionMessageRow],
        currentUserID: String,
        accountID: String
    ) throws -> [PlatformSDK.Message] {
        var ignored = false
        return try mapAndHashMessage(
            messageRow: messageRow,
            attachmentRows: attachmentRows,
            reactionRows: reactionRows,
            currentUserID: currentUserID,
            accountID: accountID,
            awaitsRichLinkAttachments: &ignored
        )
    }

    nonisolated private static func mapAndHashMessage(
        messageRow: MappedMessageRow,
        attachmentRows: [MappedAttachmentRow],
        reactionRows: [MappedReactionMessageRow],
        currentUserID: String,
        accountID: String,
        awaitsRichLinkAttachments: inout Bool
    ) throws -> [PlatformSDK.Message] {
        let mapper = Mapper(
            messageRow: messageRow,
            attachmentRows: attachmentRows,
            reactionRows: reactionRows,
            currentUserID: currentUserID,
            accountID: accountID
        )
        let mapped = try mapper.mapMessage(awaitsRichLinkAttachments: &awaitsRichLinkAttachments)
            .filter { shouldKeepForAPI($0) }
        return mapped.map(hashMessage)
    }

    nonisolated static func hashMessage(_ message: PlatformSDK.Message) -> PlatformSDK.Message {
        copyMessage(
            message,
            senderID: Hasher.participant.tokenizeRemembering(pii: message.senderID),
            reactions: message.reactions?.map(hashReaction),
            action: message.action.map(hashAction),
            threadID: message.threadID.map { Hasher.thread.tokenizeRemembering(pii: $0) }
        )
    }

    nonisolated static func hashAction(_ action: PlatformSDK.MessageAction) -> PlatformSDK.MessageAction {
        let hash = { Hasher.participant.tokenizeRemembering(pii: $0) }
        switch action {
        case let .threadTitleUpdated(title, actorParticipantID):
            return .threadTitleUpdated(title: title, actorParticipantID: hash(actorParticipantID))
        case let .threadParticipantsAdded(participantIDs, actorParticipantID, participants):
            return .threadParticipantsAdded(participantIDs: participantIDs.map(hash), actorParticipantID: hash(actorParticipantID), participants: participants)
        case let .threadParticipantsRemoved(participantIDs, actorParticipantID, participants):
            return .threadParticipantsRemoved(participantIDs: participantIDs.map(hash), actorParticipantID: hash(actorParticipantID), participants: participants)
        case let .groupThreadCreated(title, actorParticipantID):
            return .groupThreadCreated(title: title, actorParticipantID: hash(actorParticipantID))
        case let .threadImgChanged(actorParticipantID):
            return .threadImgChanged(actorParticipantID: hash(actorParticipantID))
        case .messageRequestAccepted, .messageReactionCreated, .messageReactionDeleted:
            return action
        }
    }

    nonisolated static func hashReaction(_ reaction: PlatformSDK.MessageReaction) -> PlatformSDK.MessageReaction {
        let participantID = Hasher.participant.tokenizeRemembering(pii: reaction.participantID)
        return PlatformSDK.MessageReaction(
            id: messageReactionID(participantID: participantID, reactionKey: reaction.reactionKey),
            reactionKey: reaction.reactionKey,
            imgURL: reaction.imgURL,
            participantID: participantID,
            emoji: reaction.emoji
        )
    }

    nonisolated static func copyMessage(
        _ message: PlatformSDK.Message,
        senderID: PlatformSDK.UserID? = nil,
        reactions: [PlatformSDK.MessageReaction]? = nil,
        action: PlatformSDK.MessageAction? = nil,
        threadID: PlatformSDK.ThreadID? = nil
    ) -> PlatformSDK.Message {
        PlatformSDK.Message(
            id: message.id,
            timestamp: message.timestamp,
            editedTimestamp: message.editedTimestamp,
            editHistory: message.editHistory,
            expiresInSeconds: message.expiresInSeconds,
            forwardedCount: message.forwardedCount,
            forwardedFrom: message.forwardedFrom,
            senderID: senderID ?? message.senderID,
            text: message.text,
            textAttributes: message.textAttributes,
            textHeading: message.textHeading,
            textFooter: message.textFooter,
            attachments: message.attachments,
            tweets: message.tweets,
            links: message.links,
            iframeURL: message.iframeURL,
            reactions: reactions ?? message.reactions,
            seen: message.seen,
            sendStatus: message.sendStatus,
            isDelivered: message.isDelivered,
            isHidden: message.isHidden,
            isSender: message.isSender,
            isAction: message.isAction,
            isDeleted: message.isDeleted,
            isErrored: message.isErrored,
            parseTemplate: message.parseTemplate,
            linkedMessageThreadID: message.linkedMessageThreadID,
            linkedMessageID: message.linkedMessageID,
            linkedMessage: message.linkedMessage,
            action: action ?? message.action,
            buttons: message.buttons,
            behavior: message.behavior,
            accountID: message.accountID,
            threadID: threadID ?? message.threadID,
            sortKey: message.sortKey,
            cursor: message.cursor,
            extra: message.extra
        )
    }
}
