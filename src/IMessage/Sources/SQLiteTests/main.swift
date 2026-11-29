import Foundation
import SQLite
import Testing

@Test func basicQuery() throws {
    let database = try Database(connecting: ":memory:", flags: .readWrite)
    try database.execute(sqlWithoutEscaping: "CREATE TABLE foo (bar TEXT)")
    try database.execute(sqlWithoutEscaping: "INSERT INTO foo VALUES (\"hi\"), (NULL)")

    let stmt = try Statement.prepare(escapedSQL: "SELECT bar FROM foo", for: database)
    let strings = try stmt.mapRowsUntilDone { row in
        try row[0].optional(String.self)
    }
    #expect(strings == ["hi", nil])
}

@Test func optionals() throws {
    let database = try Database(connecting: ":memory:", flags: .readWrite)
    try database.execute(sqlWithoutEscaping: "CREATE TABLE vals (val)")
    try database.execute(sqlWithoutEscaping: "INSERT INTO vals VALUES (NULL)")

    let stmt = try Statement.prepare(escapedSQL: "SELECT val FROM vals", for: database)
    try stmt.stepUntilDone { row in
        #expect(throws: Column.Error.expectedSpecificType(columnIndex: 0, desired: .text, actual: .null, sourceLocation: .anywhere)) {
            try row[0].expect(String.self)
        }
        #expect(throws: Column.Error.expectedSomeNonNull(columnIndex: 0, preference: .integer, sourceLocation: .anywhere)) {
            try row[0].expectConverting(Int.self)
        }

        try #expect(row[0].optional(String.self) == nil)
        try #expect(row[0].optionalConverting(String.self) == nil)
    }
}

@Test func int64IntegersRoundTripExactly() throws {
    let database = try Database(connecting: ":memory:", flags: .readWrite)
    try database.execute(sqlWithoutEscaping: "CREATE TABLE vals (val INTEGER)")
    try database.execute(sqlWithoutEscaping: "INSERT INTO vals VALUES (?)", Int64.max - 1)

    let stmt = try Statement.prepare(escapedSQL: "SELECT val FROM vals", for: database)
    try stmt.stepUntilDone { row in
        try #expect(row[0].expect(Int64.self) == Int64.max - 1)
    }
}

@Test func optionalColumnConversions() throws {
    let database = try Database(connecting: ":memory:", flags: .readWrite)
    let statement = try Statement.prepare(escapedSQL: "SELECT 42, '123', NULL", for: database)
    try statement.stepUntilDone { row in
        try #expect(row[0].optionalConverting(String.self) == "42")
        try #expect(row[1].optionalConverting(Int64.self) == 123)
        try #expect(row[2].optionalConverting(Int64.self) == nil)
        #expect(throws: Column.Error.self) { try row[0].optional(String.self) }
        try #expect(row[0].optional(Int64.self) == 42)
        try #expect(row[2].optional(Int64.self) == nil)
    }
}
