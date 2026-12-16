import Foundation
import IMDatabase
@testable import IMessage
import IMessageCore
import PlatformSDK
import Testing

@Test func reactionStateSyncEventsPreserveChangeOrder() throws {
    let threadID = "any;-;fixture-contact-a@example.invalid"
    let firstActionGUID = "00000000-0000-4000-8000-000000000038"
    let secondActionGUID = "00000000-0000-4000-8000-000000000039"
    let thirdActionGUID = "00000000-0000-4000-8000-000000000040"
    let rows = try [
        2: reactionActionRow(rowID: 2, guid: firstActionGUID, threadID: threadID, reactionType: 2001, replyToGUID: nil),
        3: reactionActionRow(rowID: 3, guid: secondActionGUID, threadID: threadID, reactionType: 3001, replyToGUID: firstActionGUID),
        4: reactionActionRow(rowID: 4, guid: thirdActionGUID, threadID: threadID, reactionType: 2001, replyToGUID: secondActionGUID),
    ]

    let events = try EventWatcher.messageUpdateEvents(
        changes: [
            UpdatedMessageChange(rowID: 2, chatGUID: threadID, isNew: true, wasRead: false, wasEdited: false),
            UpdatedMessageChange(rowID: 3, chatGUID: threadID, isNew: true, wasRead: false, wasEdited: false),
            UpdatedMessageChange(rowID: 4, chatGUID: threadID, isNew: true, wasRead: false, wasEdited: false),
        ],
        messageRowsByRowID: rows,
        attachmentRows: [],
        reactionRows: [],
        currentUserID: "fixture-self@example.invalid",
        accountID: "default"
    )

    let reactionEvents = events
        .map { $0.jsonObject() }
        .filter { $0["objectName"] as? String == "message_reaction" }
    let reactionMutationTypes = reactionEvents.map { $0["mutationType"] as? String }
    let participantID = Hasher.participant.tokenizeRemembering(pii: "fixture-self@example.invalid")
    let reactionID = "\(participantID)like"
    let firstUpsertEntries = try #require(reactionEvents.first?["entries"] as? [JSONObject])
    let firstUpsert = try #require(firstUpsertEntries.first)
    let deleteEntries = try #require(reactionEvents.dropFirst().first?["entries"] as? [String])

    #expect(reactionMutationTypes == ["upsert", "delete", "upsert"])
    #expect(firstUpsert["id"] as? String == reactionID)
    #expect(firstUpsert["participantID"] as? String == participantID)
    #expect(deleteEntries == [reactionID])
}

@Test func existingReadChangesEmitMessageUpdate() throws {
    let threadID = "any;-;fixture-contact-a@example.invalid"
    let messageGUID = "00000000-0000-4000-8000-000000000041"
    let row = try normalMessageRow(rowID: 5, guid: messageGUID, threadID: threadID, dateRead: 1_000_000_000)

    let events = try EventWatcher.messageUpdateEvents(
        changes: [
            UpdatedMessageChange(rowID: row.rowID, chatGUID: threadID, isNew: false, wasRead: true, wasEdited: false),
        ],
        messageRowsByRowID: [row.rowID: row],
        attachmentRows: [],
        reactionRows: [],
        currentUserID: "fixture-self@example.invalid",
        accountID: "default"
    )

    let eventObject = try #require(events.first?.jsonObject())
    let entries = try #require(eventObject["entries"] as? [JSONObject])
    let patch = try #require(entries.first)

    #expect(events.count == 1)
    #expect(eventObject["objectName"] as? String == "message")
    #expect(eventObject["mutationType"] as? String == "update")
    #expect(patch["id"] as? String == messageGUID)
    #expect(patch["seen"] != nil)
    #expect(patch["behavior"] as? String == "keep_read")
}

