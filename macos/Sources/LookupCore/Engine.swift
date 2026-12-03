import Foundation

/// The offline half of a lookup, plus the decisions about which online
/// sources a query deserves. Offline answers in milliseconds, so the app shows
/// it at once and lets the online sections arrive after.
public final class Engine {
    public let paths: Paths
    public let history: History
    public let hanViet: HanVietClient
    private var db: Database?

    public init(paths: Paths = .standard, fetch: @escaping Fetcher = urlSessionFetcher) {
        self.paths = paths
        history = History(url: paths.history)
        hanViet = HanVietClient(paths: paths, fetch: fetch)
    }

    public var hasIndex: Bool {
        FileManager.default.fileExists(atPath: paths.database.path)
    }

    /// Drop the open index, e.g. after a rebuild replaced the file.
    public func reopen() {
        db?.close()
        db = nil
    }

    public func search(_ query: String) throws -> SearchResult {
        if db == nil {
            db = try Database(path: paths.database.path, readOnly: true)
        }
        return try LookupCore.search(db!, query)
    }

    public func entryCount() -> Int? {
        guard hasIndex, let db = try? Database(path: paths.database.path, readOnly: true),
              let rows = try? db.query("SELECT count(*) FROM entries")
        else { return nil }
        return Int(rows.first?.first ?? "")
    }
}
