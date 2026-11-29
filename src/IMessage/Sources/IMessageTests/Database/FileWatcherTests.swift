import Foundation
@testable import IMDatabase
import Testing

@Test private func fileWatcherClearsFDOnStop() throws {
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("filewatcher-test-\(UUID().uuidString).txt")
    try Data("hello".utf8).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let watcher = FileWatcher(watching: tempFile) { _, _ in }
    try watcher.beginListening()
    #expect(try watcher.hasHardLinks() == true)
    watcher.stopListeningIfNecessary()
    #expect(try watcher.hasHardLinks() == nil)
}
