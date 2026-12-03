import Foundation

/// The offline half of a lookup, plus the decisions about which online
/// sources a query deserves. Offline answers in milliseconds, so the app shows
/// it at once and lets the online sections arrive after.
public final class Engine {
    public let paths: Paths
    public let history: History
    public let hanViet: HanVietClient
    var db: Database?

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

extension Engine {
    /// The dictionaries holding each word, in dictionary order, for the
    /// right-hand column of a list row. One indexed query per word.
    public func dictionaries(for words: [String]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for word in words {
            guard let rows = try? lookupRows(word) else { continue }
            let names = Set(rows)
            out[word] = DictionarySpec.all.map(\.name).filter(names.contains)
        }
        return out
    }

    private func lookupRows(_ word: String) throws -> [String] {
        if db == nil {
            db = try Database(path: paths.database.path, readOnly: true)
        }
        return try db!.query("SELECT DISTINCT dict FROM entries WHERE lword=?", [word.lowercased()]).map { $0[0] }
    }
}

/// How many leading characters of `word` the typed `query` covers, compared
/// the way search compares (case and diacritics ignored): "nghien" covers the
/// first six characters of "nghiên cứu". Zero when it is not a prefix.
public func matchedPrefixLength(_ word: String, _ query: String) -> Int {
    let target = normalize(query)
    guard !target.isEmpty else { return 0 }
    var prefix = ""
    for (i, character) in word.enumerated() {
        prefix.append(character)
        let normalized = normalize(prefix)
        if normalized == target { return i + 1 }
        if !target.hasPrefix(normalized) { return 0 }
    }
    return 0
}
