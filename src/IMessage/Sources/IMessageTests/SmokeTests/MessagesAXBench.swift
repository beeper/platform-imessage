import AppKit
import ApplicationServices
import AccessibilityControl
import Foundation
import Testing
import IMessageCore
@testable import IMessage

// Live benchmark of the element lookups MessagesAppElements performs. Run it through `scripts/ax-bench`.
//
// Two modes:
// - Attach (default): times the lookups available in the running Messages' current state. Strictly
//   read-only: never presses, types, opens deep links, or changes the selection.
// - Launch (IMESSAGE_AX_BENCH_LAUNCH=1): launches its own hidden secondary Messages instance, then
//   drives it through states that only exist after interaction: a thread, a selected message, the
//   reply overlay, and the tapback picker. It only sends deep links to and performs AX actions on its
//   own instance (no keystrokes; never reacts, sends, or edits), and quits the instance afterwards. It
//   picks a 1:1 chat with no unread incoming messages so opening it marks nothing read.
//
// Prints and records timings, counts, and roles/structural identifiers only, never text content or
// chat identifiers.
//
// Environment:
//   IMESSAGE_RUN_AX_BENCH=1          enable
//   IMESSAGE_AX_BENCH_LAUNCH=1       launch mode (see above)
//   IMESSAGE_AX_BENCH_ITERATIONS=N   timed iterations per probe (default 10)
//   IMESSAGE_AX_BENCH_WARMUP=N       untimed iterations per probe first (default 1)
//   IMESSAGE_AX_BENCH_FILTER=a,b     only probes whose name contains any of these (case-insensitive)
//   IMESSAGE_AX_BENCH_PID=pid        attach mode: target this Messages process (default: the only running one)
//   IMESSAGE_AX_BENCH_THREAD=guid    launch mode: chat to open (default: picked from chat.db)
//   IMESSAGE_AX_BENCH_MESSAGE=guid   launch mode: message in that chat to select (default: its latest text message)
//   IMESSAGE_AX_BENCH_OUT=path       also write results as JSON
//   IMESSAGE_AX_BENCH_LABEL=text     label recorded in the JSON (e.g. the BetterSwiftAX ref)
@Test(.enabled(if: ProcessInfo.processInfo.environment["IMESSAGE_RUN_AX_BENCH"] == "1"))
@MainActor
func messagesAXBench() async throws {
    try #require(AXIsProcessTrusted(), "AX bench requires Accessibility permission for the terminal running it")
    let config = AXBenchConfig(ProcessInfo.processInfo.environment)
    let report: AXBenchReport
    if config.launch {
        Defaults.registerDefaults()
        let target = try config.target ?? axBenchPickTarget()
        let threadURL = try MessagesDeepLink(threadID: target.threadID, body: nil).url()
        let app = try await runSmokeWorker {
            try await MessagesInstanceTarget.launchSecondaryInstance(initialDeepLink: threadURL, hiding: true)
        }
        defer { axBenchQuit(app) }
        report = try await runSmokeWorker { try await AXBench(app: app, config: config, target: target).run() }
    } else {
        let app = try axBenchAttachedApp(pid: config.pid)
        report = try await runSmokeWorker { try await AXBench(app: app, config: config, target: nil).run() }
    }
    print(report.table())
    if let path = config.outputPath {
        let data = try JSONSerialization.data(withJSONObject: report.json(), options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: path))
        print("AX_BENCH wrote \(path)")
    }
}

// MARK: - Configuration and targets

private struct AXBenchTarget: Sendable {
    let threadID: String
    let messageGUID: String
}

private struct AXBenchConfig: Sendable {
    var launch = false
    var iterations = 10
    var warmup = 1
    var filters: [String] = []
    var pid: pid_t?
    var target: AXBenchTarget?
    var outputPath: String?
    var label: String?

