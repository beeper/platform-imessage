import Foundation
import IMessageCore
import SQLite

private let groupChatStyle = 43

extension IMDatabase {
    package func groupThreadTopology() throws -> GroupThreadTopology {
        let dataVersion = try databaseDataVersion()
        if let cached = cachedGroupThreadTopology, cached.dataVersion == dataVersion {
            return cached.topology
        }

        let topology = try loadGroupThreadTopology()
        cachedGroupThreadTopology = (dataVersion: dataVersion, topology: topology)
        return topology
    }

    public func canonicalChatGUID(for chatGUID: String) throws -> String {
        try groupThreadTopology().canonicalGUID(for: chatGUID)
    }

    public func activeChatGUID(for chatGUID: String) throws -> String {
        try groupThreadTopology().activeGUID(for: chatGUID)
    }

    public func siblingGroupChatGUIDs(for chatGUID: GUID<Chat>) throws -> [GUID<Chat>] {
        try groupThreadTopology().memberGUIDs(for: chatGUID.guts).map(GUID<Chat>.init(stringLiteral:))
    }

    package func groupCluster(forGUID chatGUID: String) throws -> GroupThreadCluster? {
        try groupThreadTopology().clusterByGUID[chatGUID]
    }

    package func groupCluster(forRowID chatRowID: Int) throws -> GroupThreadCluster? {
        try groupThreadTopology().clusterByRowID[chatRowID]
    }

    public func groupThreadAliases() throws -> [String: String] {
        try groupThreadTopology().absorbedToCanonicalGUID
    }

    package func groupAudience(forChatGUID chatGUID: String) throws -> (displayName: String, participants: Set<String>)? {
        let chatStatement = try cachedStatement(forEscapedSQL: """
        SELECT c.ROWID, COALESCE(c.display_name, '')
        FROM chat AS c
        WHERE c.guid = ? AND c.style = \(groupChatStyle)
        LIMIT 1
        """).reset()
        try chatStatement.bind(chatGUID)
        guard let meta = try chatStatement.mapRowsUntilDone({ row in
            (rowID: try row[0].expect(Int.self), displayName: try row[1].optional(String.self) ?? "")
        }).first else {
            return nil
        }

        let handleStatement = try cachedStatement(forEscapedSQL: """
        SELECT COALESCE(NULLIF(h.person_centric_id, ''), h.id)
        FROM chat_handle_join AS chj
        INNER JOIN handle AS h ON h.ROWID = chj.handle_id
        WHERE chj.chat_id = ?
        """).reset()
        try handleStatement.bind(meta.rowID)
        let participants = Set(try handleStatement.compactMapRowsUntilDone { row in
            try row[0].optional(String.self)?.nonEmpty
        })
        return (displayName: meta.displayName, participants: participants)
    }

    package func activeGroupChatGUIDs(among guids: [String]) throws -> [String] {
        guard !guids.isEmpty else { return [] }
        let placeholders = guids.map { _ in "?" }.joined(separator: ", ")
        let sql = """
        SELECT c.guid
        FROM chat AS c
        WHERE c.guid IN (\(placeholders))
          AND EXISTS (SELECT 1 FROM chat_message_join AS cmj WHERE cmj.chat_id = c.ROWID)
        """
        let statement = try Statement.prepare(escapedSQL: sql, for: database)
        try statement.bind(guids.map { $0 as any SQLiteBindable })
        return try statement.compactMapRowsUntilDone { row in
            try row[0].optional(String.self)
        }
    }

    private func databaseDataVersion() throws -> Int {
        let statement = try cachedStatement(forEscapedSQL: "PRAGMA main.data_version").reset()
        return try statement.compactMapRowsUntilDone { row in
            try row[0].optionalConverting(Int.self)
        }.first ?? 0
    }

    private struct RawGroupMeta {
        let rowID: Int
        let guid: String
        let displayName: String
        let groupID: String?
        let lastReadMessageTimestamp: Int
        let lastMessageDate: Int
        let lastMessageRowID: Int
    }

    private enum GroupMetaColumn {
        static let rowID = 0
        static let guid = 1
        static let displayName = 2
        static let groupID = 3
        static let lastReadTimestamp = 4
        static let lastMessageDate = 5
        static let lastMessageRowID = 6
    }

