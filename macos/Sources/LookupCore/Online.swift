import Foundation

/// Every network request goes through one of these, so tests can stand in a
/// fake and nothing ever reaches the network from the suite.
public typealias Fetcher = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

public let urlSessionFetcher: Fetcher = { request in
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return (data, http)
}

func get(_ url: URL, timeout: TimeInterval, using fetch: Fetcher) async throws -> Data {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    let (data, response) = try await fetch(request)
    guard (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
    return data
}

/// Query strings the way Python's urlencode builds them. URLComponents leaves
/// "+" alone, which the server reads as a space: "C++" would become "C  ".
func queryString(_ items: [(String, String)]) -> String {
    items.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&")
}

// MARK: - Wikipedia

public struct Article: Equatable, Sendable, Codable {
    public let title: String
    public let extract: String
    public let url: URL

    public init(title: String, extract: String, url: URL) {
        self.title = title
        self.extract = extract
        self.url = url
    }
}

public enum Wikipedia {
    static let api = "https://en.wikipedia.org/w/api.php"
    /// The section is an extra, so it gets a tight budget and a short extract.
    static let timeout: TimeInterval = 4
    static let extractChars = 600

    /// Always built from the resolved title, never from a URL in the response.
    public static func articleURL(_ title: String) -> URL {
        URL(string: "https://en.wikipedia.org/wiki/" + percentEncode(title.replacingOccurrences(of: " ", with: "_")))!
    }

    public static func summaryURL(_ query: String) -> URL {
        URL(string: api + "?" + queryString([
            // One round trip: search and extract in a single request.
            ("generator", "search"), ("gsrsearch", query), ("gsrnamespace", "0"), ("gsrlimit", "1"),
            ("prop", "extracts|pageprops"), ("ppprop", "disambiguation"),
            ("exintro", "1"), ("explaintext", "1"), ("exchars", String(extractChars)),
            ("redirects", "1"),
            ("action", "query"), ("format", "json"), ("formatversion", "2"), ("maxlag", "5"),
        ]))!
    }

    /// Top article for a query, or nil. Never throws: it is an optional extra.
    public static func summary(_ query: String, using fetch: Fetcher = urlSessionFetcher) async -> Article? {
        guard let data = try? await get(summaryURL(query), timeout: timeout, using: fetch) else { return nil }
        return parseSummary(data)
    }

    static func parseSummary(_ data: Data) -> Article? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["error"] == nil,
              let pages = (root["query"] as? [String: Any])?["pages"] as? [[String: Any]],
              let page = pages.first
        else { return nil }
        // "Things may refer to:" says nothing, and the runners-up for an
        // ambiguous word are unrelated: "Stranger Things" for "things".
        if let props = page["pageprops"] as? [String: Any], props["disambiguation"] != nil { return nil }
        guard page["missing"] == nil,
              let title = page["title"] as? String, !title.isEmpty,
              let extract = page["extract"] as? String
        else { return nil }
        let text = stripControl(extract).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return Article(title: stripControl(title), extract: text, url: articleURL(title))
    }
}

// MARK: - hvdic.thivien.net

public struct HanViet: Equatable, Sendable, Codable {
    public struct Sense: Equatable, Sendable, Codable {
        public let source: String
        public let meaning: String
    }

    public var reading: String
    public var chars: [String]
    public var senses: [Sense]
}

/// An entry plus the page it came from.
public struct HanVietEntry: Equatable, Sendable {
    public let reading: String
    public let chars: [String]
    public let senses: [HanViet.Sense]
    public let url: URL
}

/// The offline dictionaries hold no Han characters, so Chinese text is looked
/// up on hvdic.thivien.net. EVERYTHING that knows that site's HTML lives in
/// `parse` and `parseSearch`; if the page changes, fix those, re-capture the
/// fixtures, and bump `parserVersion` so cached entries are discarded.
public enum Hvdic {
    static let pageURL = "https://hvdic.thivien.net/whv/"
    static let searchURL = "https://hvdic.thivien.net/"
    static let timeout: TimeInterval = 4
    public static let parserVersion = 2
    static let cacheLimit = 500
    static let maxSources = 3
    static let maxChars = 600

