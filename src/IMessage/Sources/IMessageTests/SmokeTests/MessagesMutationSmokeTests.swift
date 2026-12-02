import AppKit
import ApplicationServices
import Foundation
import Testing
import IMessageCore
@testable import IMessage

// Opt-in only: really sends, reacts, edits, unsends, and deletes in one 1:1 conversation, through
// MessagesController's platform entry points on a secondary Messages instance, and checks each effect
// in chat.db. Use an address you own; everything it sends is tagged "[ax smoke <run id>]".
//
//   IMESSAGE_RUN_MUTATION_SMOKE=1
//   IMESSAGE_MUTATION_SMOKE_ADDRESS=someone@example.com   the 1:1 conversation to act in (must exist)
//   IMESSAGE_MUTATION_SMOKE_DELETE_THREAD=1               also delete that whole conversation at the end
//
// Steps run in order and each records its own pass/fail, so one failure doesn't hide the rest.
@Test(.enabled(if: ProcessInfo.processInfo.environment["IMESSAGE_RUN_MUTATION_SMOKE"] == "1"))
@MainActor
func messagesMutationSmoke() async throws {
    let env = ProcessInfo.processInfo.environment
    let address = try #require(env["IMESSAGE_MUTATION_SMOKE_ADDRESS"].flatMap { $0.isEmpty ? nil : $0 },
                               "Set IMESSAGE_MUTATION_SMOKE_ADDRESS")
    try #require(AXIsProcessTrusted(), "Mutation smoke requires Accessibility permission")
    try #require(!address.contains("'"))
    Defaults.registerDefaults()
    let originalSecondary = Preferences.useSecondaryMessagesInstance
    Preferences.useSecondaryMessagesInstance = true
    defer { Preferences.useSecondaryMessagesInstance = originalSecondary }

    let threadID = try #require(
        try smokeQueryChatDB(
            "SELECT c.guid FROM chat c JOIN chat_handle_join chj ON chj.chat_id = c.ROWID JOIN handle h ON h.ROWID = chj.handle_id "
                + "WHERE c.style = 45 AND h.id = '\(address)' ORDER BY c.ROWID DESC LIMIT 1;",
            purpose: "Finding the conversation"
        ).first.map { String($0[0]) },
        "No existing 1:1 conversation with \(address)"
    )
    let runID = String(UUID().uuidString.prefix(8)).lowercased()
    let tag = "[ax smoke \(runID)]"

    let controller = try await runSmokeWorker {
        try await MessagesController(reportErrorMessage: { Issue.record(Comment(rawValue: $0)) })
    }
    defer { controller.dispose() }

    var report: [(step: String, result: String)] = []
    func step(_ name: String, _ body: () async throws -> String) async {
        // Space actions out as a person or the bridge would: some finish asynchronously (closing the
        // reply overlay is deferred 1.5 s), and back-to-back actions trip over that.
        try? await Task.sleep(forTimeInterval: 2)
        let start = Date()
        do {
            let detail = try await body()
            report.append((name, String(format: "ok   %5.1fs  %@", -start.timeIntervalSinceNow, detail)))
        } catch {
            report.append((name, String(format: "FAIL %5.1fs  %@", -start.timeIntervalSinceNow, String(describing: error))))
            Issue.record(Comment(rawValue: "\(name): \(error)"))
        }
    }
    func run(_ body: @escaping @Sendable () async throws -> Void) async throws {
        try await runSmokeWorker { try await body() }
    }
    let db = MutationSmokeDB(threadID: threadID)

    // Text
    var textGUID: String?
    await step("send text") {
        let since = try db.maxRowID()
        try await run { try await controller.sendMessage(threadID: threadID, text: "\(tag) text", filePath: nil, quotedMessageID: nil) }
        textGUID = try await db.waitForSent(after: since, "text") { $0.text == "\(tag) text" }.guid
        return "in chat.db"
    }

    await step("typing on/off") {
        try await run { try await controller.sendTypingStatus(threadID: threadID) }
        try await Task.sleep(forTimeInterval: 1)
        try await run { try await controller.clearTypingStatus() }
        return "no error (not observable in chat.db)"
    }

    // Reactions
    let reactions: [(name: String, key: String, onType: Int, emoji: String?)] = [
        ("heart", "heart", 2000, nil), ("like", "like", 2001, nil), ("dislike", "dislike", 2002, nil),
        ("laugh", "laugh", 2003, nil), ("emphasize", "emphasize", 2004, nil), ("question", "question", 2005, nil),
        ("emoji 🔥", "🔥", 2006, "🔥"),
    ]
    for reaction in reactions {
        await step("react \(reaction.name) on/off") {
            let guid = try textGUID.orThrow(ErrorMessage("no text message"))
            var since = try db.maxRowID()
            try await run { try await controller.setReaction(threadID: threadID, messageID: guid, reactionName: reaction.key, on: true) }
            _ = try await db.waitForSent(after: since, "\(reaction.name) on") {
                $0.associatedType == reaction.onType && $0.associatedGUID.hasSuffix(guid)
                    && (reaction.emoji == nil || $0.associatedEmoji == reaction.emoji)
            }
            since = try db.maxRowID()
            try await run { try await controller.setReaction(threadID: threadID, messageID: guid, reactionName: reaction.key, on: false) }
            _ = try await db.waitForSent(after: since, "\(reaction.name) off") {
                $0.associatedType == reaction.onType + 1000 && $0.associatedGUID.hasSuffix(guid)
            }
            return "\(reaction.onType) then \(reaction.onType + 1000)"
        }
    }

    // Reply
    var replyGUID: String?
    await step("reply") {
        let guid = try textGUID.orThrow(ErrorMessage("no text message"))
        let since = try db.maxRowID()
        try await run { try await controller.sendMessage(threadID: threadID, text: "\(tag) reply", filePath: nil, quotedMessageID: guid) }
        let reply = try await db.waitForSent(after: since, "reply") { $0.text == "\(tag) reply" }
        replyGUID = reply.guid
        guard reply.threadOriginator == guid else {
            throw ErrorMessage("sent, but not as a reply (thread_originator_guid is \(reply.threadOriginator.isEmpty ? "empty" : "another message"))")
        }
        return "thread_originator_guid matches"
    }

    // Edit
    await step("edit") {
        let guid = try textGUID.orThrow(ErrorMessage("no text message"))
        try await run { try await controller.editMessage(threadID: threadID, messageID: guid, newText: "\(tag) edited") }
        _ = try await db.waitFor("edit") { try db.message(guid: guid)?.dateEdited ?? 0 > 0 }
        return "date_edited set"
    }

    // Attachment
    await step("send file + loadAttachment") {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ax-smoke-\(runID).txt")
        try "\(tag) attachment\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let since = try db.maxRowID()
        try await run { try await controller.sendMessage(threadID: threadID, text: nil, filePath: file.path, quotedMessageID: nil) }
        let sent = try await db.waitForSent(after: since, "attachment") { $0.hasAttachments }
        try await run { try await controller.loadAttachment(threadID: threadID, messageID: sent.guid) }
        return "attachment row in chat.db; loadAttachment ok"
    }

    // Undo send
    await step("undo send") {
        let since = try db.maxRowID()
        try await run { try await controller.sendMessage(threadID: threadID, text: "\(tag) unsend me", filePath: nil, quotedMessageID: nil) }
        let sent = try await db.waitForSent(after: since, "message to unsend") { $0.text == "\(tag) unsend me" }
        try await Task.sleep(forTimeInterval: 2) // let it deliver; unsend needs a sent message
        try await run { try await controller.undoSend(threadID: threadID, messageID: sent.guid) }
        // Unsending clears the text and sets date_edited (date_retracted stays 0 on current macOS).
        _ = try await db.waitFor("unsend") {
            guard let row = try db.message(guid: sent.guid) else { return false }
            return row.dateRetracted > 0 || (row.dateEdited > 0 && row.text.isEmpty)
        }
        return "text cleared"
    }

    // Delete message
    await step("delete message") {
        let guid = try replyGUID.orThrow(ErrorMessage("no reply message"))
        try await run { try await controller.deleteMessage(threadID: threadID, messageID: guid) }
        _ = try await db.waitFor("delete") { try !db.isInChat(guid: guid) }
        return "removed from the conversation"
    }

    // Thread-level toggles
    await step("mark unread, then read") {
        try await run { try await controller.toggleThreadRead(threadID: threadID, read: false) }
        try await run { try await controller.toggleThreadRead(threadID: threadID, read: true) }
        return "no error"
    }
    await step("hide alerts on/off") {
        let before = try db.chatProperties()
        try await run { try await controller.toggleHideAlerts(threadID: threadID) }
        try await Task.sleep(forTimeInterval: 1)
        try await run { try await controller.toggleHideAlerts(threadID: threadID) }
        try await Task.sleep(forTimeInterval: 1)
        return try db.chatProperties() == before ? "toggled twice, chat properties restored" : "toggled twice (chat properties changed)"
    }
    await step("notify anyway") {
        let status = try await runSmokeWorker { try await controller.activityStatus(threadID: threadID) }
        guard status.presenceStatus == .dndCanNotify else { return "skipped: recipient isn't in Focus (\(status.presenceStatus.map { "\($0)" } ?? "no status"))" }
        try await run { try await controller.notifyAnyway(threadID: threadID) }
        return "pressed"
    }

    if env["IMESSAGE_MUTATION_SMOKE_DELETE_THREAD"] == "1" {
        await step("delete thread") {
            try await run { try await controller.deleteThread(threadID: threadID) }
            // Messages keeps the chat row and moves its messages to Recently Deleted.
            _ = try await db.waitFor("thread deletion") { try db.messageCount() == 0 }
            return "no messages left in the conversation"
        }
    }

    print("MUTATION_SMOKE run=\(runID)")
    for entry in report {
        print("  \(entry.step.padding(toLength: 26, withPad: " ", startingAt: 0)) \(entry.result)")
    }
}

