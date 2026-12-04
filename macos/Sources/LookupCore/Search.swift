import Foundation

/// Tried in order, so the most specific ending wins: studies -> study, not studie.
let inflections: [(String, [String])] = [
    ("ies", ["y"]),
    ("ves", ["f", "fe"]),
    ("es", ["", "e"]),
    ("s", [""]),
    ("ing", ["", "e"]),
    ("ed", ["", "e"]),
    ("iest", ["y"]),
    ("ier", ["y"]),
    ("est", ["", "e"]),
    ("er", ["", "e"]),
    ("ly", ["", "e"]),
]

public func baseForms(_ word: String) -> [String] {
    let w = Array(word.lowercased())
    var forms: [String] = []
    for (suffix, replacements) in inflections {
        let s = Array(suffix)
        guard w.count - s.count >= 2, Array(w.suffix(s.count)) == s else { continue }
        let stem = Array(w.prefix(w.count - s.count))
        let last = stem[stem.count - 1]
        let doubled = last == stem[stem.count - 2] && !"aeiou".contains(last)
        for replacement in replacements {
            forms.append(String(stem) + replacement)
            if doubled {  // stopped -> stop, running -> run
                forms.append(String(stem.dropLast()) + replacement)
            }
        }
    }
    var seen = Set<String>()
    let me = String(w)
    return forms.filter { $0.count > 1 && $0 != me && seen.insert($0).inserted }
}

public struct Hit: Equatable, Sendable {
    public let dictionary: String
    public let word: String
    public let body: String
    /// Pre-parsed structured entry (used for macOS Dictionary Services).
    public let entry: Entry?

    public init(dictionary: String, word: String, body: String, entry: Entry? = nil) {
        self.dictionary = dictionary
        self.word = word
        self.body = body
        self.entry = entry
    }
}

public struct SearchResult: Equatable, Sendable {
    public let query: String
    public let hits: [Hit]
    public let suggestions: [String]
    /// The form the highest-priority dictionary matched: "thing" for "things".
    public let matched: String

    public var dictionaries: Set<String> { Set(hits.map(\.dictionary)) }
}

func lookup(_ db: Database, _ form: String, allowedDictionaries: Set<String>? = nil) throws -> [Hit] {
    for (column, argument) in [("lword", form.lowercased()), ("norm", normalize(form))] {
        let rows = try db.query("SELECT dict, word, body FROM entries WHERE \(column)=?", [argument])
        let hits = rows
            .filter { allowedDictionaries == nil || allowedDictionaries!.contains($0[0]) }
            .map { Hit(dictionary: $0[0], word: $0[1], body: $0[2]) }
        if !hits.isEmpty {
            return hits
        }
    }
    return []
}

public func search(_ db: Database, _ query: String, allowedDictionaries: Set<String>? = nil) throws -> SearchResult {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    var hits: [Hit] = []
    var formFor: [String: String] = [:]
    // Each dictionary resolves the word on its own: "things" being a headword
    // in one of them must not stop the others from trying "thing".
    for form in [q] + baseForms(q) {
        for hit in try lookup(db, form, allowedDictionaries: allowedDictionaries) {
            if form != q && !DictionarySpec.englishHeadwords.contains(hit.dictionary) { continue }
            if formFor[hit.dictionary] == nil { formFor[hit.dictionary] = form }
            if formFor[hit.dictionary] == form { hits.append(hit) }
        }
    }
    if !hits.isEmpty {
        // Stable, so entries within a dictionary keep their index order.
        let rank = { (hit: Hit) in DictionarySpec.order[hit.dictionary] ?? DictionarySpec.order.count }
        hits = hits.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
        return SearchResult(query: q, hits: hits, suggestions: [], matched: formFor[hits[0].dictionary]!)
    }
    return SearchResult(query: q, hits: [], suggestions: try suggestions(db, q, allowedDictionaries: allowedDictionaries), matched: q)
}

/// Headwords starting with the query, shortest first. A range over the `norm`
/// index rather than LIKE, which would scan every row on each keystroke. The
/// whole range is ranked before the limit: capping it first kept whatever came
/// first in index order, so "tr" offered "trad" and lost "try". Even a single
/// letter's range ranks in about 40ms.
func suggestions(_ db: Database, _ query: String, allowedDictionaries: Set<String>? = nil) throws -> [String] {
    let prefix = normalize(query)
    guard !prefix.isEmpty else { return [] }
    let rows: [[String]]
    if let allowed = allowedDictionaries, !allowed.isEmpty {
        let names = allowed.sorted()
        let placeholders = (0..<names.count).map { "?\($0 + 3)" }.joined(separator: ", ")
        rows = try db.query(
            """
            SELECT DISTINCT word FROM entries WHERE norm >= ?1 AND norm < ?2 AND dict IN (\(placeholders))
            ORDER BY length(word), word LIMIT 15
            """,
            [prefix, prefix + "\u{10FFFF}"] + names)
    } else {
        rows = try db.query(
            """
            SELECT DISTINCT word FROM entries WHERE norm >= ?1 AND norm < ?2
            ORDER BY length(word), word LIMIT 15
            """,
            [prefix, prefix + "\u{10FFFF}"])
    }
    return rows.map { $0[0] }
}

/// English Wikipedia is only worth asking about English words.
///
/// A query that resolved only in a Vietnamese-headword dictionary is a
/// Vietnamese word, and English Wikipedia answers those with whatever article
/// happens to mention them: "lợi ích" returns Colostrum. A query that matched
/// nothing is still worth asking about — that is the "Google" case.
public func wantsWikipedia(_ dictionaries: Set<String>) -> Bool {
    dictionaries.isEmpty || !dictionaries.isDisjoint(with: DictionarySpec.englishHeadwords)
}