    init(_ env: [String: String]) {
        launch = env["IMESSAGE_AX_BENCH_LAUNCH"] == "1"
        iterations = env["IMESSAGE_AX_BENCH_ITERATIONS"].flatMap(Int.init).map { max(1, $0) } ?? iterations
        warmup = env["IMESSAGE_AX_BENCH_WARMUP"].flatMap(Int.init).map { max(0, $0) } ?? warmup
        filters = (env["IMESSAGE_AX_BENCH_FILTER"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        pid = env["IMESSAGE_AX_BENCH_PID"].flatMap { pid_t($0) }
        if let thread = env["IMESSAGE_AX_BENCH_THREAD"], !thread.isEmpty,
           let message = env["IMESSAGE_AX_BENCH_MESSAGE"], !message.isEmpty {
            target = AXBenchTarget(threadID: thread, messageGUID: message)
        }
        outputPath = env["IMESSAGE_AX_BENCH_OUT"].flatMap { $0.isEmpty ? nil : $0 }
        label = env["IMESSAGE_AX_BENCH_LABEL"]
    }

    func includes(_ name: String) -> Bool {
        filters.isEmpty || filters.contains { name.lowercased().contains($0) }
    }
}

private func axBenchAttachedApp(pid: pid_t?) throws -> NSRunningApplication {
    if let pid {
        let app = try #require(NSRunningApplication(processIdentifier: pid), "No process with pid \(pid)")
        try #require(app.bundleIdentifier == messagesBundleID, "pid \(pid) is not Messages")
        return app
    }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: messagesBundleID)
    return try #require(
        apps.count == 1 ? apps.first : nil,
        "Requires exactly one running Messages instance (found \(apps.count)); pass IMESSAGE_AX_BENCH_PID"
    )
}

/// The most recently active 1:1 chat with no unread incoming messages, and its latest plain text
/// message. Read-only; identifiers are never logged.
private func axBenchPickTarget() throws -> AXBenchTarget {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [
        "-readonly", "-separator", "\t",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Messages/chat.db").path,
        """
        SELECT c.guid, m.guid FROM chat c
        JOIN chat_message_join j ON j.chat_id = c.ROWID
        JOIN message m ON m.ROWID = j.message_id
        WHERE c.guid LIKE '%;-;%' AND m.item_type = 0 AND m.associated_message_type = 0 AND m.text IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM chat_message_join j2 JOIN message m2 ON m2.ROWID = j2.message_id
            WHERE j2.chat_id = c.ROWID AND m2.is_from_me = 0 AND m2.is_read = 0
          )
        ORDER BY m.date DESC LIMIT 1;
        """,
    ]
    process.standardOutput = output
    process.standardError = Pipe()
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0, "Picking a chat requires Messages data access for the terminal")
    let fields = (String(data: data, encoding: .utf8) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: "\t")
    try #require(fields.count == 2, "Found no 1:1 chat without unread incoming messages; pass IMESSAGE_AX_BENCH_THREAD/_MESSAGE")
    return AXBenchTarget(threadID: String(fields[0]), messageGUID: String(fields[1]))
}

@MainActor
private func axBenchQuit(_ app: NSRunningApplication) {
    guard !app.isTerminated else { return }
    app.terminate()
    let deadline = Date().addingTimeInterval(5)
    while !app.isTerminated && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    if !app.isTerminated { app.forceTerminate() }
}

// MARK: - Probes and results

/// What a probe found. Fingerprinted after the timer stops, so fingerprinting IPCs aren't measured.
private enum AXBenchOutcome {
    case element(Accessibility.Element?)
    case elements([Accessibility.Element])
    case text(String)
}

private struct AXBenchProbe {
    let name: String
    /// For elements that may legitimately be missing in this state: not finding one (an error or
    /// nil) is the result "absent" rather than a failure.
    var optional = false
    let run: () async throws -> AXBenchOutcome
}

private struct AXBenchResult {
    let name: String
    var samplesMs: [Double] = []
    var failures = 0
    var firstError: String?
    /// Fingerprint → number of timed iterations that produced it.
    var fingerprints: [String: Int] = [:]
    /// False when a later iteration returned a different element than the first (by CFEqual).
    var sameElement = true