private struct MutationSmokeRow {
    let rowID: Int
    let guid: String
    let text: String
    let associatedType: Int
    let associatedGUID: String
    let associatedEmoji: String
    let threadOriginator: String
    let dateEdited: Int
    let dateRetracted: Int
    let hasAttachments: Bool
}

/// Reads the conversation's messages from chat.db (read-only). Text never leaves the process.
private struct MutationSmokeDB {
    let threadID: String

    private static let columns = """
        m.ROWID, m.guid, replace(replace(coalesce(m.text, ''), char(9), ' '), char(10), ' '), m.associated_message_type,
        coalesce(m.associated_message_guid, ''), coalesce(m.associated_message_emoji, ''), coalesce(m.thread_originator_guid, ''),
        m.date_edited, m.date_retracted, m.cache_has_attachments
        """

    private func rows(_ condition: String) throws -> [MutationSmokeRow] {
        try smokeQueryChatDB(
            "SELECT \(Self.columns) FROM message m JOIN chat_message_join j ON j.message_id = m.ROWID JOIN chat c ON c.ROWID = j.chat_id "
                + "WHERE c.guid = '\(threadID)' AND \(condition) ORDER BY m.ROWID;",
            purpose: "Checking the conversation"
        ).compactMap { f in
            guard f.count == 10 else { return nil }
            return MutationSmokeRow(
                rowID: Int(f[0]) ?? 0, guid: String(f[1]), text: String(f[2]), associatedType: Int(f[3]) ?? 0,
                associatedGUID: String(f[4]), associatedEmoji: String(f[5]), threadOriginator: String(f[6]),
                dateEdited: Int(f[7]) ?? 0, dateRetracted: Int(f[8]) ?? 0, hasAttachments: f[9] == "1"
            )
        }
    }

