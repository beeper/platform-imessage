import Foundation
import IMDatabase
@testable import IMessage
@testable import IMessageCore
import Testing

@Test func platformAPIDatabaseRunsConcurrentReadsInParallel() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }
    try fixture.database.execute(sqlWithoutEscaping: "PRAGMA journal_mode=WAL")
    try fixture.insertMessage(rowID: 1, text: "hello parallel")
    try fixture.insertChatJoin(messageRowID: 1)

    let createdFlags = Protected<[Bool]>([])
    let pool = PlatformAPIDatabase(maxConnections: 3) { createIndexes in
        createdFlags.withLock { $0.append(createIndexes) }
        return try IMDatabase(messagesDataBaseURL: fixture.directory, createIndexes: createIndexes)
    }

    let barrier = NSCondition()
    var arrived = 0
    let targetConcurrency = 3

    let results = try await withThrowingTaskGroup(of: Int.self) { group in
        for _ in 0..<targetConcurrency {
            group.addTask {
                try await onDedicatedThread {
                    try pool.withDatabase { db in
                        barrier.lock()
                        arrived += 1
                        if arrived == targetConcurrency {
                            barrier.broadcast()
                        } else {
                            let deadline = Date().addingTimeInterval(10.0)
                            while arrived < targetConcurrency, Date() < deadline {
                                barrier.wait(until: deadline)
                            }
                        }
                        let reachedAll = arrived == targetConcurrency
                        barrier.unlock()

                        guard reachedAll else {
                            throw ErrorMessage("Concurrent readers did not overlap; arrived=\(arrived)")
                        }
                        return try db.searchMessages(query: "hello parallel").count
                    }
                }
            }
        }

        var counts: [Int] = []
        for try await count in group {
            counts.append(count)
        }
        return counts
    }

    #expect(results == [1, 1, 1])
    let flags = createdFlags.read()
    #expect(flags.count == 3)
    #expect(flags.filter { $0 }.count == 1)
}

@Test func platformAPIDatabaseCapsAndReusesConnections() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }
    try fixture.database.execute(sqlWithoutEscaping: "PRAGMA journal_mode=WAL")
    try fixture.insertMessage(rowID: 1, text: "hello pooled")
    try fixture.insertChatJoin(messageRowID: 1)

    let createdCount = Protected(0)
    let activeCount = Protected(0)
    let peakActive = Protected(0)

    let pool = PlatformAPIDatabase(maxConnections: 2) { createIndexes in
        createdCount.withLock { $0 += 1 }
        return try IMDatabase(messagesDataBaseURL: fixture.directory, createIndexes: createIndexes)
    }

    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<8 {
            group.addTask {
                try await Task.detached(priority: .userInitiated) {
                    try pool.withDatabase { db in
                        let current = activeCount.withLock { count -> Int in
                            count += 1
                            return count
                        }
                        peakActive.withLock { peak in
                            if current > peak { peak = current }
                        }
                        defer {
                            activeCount.withLock { $0 -= 1 }
                        }

                        _ = try db.chat(withGUID: fixture.chatGUID)
                        Thread.sleep(forTimeInterval: 0.02)
                    }
                }.value
            }
        }
        try await group.waitForAll()
    }

    #expect(createdCount.read() <= 2)
    #expect(peakActive.read() <= 2)
    #expect(activeCount.read() == 0)
}

@Test func platformAPIDatabaseRecoversSlotWhenFactoryThrows() throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let createdFlags = Protected<[Bool]>([])
    let pool = PlatformAPIDatabase(maxConnections: 1) { createIndexes in
        let attempt = createdFlags.withLock { flags -> Int in
            flags.append(createIndexes)
            return flags.count
        }
        if attempt == 1 {
            throw ErrorMessage("transient open failure")
        }
        return try IMDatabase(messagesDataBaseURL: fixture.directory, createIndexes: createIndexes)
    }

    #expect(throws: Error.self) {
        try pool.withDatabase { _ in }
    }

    let found = try pool.withDatabase { db in
        try db.chat(withGUID: fixture.chatGUID) != nil
    }
    #expect(found)
    // The failed index-creating open must hand index creation to the next open.
    #expect(createdFlags.read() == [true, true])
}