    var ok: Int { samplesMs.count - failures }
    var dominantFingerprint: String {
        if let error = firstError, fingerprints.isEmpty { return "error: \(error)" }
        return fingerprints.max { $0.value < $1.value }?.key ?? "-"
    }
    var isStable: Bool { fingerprints.count <= 1 && failures == 0 }

    func percentile(_ p: Double) -> Double? {
        guard !samplesMs.isEmpty else { return nil }
        let sorted = samplesMs.sorted()
        let rank = p * Double(sorted.count - 1)
        let lower = Int(rank.rounded(.down)), upper = Int(rank.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (rank - Double(lower))
    }
}

private struct AXBenchReport {
    let config: AXBenchConfig
    let pid: pid_t
    let appWasHidden: Bool
    let results: [AXBenchResult]

    func table() -> String {
        func pad(_ s: String, _ width: Int, left: Bool = false) -> String {
            let fill = String(repeating: " ", count: max(0, width - s.count))
            return left ? s + fill : fill + s
        }
        func ms(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "-" }
        var lines = [
            "AX_BENCH Messages pid=\(pid) mode=\(config.launch ? "launch" : "attach") hidden=\(appWasHidden) "
                + "iterations=\(config.iterations) warmup=\(config.warmup)\(config.label.map { " label=\($0)" } ?? "")",
            "\(pad("Probe", 44, left: true)) \(pad("p50 ms", 9)) \(pad("p90 ms", 9)) \(pad("min", 8)) \(pad("max", 8)) \(pad("ok", 6))  Result",
            String(repeating: "-", count: 118),
        ]
        for result in results {
            var flag = result.isStable ? "" : "  ⚠️ UNSTABLE"
            if !result.sameElement { flag += "  (new element each call)" }
            lines.append(
                "\(pad(result.name, 44, left: true)) \(pad(ms(result.percentile(0.5)), 9)) \(pad(ms(result.percentile(0.9)), 9)) "
                    + "\(pad(ms(result.samplesMs.min()), 8)) \(pad(ms(result.samplesMs.max()), 8)) "
                    + "\(pad("\(result.ok)/\(result.samplesMs.count)", 6))  \(result.dominantFingerprint)\(flag)"
            )
        }
        return lines.joined(separator: "\n")
    }

    func json() -> [String: Any] {
        [
            "meta": [
                "label": config.label ?? "",
                "mode": config.launch ? "launch" : "attach",
                "pid": Int(pid),
                "appWasHidden": appWasHidden,
                "iterations": config.iterations,
                "warmup": config.warmup,
                "os": ProcessInfo.processInfo.operatingSystemVersionString,
                "date": ISO8601DateFormatter().string(from: Date()),
            ],
            "probes": results.map { result -> [String: Any] in
                [
                    "name": result.name,
                    "samplesMs": result.samplesMs,
                    "failures": result.failures,
                    "error": result.firstError ?? NSNull(),
                    "fingerprints": result.fingerprints,
                    "result": result.dominantFingerprint,
                    "stable": result.isStable,
                    "sameElement": result.sameElement,
                ]
            },
        ]
    }
}

// MARK: - Bench

private struct AXBench {
    let app: NSRunningApplication
    let config: AXBenchConfig
    /// Set in launch mode, where the bench may navigate its own instance.
    let target: AXBenchTarget?

