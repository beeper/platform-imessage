import Collections
import Foundation
import IMessageCore
import SQLite

public enum DateOrdering {
    case newestFirst
    case oldestFirst

    var sqlKeyword: String {
        switch self {
        case .newestFirst: "DESC"
        case .oldestFirst: "ASC"
        }
    }
}

public struct MessageQueryFilter {
    let comparison: String
    let dateNanoseconds: Int64

    public static func before(nanosecondsSinceReferenceDate dateNanoseconds: Int64) -> Self {
        MessageQueryFilter(comparison: "<", dateNanoseconds: dateNanoseconds)
    }

    public static func after(nanosecondsSinceReferenceDate dateNanoseconds: Int64) -> Self {
        MessageQueryFilter(comparison: ">", dateNanoseconds: dateNanoseconds)
    }
}

private let messagesQuerySelection = """
SELECT c.guid, m.ROWID, m.guid, m.balloon_bundle_id, m.thread_originator_guid, m.text, m.attributedBody, m.is_from_me, m.is_sent, m.date, m.date_read, m.message_summary_info
"""


public extension IMDatabase {
    func message(
        with guid: GUID<Message>,
        withAttachments includeAttachments: Bool = true,
        ) throws -> (message: Message, chatGUID: GUID<Chat>)? {
        let statement = try cachedStatement(forEscapedSQL: """
        \(messagesQuerySelection)
        FROM message m
        LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        LEFT JOIN chat c ON cmj.chat_id = c.ROWID
        WHERE m.guid = ?
        """).reset()
        try statement.bind(guid)

        guard let (initialMessage, chatGUID) = try statement.compactMapRowsUntilDone({ row -> (Message, GUID<Chat>)? in
            guard let chatGUID = try row[0].optionalConverting(String.self) else {
                // drop orphaned (not within a chat) messages
                return nil
            }
            return try (Message(row: row), GUID(chatGUID))
        }).first else {
            return nil
        }

        var message = initialMessage
        if includeAttachments {
            try hydrateAttachments(for: &message)
        }

        return (message, chatGUID)
    }

    func messages(
        in chatGUID: GUID<Chat>,
        filter: MessageQueryFilter? = nil,
        order: DateOrdering = .newestFirst,
        limit: Int = 50,
        withAttachments includeAttachments: Bool = true,
        ) throws -> some Collection<Message> {
        // Start from the chat's own date index. Walking message by date and
        // filtering on the chat reads every message in between for a quiet chat.
        let statement = try cachedStatement(forEscapedSQL: """
        \(messagesQuerySelection)
        FROM chat c
        CROSS JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        CROSS JOIN message m ON m.ROWID = cmj.message_id
        WHERE c.guid = ?
        \(filter.map { "AND cmj.message_date \($0.comparison) ?" } ?? "")
        ORDER BY cmj.message_date \(order.sqlKeyword)
        LIMIT ?
        """).reset()
        if let filter {
            try statement.bind(chatGUID, filter.dateNanoseconds, limit)
        } else {
            try statement.bind(chatGUID, limit)
        }

        var messages = OrderedDictionary<Message.ID, Message>()
        try statement.stepUntilDone { row in
            let message = try Message(row: row)
            messages[message.id] = message
        }

        if includeAttachments {
            try hydrateAttachments(for: &messages)
        }

        return messages.values
    }

    private func renderedMessageFilters() throws -> [String] {
        let messageColumns = try tableColumns("message")
        var filters = [
            "m.item_type = 0",
            "(m.associated_message_type IS NULL OR m.associated_message_type = 0)",
        ]
        if messageColumns.contains("is_empty") {
            filters.append("COALESCE(m.is_empty, 0) = 0")
        }
        if messageColumns.contains("date_retracted") {
            filters.append("COALESCE(m.date_retracted, 0) = 0")
        }
        if messageColumns.contains("was_detonated") {
            filters.append("COALESCE(m.was_detonated, 0) = 0")
        }
        if messageColumns.contains("schedule_type") {
            filters.append("COALESCE(m.schedule_type, 0) = 0")
        }
        return filters
    }

