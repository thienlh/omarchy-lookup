import Foundation

/// The offline half of a lookup, plus the decisions about which online
/// sources a query deserves. Offline answers in milliseconds, so the app shows
/// it at once and lets the online sections arrive after.
public final class Engine {
    public let paths: Paths
    public let history: History
    public let hanViet: HanVietClient
    public let systemDictionary: any SystemDictionaryProviding
    public let vietnameseDictionary: any SystemDictionaryProviding
    var db: Database?

    public init(
        paths: Paths = .standard,
        fetch: @escaping Fetcher = urlSessionFetcher,
        systemDictionary: any SystemDictionaryProviding = SystemJapaneseDictionary.shared,
        vietnameseDictionary: any SystemDictionaryProviding = SystemVietnameseDictionary.shared
    ) {
        self.paths = paths
        history = History(url: paths.history)
        hanViet = HanVietClient(paths: paths, fetch: fetch)
        self.systemDictionary = systemDictionary
        self.vietnameseDictionary = vietnameseDictionary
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
        let sqlResult = try LookupCore.search(db!, query, allowedDictionaries: DictionarySpec.indexedNames)
        // Fall back to macOS's built-in Lạc Việt dictionary when StarDict has no hit.
        let lacVietHits = sqlResult.hits.isEmpty ? vietnameseDictionary.lookup(sqlResult.query) : []
        let systemHits = systemDictionary.lookup(sqlResult.query)
        let combined = sqlResult.hits + lacVietHits + systemHits
        if !combined.isEmpty {
            let rank = { (hit: Hit) in DictionarySpec.order[hit.dictionary] ?? DictionarySpec.order.count }
            let sorted = combined.enumerated()
                .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
                .map(\.element)
            let matched: String
            if !sqlResult.hits.isEmpty {
                matched = sqlResult.matched
            } else if let first = lacVietHits.first {
                matched = first.word
            } else {
                matched = systemHits.first?.word ?? sqlResult.query
            }
            return SearchResult(query: sqlResult.query, hits: sorted, suggestions: [], matched: matched)
        }
        let lacVietSuggestions = vietnameseDictionary.suggestions(for: sqlResult.query, limit: 15)
        let systemSuggestions = systemDictionary.suggestions(for: sqlResult.query, limit: 15)
        var seen = Set<String>()
        let merged = (sqlResult.suggestions + lacVietSuggestions + systemSuggestions)
            .filter { seen.insert($0.lowercased()).inserted }
            .sorted { ($0.count, $0) < ($1.count, $1) }
        return SearchResult(
            query: sqlResult.query, hits: [], suggestions: Array(merged.prefix(15)), matched: sqlResult.query)
    }

    public func entryCount() -> Int? {
        guard hasIndex, let db = try? Database(path: paths.database.path, readOnly: true) else { return nil }
        let names = DictionarySpec.indexedNames.sorted()
        let placeholders = (0..<names.count).map { "?\($0 + 1)" }.joined(separator: ", ")
        guard let rows = try? db.query("SELECT count(*) FROM entries WHERE dict IN (\(placeholders))", names) else {
            return nil
        }
        return Int(rows.first?.first ?? "")
    }
}

extension Engine {
    /// The dictionaries holding each word, in dictionary order, for the
    /// right-hand column of a list row. One indexed query per word.
    public func dictionaries(for words: [String]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for word in words {
            var names = Set((try? lookupRows(word)) ?? []).intersection(DictionarySpec.indexedNames)
            if names.isEmpty {
                names.formUnion(vietnameseDictionary.contains(word))
            }
            names.formUnion(systemDictionary.contains(word))
            out[word] = DictionarySpec.displayOrder.filter(names.contains)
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
