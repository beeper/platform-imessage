import Foundation
import SQLite

package struct MessageSearchResult {
    package let rowIDs: [Int]
    package let hasMore: Bool
    /// Compound `"date,rowID"` cursor for fetching the next page of *older* matches (`.before`).
    package let oldestCursor: String?
    /// Compound `"date,rowID"` cursor for fetching the next page of *newer* matches (`.after`).
    package let newestCursor: String?
}

extension IMDatabase {
    /// Searches messages by text content, properly decoding attributedBody.
    /// Returns ROWIDs of matching messages that can be used to fetch full message data.
    /// - Parameters:
    ///   - query: The search term (case-insensitive)
    ///   - chatGUID: Optional chat GUID to filter messages by conversation
    ///   - mediaOnly: If true, only return messages with attachments
    ///   - sender: Optional sender filter - "me" for sent messages, "others" for received messages
    ///   - cursor: Optional compound `"date,rowID"` message cursor to page before or after
    ///   - direction: Whether the cursor should fetch older (`before`) or newer (`after`) matches
    ///   - limit: Maximum number of results to return
    /// - Returns: Array of ROWIDs for messages that match the search query
    public func searchMessages(
        query: String,
        chatGUID: String? = nil,
        mediaOnly: Bool = false,
        sender: String? = nil,
        cursor: String? = nil,
        direction: MappedPageDirection? = nil,
        limit: Int = 20
    ) throws -> [Int] {
        try searchMessageRowIDs(
            query: query,
            chatGUID: chatGUID,
            mediaOnly: mediaOnly,
            sender: sender,
            cursor: cursor,
            direction: direction,
            limit: limit
        ).rowIDs
    }