    func run() async throws -> AXBenchReport {
        let elements = MessagesAppElements(runningApp: app, openDeepLink: { _ in
            throw ErrorMessage("AX bench never opens deep links through MessagesAppElements")
        })
        // Resolve the main window without `mainWindow`'s recovery steps (reopen, prompt reset,
        // force-terminate), then seed the cache so the other getters skip straight to their lookup.
        let window: Accessibility.Element
        if target != nil {
            window = try await waitFor("main window of the launched instance", timeout: 15) { elements.getMainWindow() }
            elements.cachedMainWindow = window
            // Wait until the opened thread's transcript has laid out messages.
            _ = try await waitFor("transcript messages", timeout: 10) { () async -> Bool? in
                guard let transcript = try? await elements.transcriptView,
                      let cells = try? MessagesAppElements.messageContainerCells(in: transcript), !cells.isEmpty
                else { return nil }
                return true
            }
        } else {
            window = try #require(elements.getMainWindow(), "Messages has no main window; open it and rerun")
        }
        elements.cachedMainWindow = window
        let appWasHidden = app.isHidden

        var results: [AXBenchResult] = []
        func runStage(_ probes: [AXBenchProbe]) async {
            for probe in probes where config.includes(probe.name) {
                // Let work a previous probe left queued in Messages (e.g. a dump's retries) drain, so it
                // isn't billed to this one.
                try? await Task.sleep(forTimeInterval: 0.1)
                results.append(await measure(probe))
            }
        }
        /// Records every probe of a stage as not run when its setup didn't reach the expected state.
        func skipStage(_ names: [String], because error: Error) {
            for name in names where config.includes(name) {
                results.append(AXBenchResult(name: name, firstError: "stage not reached: \(error)"))
            }
        }

        if target != nil { try await settle() }
        let transcript = try? await elements.transcriptView
        await runStage(threadProbes(elements: elements, window: window, transcript: transcript))

        guard let target else {
            return AXBenchReport(config: config, pid: app.processIdentifier, appWasHidden: appWasHidden, results: results)
        }

        // Selected message (the non-overlay message deep link, as withMessageCell uses).
        let selectLink = MessagesDeepLink.message(guid: target.messageGUID, partIndex: 0, overlay: false, threadID: target.threadID)
        func selectedCell() async throws -> Accessibility.Element {
            try await openAndWait(selectLink, "selected message cell") {
                guard let transcript = try? await elements.transcriptView else { return nil }
                return try? MessagesAppElements.firstSelectedMessageCell(in: transcript)
            }
        }
        do {
            let selected = try await selectedCell()
            try await settle()
            let transcript = try await elements.transcriptView
            await runStage(messageProbes(transcript: transcript, selected: selected))
        } catch {
            skipStage(messageProbes(transcript: window, selected: window).map(\.name), because: error)
        }

        // Reply overlay (the overlay message deep link).
        let overlayLink = MessagesDeepLink.message(guid: target.messageGUID, partIndex: 0, overlay: true, threadID: target.threadID)
        do {
            let reply = try await openAndWait(overlayLink, "reply transcript") { () async -> Accessibility.Element? in
                guard let reply = try? await elements.replyTranscriptView,
                      (try? MessagesAppElements.firstMessageCell(in: reply)) != nil
                else { return nil }
                return reply
            }
            try await settle()
            await runStage(replyProbes(elements: elements, reply: reply))
            try? reply.cancel() // as closeReplyTranscriptView does
        } catch {
            skipStage(replyProbes(elements: elements, reply: window).map(\.name), because: error)
        }

        // Tapback picker, opened with the cell's React action as openReactionPicker does. Nothing in it
        // is pressed; the instance quits afterwards.
        do {
            let cell = try await selectedCell()
            let react = try cell.supportedActions().first(where: MessagesAppElements.isReactAction)
                .orThrow(ErrorMessage("message cell has no React action"))
            try react()
            _ = try await waitFor("tapback picker", timeout: 5) { () async -> Bool? in
                ((try? await elements.iOSContentGroupFirstChild.children.count()) ?? 0) > 0 ? true : nil
            }
            try await settle()
            await runStage(tapbackProbes(elements: elements))
            try? react() // performing it again closes the picker
        } catch {
            skipStage(tapbackProbes(elements: elements).map(\.name), because: error)
        }

        return AXBenchReport(config: config, pid: app.processIdentifier, appWasHidden: appWasHidden, results: results)
    }

    // MARK: Stages

