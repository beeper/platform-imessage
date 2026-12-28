import Foundation
@testable import IMDatabase
@testable import IMessage
import IMessageCore
import PlatformSDK
@testable import SQLite
import Testing

private let groupStyle = 43
private let directStyle = 45
private let heartReactionType = 2000

private final class SplitGroupFixture {
    let directory: URL
    let databasePath: String
    let writer: Database
    let imDatabase: IMDatabase
    let hasDateEdited: Bool
    let hasRecoverableJoin: Bool

    init(schema: String = ChatDatabaseSchema.newest) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("split-group-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("chat.db").path
        writer = try Database(connecting: databasePath, flags: [.readWrite, .createIfNecessary])
        try ChatDatabaseSchema.create(schema, in: writer)
        hasDateEdited = try writer.tableColumns("message").contains("date_edited")
        hasRecoverableJoin = try !writer.tableColumns("chat_recoverable_message_join").isEmpty
        imDatabase = try IMDatabase(messagesDataBaseURL: directory)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    func insertHandle(rowID: Int, id: String, service: String = "iMessage", personCentricID: String? = nil) throws {
        try writer.execute(
            sqlWithoutEscaping: """
            INSERT INTO handle (ROWID, id, service, person_centric_id)
            VALUES (?, ?, ?, ?)
            """,
            rowID,
            id,
            service,
            personCentricID
        )
    }

    func insertChat(
        rowID: Int,
        guid: String,
        style: Int = groupStyle,
        displayName: String? = nil,
        serviceName: String = "iMessage",
        groupID: String? = nil,
        roomName: String? = nil,
        lastReadTimestamp: Int = 0
    ) throws {
        let effectiveRoomName = roomName ?? (style == groupStyle ? "room-\(rowID)" : nil)
        try writer.execute(
            sqlWithoutEscaping: """
            INSERT INTO chat (ROWID, guid, style, state, chat_identifier, service_name, room_name, account_login, display_name, group_id, last_read_message_timestamp)
            VALUES (?, ?, ?, 3, ?, ?, ?, 'E:owner@example.com', ?, ?, ?)
            """,
            rowID,
            guid,
            style,
            effectiveRoomName ?? guid,
            serviceName,
            effectiveRoomName,
            displayName,
            groupID,
            lastReadTimestamp
        )
    }

    func joinHandle(chatRowID: Int, handleRowID: Int) throws {
        try writer.execute(
            sqlWithoutEscaping: "INSERT INTO chat_handle_join (chat_id, handle_id) VALUES (?, ?)",
            chatRowID,
            handleRowID
        )
    }

    func insertMessage(
        rowID: Int,
        chatRowID: Int,
        guid: String? = nil,
        text: String,
        attributedBody: Data? = nil,
        date: Int,
        isFromMe: Int = 0,
        isRead: Int = 1,
        handleRowID: Int = 1,
        service: String = "iMessage",
        dateRead: Int = 0,
        dateEdited: Int = 0,
        associatedMessageGUID: String? = nil,
        associatedMessageType: Int = 0
    ) throws {
        let effectiveGUID = guid ?? "msg-\(rowID)"
        try writer.execute(
            sqlWithoutEscaping: """
            INSERT INTO message (
                ROWID, guid, text, attributedBody, handle_id, service, date, date_read, is_from_me, is_read,
                item_type, is_finished, is_system_message, associated_message_guid, associated_message_type
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 1, 0, ?, ?)
            """,
            rowID,
            effectiveGUID,
            text,
            attributedBody,
            isFromMe == 1 ? 0 : handleRowID,
            service,
            date,
            dateRead,
            isFromMe,
            isRead,
            associatedMessageGUID,
            associatedMessageType
        )
        if hasDateEdited, dateEdited != 0 {
            try writer.execute(
                sqlWithoutEscaping: "UPDATE message SET date_edited = ? WHERE ROWID = ?",
                dateEdited,
                rowID
            )
        }
        try joinMessage(messageRowID: rowID, chatRowID: chatRowID, date: date)
    }

    func joinMessage(messageRowID: Int, chatRowID: Int, date: Int) throws {
        try writer.execute(
            sqlWithoutEscaping: "INSERT INTO chat_message_join (chat_id, message_id, message_date) VALUES (?, ?, ?)",
            chatRowID,
            messageRowID,
            date
        )
    }

    func deleteChat(rowID: Int) throws {
        // Real macOS schemas define BEFORE/AFTER DELETE triggers (on chat, chat_message_join, message)
        // that invoke Messages-only SQLite UDFs like is_mic_enabled().
        let triggerStmt = try Statement.prepare(
            escapedSQL: "SELECT name FROM sqlite_master WHERE type = 'trigger'",
            for: writer
        )
        let triggerNames = try triggerStmt.compactMapRowsUntilDone { row in
            try row[0].optional(String.self)
        }
        for name in triggerNames {
            try writer.execute(sqlWithoutEscaping: "DROP TRIGGER IF EXISTS \"\(name)\"")
        }
        try writer.execute(sqlWithoutEscaping: "DELETE FROM chat_message_join WHERE chat_id = ?", rowID)
        try writer.execute(sqlWithoutEscaping: "DELETE FROM chat WHERE ROWID = ?", rowID)
    }
}

// MARK: - Pure topology clustering tests

@Test
func groupTopologyClustersIdenticalNameAndParticipantsAndKeepsDistinctGroupsSeparate() throws {
    let peopleA: Set<String> = ["+15550000001", "+15550000002", "+15550000003"]
    let peopleWithExtra: Set<String> = ["+15550000001", "+15550000002", "+15550000003", "+15550000004"]
    let singlePerson: Set<String> = ["+15550000001"]

    let rows = [
        // Split named group: row 10 is oldest (canonical), row 20 is newest (active).
        GroupThreadRow(rowID: 10, guid: "any;+;chatA", displayName: "Weekend Plan", groupID: "G-1", lastMessageDate: 100, lastMessageRowID: 1, lastReadMessageTimestamp: 90, participants: peopleA),
        GroupThreadRow(rowID: 20, guid: "any;+;chatB", displayName: "Weekend Plan", groupID: "G-2", lastMessageDate: 200, lastMessageRowID: 2, lastReadMessageTimestamp: 180, participants: peopleA),
        // Same group_id & name, but different audience: must NOT merge.
        GroupThreadRow(rowID: 30, guid: "any;+;chatC", displayName: "Weekend Plan", groupID: "G-1", lastMessageDate: 300, lastMessageRowID: 3, lastReadMessageTimestamp: 300, participants: peopleWithExtra),
        // Same people, different display_name (case-sensitive): must NOT merge.
        GroupThreadRow(rowID: 40, guid: "any;+;chatD", displayName: "weekend plan", groupID: "G-4", lastMessageDate: 400, lastMessageRowID: 4, lastReadMessageTimestamp: 400, participants: peopleA),
        // Split unnamed group: must merge.
        GroupThreadRow(rowID: 50, guid: "any;+;chatE", displayName: "", groupID: "G-5", lastMessageDate: 150, lastMessageRowID: 5, lastReadMessageTimestamp: 150, participants: peopleA),
        GroupThreadRow(rowID: 60, guid: "any;+;chatF", displayName: "", groupID: "G-6", lastMessageDate: 250, lastMessageRowID: 6, lastReadMessageTimestamp: 120, participants: peopleA),
        // Fewer than 2 participants (corrupt group): must NOT merge.
        GroupThreadRow(rowID: 70, guid: "any;+;chatG", displayName: "Solo", groupID: "G-7", lastMessageDate: 50, lastMessageRowID: 7, lastReadMessageTimestamp: 50, participants: singlePerson),
        GroupThreadRow(rowID: 80, guid: "any;+;chatH", displayName: "Solo", groupID: "G-8", lastMessageDate: 60, lastMessageRowID: 8, lastReadMessageTimestamp: 60, participants: singlePerson),
    ]

    let topology = GroupThreadTopology.build(from: rows)
    #expect(topology.clusters.count == 2)

    let named = try #require(topology.clusterByGUID["any;+;chatB"])
    #expect(named.canonicalRowID == 10)
    #expect(named.canonicalGUID == "any;+;chatA")
    #expect(named.activeRowID == 20)
    #expect(named.activeGUID == "any;+;chatB")
    #expect(named.memberRowIDs == [20, 10])
    #expect(named.maxLastReadMessageTimestamp == 180)
    #expect(topology.absorbedToCanonicalGUID["any;+;chatB"] == "any;+;chatA")

    let unnamed = try #require(topology.clusterByGUID["any;+;chatE"])
    #expect(unnamed.canonicalGUID == "any;+;chatE")
    #expect(unnamed.activeGUID == "any;+;chatF")
    #expect(unnamed.maxLastReadMessageTimestamp == 150)

    #expect(topology.clusterByGUID["any;+;chatC"] == nil)
    #expect(topology.clusterByGUID["any;+;chatD"] == nil)
    #expect(topology.clusterByGUID["any;+;chatG"] == nil)
    #expect(topology.clusterByGUID["any;+;chatH"] == nil)
    #expect(topology.nonActiveMemberRowIDs == [10, 50])
}

@Test
func groupTopologyKeepsCanonicalIDStableWhenNewSiblingSpawns() {
    let people: Set<String> = ["+15550000001", "+15550000002"]
    let before = GroupThreadTopology.build(from: [
        GroupThreadRow(rowID: 10, guid: "any;+;chat10", displayName: "Crew", groupID: "G1", lastMessageDate: 500, lastMessageRowID: 10, lastReadMessageTimestamp: 500, participants: people),
        GroupThreadRow(rowID: 20, guid: "any;+;chat20", displayName: "Crew", groupID: "G2", lastMessageDate: 400, lastMessageRowID: 8, lastReadMessageTimestamp: 400, participants: people),
    ])
    let after = GroupThreadTopology.build(from: [
        GroupThreadRow(rowID: 10, guid: "any;+;chat10", displayName: "Crew", groupID: "G1", lastMessageDate: 500, lastMessageRowID: 10, lastReadMessageTimestamp: 500, participants: people),
        GroupThreadRow(rowID: 20, guid: "any;+;chat20", displayName: "Crew", groupID: "G2", lastMessageDate: 400, lastMessageRowID: 8, lastReadMessageTimestamp: 400, participants: people),
        GroupThreadRow(rowID: 99, guid: "any;+;chat99", displayName: "Crew", groupID: "G3", lastMessageDate: 900, lastMessageRowID: 20, lastReadMessageTimestamp: 900, participants: people),
    ])

    #expect(before.canonicalGUID(for: "any;+;chat20") == "any;+;chat10")
    #expect(after.canonicalGUID(for: "any;+;chat99") == "any;+;chat10")
    #expect(after.activeGUID(for: "any;+;chat10") == "any;+;chat99")
}

// MARK: - End-to-end database & PlatformAPI tests across macOS 11, 15, and 27 schemas

private func populateSplitGroupFixture(_ fixture: SplitGroupFixture) throws {
    // Same person across iMessage and SMS handle rows shares person_centric_id.
    try fixture.insertHandle(rowID: 1, id: "+15550000001", service: "iMessage", personCentricID: "person-1")
    try fixture.insertHandle(rowID: 2, id: "+15550000002", service: "iMessage", personCentricID: "person-2")
    try fixture.insertHandle(rowID: 3, id: "+15550000001", service: "SMS", personCentricID: "person-1")
    try fixture.insertHandle(rowID: 4, id: "+15550000003", service: "iMessage", personCentricID: "person-3")

    // Split group: row 1 (canonical, older, stale SMS service_name) + row 2 (active, newer).
    try fixture.insertChat(rowID: 1, guid: "any;+;chat-old", style: groupStyle, displayName: "Book Club", serviceName: "SMS", groupID: "GID-OLD", lastReadTimestamp: 500)
    try fixture.insertChat(rowID: 2, guid: "any;+;chat-new", style: groupStyle, displayName: "Book Club", serviceName: "iMessage", groupID: "GID-NEW", lastReadTimestamp: 200)
    // Empty sibling with same name & handles: must NOT merge.
    try fixture.insertChat(rowID: 3, guid: "any;+;chat-empty", style: groupStyle, displayName: "Book Club", serviceName: "iMessage", groupID: "GID-EMPTY", lastReadTimestamp: 0)
    // Separate unsplit DM between sibling dates to test cursor boundaries.
    try fixture.insertChat(rowID: 4, guid: "any;-;+15550000003", style: directStyle, displayName: nil, serviceName: "iMessage", groupID: nil, lastReadTimestamp: 350)

    try fixture.joinHandle(chatRowID: 1, handleRowID: 3)
    try fixture.joinHandle(chatRowID: 1, handleRowID: 2)
    try fixture.joinHandle(chatRowID: 2, handleRowID: 1)
    try fixture.joinHandle(chatRowID: 2, handleRowID: 2)
    try fixture.joinHandle(chatRowID: 3, handleRowID: 1)
    try fixture.joinHandle(chatRowID: 3, handleRowID: 2)
    try fixture.joinHandle(chatRowID: 4, handleRowID: 4)

    // Interleaved messages across siblings:
    // t=100 (row 1, unread, old), t=200 (row 2, read), t=300 (row 1, read, shared with row 2),
    // t=320 (row 1, reaction to msg 200 in row 2), t=350 (DM row 4), t=400 (row 2, unread, active).
    try fixture.insertMessage(rowID: 10, chatRowID: 1, guid: "m-10", text: "alpha first", date: 100, isFromMe: 0, isRead: 0, handleRowID: 3)
    try fixture.insertMessage(rowID: 20, chatRowID: 2, guid: "m-20", text: "beta second", date: 200, isFromMe: 0, isRead: 1, handleRowID: 1, dateRead: 210)
    try fixture.insertMessage(rowID: 30, chatRowID: 1, guid: "m-30", text: "gamma shared", date: 300, isFromMe: 0, isRead: 1, handleRowID: 2, dateRead: 310, dateEdited: 480)
    try fixture.joinMessage(messageRowID: 30, chatRowID: 2, date: 300)
    // Cross-sibling reaction: stored in chat 1 targeting m-20 (which lives in chat 2).
    try fixture.insertMessage(
        rowID: 32,
        chatRowID: 1,
        guid: "m-32",
        text: "Loved beta second",
        date: 320,
        isFromMe: 0,
        isRead: 1,
        handleRowID: 2,
        associatedMessageGUID: "p:0/m-20",
        associatedMessageType: heartReactionType
    )
    try fixture.insertMessage(rowID: 35, chatRowID: 4, guid: "m-35", text: "dm middle", date: 350, isFromMe: 0, isRead: 1, handleRowID: 4, dateRead: 360)
    try fixture.insertMessage(rowID: 40, chatRowID: 2, guid: "m-40", text: "delta newest", date: 400, isFromMe: 0, isRead: 0, handleRowID: 1)
}

@Test(arguments: SyntheticChatDatabase.schemas)
func splitGroupUnifiesThreadsMessagesReactionsAndSearch(schema: String) throws {
    let fixture = try SplitGroupFixture(schema: schema)
    defer { fixture.cleanup() }
    try populateSplitGroupFixture(fixture)

    let db = fixture.imDatabase

    // 1. Thread list merges rows 1 and 2 into one logical thread: active row 2 (t=400) mapped to canonical GUID (row 1).
    let page1 = try db.mappedThreadRows(cursor: nil, direction: nil, limit: 2)
    #expect(page1.count == 2)
    #expect(page1[0].rowID == 2)
    #expect(page1[0].threadGUID == "any;+;chat-old")
    #expect(page1[0].msgDate == 400)
    #expect(page1[0].lastReadMessageTimestamp == 500)
    #expect(page1[0].groupID == "GID-NEW")
    #expect(page1[1].threadGUID == "any;-;+15550000003")

    // Cursor falling between the two sibling dates (375) must NOT re-emit the merged group (row 1 is at 320).
    let afterBetween = try db.mappedThreadRows(cursor: "375", direction: .before, limit: 5)
    #expect(afterBetween.map(\.threadGUID) == ["any;-;+15550000003"])

    // 2. Message paging merges siblings chronologically, deduplicates shared join (m-30), and canonicalizes threadID.
    let latestPage = try db.mappedMessageRows(in: "any;+;chat-old", cursor: nil, direction: nil, limit: 10)
    #expect(latestPage.map(\.guid) == ["m-40", "m-32", "m-30", "m-20", "m-10"])
    #expect(latestPage.allSatisfy { $0.threadID == "any;+;chat-old" })

    let beforeCursor = try db.mappedMessageRows(in: "any;+;chat-old", cursor: "350", direction: .before, limit: 2)
    #expect(beforeCursor.map(\.guid) == ["m-32", "m-30"])

    let afterCursor = try db.mappedMessageRows(in: "any;+;chat-old", cursor: "350", direction: .after, limit: 10)
    if fixture.hasDateEdited {
        // Includes m-30 (edited at 480 > 350) plus newer m-40, deduplicated.
        #expect(afterCursor.map(\.guid) == ["m-30", "m-40"])
    } else {
        #expect(afterCursor.map(\.guid) == ["m-40"])
    }

    // 3. Single-message lookup across siblings and latest visible message skipping a newer reaction.
    let crossLookup = try db.mappedMessageRow(guid: "m-40", inChat: "any;+;chat-old")
    #expect(crossLookup?.guid == "m-40")
    #expect(crossLookup?.threadID == "any;+;chat-old")

    // 4. Cross-sibling reaction lookup finds m-32 (chat 1) for target m-20 (chat 2).
    let reactions = try db.mappedReactionRows(messageGUIDs: ["m-20"], chatGUID: "any;+;chat-old")
    #expect(reactions.map(\.rowID) == [32])

    // 5. Search across both siblings with deduplication of shared m-30.
    let searchAll = try db.searchMessageRowIDs(query: "a", chatGUID: "any;+;chat-old", limit: 10)
    #expect(searchAll.rowIDs == [40, 32, 30, 20, 10])
    let searchPage1 = try db.searchMessageRowIDs(query: "a", chatGUID: "any;+;chat-old", limit: 2)
    #expect(searchPage1.rowIDs == [40, 32])
    #expect(searchPage1.hasMore == true)
    let searchPage2 = try db.searchMessageRowIDs(
        query: "a",
        chatGUID: "any;+;chat-old",
        cursor: searchPage1.oldestCursor,
        direction: .before,
        limit: 2
    )
    #expect(searchPage2.rowIDs == [30, 20])

    // 6. Latest visible message skips a newer reaction in the other sibling.
    try fixture.insertMessage(
        rowID: 45,
        chatRowID: 1,
        guid: "m-45",
        text: "Liked delta newest",
        date: 450,
        isFromMe: 0,
        isRead: 1,
        handleRowID: 2,
        associatedMessageGUID: "p:0/m-40",
        associatedMessageType: heartReactionType
    )
    let latestVisible = try db.mappedLatestVisibleMessageRow(in: "any;+;chat-old", offset: 0)
    #expect(latestVisible?.guid == "m-40")
    #expect(latestVisible?.threadID == "any;+;chat-old")
}

@Test(arguments: SyntheticChatDatabase.schemas)
func splitGroupUnifiesUnreadsUpdatesPlatformAPIAndDeletion(schema: String) throws {
    let fixture = try SplitGroupFixture(schema: schema)
    defer { fixture.cleanup() }
    try populateSplitGroupFixture(fixture)

    let db = fixture.imDatabase
    let page1 = try db.mappedThreadRows(cursor: nil, direction: nil, limit: 1)

    // 1. Unreads: m-10 (t=100) is older than read m-30 (t=300), so only m-40 (t=400) counts as unread.
    #expect(try db.isThreadRead(chatGUID: "any;+;chat-old") == false)
    let unreadCounts = try db.mappedUnreadCounts(chatRowIDs: [page1[0].rowID])
    #expect(unreadCounts[page1[0].rowID] == 1)
    let states = try db.chatStates()
    #expect(states["any;+;chat-old"]?.isUnread == true)
    #expect(states["any;+;chat-new"] == nil)

    // 2. Marking m-40 read makes the whole cluster read even though old m-10 in chat 1 still has is_read = 0.
    try fixture.writer.execute(sqlWithoutEscaping: "UPDATE message SET is_read = 1, date_read = 500 WHERE ROWID = 40")
    #expect(try db.isThreadRead(chatGUID: "any;+;chat-old") == true)
    #expect(try db.mappedUnreadCounts(chatRowIDs: [page1[0].rowID])[page1[0].rowID] == nil)
    let readStates = try db.chatStates()
    #expect(readStates["any;+;chat-old"]?.isUnread == false)

    // 3. Incremental updates canonicalize threadID for messages landing on non-canonical sibling.
    let cursorBefore = try db.messageUpdateCursorSnapshot()
    try fixture.insertMessage(rowID: 50, chatRowID: 2, guid: "m-50", text: "epsilon live", date: 600, isFromMe: 0, isRead: 0, handleRowID: 1)
    let updates = try db.messages(since: cursorBefore)
    #expect(updates.updatedMessages.count == 1)
    #expect(updates.updatedMessages[0].chatGUID == "any;+;chat-old")
    #expect(try db.activeChatGUID(for: "any;+;chat-old") == "any;+;chat-new")

    // 4. PlatformAPI integration: canonical thread returned, absorbed alias hidden in getThread but usable in getMessages.
    let currentUser = PlatformSDK.CurrentUser(id: "+15559999999", phoneNumber: "+15559999999")
    let apiThreads = try PlatformAPI.getThreads(db: db, folderName: "normal", pagination: nil, currentUser: currentUser, accountID: "acct")
    let canonicalHashedID = Hasher.thread.tokenizeRemembering(pii: "any;+;chat-old")
    let absorbedHashedID = Hasher.thread.tokenizeRemembering(pii: "any;+;chat-new")
    #expect(apiThreads.items.contains { $0.id == canonicalHashedID })
    #expect(!apiThreads.items.contains { $0.id == absorbedHashedID })
    let mappedGroup = try #require(apiThreads.items.first { $0.id == canonicalHashedID })
    #expect(mappedGroup.extra == nil) // Latest message is iMessage despite row 1's stale SMS service_name.
    #expect(try PlatformAPI.getThread(db: db, threadID: canonicalHashedID, currentUser: currentUser, accountID: "acct")?.id == canonicalHashedID)
    #expect(try PlatformAPI.getThread(db: db, threadID: absorbedHashedID, currentUser: currentUser, accountID: "acct") == nil)
    let viaAlias = try PlatformAPI.getMessages(db: db, threadID: absorbedHashedID, pagination: nil, currentUserID: currentUser.id, accountID: "acct")
    #expect(viaAlias.items.contains { $0.id == "m-50" })
    #expect(viaAlias.items.contains { $0.id == "m-10" })

    // 5. Deleting one sibling keeps the cluster alive in chatStates; deleting both removes it.
    try fixture.deleteChat(rowID: 2)
    #expect(try db.chatStates()["any;+;chat-old"] != nil)
    try fixture.deleteChat(rowID: 1)
    #expect(try db.chatStates()["any;+;chat-old"] == nil)
}

@Test
func splitGroupCacheInvalidatesOnRenameAndSupportsTranscriptVerification() throws {
    let fixture = try SplitGroupFixture(schema: ChatDatabaseSchema.newest)
    defer { fixture.cleanup() }

    try fixture.insertHandle(rowID: 1, id: "+15550000010")
    try fixture.insertHandle(rowID: 2, id: "+15550000020")
    try fixture.insertChat(rowID: 1, guid: "any;+;g1", style: groupStyle, displayName: "Trips", groupID: "G1")
    try fixture.insertChat(rowID: 2, guid: "any;+;g2", style: groupStyle, displayName: "Trips", groupID: "G2")
    for chatRowID in [1, 2] {
        try fixture.joinHandle(chatRowID: chatRowID, handleRowID: 1)
        try fixture.joinHandle(chatRowID: chatRowID, handleRowID: 2)
    }
    try fixture.insertMessage(rowID: 1, chatRowID: 1, guid: "t-1", text: "first", date: 100, handleRowID: 1)
    try fixture.insertMessage(rowID: 2, chatRowID: 2, guid: "t-2", text: "second", date: 200, handleRowID: 2)
    try fixture.insertMessage(rowID: 3, chatRowID: 1, guid: "t-3", text: "third", date: 300, handleRowID: 1)

    let db = fixture.imDatabase
    let siblings = try db.siblingChatGUIDs(for: GUID("any;+;g1"))
    #expect(Set(siblings.map(\.guts)) == Set(["any;+;g1", "any;+;g2"]))

    let (anchor, _) = try #require(try db.message(with: GUID("t-2"), withAttachments: false))
    let before = try db.renderedMessages(in: siblings, relativeTo: anchor, direction: .newestFirst, limit: 5)
    let after = try db.renderedMessages(in: siblings, relativeTo: anchor, direction: .oldestFirst, limit: 5)
    #expect(before.map(\.guid.guts) == ["t-1"])
    #expect(after.map(\.guid.guts) == ["t-3"])

    // External rename on writer connection must invalidate the PRAGMA data_version cache.
    try fixture.writer.execute(sqlWithoutEscaping: "UPDATE chat SET display_name = 'Old Trips' WHERE ROWID = 2")
    let afterRename = try db.siblingChatGUIDs(for: GUID("any;+;g1"))
    #expect(afterRename.map(\.guts) == ["any;+;g1"])
}

@Test
func splitGroupQueriesStayWithinStepBudget() throws {
    let fixture = try SplitGroupFixture(schema: ChatDatabaseSchema.newest)
    defer { fixture.cleanup() }

    try fixture.insertHandle(rowID: 1, id: "+15551110001")
    try fixture.insertHandle(rowID: 2, id: "+15551110002")
    try fixture.insertChat(rowID: 1, guid: "any;+;big-1", style: groupStyle, displayName: "Active Group", groupID: "BIG-1")
    try fixture.insertChat(rowID: 2, guid: "any;+;big-2", style: groupStyle, displayName: "Active Group", groupID: "BIG-2")
    for chatRowID in [1, 2] {
        try fixture.joinHandle(chatRowID: chatRowID, handleRowID: 1)
        try fixture.joinHandle(chatRowID: chatRowID, handleRowID: 2)
    }

    try fixture.writer.execute(sqlWithoutEscaping: "BEGIN")
    for index in 1 ... 2000 {
        let chatRowID = index.isMultiple(of: 2) ? 2 : 1
        let text = index.isMultiple(of: 200) ? "special needle \(index)" : "regular message \(index)"
        let isRead = index > 1990 ? 0 : 1
        try fixture.insertMessage(
            rowID: index,
            chatRowID: chatRowID,
            guid: "big-m-\(index)",
            text: text,
            date: 1_000_000 + index * 1000,
            isFromMe: 0,
            isRead: isRead,
            handleRowID: 1
        )
    }
    try fixture.writer.execute(sqlWithoutEscaping: "COMMIT")

    let db = fixture.imDatabase
    // Warm topology and statements once, then verify step budgets.
    _ = try db.groupThreadTopology()
    _ = try db.mappedMessageRows(in: "any;+;big-1", cursor: nil, direction: nil, limit: 20)
    _ = try db.mappedUnreadCounts(chatRowIDs: [2])
    _ = try db.isThreadRead(chatGUID: "any;+;big-1")
    _ = try db.searchMessages(query: "needle", chatGUID: "any;+;big-1", limit: 20)

    let msgSteps = try db.countingSteps {
        let page = try db.mappedMessageRows(in: "any;+;big-1", cursor: nil, direction: nil, limit: 20)
        #expect(page.count == 20)
    }
    let unreadSteps = try db.countingSteps {
        let counts = try db.mappedUnreadCounts(chatRowIDs: [2])
        #expect(counts[2] == 10)
    }
    let readSteps = try db.countingSteps {
        let isRead = try db.isThreadRead(chatGUID: "any;+;big-1")
        #expect(isRead == false)
    }
    let searchSteps = try db.countingSteps {
        let hits = try db.searchMessages(query: "needle", chatGUID: "any;+;big-1", limit: 20)
        #expect(hits.count == 10)
    }
    let commonSearchSteps = try db.countingSteps {
        let hits = try db.searchMessages(query: "regular", chatGUID: "any;+;big-1", limit: 20)
        #expect(hits.count == 20)
    }

    #expect(msgSteps <= 15_000)
    #expect(unreadSteps <= 10_000)
    #expect(readSteps <= 2000)
    #expect(searchSteps <= 100_000)
    #expect(commonSearchSteps <= 5000)
}

// MARK: - Review regression tests (audience safety, offsets, global dedup, reactions, live merge)

@Test
func groupRouteTrackerBlocksWritesWhenActiveSiblingSplitsOrChangesAudience() throws {
    let fixture = try SplitGroupFixture(schema: ChatDatabaseSchema.newest)
    defer { fixture.cleanup() }

    try fixture.insertHandle(rowID: 1, id: "+15550000101", personCentricID: "p-1")
    try fixture.insertHandle(rowID: 2, id: "+15550000102", personCentricID: "p-2")
    try fixture.insertHandle(rowID: 3, id: "+15550000103", personCentricID: "p-3")
    try fixture.insertHandle(rowID: 4, id: "+15550000104", personCentricID: "p-4")

    try fixture.insertChat(rowID: 1, guid: "any;+;g1", style: groupStyle, displayName: "Squad", groupID: "G1")
    try fixture.insertChat(rowID: 2, guid: "any;+;g2", style: groupStyle, displayName: "Squad", groupID: "G2")
    for chatID in [1, 2] {
        for handleID in [1, 2, 3] {
            try fixture.joinHandle(chatRowID: chatID, handleRowID: handleID)
        }
    }
    try fixture.insertMessage(rowID: 1, chatRowID: 1, guid: "m1", text: "old", date: 100, handleRowID: 1)
    try fixture.insertMessage(rowID: 2, chatRowID: 2, guid: "m2", text: "active", date: 200, handleRowID: 2)

    let db = fixture.imDatabase
    var tracker = GroupRouteTracker()
    tracker.seedIfAbsent(topology: try db.groupThreadTopology())

    let initial = try tracker.resolveWriteTarget(
        rawGUID: "any;+;g1",
        topology: try db.groupThreadTopology(),
        expectedAudience: nil,
        loadAudience: { try db.groupAudience(forChatGUID: $0) }
    )
    #expect(initial.canonical == "any;+;g1")
    #expect(initial.active == "any;+;g2")

    // Case 1: Participant 3 is removed from active sibling g2.
    try fixture.writer.execute(sqlWithoutEscaping: "DELETE FROM chat_handle_join WHERE chat_id = 2 AND handle_id = 3")
    #expect(throws: GroupAudienceChangedError.self) {
        _ = try tracker.resolveWriteTarget(
            rawGUID: "any;+;g1",
            topology: try db.groupThreadTopology(),
            expectedAudience: nil,
            loadAudience: { try db.groupAudience(forChatGUID: $0) }
        )
    }
    // Queued send with pre-lock expectedAudience also fails cleanly.
    #expect(throws: GroupAudienceChangedError.self) {
        _ = try tracker.resolveWriteTarget(
            rawGUID: "any;+;g2",
            topology: try db.groupThreadTopology(),
            expectedAudience: initial.audience,
            loadAudience: { try db.groupAudience(forChatGUID: $0) }
        )
    }

    // Restore member 3, then test Case 2: Participant 4 added to g2.
    try fixture.joinHandle(chatRowID: 2, handleRowID: 3)
    try fixture.joinHandle(chatRowID: 2, handleRowID: 4)
    #expect(throws: GroupAudienceChangedError.self) {
        _ = try tracker.resolveWriteTarget(
            rawGUID: "any;+;g1",
            topology: try db.groupThreadTopology(),
            expectedAudience: nil,
            loadAudience: { try db.groupAudience(forChatGUID: $0) }
        )
    }

    // Restore membership, then test Case 3: Active sibling g2 is renamed.
    try fixture.writer.execute(sqlWithoutEscaping: "DELETE FROM chat_handle_join WHERE chat_id = 2 AND handle_id = 4")
    try fixture.writer.execute(sqlWithoutEscaping: "UPDATE chat SET display_name = 'New Squad' WHERE ROWID = 2")
    #expect(throws: GroupAudienceChangedError.self) {
        _ = try tracker.resolveWriteTarget(
            rawGUID: "any;+;g1",
            topology: try db.groupThreadTopology(),
            expectedAudience: nil,
            loadAudience: { try db.groupAudience(forChatGUID: $0) }
        )
    }

    // Case 4: Canonical sibling g1 itself gains a new participant (handle 5) while g2 stays unchanged.
    // (Deleting handle 4 from chat_handle_join above triggered macOS's orphan-handle cleanup.)
    try fixture.writer.execute(sqlWithoutEscaping: "UPDATE chat SET display_name = 'Squad' WHERE ROWID = 2")
    try fixture.insertHandle(rowID: 5, id: "+15550000105", personCentricID: "p-5")
    try fixture.joinHandle(chatRowID: 1, handleRowID: 5)
    #expect(throws: GroupAudienceChangedError.self) {
        _ = try tracker.resolveWriteTarget(
            rawGUID: "any;+;g1",
            topology: try db.groupThreadTopology(),
            expectedAudience: nil,
            loadAudience: { try db.groupAudience(forChatGUID: $0) }
        )
    }

    // Refreshing threads via acknowledge() clears the split guard so writes succeed once UI updates.
    tracker.acknowledge(canonicalGUIDs: ["any;+;g1"], topology: try db.groupThreadTopology())
    let afterRefresh = try tracker.resolveWriteTarget(
        rawGUID: "any;+;g1",
        topology: try db.groupThreadTopology(),
        expectedAudience: nil,
        loadAudience: { try db.groupAudience(forChatGUID: $0) }
    )
    #expect(afterRefresh.active == "any;+;g1")

    // Case 5: Three-sibling cluster (g1, g2, g3 with g3 active); g3 gains a new participant (handle 6).
    // seedIfAbsent() must NOT overwrite the tracked route with g2; only acknowledge() clears it.
    try fixture.writer.execute(sqlWithoutEscaping: "DELETE FROM chat_handle_join WHERE chat_id = 1 AND handle_id = 5")
    try fixture.insertChat(rowID: 3, guid: "any;+;g3", style: groupStyle, displayName: "Squad", groupID: "G3")
    for handleID in [1, 2, 3] {
        try fixture.joinHandle(chatRowID: 3, handleRowID: handleID)
    }
    try fixture.insertMessage(rowID: 3, chatRowID: 3, guid: "m3", text: "newest", date: 300, handleRowID: 1)
    tracker.acknowledge(canonicalGUIDs: ["any;+;g1"], topology: try db.groupThreadTopology())
    let threeWay = try tracker.resolveWriteTarget(
        rawGUID: "any;+;g1",
        topology: try db.groupThreadTopology(),
        expectedAudience: nil,
        loadAudience: { try db.groupAudience(forChatGUID: $0) }
    )
    #expect(threeWay.active == "any;+;g3")

    try fixture.insertHandle(rowID: 6, id: "+15550000106", personCentricID: "p-6")
    try fixture.joinHandle(chatRowID: 3, handleRowID: 6)
    // Repeated seedIfAbsent() does not bypass the split guard.
    tracker.seedIfAbsent(topology: try db.groupThreadTopology())
    #expect(throws: GroupAudienceChangedError.self) {
        _ = try tracker.resolveWriteTarget(
            rawGUID: "any;+;g1",
            topology: try db.groupThreadTopology(),
            expectedAudience: nil,
            loadAudience: { try db.groupAudience(forChatGUID: $0) }
        )
    }
    // After thread list refresh acknowledges g1, routing cleanly moves to g2.
    tracker.acknowledge(canonicalGUIDs: ["any;+;g1"], topology: try db.groupThreadTopology())
    let afterThreeWayRefresh = try tracker.resolveWriteTarget(
        rawGUID: "any;+;g1",
        topology: try db.groupThreadTopology(),
        expectedAudience: nil,
        loadAudience: { try db.groupAudience(forChatGUID: $0) }
    )
    #expect(afterThreeWayRefresh.active == "any;+;g2")
}