    func latestRenderedMessages(
        in chatGUIDs: [GUID<Chat>],
        limit: Int = 20
    ) throws -> [Message] {
        guard !chatGUIDs.isEmpty, limit > 0 else { return [] }
        let filters = try renderedMessageFilters()
        let statement = try cachedStatement(forEscapedSQL: """
        \(messagesQuerySelection)
        FROM chat c
        CROSS JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        CROSS JOIN message m ON m.ROWID = cmj.message_id
        WHERE c.guid = ?
          AND \(filters.joined(separator: " AND "))
        ORDER BY cmj.message_date DESC, cmj.message_id DESC
        LIMIT ?
        """)

        if chatGUIDs.count == 1 {
            try statement.reset()
            try statement.bind(chatGUIDs[0], limit)
            var newestFirst = [Message]()
            try statement.stepUntilDone { row in
                newestFirst.append(try Message(row: row))
            }
            return newestFirst.reversed()
        }

        var byID = [Int: Message]()
        for guid in chatGUIDs {
            try statement.reset()
            try statement.bind(guid, limit)
            try statement.stepUntilDone { row in
                let message = try Message(row: row)
                byID[message.id] = message
            }
        }
        let sorted = byID.values.sorted { lhs, rhs in
            let lDate = lhs.dateNanosecondsSinceReferenceDate ?? 0
            let rDate = rhs.dateNanosecondsSinceReferenceDate ?? 0
            if lDate != rDate { return lDate < rDate }
            return lhs.id < rhs.id
        }
        return Array(sorted.suffix(limit))
    }

    func renderedMessagesInThread(
        originatorGUID: GUID<Message>,
        in chatGUIDs: [GUID<Chat>],
        limit: Int = 20
    ) throws -> [Message] {
        guard !chatGUIDs.isEmpty, limit > 0 else { return [] }
        let filters = try renderedMessageFilters()
        let allowed = Set(chatGUIDs)
        var byID = [Int: Message]()

        if let (originator, chatGUID) = try message(with: originatorGUID, withAttachments: false),
           allowed.contains(chatGUID) {
            byID[originator.id] = originator
        }

        let repliesStatement = try cachedStatement(forEscapedSQL: """
        \(messagesQuerySelection)
        FROM message m
        INNER JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        INNER JOIN chat c ON c.ROWID = cmj.chat_id
        WHERE m.thread_originator_guid = ?
          AND \(filters.joined(separator: " AND "))
        ORDER BY cmj.message_date DESC, m.ROWID DESC
        LIMIT ?
        """)
        try repliesStatement.reset()
        try repliesStatement.bind(originatorGUID, limit)
        try repliesStatement.stepUntilDone { row in
            if let rawChatGUID = try row[0].optionalConverting(String.self),
               allowed.contains(GUID<Chat>(rawChatGUID)) {
                let message = try Message(row: row)
                byID[message.id] = message
            }
        }

        return byID.values.sorted { lhs, rhs in
            let lDate = lhs.dateNanosecondsSinceReferenceDate ?? 0
            let rDate = rhs.dateNanosecondsSinceReferenceDate ?? 0
            if lDate != rDate { return lDate < rDate }
            return lhs.id < rhs.id
        }
    }