    /// Everything readable once a thread is open: what sending, selecting, and polling use.
    private func threadProbes(
        elements: MessagesAppElements,
        window: Accessibility.Element,
        transcript: Accessibility.Element?
    ) -> [AXBenchProbe] {
        func requireTranscript() throws -> Accessibility.Element {
            try transcript.orThrow(ErrorMessage("no transcript (select a conversation in Messages)"))
        }
        func conversationList() throws -> Accessibility.Element {
            try MessagesAppElements.getConversationList(window: window, useFastPath: true)
                .orThrow(ErrorMessage("ConversationList not found"))
        }
        return [
            // Window resolution
            .init(name: "thread/allWindows") { .elements(elements.allWindows) },
            .init(name: "thread/getMainWindow (uncached)") { .element(elements.getMainWindow()) },
            .init(name: "thread/isMainWindow") { .text("\(elements.isMainWindow(window: window))") },
            // ax-bench:new-api-begin
            .init(name: "check/isMainWindow sections path finds the tree's list") {
                let fast = MessagesAppElements.sectionConversationList(inside: window)
                let tree = MessagesAppElements.getConversationList(window: window, useFastPath: false)
                return .text(fast != nil && fast == tree ? "same" : "DIFFERENT (sections=\(fast != nil), tree=\(tree != nil))")
            },
            // ax-bench:new-api-end
            .init(name: "thread/main window isFrameValid") { .text("\(window.isFrameValid)") },
            .init(name: "thread/main window title") { _ = try window.title(); return .text("read") },
            .init(name: "thread/focusedElement") { .element(try elements.app.focusedElement()) },
            .init(name: "thread/focusedElement shallow dump") {
                var buffer = ""
                try elements.app.focusedElement().dumpXML(to: &buffer, shallow: true)
                return .text("dumped")
            },
            .init(name: "thread/mainWindowSections") { .elements(Array(try await elements.mainWindowSections)) },
            // Conversation list
            .init(name: "thread/conversationList (sections)") {
                .element(MessagesAppElements.getConversationList(window: window, useFastPath: true))
            },
            .init(name: "thread/conversationList (tree search)") {
                .element(MessagesAppElements.getConversationList(window: window, useFastPath: false))
            },
            .init(name: "thread/conversationsList (getter)") { .element(try await elements.conversationsList) },
            .init(name: "thread/CKConversationListCollectionView") {
                .element(MessagesAppElements.getCKConversationListCollectionView(window: window))
            },
            .init(name: "thread/conversationList rows") { .elements(try conversationList().children()) },
            .init(name: "thread/selectedThreadCell") { .element(try? conversationList().selectedChildren[0]) },
            .init(name: "thread/selectedThreadCell isInViewport") {
                .text("\(try conversationList().selectedChildren[0].isInViewport)")
            },
            .init(name: "thread/selectedThreadCell actions") {
                .text("count=\(try conversationList().selectedChildren[0].supportedActions().count)")
            },
            .init(name: "thread/selectedThreadCell label") {
                let row = try conversationList().selectedChildren[0]
                _ = (try? row.attribute(Accessibility.Names.AttributeName<[String]>("AXUserInputLabels"))().first)
                    ?? (try? row.localizedDescription())
                return .text("read")
            },
            .init(name: "thread/searchField") { .element(try await elements.searchField) },
            // Transcript
            .init(name: "thread/transcriptView") { .element(try await elements.transcriptView) },
            .init(name: "thread/replyTranscriptView (if present)", optional: true) { .element(try await elements.replyTranscriptView) },
            .init(name: "thread/closeReplyTranscriptView check (closed)", optional: true) {
                .element(await elements.openReplyTranscriptView)
            },
            // ax-bench:new-api-begin
            .init(name: "check/openReplyTranscriptView agrees (closed)") {
                let fast = await elements.openReplyTranscriptView
                let full = try? await elements.replyTranscriptView
                return .text(fast == full ? "same" : "DIFFERENT (fast=\(fast != nil), full=\(full != nil))")
            },
            // ax-bench:new-api-end
            .init(name: "thread/messageBodyField (sections)") { .element(try await elements.messageBodyField) },
            .init(name: "thread/messageBodyField (tree search)") {
                .element(window.recursivelyFindChild(withID: "messageBodyField"))
            },
            .init(name: "thread/messageBodyField placeholder") {
                let placeholder = try await elements.messageBodyField.placeholderValue()
                return .text(LocalizedStrings.composePlaceholders.contains(placeholder) ? "compose" : "other")
            },
            .init(name: "thread/messageContainerCells") {
                .elements(try MessagesAppElements.messageContainerCells(in: requireTranscript()))
            },
            .init(name: "thread/snapshotBackedMessageContainerCells") {
                .elements(Array(try MessagesAppElements.snapshotBackedMessageContainerCells(in: requireTranscript())))
            },
            .init(name: "thread/customActionNames") {
                .text("cells=\(MessagesAppElements.customActionNames(in: try requireTranscript()).count)")
            },
            .init(name: "thread/firstMessageCell") {
                .element(try MessagesAppElements.firstMessageCell(in: requireTranscript()))
            },
            .init(name: "thread/firstSelectedMessageCell (if present)", optional: true) {
                .element(try MessagesAppElements.firstSelectedMessageCell(in: requireTranscript()))
            },
            .init(name: "thread/threadActivityCells") {
                .elements(try MessagesAppElements.threadActivityCells(in: requireTranscript()))
            },
            .init(name: "thread/activityObservation") {
                .text("\(MessagesController.activityObservation(in: try requireTranscript()))")
            },
            .init(name: "thread/notifyAnywayButton (if present)", optional: true) { .element(try await elements.notifyAnywayButton) },
            // iOS content and window chrome
            .init(name: "thread/iOSContentGroup") { .element(try await elements.iOSContentGroup) },
            .init(name: "thread/iOSContentGroupFirstChild") { .element(try await elements.iOSContentGroupFirstChild) },
            .init(name: "thread/splitter (if present)", optional: true) { .element(try await elements.splitter) },
            .init(name: "thread/alertSheet (if present)", optional: true) { .element(try await elements.alertSheet) },
            .init(name: "thread/menu bar item toggleHideAlerts:") {
                .element(try await elements.conversationMenuItem("toggleHideAlerts:"))
            },
            // Wrapper overhead: the same reads through raw HIServices and through BetterSwiftAX.
            .init(name: "lib/raw AXSections") { .text(axBenchRawCount(window, "AXSections")) },
            .init(name: "lib/sections()") { .text("count=\(try window.sections().count)") },
            .init(name: "lib/raw AXChildren (transcript)") { .text(axBenchRawCount(try requireTranscript(), kAXChildrenAttribute)) },
            .init(name: "lib/children() (transcript)") { .elements(try requireTranscript().children()) },
            .init(name: "lib/raw AXIdentifier x sections") {
                let sections = try window.sections().compactMap { $0["SectionObject"].flatMap { Accessibility.Element(erased: $0) } }
                for section in sections { _ = axBenchRawCount(section, kAXIdentifierAttribute) }
                return .text("count=\(sections.count)")
            },
            .init(name: "lib/identifier() x sections") {
                let sections = try window.sections().compactMap { $0["SectionObject"].flatMap { Accessibility.Element(erased: $0) } }
                for section in sections { _ = try? section.identifier() }
                return .text("count=\(sections.count)")
            },
            // Library-level traversals over the main window
            .init(name: "thread/recursiveChildren (main window)") {
                var count = 0
                for _ in window.recursiveChildren() { count += 1 }
                return .text("count=\(count)")
            },
            .init(name: "thread/dumpXML (main window, depth 10)") {
                var buffer = ""
                try window.dumpXML(
                    to: &buffer, maxDepth: 10, excludingPII: true, includeActions: false,
                    includeSections: true, adaptiveDroppedAttributeRetry: true
                )
                return .text("dumped")
            },
        ]
    }