@Test func newMessagesOnlyEmitUpsertEvenWhenRead() throws {
    let threadID = "any;-;fixture-contact-a@example.invalid"
    let row = try normalMessageRow(
        rowID: 6,
        guid: "00000000-0000-4000-8000-000000000042",
        threadID: threadID,
        dateRead: 1_000_000_000
    )

    let events = try EventWatcher.messageUpdateEvents(
        changes: [
            UpdatedMessageChange(rowID: row.rowID, chatGUID: threadID, isNew: true, wasRead: true, wasEdited: false),
        ],
        messageRowsByRowID: [row.rowID: row],
        attachmentRows: [],
        reactionRows: [],
        currentUserID: "fixture-self@example.invalid",
        accountID: "default"
    )

    let eventObject = try #require(events.first?.jsonObject())

    #expect(events.count == 1)
    #expect(eventObject["objectName"] as? String == "message")
    #expect(eventObject["mutationType"] as? String == "upsert")
}

@Test func missingChatJoinDefersNewMessageUntilLaterTick() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 10
    let messageGUID = "00000000-0000-4000-8000-000000000044"
    try fixture.insertMessage(rowID: rowID, guid: messageGUID, text: "hello from deferred row")
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID - 1)

    let firstTickEvents = try await watcher.collectMessageUpdateEvents()
    #expect(firstTickEvents.isEmpty)

    try fixture.insertChatJoin(messageRowID: rowID)

    let secondTickEvents = try await collectAndCommit(watcher)
    let eventObject = try firstMessageEventObject(in: secondTickEvents)
    let entry = try firstMessageEntry(in: eventObject)

    #expect(secondTickEvents.count == 1)
    #expect(eventObject["mutationType"] as? String == "upsert")
    #expect(entry["id"] as? String == messageGUID)
}

@Test func missingChatJoinDropsNewMessageAfterTimeout() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 40
    try fixture.insertMessage(rowID: rowID, text: "never joins a chat")
    // Cursor already past the row so the main query returns nothing; only the
    // seeded pending entry drives this tick.
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID)
    watcher.pendingUnresolvedNewMessageRowIDs[rowID] = Date().addingTimeInterval(-11)

    let events = try await watcher.collectMessageUpdateEvents()

    #expect(events.isEmpty)
    #expect(watcher.pendingUnresolvedNewMessageRowIDs[rowID] == nil)
    #expect(watcher.pendingWakeTask == nil)
}

@Test func pendingLinkPreviewExpiresAfterTimeout() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 50
    try insertOutgoingURLMessage(
        fixture: fixture,
        rowID: rowID,
        guid: "00000000-0000-4000-8000-000000000050",
        text: "https://fixture.example.invalid/link"
    )
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID)
    watcher.pendingMessageHydrationCandidates[rowID] = PendingMessageHydrationCandidate(
        firstSeen: Date().addingTimeInterval(-121),
        chatGUID: fixture.chatGUID,
        kind: .linkPreview
    )

    // Payload never landed; the candidate is past its budget and must be
    // dropped without emitting a spurious update.
    let events = try await watcher.collectMessageUpdateEvents()

    #expect(events.isEmpty)
    #expect(watcher.pendingMessageHydrationCandidates[rowID] == nil)
    #expect(watcher.pendingWakeTask == nil)
}

@Test func deferredNewMessageArmsWakeUntilResolved() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 60
    try fixture.insertMessage(rowID: rowID, guid: "00000000-0000-4000-8000-000000000060", text: "deferred")
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID - 1)

    let firstTickEvents = try await watcher.collectMessageUpdateEvents()
    #expect(firstTickEvents.isEmpty)
    // A wake is armed so the pending row still resolves if the DB goes quiet.
    #expect(watcher.pendingWakeTask != nil)

    try fixture.insertChatJoin(messageRowID: rowID)

    let secondTickEvents = try await collectAndCommit(watcher)
    #expect(secondTickEvents.count == 1)
    // Nothing left pending, so the wake is cleared.
    #expect(watcher.pendingWakeTask == nil)
}