    func otherChatRenderedCandidates(
        containingText needle: String,
        isFromMe: Bool,
        excludingChatGUIDs: Set<GUID<Chat>>,
        limit: Int = 50,
        tailMessagesPerChat: Int = 10,
        recentRowWindow: Int = 10_000
    ) throws -> [(chatGUID: GUID<Chat>, message: Message)] {
        guard !needle.isEmpty, limit > 0 else { return [] }
        let filters = try renderedMessageFilters()
        let filterClause = filters.joined(separator: " AND ")
        let isFromMeInt = isFromMe ? 1 : 0
        let needleData = Data(needle.utf8)

        var results = [(chatGUID: GUID<Chat>, message: Message)]()
        var seenMessageIDs = Set<Int>()

        if tailMessagesPerChat > 0 {
            let chatsStatement = try cachedStatement(forEscapedSQL: "SELECT ROWID, guid FROM chat").reset()
            var otherChats = [(rowID: Int, guid: GUID<Chat>)]()
            try chatsStatement.stepUntilDone { row in
                guard let rowID = try row[0].optional(Int.self),
                      let rawGUID = try row[1].optional(String.self)?.nonEmpty
                else { return }
                let guid = GUID<Chat>(rawGUID)
                if !excludingChatGUIDs.contains(guid) {
                    otherChats.append((rowID, guid))
                }
            }

            let tailStatement = try cachedStatement(forEscapedSQL: """
            SELECT NULL, sub.ROWID, sub.guid, sub.balloon_bundle_id, sub.thread_originator_guid, sub.text, sub.attributedBody, sub.is_from_me, sub.is_sent, sub.date, sub.date_read, sub.message_summary_info
            FROM (
                SELECT m.ROWID, m.guid, m.balloon_bundle_id, m.thread_originator_guid, m.text, m.attributedBody, m.is_from_me, m.is_sent, m.date, m.date_read, m.message_summary_info
                FROM chat_message_join cmj
                CROSS JOIN message m ON m.ROWID = cmj.message_id
                WHERE cmj.chat_id = ?
                  AND \(filterClause)
                ORDER BY cmj.message_date DESC, cmj.message_id DESC
                LIMIT ?
            ) sub
            WHERE sub.is_from_me = ?
              AND (
                (sub.text IS NOT NULL AND instr(sub.text, ?) > 0)
                OR (sub.attributedBody IS NOT NULL AND instr(sub.attributedBody, ?) > 0)
              )
            """)

            for chat in otherChats {
                guard results.count < limit else { return results }
                try tailStatement.reset()
                try tailStatement.bind(chat.rowID, tailMessagesPerChat, isFromMeInt, needle, needleData)
                try tailStatement.stepUntilStopped { row in
                    let message = try Message(row: row)
                    if seenMessageIDs.insert(message.id).inserted {
                        results.append((chat.guid, message))
                    }
                    return results.count < limit
                }
            }
        }

        guard results.count < limit, recentRowWindow > 0 else { return results }

        let maxRowID = try lastMessageRowID()
        let minRowID = max(0, maxRowID - recentRowWindow)
        let recentStatement = try cachedStatement(forEscapedSQL: """
        \(messagesQuerySelection)
        FROM message m
        CROSS JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        CROSS JOIN chat c ON c.ROWID = cmj.chat_id
        WHERE m.ROWID > ?
          AND m.is_from_me = ?
          AND (
            (m.text IS NOT NULL AND instr(m.text, ?) > 0)
            OR (m.attributedBody IS NOT NULL AND instr(m.attributedBody, ?) > 0)
          )
          AND \(filterClause)
        ORDER BY m.ROWID DESC
        """)
        try recentStatement.reset()
        try recentStatement.bind(minRowID, isFromMeInt, needle, needleData)

        try recentStatement.stepUntilStopped { row in
            guard let rawChatGUID = try row[0].optionalConverting(String.self) else { return true }
            let chatGUID = GUID<Chat>(rawChatGUID)
            guard !excludingChatGUIDs.contains(chatGUID) else { return true }
            let message = try Message(row: row)
            if seenMessageIDs.insert(message.id).inserted {
                results.append((chatGUID, message))
            }
            return results.count < limit
        }
        return results
    }

    func renderedMessages(
        in chatGUIDs: [GUID<Chat>],
        relativeTo message: Message,
        direction: DateOrdering,
        limit: Int = 10
    ) throws -> [Message] {
        guard chatGUIDs.count > 1 else {
            guard let first = chatGUIDs.first else { return [] }
            return try renderedMessages(in: first, relativeTo: message, direction: direction, limit: limit)
        }

        let dateStatement = try cachedStatement(forEscapedSQL: """
        SELECT cmj.message_date
        FROM chat c
        JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        WHERE c.guid = ? AND cmj.message_id = ?
        LIMIT 1
        """)
        var joinDate: Int64?
        for chatGUID in chatGUIDs {
            try dateStatement.reset()
            try dateStatement.bind(chatGUID, message.id)
            if let found = try dateStatement.compactMapRowsUntilDone({ try $0[0].optional(Int64.self) }).first {
                joinDate = found
                break
            }
        }
        guard let anchorDate = joinDate ?? message.dateNanosecondsSinceReferenceDate else {
            return []
        }

        var byID = [Int: Message]()
        for chatGUID in chatGUIDs {
            let messages = try renderedMessages(
                in: chatGUID,
                anchorDate: anchorDate,
                anchorMessageID: message.id,
                direction: direction,
                limit: limit
            )
            for item in messages where byID[item.id] == nil {
                byID[item.id] = item
            }
        }
        let sorted = byID.values.sorted { lhs, rhs in
            let leftKey = (lhs.dateNanosecondsSinceReferenceDate ?? 0, lhs.id)
            let rightKey = (rhs.dateNanosecondsSinceReferenceDate ?? 0, rhs.id)
            return direction == .newestFirst ? leftKey > rightKey : leftKey < rightKey
        }
        return Array(sorted.prefix(limit))
    }