    /// With a message selected: what withMessageCell resolves before reacting, replying, or undoing.
    private func messageProbes(transcript: Accessibility.Element, selected: Accessibility.Element) -> [AXBenchProbe] {
        [
            .init(name: "message/firstSelectedMessageCell") {
                .element(try MessagesAppElements.firstSelectedMessageCell(in: transcript))
            },
            .init(name: "message/selected cell isInViewport") { .text("\(selected.isInViewport)") },
            .init(name: "message/selected cell actions") {
                let actions = try selected.supportedActions()
                return .text("count=\(actions.count) react=\(actions.contains(where: MessagesAppElements.isReactAction))")
            },
            .init(name: "message/selected cell role+identifier") {
                _ = try? selected.role()
                _ = try? selected.identifier()
                return .text("read")
            },
            .init(name: "message/messageContainerCells") {
                .elements(try MessagesAppElements.messageContainerCells(in: transcript))
            },
            // withMessageCell's axOffset != 0 path: locate the selected container among all of them by frame.
            .init(name: "message/axOffset 1 target cell") {
                .element(try MessagesAppElements.messageCell(atOffset: 1, from: selected, in: transcript))
            },
            // ax-bench:new-api-begin
            .init(name: "check/axOffset walk agrees with full scan") {
                // Every offset that the full scan can resolve, in both directions, plus one past each end.
                let cells = try MessagesAppElements.messageContainerCells(in: transcript)
                var mismatches: [Int] = []
                for offset in -cells.count...cells.count where offset != 0 {
                    let walk = try? MessagesAppElements.messageCell(atOffset: offset, from: selected, in: transcript)
                    let scan = try? axBenchOffsetFullScan(offset, from: selected, in: transcript)
                    if walk != scan { mismatches.append(offset) }
                }
                return .text(mismatches.isEmpty ? "same for offsets ±\(cells.count)" : "DIFFERENT at offsets \(mismatches)")
            },
            // ax-bench:new-api-end
        ]
    }

