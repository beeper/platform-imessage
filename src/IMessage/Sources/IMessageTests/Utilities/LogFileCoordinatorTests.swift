import Foundation
@testable import IMessageCore
import Testing

@Test private func logFileCoordinatorRevivesHandleAndAppendsWithoutOverwriting() async throws {
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("log-coordinator-\(UUID().uuidString).log")
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let coordinator = try LogFileCoordinator(url: tempFile)
    await coordinator.emit(line: "first-line")

    // Revive the file handle (e.g. after handle error/rotation) and ensure we seek to EOF
    // and write to the newly revived handle rather than overwriting byte 0.
    try await coordinator.reviveFileHandle()
    await coordinator.emit(line: "second-line")

    let contents = try String(contentsOf: tempFile, encoding: .utf8)
    #expect(contents == "first-line\nsecond-line\n")
}