@Test
func splitGroupDeduplicatesGlobalLatestVisibleAndNormalizesCrossSiblingReactions() throws {
    let fixture = try SplitGroupFixture(schema: ChatDatabaseSchema.newest)
    defer { fixture.cleanup() }

    // Same person (person-1) has phone handle in sibling 1 and email handle in sibling 2 (active).
    try fixture.insertHandle(rowID: 1, id: "+15550000201", service: "SMS", personCentricID: "person-1")
    try fixture.insertHandle(rowID: 2, id: "alice@example.com", service: "iMessage", personCentricID: "person-1")
    try fixture.insertHandle(rowID: 3, id: "+15550000202", service: "iMessage", personCentricID: "person-2")
    try fixture.insertHandle(rowID: 4, id: "+15550000203", service: "iMessage", personCentricID: "person-3")

    try fixture.insertChat(rowID: 1, guid: "any;+;grp-1", style: groupStyle, displayName: "Design", groupID: "D1")
    try fixture.insertChat(rowID: 2, guid: "any;+;grp-2", style: groupStyle, displayName: "Design", groupID: "D2")
    try fixture.insertChat(rowID: 3, guid: "any;-;+15550000203", style: directStyle, displayName: nil, groupID: nil)
    try fixture.joinHandle(chatRowID: 1, handleRowID: 1)
    try fixture.joinHandle(chatRowID: 1, handleRowID: 3)
    try fixture.joinHandle(chatRowID: 2, handleRowID: 2)
    try fixture.joinHandle(chatRowID: 2, handleRowID: 3)
    try fixture.joinHandle(chatRowID: 3, handleRowID: 4)

    // Preceding DM at t=100, then shared group message at t=200 joined to BOTH siblings.
    try fixture.insertMessage(rowID: 1, chatRowID: 3, guid: "dm-1", text: "dm message", date: 100, handleRowID: 4)
    try fixture.insertMessage(rowID: 2, chatRowID: 1, guid: "grp-shared", text: "shared hello", date: 200, handleRowID: 1)
    try fixture.joinMessage(messageRowID: 2, chatRowID: 2, date: 200)
    // Add heart in sibling 1 (handle 1 = phone), remove heart in sibling 2 (handle 2 = email).
    try fixture.insertMessage(
        rowID: 3,
        chatRowID: 1,
        guid: "react-add",
        text: "Loved shared hello",
        date: 210,
        handleRowID: 1,
        associatedMessageGUID: "p:0/grp-shared",
        associatedMessageType: heartReactionType
    )
    try fixture.insertMessage(
        rowID: 4,
        chatRowID: 2,
        guid: "react-remove",
        text: "Removed a heart",
        date: 220,
        handleRowID: 2,
        associatedMessageGUID: "p:0/grp-shared",
        associatedMessageType: 3000
    )

    let db = fixture.imDatabase

    // Global latest-N must deduplicate shared message row 2 instead of returning [2, 2, 1].
    let latest0 = try db.mappedLatestVisibleMessageRow(in: nil, offset: 0)
    let latest1 = try db.mappedLatestVisibleMessageRow(in: nil, offset: 1)
    #expect(latest0?.rowID == 2)
    #expect(latest0?.threadID == "any;+;grp-1")
    #expect(latest0?.participantID == "alice@example.com")
    #expect(latest1?.rowID == 1)
    #expect(latest1?.threadID == "any;-;+15550000203")

    // Reaction add/remove from equivalent person_centric_id handles must cancel out cleanly.
    let currentUser = PlatformSDK.CurrentUser(id: "+15559999999", phoneNumber: "+15559999999")
    let canonicalHashedID = Hasher.thread.tokenizeRemembering(pii: "any;+;grp-1")
    let messages = try PlatformAPI.getMessages(db: db, threadID: canonicalHashedID, pagination: nil, currentUserID: currentUser.id, accountID: "acct")
    let sharedMsg = try #require(messages.items.first { $0.id == "grp-shared" })
    #expect(sharedMsg.reactions == nil)
}

