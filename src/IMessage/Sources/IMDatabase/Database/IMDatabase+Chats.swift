import IMessageCore
import Logging

private let log = Logger(label: "imdb.chats")

public extension IMDatabase {
    // TODO: replace with overload that takes `GUID`
    func chat(withGUID chatGUID: String) throws -> Chat? {
        let statement = try cachedStatement(forEscapedSQL: """
        SELECT ROWID, display_name, service_name
        FROM chat
        WHERE guid = ?
        """)

        try statement.reset()
        try statement.bind(chatGUID)

        let chats = try statement.mapRowsUntilDone { row in
            let displayName = try row[1].optional(String.self)?.nonEmpty
            let serviceName = try Chat.ServiceName(rawValue: row[2].optional(String.self) ?? "NONE")
            return try Chat(id: row[0].expect(Int.self), guid: GUID(chatGUID), displayName: displayName, serviceName: serviceName)
        }

        if chats.count > 1 {
            log.warning("database anomaly: more than one chat returned by guid query")
        }
        return chats.first
    }

    func chat(withGUID guid: GUID<Chat>) throws -> Chat? {
        try chat(withGUID: guid.guts)
    }

    func latestMessageService(chatRowID: Int) throws -> Chat.ServiceName? {
        let statement = try cachedStatement(forEscapedSQL: """
        SELECT m.service
        FROM chat_message_join AS cmj
        INNER JOIN message AS m ON m.ROWID = cmj.message_id
        WHERE cmj.chat_id = ?
        ORDER BY cmj.message_date DESC, cmj.message_id DESC
        LIMIT 1
        """)

        try statement.reset()
        try statement.bind(chatRowID)

        return try statement.mapRowsUntilDone { row in
            try row[0].optional(String.self)?.nonEmpty.map(Chat.ServiceName.init(rawValue:))
        }.first ?? nil
    }

    func chats() throws -> [Chat] {
        let statement = try cachedStatement(forEscapedSQL: """
        SELECT ROWID, guid, display_name, service_name
        FROM chat
        """)

        try statement.reset()

        return try statement.mapRowsUntilDone { row -> Chat? in
            let id = try row[0].expect(Int.self)
            guard let guid = try row[1].optional(String.self) else {
                log.error("chat \(id) has no GUID, very spooky. dropping it on the ground")
                return nil
            }
            let displayName = try row[2].optional(String.self)?.nonEmpty
            let serviceName = try Chat.ServiceName(rawValue: row[3].optional(String.self) ?? "NONE")
            return Chat(id: id, guid: GUID(guid), displayName: displayName, serviceName: serviceName)
        }.compactMap(\.self)
    }

    // this doesn't include the user themselves, just everyone else in the group chat,
    // UNLESS the user went out of their way to redundantly add themselves, which is possible when initially creating the chat
    func handles(inChatWithGUID chatGUID: String) throws -> [Handle] {
        let statement = try cachedStatement(forEscapedSQL: """
        SELECT handle.ROWID, handle.id
        FROM chat
        INNER JOIN chat_handle_join ON chat_handle_join.chat_id = chat.ROWID
        INNER JOIN handle ON handle.ROWID = chat_handle_join.handle_id
        WHERE chat.guid = ?
        """)

        try statement.reset()
        try statement.bind(chatGUID)

        return try statement.mapRowsUntilDone { row in
            try Handle(rowid: row[0].expect(Int.self), id: row[1].expect(String.self))
        }
    }

    func siblingChatGUIDs(for chatGUID: GUID<Chat>, additionalIdentifiers: [String] = []) throws -> [GUID<Chat>] {
        let groupSiblings = try siblingGroupChatGUIDs(for: chatGUID)
        if groupSiblings.count > 1 {
            return groupSiblings
        }
        return try siblingDirectChatGUIDs(for: chatGUID, additionalIdentifiers: additionalIdentifiers)
    }

    func siblingDirectChatGUIDs(for chatGUID: GUID<Chat>, additionalIdentifiers: [String] = []) throws -> [GUID<Chat>] {
        let infoStatement = try cachedStatement(forEscapedSQL: """
        SELECT c.style, c.chat_identifier, h.person_centric_id
        FROM chat c
        LEFT JOIN chat_handle_join chj ON chj.chat_id = c.ROWID
        LEFT JOIN handle h ON h.ROWID = chj.handle_id
        WHERE c.guid = ?
        LIMIT 1
        """)
        try infoStatement.reset()
        try infoStatement.bind(chatGUID)

        var style: Int?
        var chatIdentifier: String?
        var personCentricID: String?
        try infoStatement.stepUntilDone { row in
            style = try row[0].optional(Int.self)
            chatIdentifier = try row[1].optional(String.self)?.nonEmpty
            personCentricID = try row[2].optional(String.self)?.nonEmpty
        }

        var result = [chatGUID]
        var seen: Set<GUID<Chat>> = [chatGUID]
        guard style == 45 else { return result }

        var identifiers = Set(additionalIdentifiers.compactMap(\.nonEmpty))
        if let chatIdentifier {
            identifiers.insert(chatIdentifier)
        }

        if !identifiers.isEmpty {
            let byIdentifier = try cachedStatement(forEscapedSQL: """
            SELECT guid
            FROM chat
            WHERE style = 45 AND chat_identifier = ?
            """)
            for identifier in identifiers.sorted() {
                try byIdentifier.reset()
                try byIdentifier.bind(identifier)
                try byIdentifier.stepUntilDone { row in
                    if let raw = try row[0].optional(String.self)?.nonEmpty {
                        let guid = GUID<Chat>(raw)
                        if seen.insert(guid).inserted {
                            result.append(guid)
                        }
                    }
                }
            }
        }

        if let personCentricID {
            let byPerson = try cachedStatement(forEscapedSQL: """
            SELECT DISTINCT c.guid
            FROM handle h
            INNER JOIN chat_handle_join chj ON chj.handle_id = h.ROWID
            INNER JOIN chat c ON c.ROWID = chj.chat_id
            WHERE h.person_centric_id = ? AND c.style = 45
            """)
            try byPerson.reset()
            try byPerson.bind(personCentricID)
            try byPerson.stepUntilDone { row in
                if let raw = try row[0].optional(String.self)?.nonEmpty {
                    let guid = GUID<Chat>(raw)
                    if seen.insert(guid).inserted {
                        result.append(guid)
                    }
                }
            }
        }

        return result
    }
}
