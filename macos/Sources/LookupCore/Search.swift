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
    let exact = try lookupExact(db, form, allowedDictionaries: allowedDictionaries)
    if !exact.isEmpty { return exact }
    return try lookupFolded(db, form, allowedDictionaries: allowedDictionaries)
}

func lookupExact(_ db: Database, _ form: String, allowedDictionaries: Set<String>? = nil) throws -> [Hit] {
    let rows = try db.query("SELECT dict, word, body FROM entries WHERE lword=?", [form.lowercased()])
    return rows
        .filter { allowedDictionaries == nil || allowedDictionaries!.contains($0[0]) }
        .map { Hit(dictionary: $0[0], word: $0[1], body: $0[2]) }
}

func lookupFolded(_ db: Database, _ form: String, allowedDictionaries: Set<String>? = nil) throws -> [Hit] {
    let rows = try db.query("SELECT dict, word, body FROM entries WHERE norm=?", [normalize(form)])
    return rows
        .filter { allowedDictionaries == nil || allowedDictionaries!.contains($0[0]) }
        .map { Hit(dictionary: $0[0], word: $0[1], body: $0[2]) }
}

private let vietnameseIYSwap: [Character: Character] = Dictionary(uniqueKeysWithValues: zip(
    "iìíỉĩịyỳýỷỹỵIÌÍỈĨỊYỲÝỶỸỴ",
    "yỳýỷỹỵiìíỉĩịYỲÝỶỸỴIÌÍỈĨỊ"
))

/// Orthographic i/y variants for Vietnamese open syllables ("đố kị" <-> "đố kỵ",
/// "kĩ năng" <-> "kỹ năng", "qui định" <-> "quy định"). Diphthongs ("ai", "oi",
/// "ui") and closed syllables ("linh") are untouched.
public func vietnameseIYVariants(_ query: String) -> [String] {
    let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
    var swappable: [(index: Int, swapped: String)] = []
    for (idx, token) in tokens.enumerated() {
        let nfc = token.precomposedStringWithCanonicalMapping
        guard nfc.count >= 2, let last = nfc.last, let replacement = vietnameseIYSwap[last] else { continue }
        let stem = String(nfc.dropLast())
        let normStem = normalize(stem)
        guard let prev = normStem.last else { continue }
        if normStem.hasSuffix("qu") || (prev.isLetter && !"aeiouyg".contains(prev)) {
            swappable.append((idx, stem + String(replacement)))
        }
    }
    guard !swappable.isEmpty, swappable.count <= 4 else { return [] }
    var variants: [String] = []
    for mask in 1..<(1 << swappable.count) {
        var parts = tokens
        for (bit, item) in swappable.enumerated() where (mask & (1 << bit)) != 0 {
            parts[item.index] = item.swapped
        }
        variants.append(parts.joined(separator: " "))
    }
    return variants
}

public func search(_ db: Database, _ query: String, allowedDictionaries: Set<String>? = nil) throws -> SearchResult {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    var hits: [Hit] = []
    var formFor: [String: String] = [:]

    func collect(_ found: [Hit], form: String, allowed: Set<String>? = nil) {
        var added = Set<String>()
        for hit in found {
            if let allowed, !allowed.contains(hit.dictionary) { continue }
            if formFor[hit.dictionary] != nil && !added.contains(hit.dictionary) { continue }
            formFor[hit.dictionary] = form
            added.insert(hit.dictionary)
            hits.append(hit)
        }
    }

    // Exact spellings first (original query, then Vietnamese i/y variants) so
    // an exact tone match like "ắc qui" or "chí lý" beats a folded match like
    // "ác quỷ" or "chi li". Single-token ASCII words that already matched an
    // English dictionary ("by", "my", "hi") skip i/y rewriting.
    let exactQ = try lookupExact(db, q, allowedDictionaries: allowedDictionaries)
    collect(exactQ, form: q)
    let matchedEnglish = exactQ.contains { DictionarySpec.englishHeadwords.contains($0.dictionary) }
    let allowIY = !(matchedEnglish && !q.contains(where: \.isWhitespace) && q.allSatisfy(\.isASCII))
    let iyVariants = allowIY ? vietnameseIYVariants(q) : []
    for variant in iyVariants {
        collect(try lookupExact(db, variant, allowedDictionaries: allowedDictionaries),
                form: variant, allowed: DictionarySpec.vietnameseHeadwords)
    }

    // Fall back to diacritic-folded matches only when the exact query had no hit.
    if exactQ.isEmpty {
        collect(try lookupFolded(db, q, allowedDictionaries: allowedDictionaries), form: q)
        for variant in iyVariants {
            collect(try lookupFolded(db, variant, allowedDictionaries: allowedDictionaries),
                    form: variant, allowed: DictionarySpec.vietnameseHeadwords)
        }
    }

    // Each English dictionary also resolves inflections independently: "things"
    // being a headword in one must not stop another from falling back to "thing".
    for form in baseForms(q) {
        collect(try lookup(db, form, allowedDictionaries: allowedDictionaries),
                form: form, allowed: DictionarySpec.englishHeadwords)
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

/// True for ASCII queries with internal uppercase ("xAI") or single-word
/// all-caps ("UI", "TUI") — brands and acronyms that can collide with a
/// Việt-Anh headword via case or diacritic folding.
func hasAcronymOrMixedCase(_ query: String) -> Bool {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty, q.allSatisfy(\.isASCII) else { return false }
    let tokens = q.split(whereSeparator: \.isWhitespace)
    if tokens.contains(where: { token in
        token.dropFirst().contains(where: \.isUppercase) && token.contains(where: \.isLowercase)
    }) {
        return true
    }
    let letters = q.filter(\.isLetter)
    return tokens.count == 1 && letters.count >= 2 && letters.allSatisfy(\.isUppercase)
}

/// English Wikipedia is only worth asking about English words.
///
/// A query that resolved only in a Vietnamese-headword dictionary is a
/// Vietnamese word, and English Wikipedia answers those with whatever article
/// happens to mention them: "lợi ích" returns Colostrum. A query that matched
/// nothing is still worth asking about — that is the "Google" case.
///
/// ASCII mixed-case brands ("xAI") and single-word acronyms ("UI", "TUI") still
/// ask Wikipedia even when case or diacritic folding hits Việt-Anh ("xài", "úi").
public func wantsWikipedia(_ dictionaries: Set<String>, query: String = "") -> Bool {
    dictionaries.isEmpty
        || !dictionaries.isDisjoint(with: DictionarySpec.englishHeadwords)
        || hasAcronymOrMixedCase(query)
}
