import SQLite

public let mappedThreadsLimit = 25
private let maxSQLHiddenRowIDBindings = 500

public extension IMDatabase {
    func mappedThreadRows(
        cursor: String?,
        direction: MappedPageDirection?,
        limit: Int = mappedThreadsLimit
    ) throws -> [MappedChatRow] {
        let topology = try groupThreadTopology()
        let chatColumns = try tableColumns("chat")
        let withCursor = cursor.flatMap { Int($0) }.map { (cursor: $0, direction: direction ?? .before) }
        let comparisonOperator = withCursor.map { $0.direction == .after ? ">" : "<" }
        let hiddenRowIDs = topology.nonActiveMemberRowIDs
        let filterHiddenInSQL = !hiddenRowIDs.isEmpty && hiddenRowIDs.count <= maxSQLHiddenRowIDBindings

        var sql = """
        SELECT
        \(chatSelectionSQL(chatColumns: chatColumns)),
        (SELECT MAX(message_date) FROM chat_message_join WHERE chat_id = chat.ROWID) AS msgDate
        FROM chat
        """

        var whereClauses = [String]()
        var bindings = [any SQLiteBindable]()
        if filterHiddenInSQL {
            let placeholders = Array(repeating: "?", count: hiddenRowIDs.count).joined(separator: ", ")
            whereClauses.append("chat.ROWID NOT IN (\(placeholders))")
            bindings.append(contentsOf: hiddenRowIDs.map { $0 as any SQLiteBindable })
        }
        if let comparisonOperator, let withCursor {
            whereClauses.append("msgDate \(comparisonOperator) ?")
            bindings.append(withCursor.cursor)
        } else if try hasRecoverableMessageJoin() {
            // chat.db keeps the chat row when all its messages are in Recently Deleted;
            // hide those, but keep chats that never had messages.
            whereClauses.append("""
            (msgDate IS NOT NULL
            OR NOT EXISTS (SELECT 1 FROM chat_recoverable_message_join WHERE chat_id = chat.ROWID))
            """)
        }
        if !whereClauses.isEmpty {
            sql += "\nWHERE \(whereClauses.joined(separator: "\nAND "))"
        }
        sql += "\nORDER BY msgDate DESC"
        if filterHiddenInSQL || hiddenRowIDs.isEmpty {
            sql += "\nLIMIT \(limit)"
        }

        let statement = try Statement.prepare(escapedSQL: sql, for: database)
        if !bindings.isEmpty {
            try statement.bind(bindings)
        }

        var rows = [MappedChatRow]()
        if !filterHiddenInSQL, !hiddenRowIDs.isEmpty {
            let hiddenSet = Set(hiddenRowIDs)
            let columns = MappedRowColumnIndexes(statement: statement)
            try statement.stepUntilStopped { row in
                var mapped = try MappedChatRow(row: row, columns: columns)
                guard !hiddenSet.contains(mapped.rowID) else { return true }
                if let cluster = topology.clusterByRowID[mapped.rowID] {
                    mapped.applyCluster(cluster)
                }
                rows.append(mapped)
                return rows.count < limit
            }
        } else {
            rows = try statement.mapRowsUntilDone(MappedChatRow.self)
            if !topology.isEmpty {
                for index in rows.indices {
                    if let cluster = topology.clusterByRowID[rows[index].rowID] {
                        rows[index].applyCluster(cluster)
                    }
                }
            }
        }
        return rows
    }