    func maxRowID() throws -> Int {
        try smokeQueryChatDB("SELECT coalesce(max(ROWID), 0) FROM message;", purpose: "Checking the conversation")
            .first.flatMap { Int($0[0]) } ?? 0
    }

    func message(guid: String) throws -> MutationSmokeRow? {
        try rows("m.guid = '\(guid)'").first
    }

    func isInChat(guid: String) throws -> Bool {
        try message(guid: guid) != nil
    }

    func messageCount() throws -> Int {
        try smokeQueryChatDB(
            "SELECT count(*) FROM chat_message_join j JOIN chat c ON c.ROWID = j.chat_id WHERE c.guid = '\(threadID)';",
            purpose: "Checking the conversation"
        ).first.flatMap { Int($0[0]) } ?? 0
    }

    func chatProperties() throws -> String {
        try smokeQueryChatDB("SELECT hex(properties) FROM chat WHERE guid = '\(threadID)';", purpose: "Checking the conversation")
            .first.map { String($0[0]) } ?? ""
    }

    /// The first message from me after `rowID` that matches.
    func waitForSent(after rowID: Int, _ what: String, timeout: TimeInterval = 20, _ matches: (MutationSmokeRow) -> Bool) async throws -> MutationSmokeRow {
        try await retry(withTimeout: timeout, interval: 0.5) {
            try rows("m.ROWID > \(rowID) AND m.is_from_me = 1").first(where: matches)
                .orThrow(ErrorMessage("no \(what) in chat.db after \(Int(timeout))s"))
        }
    }

    func waitFor(_ what: String, timeout: TimeInterval = 20, _ condition: () throws -> Bool) async throws -> Bool {
        try await retry(withTimeout: timeout, interval: 0.5) {
            guard try condition() else { throw ErrorMessage("no \(what) in chat.db after \(Int(timeout))s") }
            return true
        }
    }
}