@Test func outgoingURLPreviewPayloadUpdateEmitsMessageUpdateOnce() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 20
    let messageGUID = "00000000-0000-4000-8000-000000000045"
    try insertOutgoingURLMessage(
        fixture: fixture,
        rowID: rowID,
        guid: messageGUID,
        text: "https://fixture.example.invalid/link"
    )
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID - 1)

    let firstTickEvents = try await collectAndCommit(watcher)
    let firstEventObject = try firstMessageEventObject(in: firstTickEvents)
    let firstEntry = try firstMessageEntry(in: firstEventObject)

    #expect(firstEventObject["mutationType"] as? String == "upsert")
    #expect((firstEntry["links"] as? JSONArray)?.isEmpty != false)
    #expect((firstEntry["tweets"] as? JSONArray)?.isEmpty != false)
    #expect(firstEntry["iframeURL"] == nil)

    try fixture.updateMessagePayloadData(rowID: rowID, payloadData: try urlBalloonPayloadData())

    let secondTickEvents = try await collectAndCommit(watcher)
    let secondEventObject = try firstMessageEventObject(in: secondTickEvents)
    let patch = try firstMessageEntry(in: secondEventObject)
    let link = try firstLink(in: patch)

    #expect(secondTickEvents.count == 1)
    #expect(secondEventObject["mutationType"] as? String == "update")
    #expect(patch["id"] as? String == messageGUID)
    #expect(link["url"] as? String == "https://fixture.example.invalid/link")
    #expect(link["title"] as? String == "Fixture Link")

    let thirdTickEvents = try await collectAndCommit(watcher)
    #expect(thirdTickEvents.isEmpty)
}

@Test func loadingAttachmentEmitsFullUpdateWhenTransferFinishes() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 21
    let attachmentRowID = 210
    let messageGUID = "00000000-0000-4000-8000-000000000047"
    let attachmentURL = fixture.directory.appendingPathComponent("fixture-loading.jpg")
    try insertJoinedMessage(fixture: fixture, rowID: rowID, guid: messageGUID, text: "")
    try fixture.insertAttachment(
        rowID: attachmentRowID,
        messageRowID: rowID,
        guid: "00000000-0000-4000-8000-000000000210",
        filename: attachmentURL.path,
        totalBytes: 10,
        transferState: Attachment.IMFileTransferState.transferring.rawValue
    )
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID - 1)

    let firstTickEvents = try await collectAndCommit(watcher)
    let firstEventObject = try firstMessageEventObject(in: firstTickEvents)
    let firstEntry = try firstMessageEntry(in: firstEventObject)
    let loadingAttachment = try firstAttachment(in: firstEntry)

    #expect(firstEventObject["mutationType"] as? String == "upsert")
    #expect(loadingAttachment["loading"] as? Bool == true)
    #expect(watcher.pendingMessageHydrationCandidates[rowID] != nil)
    #expect(watcher.pendingWakeTask != nil)

    try Data(count: 10).write(to: attachmentURL)
    try fixture.updateAttachmentTransferState(
        rowID: attachmentRowID,
        transferState: Attachment.IMFileTransferState.finished.rawValue
    )

    let secondTickEvents = try await collectAndCommit(watcher)
    let secondEventObject = try firstMessageEventObject(in: secondTickEvents)
    let patch = try firstMessageEntry(in: secondEventObject)
    let loadedAttachment = try firstAttachment(in: patch)

    #expect(secondTickEvents.count == 1)
    #expect(secondEventObject["mutationType"] as? String == "update")
    #expect(patch["id"] as? String == "\(messageGUID)_1")
    #expect(loadedAttachment["loading"] as? Bool == false)
    #expect(watcher.pendingMessageHydrationCandidates[rowID] == nil)
    #expect(watcher.pendingWakeTask == nil)
}