    // attributedBody is a binary NSArchiver blob, so the match predicate can't live in
    // SQL. We stream rows in (date, ROWID) order, decode + substring-match each in Swift,
    // and stop as soon as we have limit+1 matches (the extra one is a lookahead that
    // yields an accurate `hasMore` without being returned). A scan cap bounds the worst
    // case: a rare/no-hit query would otherwise decode every message in the database.
    //
    //   .before / no cursor → ORDER BY date DESC, ROWID DESC  (newest first)
    //   .after  (+ cursor)  → ORDER BY date ASC,  ROWID ASC   (oldest-of-newer)
    //
    // Cursors are compound "date,rowID" so equal-date matches paginate without
    // skips/duplicates.
    package func searchMessageRowIDs(
        query: String,
        chatGUID: String? = nil,
        mediaOnly: Bool = false,
        sender: String? = nil,
        cursor: String? = nil,
        direction: MappedPageDirection? = nil,
        limit: Int = 20
    ) throws -> MessageSearchResult {
        guard limit > 0 else {
            return MessageSearchResult(rowIDs: [], hasMore: false, oldestCursor: nil, newestCursor: nil)
        }

        let queryLower = query.lowercased()
        let parsedCursor = cursor.flatMap(Self.parseSearchCursor)
        let isAscending = parsedCursor != nil && (direction ?? .before) == .after
        let comparisonOperator = isAscending ? ">" : "<"
        let orderDirection = isAscending ? "ASC" : "DESC"
        let matchLimit = limit == Int.max ? limit : limit + 1
        let scanCap = limit == Int.max ? Int.max : limit * 200

        // For chat-scoped search, start from chat_message_join's chat_id/date
        // indexes (touching only the requested chat's messages) rather than
        // filtering `message ORDER BY date` after the fact, which walks the
        // whole date index to find a sparse chat. Mirrors mappedMessageRows.
        let chatRowIDs: [Int]?
        if let chatGUID {
            if let cluster = try groupCluster(forGUID: chatGUID) {
                chatRowIDs = cluster.memberRowIDs
            } else {
                guard let resolved = try mappedChatRowID(guid: chatGUID) else {
                    return MessageSearchResult(rowIDs: [], hasMore: false, oldestCursor: nil, newestCursor: nil)
                }
                chatRowIDs = [resolved]
            }
        } else {
            chatRowIDs = nil
        }

        let isClusteredScope = (chatRowIDs?.count ?? 0) > 1
        // Cursor/ordering keys: cmj's denormalized message_date/message_id when
        // chat-scoped (keeps the chat index in play), else message's own columns.
        let dateColumn = chatRowIDs != nil ? "cmj.message_date" : "m.date"
        let rowIDColumn = chatRowIDs != nil ? "cmj.message_id" : "m.ROWID"

        var filterSQL = ""
        if mediaOnly {
            filterSQL += "\nAND m.cache_has_attachments = 1"
        }
        if sender == "me" {
            filterSQL += "\nAND m.is_from_me = 1"
        } else if sender == "others" {
            filterSQL += "\nAND m.is_from_me = 0"
        }
        if parsedCursor != nil {
            // Stable compound comparison so equal-date matches aren't skipped.
            filterSQL += "\nAND (\(dateColumn) \(comparisonOperator) ? OR (\(dateColumn) = ? AND \(rowIDColumn) \(comparisonOperator) ?))"
        }

        let statementSQL: String
        if isClusteredScope, let chatRowIDs {
            // Stream each sibling via its own chat_id/date index and merge in Swift so
            // SQLite never materializes temporary B-trees across UNION ALL arms.
            let perSiblingSQL = """
            SELECT m.ROWID, \(dateColumn), m.text, m.attributedBody
            FROM chat_message_join AS cmj
            INNER JOIN message AS m ON m.ROWID = cmj.message_id
            WHERE cmj.chat_id = ?
            AND (m.text IS NOT NULL OR m.attributedBody IS NOT NULL)\(filterSQL)
            ORDER BY \(dateColumn) \(orderDirection), \(rowIDColumn) \(orderDirection)
            """
            return try searchClusteredSiblings(
                sql: perSiblingSQL,
                chatRowIDs: chatRowIDs,
                parsedCursor: parsedCursor,
                isAscending: isAscending,
                queryLower: queryLower,
                limit: limit,
                matchLimit: matchLimit,
                scanCap: scanCap
            )
        } else {
            var params: [any SQLiteBindable] = []
            if let singleChatRowID = chatRowIDs?.first {
                statementSQL = """
                SELECT m.ROWID, \(dateColumn), m.text, m.attributedBody
                FROM chat_message_join AS cmj
                INNER JOIN message AS m ON m.ROWID = cmj.message_id
                WHERE cmj.chat_id = ?
                AND (m.text IS NOT NULL OR m.attributedBody IS NOT NULL)\(filterSQL)
                ORDER BY \(dateColumn) \(orderDirection), \(rowIDColumn) \(orderDirection)
                """
                params.append(singleChatRowID)
            } else {
                var recoverableFilter = ""
                // Recently Deleted (macOS 13+) keeps the message row but moves its chat join here.
                if try hasRecoverableMessageJoin() {
                    recoverableFilter = "\nAND m.ROWID NOT IN (SELECT message_id FROM chat_recoverable_message_join WHERE message_id IS NOT NULL)"
                }
                statementSQL = """
                SELECT m.ROWID, \(dateColumn), m.text, m.attributedBody
                FROM message m
                WHERE (m.text IS NOT NULL OR m.attributedBody IS NOT NULL)\(recoverableFilter)\(filterSQL)
                ORDER BY \(dateColumn) \(orderDirection), \(rowIDColumn) \(orderDirection)
                """
            }

            let statement = try cachedStatement(forEscapedSQL: statementSQL).reset()
            if let parsedCursor {
                params.append(parsedCursor.date)
                params.append(parsedCursor.date)
                params.append(parsedCursor.rowID)
            }
            try statement.bind(params)

            var matched: [(rowID: Int, date: Int)] = []
            var lastScanned: (rowID: Int, date: Int)?
            var scanned = 0
            var capHit = false

            try statement.stepUntilStopped(handlingRows: { row in
                scanned += 1
                let rowID = try row[0].expect(Int.self)
                let date = try row[1].optional(Int.self) ?? 0
                lastScanned = (rowID: rowID, date: date)

                let plainText = try row[2].optional(String.self)
                let attributedBodyData = try row[3].optional(Data.self)

                if Self.matchesSearchQuery(plainText: plainText, attributedBodyData: attributedBodyData, queryLower: queryLower) {
                    matched.append((rowID: rowID, date: date))
                    if matched.count >= matchLimit {
                        return false
                    }
                }

                // Bound the worst case: stop scanning once we've examined scanCap candidates.
                if scanned >= scanCap {
                    capHit = true
                    return false
                }

                return true
            })

            return Self.buildSearchResult(
                matched: matched,
                limit: limit,
                capHit: capHit,
                lastScanned: lastScanned,
                isAscending: isAscending
            )
        }
    }

    private struct SearchCandidateRow {
        let rowID: Int
        let date: Int
        let plainText: String?
        let attributedBodyData: Data?
    }