    func mappedThreadRow(guid: String) throws -> MappedChatRow? {
        let topology = try groupThreadTopology()
        let cluster = topology.clusterByGUID[guid]
        let targetGUID = cluster?.activeGUID ?? guid
        let chatColumns = try tableColumns("chat")
        let sql = """
        SELECT
        \(chatSelectionSQL(chatColumns: chatColumns)),
        (SELECT MAX(message_date) FROM chat_message_join WHERE chat_id = chat.ROWID) AS msgDate
        FROM chat
        WHERE chat.guid = ?
        """
        let statement = try Statement.prepare(escapedSQL: sql, for: database)
        try statement.bind(targetGUID)
        guard var row = try statement.mapRowsUntilDone(MappedChatRow.self).first else {
            return nil
        }
        if let cluster {
            row.applyCluster(cluster)
        }
        return row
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
        let topology = try groupThreadTopology()
        let singleRowIDs = chatRowIDs.filter { topology.clusterByRowID[$0] == nil }
        let clusteredRowIDs = chatRowIDs.filter { topology.clusterByRowID[$0] != nil }

        var counts = [Int: Int]()
        if !singleRowIDs.isEmpty {
            counts = try mappedSingletonUnreadCounts(chatRowIDs: singleRowIDs)
        }
        for rowID in clusteredRowIDs {
            guard let cluster = topology.clusterByRowID[rowID] else { continue }
            let unreadCount = try mappedClusterUnreadCount(memberRowIDs: cluster.memberRowIDs)
            if unreadCount > 0 {
                counts[rowID] = unreadCount
            }
        }
        return counts
    }

    private func mappedSingletonUnreadCounts(chatRowIDs: [Int]) throws -> [Int: Int] {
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

    private func mappedClusterUnreadCount(memberRowIDs: [Int]) throws -> Int {
        let latestReadStatement = try cachedStatement(forEscapedSQL: """
        SELECT COALESCE(cm.message_date, 0), cm.message_id
        FROM chat_message_join AS cm
        CROSS JOIN message AS m ON m.ROWID = cm.message_id
        WHERE cm.chat_id = ?
          AND m.is_read = 1
          AND \(unreadCandidatePredicateSQL)
        ORDER BY cm.message_date DESC, cm.message_id DESC
        LIMIT 1
        """)

        var watermark: (date: Int, messageID: Int)?
        for memberRowID in memberRowIDs {
            try latestReadStatement.reset()
            try latestReadStatement.bind(memberRowID)
            try latestReadStatement.stepUntilDone { row in
                let candidate = (
                    date: try row[0].expectConverting(Int.self),
                    messageID: try row[1].expectConverting(Int.self)
                )
                if let current = watermark {
                    if candidate > current {
                        watermark = candidate
                    }
                } else {
                    watermark = candidate
                }
            }
        }

        var unreadMessageIDs = Set<Int>()
        if let watermark {
            let unreadAfterWatermark = try cachedStatement(forEscapedSQL: """
            SELECT cm.message_id
            FROM chat_message_join AS cm
            CROSS JOIN message AS m ON m.ROWID = cm.message_id
            WHERE cm.chat_id = ?
              AND cm.message_date >= ?
              AND (COALESCE(cm.message_date, 0), cm.message_id) > (?, ?)
              AND m.is_read = 0
              AND \(unreadCandidatePredicateSQL)
            """)
            for memberRowID in memberRowIDs {
                try unreadAfterWatermark.reset()
                try unreadAfterWatermark.bind(memberRowID, watermark.date, watermark.date, watermark.messageID)
                try unreadAfterWatermark.stepUntilDone { row in
                    unreadMessageIDs.insert(try row[0].expectConverting(Int.self))
                }
            }
        } else {
            let unreadAll = try cachedStatement(forEscapedSQL: """
            SELECT cm.message_id
            FROM chat_message_join AS cm
            CROSS JOIN message AS m ON m.ROWID = cm.message_id
            WHERE cm.chat_id = ?
              AND m.is_read = 0
              AND \(unreadCandidatePredicateSQL)
            """)
            for memberRowID in memberRowIDs {
                try unreadAll.reset()
                try unreadAll.bind(memberRowID)
                try unreadAll.stepUntilDone { row in
                    unreadMessageIDs.insert(try row[0].expectConverting(Int.self))
                }
            }
        }
        return unreadMessageIDs.count
    }
}

private func chatSelectionSQL(chatColumns: [String]) -> String {
    var selections = ["chat.ROWID AS ROWID"]
    selections += chatColumns
        .filter { $0 != "ROWID" }
        .map { "chat.\($0) AS \($0)" }
    return selections.joined(separator: ",\n")
}