@Test func pendingAttachmentLoadExpiresAfterTimeout() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 22
    try insertJoinedMessage(fixture: fixture, rowID: rowID, guid: "00000000-0000-4000-8000-000000000048", text: "")
    try fixture.insertAttachment(
        rowID: 220,
        messageRowID: rowID,
        filename: "/tmp/fixture-never-loads.jpg",
        transferState: Attachment.IMFileTransferState.transferring.rawValue
    )
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID)
    watcher.pendingMessageHydrationCandidates[rowID] = PendingMessageHydrationCandidate(
        firstSeen: Date().addingTimeInterval(-121),
        chatGUID: fixture.chatGUID,
        kind: .attachmentLoad
    )

    let events = try await watcher.collectMessageUpdateEvents()

    #expect(events.isEmpty)
    #expect(watcher.pendingMessageHydrationCandidates[rowID] == nil)
    #expect(watcher.pendingWakeTask == nil)
}

@Test func multiAttachmentWaitsForAllTransfersBeforeUpdating() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 23
    let messageGUID = "00000000-0000-4000-8000-000000000049"
    try insertJoinedMessage(fixture: fixture, rowID: rowID, guid: messageGUID, text: "")
    try fixture.insertAttachment(
        rowID: 230,
        messageRowID: rowID,
        guid: "00000000-0000-4000-8000-000000000230",
        filename: "/tmp/fixture-album-1.jpg",
        totalBytes: 10,
        transferState: Attachment.IMFileTransferState.transferring.rawValue
    )
    try fixture.insertAttachment(
        rowID: 231,
        messageRowID: rowID,
        guid: "00000000-0000-4000-8000-000000000231",
        filename: "/tmp/fixture-album-2.jpg",
        totalBytes: 10,
        transferState: Attachment.IMFileTransferState.transferring.rawValue
    )
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID - 1)

    // First tick: both attachments loading -> candidate tracked, wake armed.
    _ = try await collectAndCommit(watcher)
    #expect(watcher.pendingMessageHydrationCandidates[rowID] != nil)
    #expect(watcher.pendingWakeTask != nil)

    // Only one attachment finishes -> message is not ready, so no event fires and
    // the candidate stays pending (guards against album flicker).
    try fixture.updateAttachmentTransferState(
        rowID: 230,
        transferState: Attachment.IMFileTransferState.finished.rawValue
    )
    let partialTickEvents = try await collectAndCommit(watcher)
    #expect(partialTickEvents.isEmpty)
    #expect(watcher.pendingMessageHydrationCandidates[rowID] != nil)
    #expect(watcher.pendingWakeTask != nil)

    // The second attachment finishes -> exactly one full update, candidate cleared.
    try fixture.updateAttachmentTransferState(
        rowID: 231,
        transferState: Attachment.IMFileTransferState.finished.rawValue
    )
    let finalTickEvents = try await collectAndCommit(watcher)
    let finalEventObject = try firstMessageEventObject(in: finalTickEvents)

    #expect(finalTickEvents.count == 1)
    #expect(finalEventObject["mutationType"] as? String == "update")
    #expect(watcher.pendingMessageHydrationCandidates[rowID] == nil)
    #expect(watcher.pendingWakeTask == nil)
}

@Test func failedAttachmentTransferDropsCandidateWithoutEmitting() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 24
    try insertJoinedMessage(fixture: fixture, rowID: rowID, guid: "00000000-0000-4000-8000-000000000050", text: "")
    try fixture.insertAttachment(
        rowID: 240,
        messageRowID: rowID,
        guid: "00000000-0000-4000-8000-000000000240",
        filename: "/tmp/fixture-fails.jpg",
        totalBytes: 10,
        transferState: Attachment.IMFileTransferState.transferring.rawValue
    )
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID - 1)

    // First tick: attachment loading -> candidate tracked, wake armed.
    _ = try await collectAndCommit(watcher)
    #expect(watcher.pendingMessageHydrationCandidates[rowID] != nil)
    #expect(watcher.pendingWakeTask != nil)

    // Transfer fails terminally -> the candidate is dropped on the very next tick
    // (no event, wake disarmed) instead of polling for the full hydration timeout.
    try fixture.updateAttachmentTransferState(
        rowID: 240,
        transferState: Attachment.IMFileTransferState.error.rawValue
    )
    let events = try await collectAndCommit(watcher)

    #expect(events.isEmpty)
    #expect(watcher.pendingMessageHydrationCandidates[rowID] == nil)
    #expect(watcher.pendingWakeTask == nil)
}