@Test
func splitGroupClosestSelectableAndEventWatcherLiveMerge() throws {
    let fixture = try SplitGroupFixture(schema: ChatDatabaseSchema.newest)
    defer { fixture.cleanup() }

    try fixture.insertHandle(rowID: 1, id: "+15550000301", personCentricID: "p1")
    try fixture.insertHandle(rowID: 2, id: "+15550000302", personCentricID: "p2")
    try fixture.insertChat(rowID: 1, guid: "any;+;m-a", style: groupStyle, displayName: "Alpha", groupID: "MA")
    try fixture.insertChat(rowID: 2, guid: "any;+;m-b", style: groupStyle, displayName: "Beta", groupID: "MB")
    for chatID in [1, 2] {
        try fixture.joinHandle(chatRowID: chatID, handleRowID: 1)
        try fixture.joinHandle(chatRowID: chatID, handleRowID: 2)
    }

    func archivedPart(_ text: String) -> Data {
        NSArchiver.archivedData(withRootObject: NSAttributedString(
            string: text,
            attributes: [.imPart: NSNumber(value: 0)]
        ))
    }

    // Start with two distinct names so EventWatcher tracks both separately.
    try fixture.insertMessage(rowID: 1, chatRowID: 1, guid: "msg-a1", text: "first text", attributedBody: archivedPart("first text"), date: 100, handleRowID: 1)
    try fixture.insertMessage(rowID: 2, chatRowID: 2, guid: "msg-b2", text: "middle text", attributedBody: archivedPart("middle text"), date: 200, handleRowID: 2)
    try fixture.insertMessage(rowID: 3, chatRowID: 1, guid: "msg-a3", text: "😀", attributedBody: archivedPart("😀"), date: 300, handleRowID: 1)

    let db = fixture.imDatabase
    let watcher = try EventWatcher(
        serverEventSender: { _ in },
        initialUpdatesCursor: try db.messageUpdateCursorSnapshot(),
        currentUserID: "+15559999999",
        accountID: "acct",
        db: db
    )
    watcher.chatStates = try db.chatStates().mapValues(TimestampedChatState.init)
    watcher.lastGroupClustersByCanonical = EventWatcher.groupClusterMembersByCanonical(from: try db.groupThreadTopology())

    // Rename chat 2 to match chat 1 → live merge!
    try fixture.writer.execute(sqlWithoutEscaping: "UPDATE chat SET display_name = 'Alpha' WHERE ROWID = 2")
    let mergeEvents = try watcher.diffChatStates()
    let canonicalHashed = Hasher.thread.tokenizeRemembering(pii: "any;+;m-a")
    let absorbedHashed = Hasher.thread.tokenizeRemembering(pii: "any;+;m-b")
    let refreshedCanonical = mergeEvents.contains { event in
        if case let .refreshMessagesInThread(id) = event { return id == canonicalHashed }
        return false
    }
    let deletedAbsorbed = mergeEvents.contains { event in
        if case let .deleteThreads(ids) = event { return ids.contains(absorbedHashed) }
        return false
    }
    #expect(refreshedCanonical)
    #expect(deletedAbsorbed)

    // Now verify closest-selectable across merged siblings: target is emoji-only msg-a3 (chat 1);
    // interleaved msg-b2 (chat 2) is closer than msg-a1 (chat 1), so closest selectable must be msg-b2 at offset -1.
    let siblings = try db.siblingChatGUIDs(for: GUID("any;+;m-a"))
    let (targetMsg, _) = try #require(try db.message(with: GUID("msg-a3"), withAttachments: false))
    let targetPart = try #require(targetMsg.parts.first)
    let closest = try #require(try db.findClosestSelectablePart(from: targetPart, parentMessage: targetMsg, in: siblings))
    #expect(closest.closestSelectable.parentMessageGUID.description == "msg-b2")
    #expect(closest.offsetFromTarget == -1)
}