    /// With the reply overlay open: what overlay reactions and replies use.
    private func replyProbes(elements: MessagesAppElements, reply: Accessibility.Element) -> [AXBenchProbe] {
        [
            .init(name: "reply/replyTranscriptView") { .element(try await elements.replyTranscriptView) },
            .init(name: "reply/closeReplyTranscriptView check (open)") { .element(await elements.openReplyTranscriptView) },
            // ax-bench:new-api-begin
            .init(name: "check/openReplyTranscriptView agrees (open)") {
                let fast = await elements.openReplyTranscriptView
                let full = try? await elements.replyTranscriptView
                return .text(fast != nil && fast == full ? "same" : "DIFFERENT (fast=\(fast != nil), full=\(full != nil))")
            },
            // ax-bench:new-api-end
            .init(name: "reply/transcriptView (if present)", optional: true) { .element(try await elements.transcriptView) },
            .init(name: "reply/firstMessageCell") { .element(try MessagesAppElements.firstMessageCell(in: reply)) },
            .init(name: "reply/customActionNames") { .text("cells=\(MessagesAppElements.customActionNames(in: reply).count)") },
            .init(name: "reply/messageBodyField placeholder") {
                let placeholder = try await elements.messageBodyField.placeholderValue()
                return .text(LocalizedStrings.composePlaceholders.contains(placeholder) ? "compose" : "reply")
            },
        ]
    }

    /// With the tapback picker open: what setReaction uses to find its button.
    private func tapbackProbes(elements: MessagesAppElements) -> [AXBenchProbe] {
        [
            .init(name: "tapback/iOSContentGroupFirstChild") { .element(try await elements.iOSContentGroupFirstChild) },
            .init(name: "tapback/reactionsView") { .element(try await elements.reactionsView) },
            .init(name: "tapback/tapbackPickerCollectionView") { .element(try await elements.tapbackPickerCollectionView) },
            .init(name: "tapback/tapback buttons by identifier") {
                let buttons = try await elements.tapbackPickerCollectionView.children()
                let identified = buttons.filter { (try? $0.identifier()) != nil }
                return .text("count=\(buttons.count) identified=\(identified.count)")
            },
            .init(name: "tapback/reactButtons") { .elements(try await elements.reactButtons) },
            .init(name: "tapback/addCustomEmojiReactionButton") { .element(try await elements.addCustomEmojiReactionButton) },
        ]
    }

    // MARK: Helpers

    private func openAndWait<T>(
        _ link: MessagesDeepLink,
        _ description: String,
        _ condition: () async -> T?
    ) async throws -> T {
        try MessagesInstanceTarget.sendDeepLink(try link.url(), to: app)
        return try await waitFor(description, timeout: 5, condition)
    }