    func renderedMessages(
        in chatGUID: GUID<Chat>,
        relativeTo message: Message,
        direction: DateOrdering,
        limit: Int = 10
    ) throws -> [Message] {
        let dateStatement = try cachedStatement(forEscapedSQL: """
        SELECT cmj.message_date
        FROM chat c
        JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        WHERE c.guid = ? AND cmj.message_id = ?
        LIMIT 1
        """).reset()
        try dateStatement.bind(chatGUID, message.id)
        let joinDate = try dateStatement.compactMapRowsUntilDone { row -> Int64? in
            try row[0].optional(Int64.self)
        }.first
        guard let anchorDate = joinDate ?? message.dateNanosecondsSinceReferenceDate else {
            return []
        }

        return try renderedMessages(
            in: chatGUID,
            anchorDate: anchorDate,
            anchorMessageID: message.id,
            direction: direction,
            limit: limit
        )
    }

    private func renderedMessages(
        in chatGUID: GUID<Chat>,
        anchorDate: Int64,
        anchorMessageID: Int,
        direction: DateOrdering,
        limit: Int
    ) throws -> [Message] {
        let filters = try renderedMessageFilters()

        let boundOp = direction == .newestFirst ? "<=" : ">="
        let op = direction == .newestFirst ? "<" : ">"
        let kw = direction.sqlKeyword
        let statement = try cachedStatement(forEscapedSQL: """
        \(messagesQuerySelection)
        FROM chat c
        CROSS JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        CROSS JOIN message m ON m.ROWID = cmj.message_id
        WHERE c.guid = ?
          AND \(filters.joined(separator: " AND "))
          AND cmj.message_date \(boundOp) ?
          AND (cmj.message_date \(op) ? OR cmj.message_id \(op) ?)
        ORDER BY cmj.message_date \(kw), cmj.message_id \(kw)
        LIMIT ?
        """).reset()
        try statement.bind(chatGUID, anchorDate, anchorDate, anchorMessageID, limit)

        var result = [Message]()
        try statement.stepUntilDone { row in
            result.append(try Message(row: row))
        }
        return result
    }
}

private extension Message {
    init(row: borrowing Row) throws {
        let dateNanoseconds = try row[9].imCoreDateNanoseconds()
        let dateReadNanoseconds = try row[10].imCoreDateNanoseconds()

        // (skipping `c.guid`)
        self = try Message(
            id: row[1].expect(Int.self),
            guid: GUID<Message>(row[2].expect(String.self)),
            balloonBundleID: try row[3].optional(String.self),
            threadOriginatorGUID: try row[4].optional(String.self)?.nonEmpty.map(GUID<Message>.init(stringLiteral:)),
            text: row[5].optional(String.self).map {
                Sensitive(.messageText, hiding: $0)
            },
            attributedBody: row[6].optional(Data.self).flatMap {
                try Sensitive(.messageAttributedBody, hiding: AttributedBodyDecoder.attributedString(from: $0))
            },
            isFromMe: row[7].looseBool(),
            isSent: row[8].looseBool(),
            dateNanosecondsSinceReferenceDate: dateNanoseconds,
            dateReadNanosecondsSinceReferenceDate: dateReadNanoseconds,
            summaryInfo: row[11].optionalConverting(Data.self).map(Message.SummaryInfo.init(blob:)),
            )
    }
}