    /// A reading ("nhất") goes through the search form; their robots.txt
    /// disallows /api/, so never use that.
    public static func url(for query: String) -> URL {
        if hasHan(query) {
            return URL(string: pageURL + percentEncode(query, keeping: "/"))!
        }
        return URL(string: searchURL + "?" + queryString([("Value", query), ("Mode", "1"), ("Type", "3")]))!
    }

    private static func clean(_ fragment: String) -> String {
        var s = fragment.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return stripControl(htmlUnescape(s)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matches(_ pattern: String, _ page: String, dotAll: Bool = false) -> [[String]] {
        let regex = try! NSRegularExpression(pattern: pattern, options: dotAll ? [.dotMatchesLineSeparators] : [])
        let ns = page as NSString
        return regex.matches(in: page, range: NSRange(location: 0, length: ns.length)).map { match in
            (1..<match.numberOfRanges).map { ns.substring(with: match.range(at: $0)) }
        }
    }

    /// Reading and glosses from a character page, or nil if it has neither, so
    /// a redesign degrades to showing nothing rather than junk.
    public static func parse(_ page: String) -> HanViet? {
        let reading = matches(#"Âm Hán Việt:\s*(?:<[^>]+>)*([^<]+)"#, page).first.map { clean($0[0]) } ?? ""
        var senses: [HanViet.Sense] = []
        for groups in matches(
            #"class="hvres-source"[^>]*>(.*?)</p>\s*<div[^>]*class="hvres-meaning[^"]*"[^>]*>(.*?)</div>"#,
            page, dotAll: true)
        {
            let source = clean(groups[0]), meaning = clean(groups[1])
            // The same markup carries metadata headings ("Âm đọc khác", "Dị
            // thể"). The actual dictionaries are the ones named "Từ điển ...".
            if source.hasPrefix("Từ điển") && !meaning.isEmpty {
                senses.append(.init(source: source, meaning: String(meaning.prefix(maxChars))))
            }
        }
        if reading.isEmpty && senses.isEmpty { return nil }
        return HanViet(reading: reading, chars: [], senses: Array(senses.prefix(maxSources)))
    }

    /// The same contract, for a search by reading: the page lists each
    /// matching character in a goto-link ("一 nhất") and then the glosses.
    public static func parseSearch(_ page: String) -> HanViet? {
        var chars: [String] = []
        for groups in matches(#"class="hvres-goto-link"[^>]*>([^<]{1,24})</"#, page) {
            let text = stripControl(groups[0]).trimmingCharacters(in: .whitespaces)
            if let head = text.split(separator: " ").first.map(String.init), hasHan(head), !chars.contains(head) {
                chars.append(head)
            }
        }
        guard !chars.isEmpty else { return nil }
        return HanViet(reading: "", chars: chars, senses: parse(page)?.senses ?? [])
    }
}

/// Cached hvdic lookups. A character's reading does not change, so entries
/// never expire; a miss is cached too, so a word with no entry is not
/// refetched. An actor because several lookups can be in flight while typing.
public actor HanVietClient {
    struct CacheFile: Codable {
        struct Item: Codable {
            let query: String
            let entry: HanViet?
        }

        let parser: Int
        var entries: [Item]
    }

    let paths: Paths
    let fetch: Fetcher
    private var syllables: Set<String>?
    private var cache: [CacheFile.Item]?

    public init(paths: Paths, fetch: @escaping Fetcher = urlSessionFetcher) {
        self.paths = paths
        self.fetch = fetch
    }

    /// A single syllable that some Han character is actually read as. Nôm
    /// readings make a few English words ("run", "can") pass too; a wasted,
    /// cached lookup is the better trade than dropping real readings.
    /// ASCII acronyms and mixed-case brands ("UI", "AI", "DAO", "xAI") are
    /// excluded so they can still reach Wikipedia.
    public func isReading(_ query: String) -> Bool {
        guard !query.contains(" "), !hasAcronymOrMixedCase(query), let syllables = loadSyllables() else { return false }
        return syllables.contains(query.lowercased())
    }

    /// Only a successful read is kept. The file is optional at setup, so a
    /// missing one is retried on the next query, and a later rebuild that
    /// writes it takes effect without restarting the app.
    private func loadSyllables() -> Set<String>? {
        if let syllables { return syllables }
        guard let text = try? String(contentsOf: paths.syllables, encoding: .utf8) else { return nil }
        let loaded = Set(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        syllables = loaded
        return loaded
    }

    public func wants(_ query: String) -> Bool {
        // Japanese words with kana (e.g. 食べる) are not Chinese/Hán-Việt.
        guard !hasKana(query) else { return false }
        return hasHan(query) || isReading(query)
    }

    public func entry(_ query: String) async -> HanVietEntry? {
        let byReading = !hasHan(query)
        var entry: HanViet?
        if let cached = loadCache().first(where: { $0.query == query }) {
            entry = cached.entry
        } else {
            guard let data = try? await get(Hvdic.url(for: query), timeout: Hvdic.timeout, using: fetch) else {
                return nil  // a network failure is not cached
            }
            let page = String(decoding: data, as: UTF8.self)
            entry = byReading ? Hvdic.parseSearch(page) : Hvdic.parse(page)
            store(query, entry)
        }
        guard let entry else { return nil }
        return HanVietEntry(reading: entry.reading, chars: entry.chars, senses: entry.senses, url: Hvdic.url(for: query))
    }

    private func loadCache() -> [CacheFile.Item] {
        if let cache { return cache }
        var items: [CacheFile.Item] = []
        if let data = try? Data(contentsOf: paths.hvdicCache),
           let file = try? JSONDecoder().decode(CacheFile.self, from: data),
           file.parser == Hvdic.parserVersion
        {
            items = file.entries
        }
        cache = items
        return items
    }

    private func store(_ query: String, _ entry: HanViet?) {
        var items = loadCache().filter { $0.query != query }
        items.append(.init(query: query, entry: entry))
        items = Array(items.suffix(Hvdic.cacheLimit))
        cache = items
        // Never fatal: the cache is a convenience.
        guard let data = try? JSONEncoder().encode(CacheFile(parser: Hvdic.parserVersion, entries: items)) else { return }
        try? FileManager.default.createDirectory(at: paths.appDir, withIntermediateDirectories: true)
        try? data.write(to: paths.hvdicCache, options: .atomic)
    }
}

// MARK: - Which sources to ask

/// The user's online switches. Both default to on.
public struct OnlineSources: Equatable, Sendable {
    public var wikipedia: Bool
    public var hanViet: Bool

    public init(wikipedia: Bool, hanViet: Bool) {
        self.wikipedia = wikipedia
        self.hanViet = hanViet
    }

    public static let none = OnlineSources(wikipedia: false, hanViet: false)

    /// What Settings saved. The CLI inside the bundle reads the same domain.
    public static func saved(_ defaults: UserDefaults = .standard) -> OnlineSources {
        OnlineSources(
            wikipedia: defaults.object(forKey: "wikipedia") as? Bool ?? true,
            hanViet: defaults.object(forKey: "hanViet") as? Bool ?? true)
    }
}

public struct OnlinePlan: Equatable, Sendable {
    public let hanViet: Bool
    public let wikipedia: Bool

    public init(hanViet: Bool, wikipedia: Bool) {
        self.hanViet = hanViet
        self.wikipedia = wikipedia
    }

    public var any: Bool { hanViet || wikipedia }
}

extension Engine {
    /// Which online sections a lookup gets. Whether the query *is* Hán-Việt is
    /// settled before the switches apply: turning hvdic off must not send 學
    /// to English Wikipedia instead, which has nothing for it.
    public func plan(_ result: SearchResult, sources: OnlineSources) async -> OnlinePlan {
        let isHanViet = await hanViet.wants(result.query)
        return OnlinePlan(
            hanViet: sources.hanViet && isHanViet,
            wikipedia: sources.wikipedia && !isHanViet && !hasKana(result.query)
                && wantsWikipedia(result.dictionaries, query: result.query))
    }
}

// MARK: - Google

public enum Google {
    static let baseURL = "https://www.google.com/search"

    public static func searchURL(for query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: baseURL + "?" + queryString([("q", trimmed)]))
    }
}

// MARK: - Word links

/// Links inside a rendered entry that look up another word rather than open a
/// page. The word is percent-encoded whole, so any text survives: a path-style
/// URL turned "//example.com" into nil and crashed the panel.
public enum WordLink {
    public static let scheme = "lookup-word"

    public static func url(_ word: String) -> URL? {
        URL(string: scheme + ":" + percentEncode(word))
    }

    public static func word(_ url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        return String(url.absoluteString.dropFirst(scheme.count + 1)).removingPercentEncoding
    }
}