    /// Lets animations and layout from a state change finish before timing starts. Without it, a build
    /// that reaches the state sooner starts measuring earlier in the transition and looks slower.
    private func settle() async throws {
        try await Task.sleep(forTimeInterval: 1.0)
    }

    private func waitFor<T>(_ description: String, timeout: TimeInterval, _ condition: () async -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = await condition() { return value }
            try await Task.sleep(forTimeInterval: 0.1)
        }
        throw ErrorMessage("timed out after \(Int(timeout))s waiting for \(description)")
    }

    private func measure(_ probe: AXBenchProbe) async -> AXBenchResult {
        for _ in 0..<config.warmup {
            _ = try? await probe.run()
        }
        var result = AXBenchResult(name: probe.name)
        var firstElement: Accessibility.Element??
        for _ in 0..<config.iterations {
            let start = DispatchTime.now().uptimeNanoseconds
            let outcome: Result<AXBenchOutcome, Error>
            do {
                outcome = .success(try await probe.run())
            } catch {
                outcome = probe.optional ? .success(.text("absent")) : .failure(error)
            }
            result.samplesMs.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            switch outcome {
            case .success(let outcome):
                let found = fingerprint(outcome)
                result.fingerprints[probe.optional && found == "nil" ? "absent" : found, default: 0] += 1
                if case .element(let element) = outcome {
                    if let firstElement {
                        if firstElement != element { result.sameElement = false }
                    } else {
                        firstElement = .some(element)
                    }
                }
            case .failure(let error):
                result.failures += 1
                if result.firstError == nil { result.firstError = String(describing: error) }
            }
        }
        return result
    }
}

private func fingerprint(_ outcome: AXBenchOutcome) -> String {
    switch outcome {
    case .element(let element):
        return element.map(fingerprint) ?? "nil"
    case .elements(let elements):
        return "count=\(elements.count)"
    case .text(let text):
        return text
    }
}

/// Role, subrole, and identifier, read one attribute at a time so fingerprints don't depend on the
/// batch paths being benchmarked. Identifiers with digits (e.g. GUID-bearing cell IDs) are dropped.
private func fingerprint(_ element: Accessibility.Element) -> String {
    var parts = [(try? element.role()) ?? "?"]
    if let subrole = try? element.subrole() { parts.append(subrole) }
    if let identifier = try? element.identifier(), !identifier.isEmpty {
        let structural = identifier.count <= 48 && identifier.allSatisfy { $0.isLetter || "_.-".contains($0) }
        parts.append("#" + (structural ? identifier : "<id>"))
    }
    return parts.joined(separator: " ")
}

/// Reads one attribute with raw `AXUIElementCopyAttributeValue`, for comparing against the wrapper.
private func axBenchRawCount(_ element: Accessibility.Element, _ attribute: String) -> String {
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(element.raw, attribute as CFString, &value) == .success, let value else { return "error" }
    return (value as? [AnyObject]).map { "count=\($0.count)" } ?? "value"
}

/// withMessageCell's original axOffset lookup: filter every container cell, then index by the selected
/// container's frame. The reference that `MessagesAppElements.messageCell(atOffset:from:in:)` must match.
private func axBenchOffsetFullScan(
    _ offset: Int,
    from selected: Accessibility.Element,
    in transcript: Accessibility.Element
) throws -> Accessibility.Element {
    let containerFrame = try selected.parent().frame()
    let containerCells = try MessagesAppElements.messageContainerCells(in: transcript)
    guard let idx = containerCells.firstIndex(where: { (try? $0.frame()) == containerFrame }) else {
        throw ErrorMessage("Could not find target message cell")
    }
    let targetIndex = idx - offset
    guard targetIndex >= 0, targetIndex < containerCells.count else {
        throw ErrorMessage("Desired index \(targetIndex) is out of bounds (array count: \(containerCells.count))")
    }
    return try containerCells[targetIndex].children[0]
}