@Test func readAndPreviewChangesForSameRowEmitOneFullUpdate() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 30
    let messageGUID = "00000000-0000-4000-8000-000000000046"
    try insertOutgoingURLMessage(
        fixture: fixture,
        rowID: rowID,
        guid: messageGUID,
        text: "https://fixture.example.invalid/link"
    )
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID - 1)

    let firstTickEvents = try await collectAndCommit(watcher)
    #expect(firstTickEvents.count == 1)

    try fixture.updateMessagePayloadData(rowID: rowID, payloadData: try urlBalloonPayloadData())
    try fixture.database.execute(
        sqlWithoutEscaping: "UPDATE message SET date_read = ?, is_read = 1 WHERE ROWID = ?",
        1_000_000_000,
        rowID
    )

    let secondTickEvents = try await collectAndCommit(watcher)
    let eventObject = try firstMessageEventObject(in: secondTickEvents)
    let patch = try firstMessageEntry(in: eventObject)
    let link = try firstLink(in: patch)

    #expect(secondTickEvents.count == 1)
    #expect(eventObject["mutationType"] as? String == "update")
    #expect(patch["id"] as? String == messageGUID)
    #expect(patch["senderID"] != nil)
    #expect(link["title"] as? String == "Fixture Link")
}

@Test func batchResolvesPendingNewMessagesIndependently() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    // rowA has a chat join and resolves this tick.
    let rowA = 80
    try insertJoinedMessage(fixture: fixture, rowID: rowA, guid: "00000000-0000-4000-8000-000000000080", text: "resolves")
    // rowB has no chat join yet and stays pending.
    let rowB = 81
    try fixture.insertMessage(rowID: rowB, text: "still pending")
    // rowC has no chat join and is past the join budget, so it's dropped.
    let rowC = 82
    try fixture.insertMessage(rowID: rowC, text: "times out")

    // Cursor past every row so the main query returns nothing; only the seeded
    // pending entries drive this tick.
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowC)
    let now = Date()
    watcher.pendingUnresolvedNewMessageRowIDs[rowA] = now
    watcher.pendingUnresolvedNewMessageRowIDs[rowB] = now
    watcher.pendingUnresolvedNewMessageRowIDs[rowC] = now.addingTimeInterval(-11)

    let events = try await collectAndCommit(watcher)
    let eventObject = try firstMessageEventObject(in: events)

    // Only rowA produced an event; rowB stays pending; rowC was dropped.
    #expect(events.count == 1)
    #expect(eventObject["mutationType"] as? String == "upsert")
    #expect(watcher.pendingUnresolvedNewMessageRowIDs[rowA] == nil)
    #expect(watcher.pendingUnresolvedNewMessageRowIDs[rowB] != nil)
    #expect(watcher.pendingUnresolvedNewMessageRowIDs[rowC] == nil)
}

@Test func collectionErrorKeepsPendingWakeArmed() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let rowID = 70
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: rowID)
    // A new message is awaiting chat-join resolution, well within budget.
    watcher.pendingUnresolvedNewMessageRowIDs[rowID] = Date()

    // Break the database so this tick throws while pending work remains.
    try fixture.database.execute(sqlWithoutEscaping: "DROP TABLE message")

    await #expect(throws: (any Error).self) {
        try await watcher.collectMessageUpdateEvents()
    }

    // The `defer` re-armed the wake despite the throw, so the still-pending row
    // keeps getting re-poked instead of being stranded on a quiet DB.
    #expect(watcher.pendingWakeTask != nil)
    #expect(watcher.pendingUnresolvedNewMessageRowIDs[rowID] != nil)
}

