import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A thin wrapper over the SQLite C API: every column here is text.
public final class Database {
    private var handle: OpaquePointer?

    public init(path: String, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        if sqlite3_open_v2(path, &handle, flags, nil) != SQLITE_OK {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open"
            sqlite3_close_v2(handle)
            handle = nil
            throw LookupError.database(message)
        }
    }

    public static func inMemory() throws -> Database {
        try Database(path: ":memory:")
    }

    deinit {
        close()
    }

    public func close() {
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    public func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "exec"
            sqlite3_free(error)
            throw LookupError.database(message)
        }
    }

    public func query(_ sql: String, _ arguments: [String] = []) throws -> [[String]] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(statement, arguments)
        var rows: [[String]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw LookupError.database(message) }
            let columns = sqlite3_column_count(statement)
            rows.append((0..<columns).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            })
        }
        return rows
    }

    /// Run one statement many times inside a single transaction.
    public func insert<S: Sequence>(_ sql: String, rows: S) throws where S.Element == [String] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try execute("BEGIN")
        do {
            for row in rows {
                bind(statement, row)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw LookupError.database(message) }
                sqlite3_reset(statement)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private var message: String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "closed"
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw LookupError.database(message)
        }
        return statement
    }

    private func bind(_ statement: OpaquePointer?, _ arguments: [String]) {
        sqlite3_clear_bindings(statement)
        for (i, argument) in arguments.enumerated() {
            sqlite3_bind_text(statement, Int32(i + 1), argument, -1, SQLITE_TRANSIENT)
        }
    }
}

public enum Index {
    public static let schema = "CREATE TABLE entries(dict TEXT, word TEXT, lword TEXT, norm TEXT, body TEXT)"

    public static func row(_ dictionary: String, _ word: String, _ body: String) -> [String] {
        [dictionary, word, word.lowercased(), normalize(word), body]
    }

    /// Build the index into a temporary file and move it into place, so a
    /// failed build never leaves a half-written index behind.
    public static func build(paths: Paths, progress: (String) -> Void = { _ in }) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.appDir, withIntermediateDirectories: true)
        for dictionary in DictionarySpec.all
        where !fm.fileExists(atPath: paths.base(of: dictionary).path + ".idx") {
            throw LookupError.missingData(paths.base(of: dictionary).path)
        }
        // Each build gets its own file. The first-run panel, Settings and the
        // CLI can all start one; sharing a name let one unlink the other's
        // file mid-write and left no index at all.
        let tmp = paths.database.path + ".\(UUID().uuidString).tmp"
        do {
            let db = try Database(path: tmp)
            defer { db.close() }
            try db.execute("PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF;")
            try db.execute(schema)
            for dictionary in DictionarySpec.all {
                progress(dictionary.name)
                let rows = try StarDict.entries(base: paths.base(of: dictionary))
                    .lazy.map { row(dictionary.name, $0.0, $0.1) }
                try db.insert("INSERT INTO entries VALUES(?,?,?,?,?)", rows: rows)
            }
            try db.execute("CREATE INDEX i_lword ON entries(lword)")
            try db.execute("CREATE INDEX i_norm ON entries(norm)")
        } catch {
            try? fm.removeItem(atPath: tmp)
            throw error
        }
        if rename(tmp, paths.database.path) != 0 {
            throw LookupError.database("rename: \(String(cString: strerror(errno)))")
        }
    }
}