    private func searchClusteredSiblings(
        sql: String,
        chatRowIDs: [Int],
        parsedCursor: (date: Int, rowID: Int)?,
        isAscending: Bool,
        queryLower: String,
        limit: Int,
        matchLimit: Int,
        scanCap: Int
    ) throws -> MessageSearchResult {
        struct StreamCursor {
            let statement: Statement
            var head: SearchCandidateRow?
        }

        let readNext: (Statement) throws -> SearchCandidateRow? = { statement in
            try statement.stepNext { row in
                SearchCandidateRow(
                    rowID: try row[0].expect(Int.self),
                    date: try row[1].optional(Int.self) ?? 0,
                    plainText: try row[2].optional(String.self),
                    attributedBodyData: try row[3].optional(Data.self)
                )
            }
        }

        var cursors = [StreamCursor]()
        cursors.reserveCapacity(chatRowIDs.count)
        defer {
            for cursor in cursors {
                _ = try? cursor.statement.reset()
            }
        }

        for memberRowID in chatRowIDs {
            let statement = try Statement.prepare(escapedSQL: sql, for: database)
            var params: [any SQLiteBindable] = [memberRowID]
            if let parsedCursor {
                params.append(parsedCursor.date)
                params.append(parsedCursor.date)
                params.append(parsedCursor.rowID)
            }
            try statement.bind(params)
            let head = try readNext(statement)
            cursors.append(StreamCursor(statement: statement, head: head))
        }

        var matched: [(rowID: Int, date: Int)] = []
        var seenRowIDs = Set<Int>()
        var lastScanned: (rowID: Int, date: Int)?
        var scanned = 0
        var capHit = false

        while true {
            var bestIndex: Int?
            for index in cursors.indices {
                guard let candidate = cursors[index].head else { continue }
                guard let currentBest = bestIndex, let bestRow = cursors[currentBest].head else {
                    bestIndex = index
                    continue
                }
                let lhs = (candidate.date, candidate.rowID)
                let rhs = (bestRow.date, bestRow.rowID)
                if isAscending ? lhs < rhs : lhs > rhs {
                    bestIndex = index
                }
            }

            guard let chosenIndex = bestIndex, let row = cursors[chosenIndex].head else {
                break
            }
            cursors[chosenIndex].head = try readNext(cursors[chosenIndex].statement)

            guard seenRowIDs.insert(row.rowID).inserted else {
                continue
            }
            scanned += 1
            lastScanned = (rowID: row.rowID, date: row.date)

            if Self.matchesSearchQuery(plainText: row.plainText, attributedBodyData: row.attributedBodyData, queryLower: queryLower) {
                matched.append((rowID: row.rowID, date: row.date))
                if matched.count >= matchLimit {
                    break
                }
            }
            if scanned >= scanCap {
                capHit = true
                break
            }
        }

        return Self.buildSearchResult(
            matched: matched,
            limit: limit,
            capHit: capHit,
            lastScanned: lastScanned,
            isAscending: isAscending
        )
    }

    private static func matchesSearchQuery(
        plainText: String?,
        attributedBodyData: Data?,
        queryLower: String
    ) -> Bool {
        // Prefer attributedBody (more complete than the text column), falling back to it.
        var messageText: String?
        if let data = attributedBodyData {
            messageText = try? AttributedBodyDecoder.plainText(from: data)
        }
        if messageText?.isEmpty ?? true {
            messageText = plainText
        }
        return messageText?.lowercased().contains(queryLower) ?? false
    }

    private static func buildSearchResult(
        matched: [(rowID: Int, date: Int)],
        limit: Int,
        capHit: Bool,
        lastScanned: (rowID: Int, date: Int)?,
        isAscending: Bool
    ) -> MessageSearchResult {
        let returned = Array(matched.prefix(limit))
        let foundMore = matched.count > limit
        // More results exist either via the lookahead match, or because the cap
        // truncated the scan before we could prove there were none.
        let hasMore = foundMore || capHit

        // `returned` is already in SQL (date, ROWID) order, so the boundaries are its ends.
        var oldestCursor = Self.searchCursorString(isAscending ? returned.first : returned.last)
        var newestCursor = Self.searchCursorString(isAscending ? returned.last : returned.first)

        // On a cap-hit without a full lookahead, resume from the last *scanned*
        // candidate so the next page doesn't rescan the same window (and so an
        // all-non-match page still hands back a usable continuation cursor).
        if capHit, !foundMore, let lastScanned {
            let continuation = Self.searchCursorString(lastScanned)
            if isAscending {
                newestCursor = continuation
            } else {
                oldestCursor = continuation
            }
        }

        return MessageSearchResult(
            rowIDs: returned.map(\.rowID),
            hasMore: hasMore,
            oldestCursor: oldestCursor,
            newestCursor: newestCursor
        )
    }

    /// Parses a compound `"date,rowID"` cursor. Returns `nil` for any input that isn't
    /// a well-formed pair (treated as no cursor) — search only ever emits this format.
    private static func parseSearchCursor(_ cursor: String) -> (date: Int, rowID: Int)? {
        let parts = cursor.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let date = Int(parts[0]), let rowID = Int(parts[1]) else { return nil }
        return (date: date, rowID: rowID)
    }

    private static func searchCursorString(_ row: (rowID: Int, date: Int)?) -> String? {
        guard let row else { return nil }
        return "\(row.date),\(row.rowID)"
    }
}
