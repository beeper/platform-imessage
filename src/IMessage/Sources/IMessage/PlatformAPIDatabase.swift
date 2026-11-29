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
        // Returning the dropped connections releases them after the lock is released.
        let (_, watcher) = locked { () -> ([IMDatabase], IMDatabase?) in
            state.generation &+= 1
            if state.indexState == .ready {
                state.indexState = .needed
            }
            let dropped = (state.idle, state.watcherDatabase)
            state.idle = []
            state.watcherDatabase = nil
            condition.broadcast()
            return dropped
        }

        watcher?.stopListeningForChanges()
    }

    private func checkout() throws -> (IMDatabase, UInt64) {
        condition.lock()
        while true {
            let generation = state.generation
            if let db = state.idle.popLast() {
                state.checkedOut += 1
                condition.unlock()
                return (db, generation)
            }

            if state.checkedOut < maxConnections, state.indexState != .creating {
                state.checkedOut += 1
                let createIndexes = claimIndexCreation()
                condition.unlock()

                do {
                    return (try openConnection(createIndexes: createIndexes, generation: generation), generation)
                } catch {
                    locked {
                        state.checkedOut -= 1
                        condition.broadcast()
                    }
                    throw error
                }
            }

            condition.wait()
        }
    }

    private func checkin(_ db: IMDatabase, generation: UInt64) {
        locked {
            state.checkedOut -= 1
            if state.generation == generation {
                state.idle.append(db)
            }
            condition.broadcast()
        }
    }

    private func ensureWatcherDatabase() throws -> IMDatabase {
        condition.lock()
        while true {
            if let watcher = state.watcherDatabase {
                condition.unlock()
                return watcher
            }

            if !state.creatingWatcher, state.indexState != .creating {
                state.creatingWatcher = true
                let createIndexes = claimIndexCreation()
                let generation = state.generation
                condition.unlock()

                defer {
                    locked {
                        state.creatingWatcher = false
                        condition.broadcast()
                    }
                }
                let db = try openConnection(createIndexes: createIndexes, generation: generation)
                locked {
                    if state.generation == generation {
                        state.watcherDatabase = db
                    }
                }
                return db
            }

            condition.wait()
        }
    }

    /// Must be called with the lock held. Returns whether the caller should create indexes.
    private func claimIndexCreation() -> Bool {
        guard state.indexState == .needed else { return false }
        state.indexState = .creating
        return true
    }

    /// Opens a connection outside the lock, finishing the index-creation claim if the caller holds it.
    private func openConnection(createIndexes: Bool, generation: UInt64) throws -> IMDatabase {
        guard createIndexes else { return try makeDatabase(false) }

        var succeeded = false
        defer {
            locked {
                state.indexState = succeeded && state.generation == generation ? .ready : .needed
                condition.broadcast()
            }
        }
        let db = try makeDatabase(true)
        succeeded = true
        return db
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        condition.lock()
        defer { condition.unlock() }
        return try body()
    }

    private enum IndexState {
        case needed, creating, ready
    }

    private struct State {
        var idle: [IMDatabase] = []
        var checkedOut = 0
        var watcherDatabase: IMDatabase?
        var indexState = IndexState.needed
        var creatingWatcher = false
        var generation: UInt64 = 0
    }
}