private func insertJoinedMessage(
    fixture: ChatDatabaseFixture,
    rowID: Int,
    guid: String,
    text: String
) throws {
    try fixture.insertMessage(rowID: rowID, guid: guid, text: text)
    try fixture.insertChatJoin(messageRowID: rowID)
}

private func normalMessageRow(
    rowID: Int,
    guid: String,
    threadID: String,
    dateRead: Int? = nil,
    text: String = "hello"
) throws -> MappedMessageRow {
    try MappedMessageRow(object: [
        "ROWID": rowID,
        "guid": guid,
        "date": rowID,
        "date_read": dateRead as Any,
        "is_from_me": 0,
        "is_read": dateRead == nil ? 0 : 1,
        "handle_id": 1,
        "item_type": 0,
        "service": "iMessage",
        "text": text,
        "threadID": threadID,
        "participantID": "fixture-contact-a@example.invalid",
    ])
}

private func reactionActionRow(
    rowID: Int,
    guid: String,
    threadID: String,
    reactionType: Int,
    replyToGUID: String?
) throws -> MappedMessageRow {
    try MappedMessageRow(object: [
        "ROWID": rowID,
        "guid": guid,
        "date": rowID,
        "is_from_me": 1,
        "handle_id": 0,
        "item_type": 0,
        "service": "iMessage",
        "threadID": threadID,
        "associated_message_guid": "00000000-0000-4000-8000-000000000043",
        "associated_message_type": reactionType,
        "reply_to_guid": replyToGUID as Any,
    ])
}

/// Mirrors `watchForever`'s success path: collect a tick's events, then commit
/// the pending-send removals as if the (no-op) sender had succeeded. Tests that
/// assert post-resolution pending/wake state must commit, since resolved rows
/// now stay pending until their events are sent.
private func collectAndCommit(_ watcher: EventWatcher) async throws -> [ServerEvent] {
    let events = try await watcher.collectMessageUpdateEvents()
    watcher.commitPendingSends()
    return events
}

private func fixtureEventWatcher(
    fixture: ChatDatabaseFixture,
    lastRowID: Int
) throws -> EventWatcher {
    try EventWatcher(
        serverEventSender: { _ in },
        initialUpdatesCursor: MessageUpdatesCursor(
            lastRowID: lastRowID,
            lastDateReadNanoseconds: 0,
            lastDateEditedNanoseconds: 0
        ),
        currentUserID: "fixture-self@example.invalid",
        accountID: "default",
        db: fixture.imDatabase
    )
}

private func insertOutgoingURLMessage(
    fixture: ChatDatabaseFixture,
    rowID: Int,
    guid: String,
    text: String
) throws {
    try fixture.insertMessage(rowID: rowID, guid: guid)
    try fixture.database.execute(
        sqlWithoutEscaping: """
        UPDATE message
        SET text = ?, is_from_me = 1, is_sent = 1, is_delivered = 1, balloon_bundle_id = ?
        WHERE ROWID = ?
        """,
        text,
        BalloonBundleKind.url.rawValue,
        rowID
    )
    try fixture.insertChatJoin(messageRowID: rowID)
}

private func urlBalloonPayloadData() throws -> Data {
    let values = try loadFixture("message_url_balloon")
    let messageRow = try #require(values.first as? FixtureJSONObject)
    return try #require(messageRow["payload_data"] as? Data)
}

private func firstMessageEventObject(in events: [ServerEvent]) throws -> JSONObject {
    let eventObject = try #require(events.first?.jsonObject())
    #expect(eventObject["objectName"] as? String == "message")
    return eventObject
}

private func firstMessageEntry(in eventObject: JSONObject) throws -> JSONObject {
    let entries = try #require(eventObject["entries"] as? [JSONObject])
    return try #require(entries.first)
}

