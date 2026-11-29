import Foundation
@testable import IMDatabase
import Testing

@Test private func fsEventsWatcherDeallocatesWithoutRetainCycle() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fsevents-deinit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    weak var weakWatcher: FSEventsWatcher?
    do {
        let watcher = try FSEventsWatcher(watchingPath: tempDir.path) { _, _ in }
        weakWatcher = watcher
        #expect(weakWatcher != nil)
    }
    #expect(weakWatcher == nil)
}
