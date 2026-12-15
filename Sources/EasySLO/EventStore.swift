import Foundation
import SQLite3

/// Owned by the SDK's serial worker.
final class EventStore {
    struct Row {
        let id: String
        let payload: String
    }

    private let database: OpaquePointer

    init(file: URL) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw StorageError.sqlite(result)
        }
        database = handle

        try execute("PRAGMA busy_timeout = 1000")
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS queue (
                    id TEXT PRIMARY KEY, payload TEXT NOT NULL, created REAL NOT NULL, bytes INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS queue_created ON queue(created);
                CREATE TABLE IF NOT EXISTS identity (id INTEGER PRIMARY KEY, customer TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS totals (id INTEGER PRIMARY KEY, events INTEGER NOT NULL, bytes INTEGER NOT NULL);
                INSERT OR IGNORE INTO totals SELECT 1, COUNT(*), COALESCE(SUM(bytes), 0) FROM queue;
                CREATE TRIGGER IF NOT EXISTS queued AFTER INSERT ON queue BEGIN
                    UPDATE totals SET events = events + 1, bytes = bytes + NEW.bytes WHERE id = 1;
                END;
                CREATE TRIGGER IF NOT EXISTS dequeued AFTER DELETE ON queue BEGIN
                    UPDATE totals SET events = events - 1, bytes = bytes - OLD.bytes WHERE id = 1;
                END;
                """)
            try statement("INSERT OR IGNORE INTO identity VALUES (1, ?)") { statement in
                try bind(UUID().uuidString.lowercased(), to: 1, in: statement)
                try check(sqlite3_step(statement), expecting: SQLITE_DONE)
            }
        }
    }

    deinit {
        sqlite3_close(database)
    }

    func customerID() throws -> String {
        try statement("SELECT customer FROM identity WHERE id = 1") { statement in
            try check(sqlite3_step(statement), expecting: SQLITE_ROW)
            return column(0, in: statement)
        }
    }

    func append(_ row: Row, at date: Date) throws -> Int {
        try transaction {
            try statement("INSERT INTO queue VALUES (?, ?, ?, ?)") { statement in
                try bind(row.id, to: 1, in: statement)
                try bind(row.payload, to: 2, in: statement)
                try check(sqlite3_bind_double(statement, 3, date.timeIntervalSince1970))
                try check(sqlite3_bind_int(statement, 4, Int32(row.payload.utf8.count)))
                try check(sqlite3_step(statement), expecting: SQLITE_DONE)
            }
            var dropped = 0
            if try overCapacity() {
                try execute("UPDATE totals SET events=(SELECT COUNT(*) FROM queue), bytes=(SELECT COALESCE(SUM(bytes),0) FROM queue) WHERE id=1")
            }
            while try overCapacity() {
                try execute("""
                    DELETE FROM queue WHERE rowid IN (
                        SELECT rowid FROM queue ORDER BY created, rowid LIMIT 100
                    )
                    """)
                let removed = Int(sqlite3_changes(database))
                guard removed > 0, dropped <= 10000 else { throw StorageError.sqlite(SQLITE_CORRUPT) }
                dropped += removed
            }
            return dropped
        }
    }

    func expire(before date: Date) throws -> Int {
        try statement("DELETE FROM queue WHERE created < ?") { statement in
            try check(sqlite3_bind_double(statement, 1, date.timeIntervalSince1970))
            try check(sqlite3_step(statement), expecting: SQLITE_DONE)
            return Int(sqlite3_changes(database))
        }
    }

    func count() throws -> Int {
        try statement("SELECT events FROM totals WHERE id = 1") { statement in
            try check(sqlite3_step(statement), expecting: SQLITE_ROW)
            return Int(sqlite3_column_int(statement, 0))
        }
    }

    func read(limit: Int) throws -> [Row] {
        try statement("SELECT id, payload FROM queue ORDER BY created, rowid LIMIT ?") { statement in
            try check(sqlite3_bind_int(statement, 1, Int32(limit)))
            var rows: [Row] = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                rows.append(Row(id: column(0, in: statement), payload: column(1, in: statement)))
                status = sqlite3_step(statement)
            }
            try check(status, expecting: SQLITE_DONE)
            return rows
        }
    }

    func remove(ids: [String]) throws {
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        try statement("DELETE FROM queue WHERE id IN (\(placeholders))") { statement in
            for (index, id) in ids.enumerated() {
                try bind(id, to: Int32(index + 1), in: statement)
            }
            try check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
    }

    private func overCapacity() throws -> Bool {
        try statement("SELECT events > 10000 OR bytes > 10485760 FROM totals WHERE id = 1") { statement in
            try check(sqlite3_step(statement), expecting: SQLITE_ROW)
            return sqlite3_column_int(statement, 0) != 0
        }
    }

    private func transaction<T>(_ operation: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try operation()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(database, sql, nil, nil, nil))
    }

    private func statement<T>(_ sql: String, _ operation: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &handle, nil))
        guard let handle else { throw StorageError.sqlite(SQLITE_ERROR) }
        defer { sqlite3_finalize(handle) }
        return try operation(handle)
    }

    private func bind(_ value: String, to index: Int32, in statement: OpaquePointer) throws {
        // SQLITE_TRANSIENT asks SQLite to copy the Swift string.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try check(sqlite3_bind_text(statement, index, value, -1, transient))
    }

    private func column(_ index: Int32, in statement: OpaquePointer) -> String {
        sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
    }

    private func check(_ result: Int32, expecting expected: Int32 = SQLITE_OK) throws {
        guard result == expected else { throw StorageError.sqlite(result) }
    }

    private enum StorageError: Error {
        case sqlite(Int32)
    }
}