private func firstLink(in messageObject: JSONObject) throws -> JSONObject {
    let links = try #require(messageObject["links"] as? [JSONObject])
    return try #require(links.first)
}

private func firstAttachment(in messageObject: JSONObject) throws -> JSONObject {
    let attachments = try #require(messageObject["attachments"] as? [JSONObject])
    return try #require(attachments.first)
}

@Test func receiptOnOutgoingRowOverridesStaleStatus() throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }
    let now = Int(Date().timeIntervalSinceReferenceDate * 1_000_000_000)
    try fixture.insertMessage(rowID: 1, text: "fixture", date: now)
    try fixture.insertChatJoin(messageRowID: 1, messageDate: now)

    func status(_ fromMe: Int = 1, delivered: Int = 0, dateDelivered: Int = 0, dateRead: Int = 0,
                sent: Int = 0, error: Int = 4) throws -> PlatformSDK.Message {
        try fixture.database.execute(sqlWithoutEscaping: """
            UPDATE message SET is_from_me = ?, is_delivered = ?, date_delivered = ?,
                date_read = ?, is_sent = ?, error = ? WHERE ROWID = 1
            """, fromMe, delivered, dateDelivered, dateRead, sent, error)
        let row = try #require(try fixture.imDatabase.mappedMessageRows(rowIDs: [1]).first)
        let mapper = Mapper(messageRow: row, attachmentRows: [], reactionRows: [],
                            currentUserID: "fixture-self@example.invalid", accountID: "default")
        return try #require(try mapper.mapMessage().first)
    }

    let receipts = try [
        status(delivered: 1), status(dateDelivered: now), status(dateRead: now),
        status(dateRead: now, error: 0)
    ]
    for message in receipts {
        #expect(message.isDelivered == true)
        #expect(message.isErrored == false)
        #expect(message.sendStatus == nil)
    }
    #expect(try status().isErrored == true)
    #expect(try status(sent: 1, error: 0).isDelivered == false)
    #expect(try status(error: 0).sendStatus != nil)
    // Reading an incoming message is not an outgoing delivery receipt.
    #expect(try status(0, dateRead: now).isDelivered == false)
}

@Test func lateReceiptClearsStaleErrorAfterEventCommit() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }
    let now = Int(Date().timeIntervalSinceReferenceDate * 1_000_000_000)
    try fixture.insertMessage(rowID: 1, text: "fixture", date: now)
    try fixture.insertChatJoin(messageRowID: 1, messageDate: now)
    try fixture.database.execute(sqlWithoutEscaping:
        "UPDATE message SET is_from_me = 1, is_sent = 0, error = 4 WHERE ROWID = 1")
    let watcher = try fixtureEventWatcher(fixture: fixture, lastRowID: 0)
    let first = try await collectAndCommit(watcher)
    #expect(try firstMessageEntry(in: firstMessageEventObject(in: first))["isErrored"] as? Bool == true)
    try #require(watcher.pendingSendStatusCandidates[1] != nil)

    // Only date_delivered changes. None of the row, read or edit cursors move.
    try fixture.database.execute(sqlWithoutEscaping:
        "UPDATE message SET date_delivered = ? WHERE ROWID = 1", now + 1)
    _ = try await watcher.collectMessageUpdateEvents() // Simulate an interrupted callback.
    #expect(watcher.pendingSendStatusCandidates[1] != nil)
    let events = try await collectAndCommit(watcher)
    let entry = try firstMessageEntry(in: firstMessageEventObject(in: events))
    #expect(entry["id"] as? String == "message-1")
    #expect(entry["isDelivered"] as? Bool == true)
    #expect(entry["isErrored"] as? Bool == false)
    #expect(entry["sendStatus"] is NSNull)
    #expect(watcher.pendingSendStatusCandidates[1] == nil)
    #expect(try await collectAndCommit(watcher).isEmpty)
}
