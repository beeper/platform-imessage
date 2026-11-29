import Foundation
@testable import IMDatabase
@testable import IMessage
@testable import IMessageCore
@testable import SQLite
import Testing

/// Mirrors the single-connection `Protected` lock baseline for before/after comparisons.
private final class SingleConnectionDatabaseBaseline: @unchecked Sendable {
    private let state = Protected<IMDatabase?>(nil)
    private let makeDatabase: PlatformAPIDatabase.DatabaseFactory

    init(makeDatabase: @escaping PlatformAPIDatabase.DatabaseFactory) {
        self.makeDatabase = makeDatabase
    }

    func withDatabase<T>(_ action: (IMDatabase) throws -> T) throws -> T {
        try state.withLock { cached in
            let db: IMDatabase
            if let cached {
                db = cached
            } else {
                db = try makeDatabase(true)
                cached = db
            }
            return try action(db)
        }
    }
}

/// Opt-in concurrency benchmark comparing a single mutex-guarded SQLite connection
/// against `PlatformAPIDatabase`'s read-only pool on a 200k-message WAL database.
///
/// Run with:
/// `IMESSAGE_RUN_BENCHMARKS=1 swift test -c release --filter platformAPIDatabaseBenchmark`
@Test(.enabled(if: ProcessInfo.processInfo.environment["IMESSAGE_RUN_BENCHMARKS"] == "1"))
func platformAPIDatabaseBenchmark() async throws {
    let variant = SyntheticChatDatabase.Variant(schema: ChatDatabaseSchema.newest, unread: .heavy)
    let synthetic = try SyntheticChatDatabase.shared(variant)
    // Work on a private copy: the shared fixture is also read by QueryCostTests.
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("imessage-pool-benchmark-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.copyItem(
        at: synthetic.imDatabase.messagesDataDirectory.appendingPathComponent("chat.db"),
        to: directory.appendingPathComponent("chat.db")
    )

    // Enable WAL mode to match real ~/Library/Messages/chat.db.
    let rw = try Database(connecting: directory.appendingPathComponent("chat.db").path, flags: .readWrite)
    try rw.execute(sqlWithoutEscaping: "PRAGMA journal_mode=WAL")
    // Populate attributedBody on 4,000 newest messages so search exercises real decoding.
    let sampleBody = ChatDatabaseFixture.attributedBody("hey let's catch up on the quarterly roadmap tomorrow afternoon")
    try rw.execute(
        sqlWithoutEscaping: "UPDATE message SET attributedBody = ? WHERE ROWID > ?",
        sampleBody,
        SyntheticChatDatabase.messageCount - 4_000
    )

    let factory: PlatformAPIDatabase.DatabaseFactory = { createIndexes in
        try IMDatabase(messagesDataBaseURL: directory, createIndexes: createIndexes)
    }
    let beforeDB = SingleConnectionDatabaseBaseline(makeDatabase: factory)
    let afterDB = PlatformAPIDatabase(maxConnections: 4, makeDatabase: factory)

    // Warm connections & SQLite page cache.
    _ = try beforeDB.withDatabase { try $0.mappedThreadRows(cursor: nil, direction: nil, limit: 20) }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<4 {
            group.addTask {
                try await Task.detached {
                    _ = try afterDB.withDatabase { try $0.mappedThreadRows(cursor: nil, direction: nil, limit: 20) }
                }.value
            }
        }
        try await group.waitForAll()
    }

    typealias WithDB = @Sendable ((IMDatabase) throws -> Void) throws -> Void
    let iterations = 5

    func measure(
        label: String,
        before: () async throws -> (fastMs: Double, totalMs: Double),
        after: () async throws -> (fastMs: Double, totalMs: Double)
    ) async throws {
        var bFast: [Double] = [], bTotal: [Double] = []
        var aFast: [Double] = [], aTotal: [Double] = []
        for _ in 0..<iterations {
            let b = try await before()
            bFast.append(b.fastMs); bTotal.append(b.totalMs)
            let a = try await after()
            aFast.append(a.fastMs); aTotal.append(a.totalMs)
        }
        let bf = bFast.reduce(0, +) / Double(iterations)
        let bt = bTotal.reduce(0, +) / Double(iterations)
        let af = aFast.reduce(0, +) / Double(iterations)
        let at = aTotal.reduce(0, +) / Double(iterations)
        print(String(
            format: "BENCH %-36@ | BEFORE fast=%6.1fms total=%6.1fms | AFTER fast=%6.1fms total=%6.1fms | speedup fast=%.2fx total=%.2fx",
            label as NSString, bf, bt, af, at, bf / max(af, 0.001), bt / max(at, 0.001)
        ))
    }

    // 1. Head-of-line blocking: 1 slow search + 3 fast UI reads launched concurrently.
    func runHeadOfLine(_ withDB: @escaping WithDB) async throws -> (Double, Double) {
        let start = CFAbsoluteTimeGetCurrent()
        let searchStarted = Protected(false)
        let searchTask = Task.detached(priority: .userInitiated) {
            try withDB { db in
                searchStarted.withLock { $0 = true }
                _ = try db.searchMessages(query: "zzzz_not_found_needle", limit: 20)
            }
        }
        _ = await eventually { searchStarted.read() }

        let fastStart = CFAbsoluteTimeGetCurrent()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await Task.detached(priority: .userInitiated) {
                    try withDB { db in _ = try db.mappedThreadRows(cursor: nil, direction: nil, limit: 20) }
                }.value
            }
            group.addTask {
                try await Task.detached(priority: .userInitiated) {
                    try withDB { db in _ = try db.mappedMessageRows(in: SyntheticChatDatabase.chatGUID(1), cursor: nil, direction: nil, limit: 20) }
                }.value
            }
            group.addTask {
                try await Task.detached(priority: .userInitiated) {
                    try withDB { db in _ = try db.isThreadRead(chatGUID: SyntheticChatDatabase.chatGUID(1)) }
                }.value
            }
            try await group.waitForAll()
        }
        let fastMs = (CFAbsoluteTimeGetCurrent() - fastStart) * 1000
        try await searchTask.value
        let totalMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        return (fastMs, totalMs)
    }

    // 2. 4 concurrent searchMessages calls.
    func runParallelSearches(_ withDB: @escaping WithDB) async throws -> (Double, Double) {
        let start = CFAbsoluteTimeGetCurrent()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<4 {
                group.addTask {
                    try await Task.detached(priority: .userInitiated) {
                        try withDB { db in
                            _ = try db.searchMessages(query: "zzzz_not_found_\(i)", limit: 20)
                        }
                    }.value
                }
            }
            try await group.waitForAll()
        }
        let totalMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        return (totalMs, totalMs)
    }

    // 3. 16 concurrent mixed reads (4x getThreads, 8x getMessages, 4x chatStates).
    func runMixedBurst(_ withDB: @escaping WithDB) async throws -> (Double, Double) {
        let start = CFAbsoluteTimeGetCurrent()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<16 {
                group.addTask {
                    try await Task.detached(priority: .userInitiated) {
                        try withDB { db in
                            switch i % 4 {
                            case 0: _ = try db.mappedThreadRows(cursor: nil, direction: nil, limit: 50)
                            case 1: _ = try db.mappedMessageRows(in: SyntheticChatDatabase.chatGUID(1), cursor: nil, direction: nil, limit: 50)
                            case 2: _ = try db.chatStates()
                            default: _ = try db.mappedMessageRows(in: SyntheticChatDatabase.chatGUID(2 + (i % 10)), cursor: nil, direction: nil, limit: 50)
                            }
                        }
                    }.value
                }
            }
            try await group.waitForAll()
        }
        let totalMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        return (totalMs, totalMs)
    }

    try await measure(
        label: "1 slow search + 3 fast UI reads",
        before: { try await runHeadOfLine { try beforeDB.withDatabase($0) } },
        after: { try await runHeadOfLine { try afterDB.withDatabase($0) } }
    )
    try await measure(
        label: "4 concurrent searchMessages",
        before: { try await runParallelSearches { try beforeDB.withDatabase($0) } },
        after: { try await runParallelSearches { try afterDB.withDatabase($0) } }
    )
    try await measure(
        label: "16 concurrent mixed reads burst",
        before: { try await runMixedBurst { try beforeDB.withDatabase($0) } },
        after: { try await runMixedBurst { try afterDB.withDatabase($0) } }
    )
}