@Test func platformAPIDatabaseResetDuringIndexCreationRetriesIndexes() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }

    let createdFlags = Protected<[Bool]>([])
    let entered = Protected(false)
    let release = DispatchSemaphore(value: 0)
    let pool = PlatformAPIDatabase(maxConnections: 2) { createIndexes in
        let isFirst = createdFlags.withLock { flags -> Bool in
            flags.append(createIndexes)
            return flags.count == 1
        }
        if isFirst {
            entered.withLock { $0 = true }
            release.wait()
        }
        return try IMDatabase(messagesDataBaseURL: fixture.directory, createIndexes: createIndexes)
    }

    let inFlight = Task {
        try await onDedicatedThread { try pool.withDatabase { _ in } }
    }

    #expect(await eventually { entered.read() })
    pool.stopListeningAndReset()
    release.signal()
    try await inFlight.value

    // Indexes created for the dropped generation don't count; the next open creates them again.
    try pool.withDatabase { _ in }
    #expect(createdFlags.read() == [true, true])
}

@Test func platformAPIDatabaseResetDiscardsInFlightAndReensuresIndexes() async throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }
    try fixture.database.execute(sqlWithoutEscaping: "PRAGMA journal_mode=WAL")

    let createdFlags = Protected<[Bool]>([])
    let pool = PlatformAPIDatabase(maxConnections: 2) { createIndexes in
        createdFlags.withLock { $0.append(createIndexes) }
        return try IMDatabase(messagesDataBaseURL: fixture.directory, createIndexes: createIndexes)
    }

    let entered = Protected(false)
    let release = DispatchSemaphore(value: 0)
    let weakOldDB = Protected<WeakIMDatabaseBox>(WeakIMDatabaseBox())

    let inFlight = Task.detached(priority: .userInitiated) {
        try pool.withDatabase { db in
            weakOldDB.withLock { $0.value = db }
            entered.withLock { $0 = true }
            release.wait()
        }
    }

    #expect(await eventually { entered.read() })
    pool.stopListeningAndReset()
    release.signal()

    try await inFlight.value
    #expect(weakOldDB.read().value == nil)

    _ = try pool.withDatabase { _ in }
    #expect(createdFlags.read() == [true, true])
}

private final class WeakIMDatabaseBox: @unchecked Sendable {
    weak var value: IMDatabase?
}

@Test func platformAPIDatabaseChangeTopicUsesDedicatedWatcherConnection() throws {
    let fixture = try ChatDatabaseFixture()
    defer { fixture.cleanup() }
    try fixture.database.execute(sqlWithoutEscaping: "PRAGMA journal_mode=WAL")

    let createdCount = Protected(0)
    let pool = PlatformAPIDatabase(maxConnections: 1) { createIndexes in
        createdCount.withLock { $0 += 1 }
        return try IMDatabase(messagesDataBaseURL: fixture.directory, createIndexes: createIndexes)
    }

    let topic1 = try pool.changeTopic()
    let topic2 = try pool.changeTopic()
    #expect(topic1 === topic2)
    #expect(createdCount.read() == 1)

    // Querying while the watcher exists uses the query pool without deadlocking.
    let exists = try pool.withDatabase { db in
        try db.chat(withGUID: fixture.chatGUID) != nil
    }
    #expect(exists)
    #expect(createdCount.read() == 2)

    pool.stopListeningAndReset()
    let topic3 = try pool.changeTopic()
    #expect(topic3 !== topic1)
}

/// Runs blocking work on its own thread, so barriers and semaphores never starve Swift's cooperative pool.
private func onDedicatedThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        Thread { continuation.resume(with: Result { try body() }) }.start()
    }
}
