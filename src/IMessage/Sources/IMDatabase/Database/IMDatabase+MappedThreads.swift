import SQLite

public let mappedThreadsLimit = 25

public extension IMDatabase {
    func mappedThreadRows(
        cursor: String?,
        direction: MappedPageDirection?,
        limit: Int = mappedThreadsLimit
    ) throws -> [MappedChatRow] {
        let chatColumns = try tableColumns("chat")
        let withCursor = cursor.flatMap { Int($0) }.map { (cursor: $0, direction: direction ?? .before) }
        let comparisonOperator = withCursor.map { $0.direction == .after ? ">" : "<" }
        var sql = """
        SELECT
        \(chatSelectionSQL(chatColumns: chatColumns)),
        (SELECT MAX(message_date) FROM chat_message_join WHERE chat_id = chat.ROWID) AS msgDate
        FROM chat
        """
        if let comparisonOperator {
            sql += "\nWHERE msgDate \(comparisonOperator) ?"
        } else if try hasRecoverableMessageJoin() {
            // chat.db keeps the chat row when all its messages are in Recently Deleted;
            // hide those, but keep chats that never had messages.
            sql += """

            WHERE msgDate IS NOT NULL
            OR NOT EXISTS (SELECT 1 FROM chat_recoverable_message_join WHERE chat_id = chat.ROWID)
            """
        }
        sql += "\nORDER BY msgDate DESC\nLIMIT \(limit)"

        let statement = try Statement.prepare(escapedSQL: sql, for: database)
        if let withCursor {
            try statement.bind(withCursor.cursor)
        }
        return try statement.mapRowsUntilDone(MappedChatRow.self)
    }

    func mappedThreadRow(guid: String) throws -> MappedChatRow? {
        let chatColumns = try tableColumns("chat")
        let sql = """
        SELECT
        \(chatSelectionSQL(chatColumns: chatColumns)),
        (SELECT MAX(message_date) FROM chat_message_join WHERE chat_id = chat.ROWID) AS msgDate
        FROM chat
        WHERE chat.guid = ?
        """
        let statement = try Statement.prepare(escapedSQL: sql, for: database)
        try statement.bind(guid)
        return try statement.mapRowsUntilDone(MappedChatRow.self).first
    }

    func mappedExistingChatGUIDs(guids: [String]) throws -> [String] {
        guard !guids.isEmpty else { return [] }
        let sql = """
        SELECT chat.guid
        FROM chat
        WHERE chat.guid IN (\(guids.map { _ in "?" }.joined(separator: ", ")))
        """
        let statement = try Statement.prepare(escapedSQL: sql, for: database)
        try statement.bind(guids.map { $0 as any SQLiteBindable })
        return try statement.mapRowsUntilDone { row in
            try row[0].expect(String.self)
        }
    }

    func mappedThreadParticipantRows(chatRowIDs: [Int]) throws -> [Int: [MappedHandleRow]] {
        guard !chatRowIDs.isEmpty else { return [:] }
        let sql = """
        SELECT chj.chat_id AS chat_id, uncanonicalized_id, id AS participantID
        FROM handle
        LEFT JOIN chat_handle_join AS chj ON chj.handle_id = handle.ROWID
        WHERE chat_id IN (\(chatRowIDs.map { _ in "?" }.joined(separator: ", ")))
        """
        let statement = try Statement.prepare(escapedSQL: sql, for: database)
        try statement.bind(chatRowIDs.map { $0 as any SQLiteBindable })
        return try statement.mapRowsUntilDone(MappedHandleRow.self).reduce(into: [:]) { result, row in
            result[row.chatID ?? -1, default: []].append(row)
        }
    }

    func mappedUnreadCounts(chatRowIDs: [Int]) throws -> [Int: Int] {
        guard !chatRowIDs.isEmpty else { return [:] }
        let placeholders = chatRowIDs.map { _ in "?" }.joined(separator: ", ")
        // Walk unread messages and look each one's chat up once. The unary plus
        // stops SQLite probing the join's primary key once per requested chat,
        // which cost 0.5-1.4 s a page with 100k+ unread messages.
        let sql = """
        WITH latest_read AS (
          SELECT
            lcm.chat_id, lcm.message_date, lcm.message_id
          FROM
            chat c
            CROSS JOIN chat_message_join lcm ON lcm.chat_id = c.ROWID AND lcm.message_id = (
              SELECT cm.message_id
              FROM chat_message_join cm
              CROSS JOIN message m ON m.ROWID = cm.message_id
              WHERE cm.chat_id = c.ROWID
                AND m.is_read = 1
                AND \(unreadCandidatePredicateSQL)
              ORDER BY cm.message_date DESC, cm.message_id DESC
              LIMIT 1
            )
          WHERE
            c.ROWID IN (\(placeholders))
        )
        SELECT
          cm.chat_id AS chat_id, COUNT(cm.chat_id) AS unread_count
        FROM
          message m
          CROSS JOIN chat_message_join cm ON cm.message_id = m.ROWID
          LEFT JOIN latest_read lr ON lr.chat_id = cm.chat_id
        WHERE
          m.is_read = 0
          AND \(unreadCandidatePredicateSQL)
          AND +cm.chat_id IN (\(placeholders))
          AND (lr.chat_id IS NULL OR (COALESCE(cm.message_date, 0), cm.message_id) > (COALESCE(lr.message_date, 0), lr.message_id))
        GROUP BY
          cm.chat_id
        """
        let statement = try Statement.prepare(escapedSQL: sql, for: database)
        try statement.bind((chatRowIDs + chatRowIDs).map { $0 as any SQLiteBindable })
        return try statement.mapRowsUntilDone { row in
            (try row[0].expectConverting(Int.self), try row[1].expectConverting(Int.self))
        }.reduce(into: [:]) { result, pair in
            result[pair.0] = pair.1
        }
    }
}

private func chatSelectionSQL(chatColumns: [String]) -> String {
    var selections = ["chat.ROWID AS ROWID"]
    selections += chatColumns
        .filter { $0 != "ROWID" }
        .map { "chat.\($0) AS \($0)" }
    return selections.joined(separator: ",\n")
}
