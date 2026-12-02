import AppKit
import AccessibilityControl
import Darwin
import WindowControl
@testable import IMessage
import IMessageCore
import Testing

// Synchronous AppKit calls run on a worker while the main run loop delivers
// lifecycle notifications. Blocking the main thread leaves cached app state stale.
@MainActor
func runSmokeWorker<Value>(_ operation: @escaping () throws -> Value) throws -> Value {
    let result = Protected<Result<Value, Error>?>()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let completed = Result(catching: operation)
        result.withLock { $0 = completed }
        done.signal()
    }
    while done.wait(timeout: .now()) != .success {
        pumpSmokeRunLoop(for: 0.01)
    }
    return try #require(result.read()).get()
}

// Suspend the main actor while async automation runs. Pumping a nested run loop
// cannot service Swift main-actor jobs while the calling job still owns the executor.
@MainActor
func runSmokeWorker<Value>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try await Task.detached { try await operation() }.value
}

@MainActor
func pumpSmokeRunLoop(for interval: TimeInterval) {
    let deadline = Date().addingTimeInterval(interval)
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
}

@MainActor
func waitForSmoke(_ description: String = "live Messages state", timeout: TimeInterval = 5, _ condition: () throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if try condition() { return }
        try await Task.sleep(forTimeInterval: 0.02)
    }
    try #require(try condition(), Comment(rawValue: "Timed out waiting for \(description)"))
}

func smokeOnscreen(_ window: UInt32) throws -> Bool {
    try Window.listDescriptions(.onScreen).contains { $0.window.raw == window }
}

func smokeFrontmost(_ app: Accessibility.Element) throws -> Bool {
    try app.attribute(Accessibility.Attribute<Bool>.Name(kAXFrontmostAttribute))()
}

/// Every Space containing the window, including the unknown parking Space; nil if unreadable.
func smokeSpaceIDs(forWindow window: UInt32) -> [UInt64]? {
    try? Window(raw: window).currentSpaces(.allOSSpaces).map(\.raw)
}

func smokeActiveSpaceID() -> UInt64? {
    try? Space.active().raw
}

func smokeWindowSpaces(_ window: UInt32) throws -> [UInt64] {
    try #require(smokeSpaceIDs(forWindow: window))
}

func smokePoolSpaceIDs() throws -> Set<UInt64> {
    var result = Set<UInt64>()
    for space in try Space.list(.allOSSpaces) {
        guard space.kind() == .unknown else { continue }
        let values = try space.values() as NSDictionary
        if values["uuid"] as? String == PersistentUnknownSpace.uuid {
            #expect(values["ManagedSpaceID"] == nil)
            result.insert(space.raw)
        }
    }
    return result
}

func smokeManagedSpaceIDs(currentOnly: Bool = false) throws -> Set<UInt64> {
    let topology = try Display.managedSpaces()
    try #require(!topology.isEmpty)
    return Set(topology.flatMap { display -> [UInt64] in
        let current = display.currentSpace.map { [$0] } ?? []
        return currentOnly ? current : display.spaces + current
    })
}

func smokeMessagesPIDs() -> Set<pid_t> {
    Set(NSRunningApplication.runningApplications(withBundleIdentifier: messagesBundleID).map(\.processIdentifier))
}

func smokeProcessExited(_ pid: pid_t) -> Bool {
    kill(pid, 0) == -1 && errno == ESRCH
}

func smokeElements(runningApp app: NSRunningApplication) -> MessagesAppElements {
    MessagesAppElements(runningApp: app, openDeepLink: { deepLink in
        try await MessagesController.openDeepLink(deepLink, targeting: app)
    })
}

@MainActor
func smokeAssertParkedAX(elements: MessagesAppElements, window: UInt32, parking: UInt64) async throws {
    #expect(try smokeWindowSpaces(window) == [parking])
    #expect(try !elements.app.isHidden())
    #expect(try !smokeOnscreen(window))
    let main = try #require(elements.getMainWindow(), "Parking must expose the existing main window through AX")
    #expect(try main.window().raw == window)
    let search = try await runSmokeWorker { try await elements.searchField }
    let original = try #require(try search.value() as? String)
    defer { try? search.value(assign: original) }
    let query = "Beeper parked AX \(UUID().uuidString)"
    try search.value(assign: query)
    try await waitForSmoke("parked AX write/read") { try search.value() as? String == query }
    try search.value(assign: original)
    #expect(try search.value() as? String == original)
}

/// Runs a read-only query against the user's chat.db and returns each row's tab-separated fields.
func smokeQueryChatDB(_ sql: String, purpose: String) throws -> [[Substring]] {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [
        "-readonly", "-separator", "\t",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Messages/chat.db").path,
        sql,
    ]
    process.standardOutput = output
    process.standardError = Pipe()
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0, "\(purpose) requires Messages data access for the terminal")
    return try #require(String(data: data, encoding: .utf8))
        .split(separator: "\n")
        .map { $0.split(separator: "\t", omittingEmptySubsequences: false) }
}
