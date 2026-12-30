import Foundation
import IMessageCore

public struct ChatState: Equatable {
    public var isUnread: Bool
    public var lastReadMessageTimestamp: Date

    public init(isUnread: Bool, lastReadMessageTimestamp: Date) {
        self.isUnread = isUnread
        self.lastReadMessageTimestamp = lastReadMessageTimestamp
    }
}

extension ChatState: CustomStringConvertible {
    public var description: String {
        let unreadDescription = isUnread ? "unread" : "read"
        return "[\(unreadDescription), last read: \(lastReadMessageTimestamp)]"
    }
}

public extension IMDatabase {
    func isThreadRead(chatGUID: String) throws -> Bool {
        if let cluster = try groupCluster(forGUID: chatGUID) {
            return try isClusterRead(memberRowIDs: cluster.memberRowIDs)
        }
        let chat = try chat(withGUID: chatGUID).orThrow(ErrorMessage("expected chat \(chatGUID) to exist"))
        let statement = try cachedStatement(forEscapedSQL: threadUnreadQuery).reset()
        try statement.bind(chat.id)
        let isUnread = try statement.mapRowsUntilDone { row in
            try row[0].expectConverting(Int.self) != 0
        }.first ?? false
        return !isUnread
    }

    func chatStates() throws -> [String: ChatState] {
        let statement = try cachedStatement(forEscapedSQL: unreadStatesQuery).reset()

        var rawChatStates: [String: ChatState] = [:]

        try statement.stepUntilDone { row in
            let chatGUID = try row[0].expect(String.self)
            let lastReadMessageTimestamp = try Date(nanosecondsSinceReferenceDate: row[2].expect(Int.self))
            let isUnread = try row[1].expectConverting(Int.self) != 0
            rawChatStates[chatGUID] = ChatState(isUnread: isUnread, lastReadMessageTimestamp: lastReadMessageTimestamp)
        }

        let topology = try groupThreadTopology()
        guard !topology.isEmpty else {
            return rawChatStates
        }

        var mergedStates = [String: ChatState]()
        mergedStates.reserveCapacity(rawChatStates.count)
        var clusteredMembers = [String: [ChatState]]()
        for (chatGUID, state) in rawChatStates {
            if let cluster = topology.clusterByGUID[chatGUID] {
                clusteredMembers[cluster.canonicalGUID, default: []].append(state)
            } else {
                mergedStates[chatGUID] = state
            }
        }

        for (canonicalGUID, memberStates) in clusteredMembers {
            let maxLastRead = memberStates.map(\.lastReadMessageTimestamp).max() ?? Date(nanosecondsSinceReferenceDate: 0)
            let allAgree = memberStates.allSatisfy { $0.isUnread == memberStates[0].isUnread }
            let isUnread: Bool
            if allAgree {
                isUnread = memberStates[0].isUnread
            } else if let cluster = topology.clusterByGUID[canonicalGUID] {
                isUnread = try !isClusterRead(memberRowIDs: cluster.memberRowIDs)
            } else {
                isUnread = memberStates.contains(where: \.isUnread)
            }
            mergedStates[canonicalGUID] = ChatState(isUnread: isUnread, lastReadMessageTimestamp: maxLastRead)
        }

        return mergedStates
    }

    private func isClusterRead(memberRowIDs: [Int]) throws -> Bool {
        let statement = try cachedStatement(forEscapedSQL: latestUnreadCandidateQuery)
        var newest: (date: Int, messageID: Int, isRead: Bool)?
        for memberRowID in memberRowIDs {
            try statement.reset()
            try statement.bind(memberRowID)
            try statement.stepUntilDone { row in
                let candidate = (
                    date: try row[0].expectConverting(Int.self),
                    messageID: try row[1].expectConverting(Int.self),
                    isRead: try row[2].expectConverting(Int.self) != 0
                )
                if let current = newest {
                    if (candidate.date, candidate.messageID) > (current.date, current.messageID) {
                        newest = candidate
                    }
                } else {
                    newest = candidate
                }
            }
        }
        return newest?.isRead ?? true
    }
}

private let latestUnreadCandidateQuery = """
    SELECT COALESCE(cm.message_date, 0), cm.message_id, m.is_read
    FROM chat_message_join cm
    INNER JOIN message m ON m.ROWID = cm.message_id
    WHERE cm.chat_id = ?
      AND \(unreadCandidatePredicateSQL)
    ORDER BY cm.message_date DESC, cm.message_id DESC
    LIMIT 1
    """

private let unreadStatesQuery = """
    SELECT
        c.guid AS chat_guid,
        \(latestMessageUnreadExpression(chatIDExpression: "c.ROWID")) AS is_unread,
        c.last_read_message_timestamp
    FROM
        chat c
    WHERE EXISTS (
        SELECT 1
        FROM chat_message_join cm
        WHERE cm.chat_id = c.ROWID
    )
    """

private let threadUnreadQuery = """
    SELECT
        \(latestMessageUnreadExpression(chatIDExpression: "?")) AS is_unread
    """

private func latestMessageUnreadExpression(chatIDExpression: String) -> String {
    """
    COALESCE((
            SELECT m.is_read = 0
            FROM chat_message_join cm
            INNER JOIN message m ON m.ROWID = cm.message_id
            WHERE cm.chat_id = \(chatIDExpression)
              AND \(unreadCandidatePredicateSQL)
            ORDER BY cm.message_date DESC, cm.message_id DESC
            LIMIT 1
        ), 0)
    """
}
