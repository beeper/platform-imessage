import Foundation
import IMDatabase
import IMessageCore
import Logging

private let platformDatabaseLog = Logger(imessageLabel: "platform-api")

final class PlatformAPIDatabase: @unchecked Sendable {
    typealias DatabaseFactory = @Sendable (_ createIndexes: Bool) throws -> IMDatabase

    private let condition = NSCondition()
    private let maxConnections: Int
    private let makeDatabase: DatabaseFactory
    private var state = State()

    init(
        maxConnections: Int = 4,
        makeDatabase: @escaping DatabaseFactory = { createIndexes in
            try IMDatabase(createIndexes: createIndexes)
        }
    ) {
        precondition(maxConnections > 0, "maxConnections must be positive")
        self.maxConnections = maxConnections
        self.makeDatabase = makeDatabase
    }

    func withDatabase<T>(_ action: (IMDatabase) throws -> T) throws -> T {
        let (db, generation) = try checkout()
        defer { checkin(db, generation: generation) }
        return try action(db)
    }

    func changeTopic() throws -> Topic<Void> {
        let db = try ensureWatcherDatabase()

        do {
            try db.beginListeningForChanges()
        } catch {
            // DatabaseTickWaits' backstop polling preserves correctness until a later call retries listener setup.
            platformDatabaseLog.error("failed to begin listening for database changes, using backstop polling until retry: \(error)")
        }
        return db.changes
    }

    func stopListeningAndReset() {
        condition.lock()
        state.generation &+= 1
        state.indexesEnsured = false
        let idle = state.idle
        state.idle.removeAll()
        let watcher = state.watcherDatabase
        state.watcherDatabase = nil
        condition.broadcast()
        condition.unlock()

        watcher?.stopListeningForChanges()
        _ = idle
    }

    private func checkout() throws -> (IMDatabase, UInt64) {
        condition.lock()
        while true {
            if let db = state.idle.popLast() {
                state.checkedOut += 1
                let generation = state.generation
                condition.unlock()
                return (db, generation)
            }

            if state.checkedOut < maxConnections, !state.creatingIndexes {
                let shouldCreateIndexes = !state.indexesEnsured
                if shouldCreateIndexes {
                    state.creatingIndexes = true
                }
                state.checkedOut += 1
                let generation = state.generation
                condition.unlock()

                do {
                    let db = try makeDatabase(shouldCreateIndexes)
                    if shouldCreateIndexes {
                        condition.lock()
                        if state.generation == generation {
                            state.indexesEnsured = true
                        }
                        state.creatingIndexes = false
                        condition.broadcast()
                        condition.unlock()
                    }
                    return (db, generation)
                } catch {
                    condition.lock()
                    state.checkedOut -= 1
                    if shouldCreateIndexes {
                        state.creatingIndexes = false
                        condition.broadcast()
                    } else {
                        condition.signal()
                    }
                    condition.unlock()
                    throw error
                }
            }

            condition.wait()
        }
    }

    private func checkin(_ db: IMDatabase, generation: UInt64) {
        var discarded: IMDatabase?
        condition.lock()
        state.checkedOut -= 1
        if state.generation == generation, state.idle.count < maxConnections {
            state.idle.append(db)
        } else {
            discarded = db
        }
        condition.signal()
        condition.unlock()
        _ = discarded
    }

    private func ensureWatcherDatabase() throws -> IMDatabase {
        condition.lock()
        while true {
            if let watcher = state.watcherDatabase {
                condition.unlock()
                return watcher
            }

            if !state.creatingWatcher, !state.creatingIndexes {
                let shouldCreateIndexes = !state.indexesEnsured
                if shouldCreateIndexes {
                    state.creatingIndexes = true
                }
                state.creatingWatcher = true
                let generation = state.generation
                condition.unlock()

                do {
                    let db = try makeDatabase(shouldCreateIndexes)
                    var discarded: IMDatabase?
                    condition.lock()
                    if state.generation == generation {
                        if shouldCreateIndexes {
                            state.indexesEnsured = true
                        }
                        state.watcherDatabase = db
                    } else {
                        discarded = db
                    }
                    state.creatingWatcher = false
                    if shouldCreateIndexes {
                        state.creatingIndexes = false
                    }
                    condition.broadcast()
                    condition.unlock()
                    discarded?.stopListeningForChanges()
                    return db
                } catch {
                    condition.lock()
                    state.creatingWatcher = false
                    if shouldCreateIndexes {
                        state.creatingIndexes = false
                    }
                    condition.broadcast()
                    condition.unlock()
                    throw error
                }
            }

            condition.wait()
        }
    }

    private struct State {
        var idle: [IMDatabase] = []
        var checkedOut = 0
        var watcherDatabase: IMDatabase?
        var indexesEnsured = false
        var creatingIndexes = false
        var creatingWatcher = false
        var generation: UInt64 = 0
    }
}