    private func loadGroupThreadTopology() throws -> GroupThreadTopology {
        let activeGroups = try loadActiveGroupMetadata()
        guard activeGroups.count > 1 else {
            return .empty
        }

        let participantInfo = try loadActiveGroupParticipants(activeRowIDs: Set(activeGroups.keys))
        let rows = activeGroups.values.map { meta in
            GroupThreadRow(
                rowID: meta.rowID,
                guid: meta.guid,
                displayName: meta.displayName,
                groupID: meta.groupID,
                lastMessageDate: meta.lastMessageDate,
                lastMessageRowID: meta.lastMessageRowID,
                lastReadMessageTimestamp: meta.lastReadMessageTimestamp,
                participants: participantInfo.participantsByRowID[meta.rowID] ?? [],
                handleIDByPersonCentricID: participantInfo.handlesByPersonCentricIDByRowID[meta.rowID] ?? [:]
            )
        }
        return GroupThreadTopology.build(from: rows)
    }

    private func loadActiveGroupMetadata() throws -> [Int: RawGroupMeta] {
        let chatStatement = try cachedStatement(forEscapedSQL: """
        SELECT
            c.ROWID,
            c.guid,
            COALESCE(c.display_name, ''),
            c.group_id,
            COALESCE(c.last_read_message_timestamp, 0),
            (
                SELECT cmj.message_date
                FROM chat_message_join AS cmj
                WHERE cmj.chat_id = c.ROWID
                ORDER BY cmj.message_date DESC, cmj.message_id DESC
                LIMIT 1
            ) AS last_date,
            (
                SELECT cmj.message_id
                FROM chat_message_join AS cmj
                WHERE cmj.chat_id = c.ROWID
                ORDER BY cmj.message_date DESC, cmj.message_id DESC
                LIMIT 1
            ) AS last_message_id
        FROM chat AS c
        WHERE c.style = \(groupChatStyle)
        """).reset()

        var activeGroups = [Int: RawGroupMeta]()
        try chatStatement.stepUntilDone { row in
            guard let lastMessageRowID = try row[GroupMetaColumn.lastMessageRowID].optionalConverting(Int.self),
                  let guid = try row[GroupMetaColumn.guid].optional(String.self)?.nonEmpty else {
                return
            }
            let rowID = try row[GroupMetaColumn.rowID].expect(Int.self)
            activeGroups[rowID] = RawGroupMeta(
                rowID: rowID,
                guid: guid,
                displayName: try row[GroupMetaColumn.displayName].optional(String.self) ?? "",
                groupID: try row[GroupMetaColumn.groupID].optional(String.self)?.nonEmpty,
                lastReadMessageTimestamp: try row[GroupMetaColumn.lastReadTimestamp].optionalConverting(Int.self) ?? 0,
                lastMessageDate: try row[GroupMetaColumn.lastMessageDate].optionalConverting(Int.self) ?? 0,
                lastMessageRowID: lastMessageRowID
            )
        }
        return activeGroups
    }

    private struct ActiveGroupParticipantInfo {
        var participantsByRowID: [Int: Set<String>] = [:]
        var handlesByPersonCentricIDByRowID: [Int: [String: String]] = [:]
    }

    private enum GroupParticipantColumn {
        static let chatID = 0
        static let handleID = 1
        static let personCentricID = 2
    }

    private func loadActiveGroupParticipants(activeRowIDs: Set<Int>) throws -> ActiveGroupParticipantInfo {
        let handleStatement = try cachedStatement(forEscapedSQL: """
        SELECT chj.chat_id, h.id, h.person_centric_id
        FROM chat_handle_join AS chj
        INNER JOIN chat AS c ON c.ROWID = chj.chat_id
        INNER JOIN handle AS h ON h.ROWID = chj.handle_id
        WHERE c.style = \(groupChatStyle)
        """).reset()

        var info = ActiveGroupParticipantInfo()
        try handleStatement.stepUntilDone { row in
            let chatID = try row[GroupParticipantColumn.chatID].expect(Int.self)
            guard activeRowIDs.contains(chatID) else { return }
            let rawHandleID = try row[GroupParticipantColumn.handleID].optional(String.self)?.nonEmpty
            let personCentricID = try row[GroupParticipantColumn.personCentricID].optional(String.self)?.nonEmpty
            guard let participantID = personCentricID ?? rawHandleID else { return }
            info.participantsByRowID[chatID, default: []].insert(participantID)
            if let personCentricID, let rawHandleID {
                if info.handlesByPersonCentricIDByRowID[chatID]?[personCentricID] == nil {
                    info.handlesByPersonCentricIDByRowID[chatID, default: [:]][personCentricID] = rawHandleID
                }
            }
        }
        return info
    }
}
