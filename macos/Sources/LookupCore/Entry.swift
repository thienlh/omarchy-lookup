import Foundation

/// A dictionary body, parsed into what the renderer needs. Most bodies are
/// `@headword /ipa/` followed by `*` part-of-speech, `-` definition and `=`
/// example lines; the Japanese one is plain text.
public struct Entry: Equatable, Sendable {
    public enum Line: Equatable, Sendable {
        case partOfSpeech(String)
        case heading(String)
        case definition(String)
        case example(String, translation: String?)
        case text(String)
    }

    public let dictionary: String
    public let headword: String
    public let ipa: String?
    public let reading: String?
    public let lines: [Line]

    public init(dictionary: String, headword: String, ipa: String?, reading: String? = nil, lines: [Line]) {
        self.dictionary = dictionary
        self.headword = headword
        self.ipa = ipa
        self.reading = reading
        self.lines = lines
    }

    public init(_ hit: Hit) {
        if let prebuilt = hit.entry {
            self = prebuilt
            return
        }
        dictionary = hit.dictionary
        headword = hit.word
        var ipa: String?
        var lines: [Line] = []
        for raw in hit.body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let s = String(raw).trimmingTrailingWhitespace()
            if s.hasPrefix("@") {
                // Compact entries put the whole definition on the headword
                // line: "@tết âm lịch - Lunar New Year". Dropping it lost them.
                var head = String(s.dropFirst())
                if head.lowercased().hasPrefix(hit.word.lowercased()) {
                    head = String(head.dropFirst(hit.word.count))
                }
                if let slash = head.range(of: #"/([^/]+)/"#, options: .regularExpression) {
                    ipa = String(head[slash].dropFirst().dropLast())
                    head.removeSubrange(slash)
                }
                // Only a definition is rescued. The other trailing text on
                // these lines is domain labels ("Chuyên ngành kinh tế") on
                // 600k entries, which is a separate decision about senses.
                let extra = head.trimmingCharacters(in: .whitespaces)
                if extra.hasPrefix("-") {
                    lines.append(.definition(extra.trimmingLeading("- ")))
                }
            } else if s.hasPrefix("*") {
                lines.append(.partOfSpeech(s.trimmingLeading("* ")))
            } else if s.hasPrefix("-") {
                lines.append(.definition(s.trimmingLeading("- ")))
            } else if s.hasPrefix("=") {
                let rest = s.dropFirst()
                if let plus = rest.firstIndex(of: "+") {
                    lines.append(.example(
                        rest[..<plus].trimmingCharacters(in: .whitespaces),
                        translation: rest[rest.index(after: plus)...].trimmingCharacters(in: .whitespaces)))
                } else {
                    lines.append(.example(rest.trimmingCharacters(in: .whitespaces), translation: nil))
                }
            } else if !s.isEmpty {
                lines.append(.text(s))
            }
        }
        self.ipa = ipa
        self.reading = nil
        self.lines = lines
    }
}

extension String {
    func trimmingTrailingWhitespace() -> String {
        var s = Substring(self)
        while let last = s.last, last.isWhitespace { s.removeLast() }
        return String(s)
    }

    /// Python's `lstrip(chars)`.
    func trimmingLeading(_ chars: String) -> String {
        String(drop(while: { chars.contains($0) }))
    }
}

/// The plain-text rendering, line for line what `lookup --no-wiki` prints for
/// the offline part. Used by `Lookup --print` and to compare with the Python tool.
public func renderPlain(_ result: SearchResult, hanViet: HanVietEntry? = nil, article: Article? = nil) -> String {
    var out: [String] = []
    if !result.hits.isEmpty && result.matched.lowercased() != result.query.lowercased() {
        out += ["\(result.query) → \(result.matched)", ""]
    }
    if result.hits.isEmpty {
        if article == nil && hanViet == nil {
            out.append("\(result.query) — không tìm thấy / not found")
        }
        if !result.suggestions.isEmpty {
            if !out.isEmpty { out.append("") }
            out.append("Có phải bạn tìm / did you mean:")
            out += result.suggestions.map { "  \($0)" }
        }
        if article == nil && hanViet == nil { return out.joined(separator: "\n") }
        out.append("")
    }
    for hit in result.hits {
        let entry = Entry(hit)
        var head = entry.headword
        if let ipa = entry.ipa {
            head += "  /\(ipa)/"
        } else if let reading = entry.reading {
            head += "  \(reading)"
        }
        out.append("\(head)  [\(entry.dictionary)]")
        for line in entry.lines {
            switch line {
            case .partOfSpeech(let s): out.append(s)
            case .heading(let s): out.append("  \(s)")
            case .definition(let s): out.append("  \(s)")
            case .example(let s, let translation):
                out.append("    \(s)" + (translation.map { " → \($0)" } ?? ""))
            case .text(let s): out.append("  \(s)")
            }
        }
        out.append("")
    }
    if let hanViet {
        var head = result.query
        if !hanViet.reading.isEmpty { head += "  âm: \(hanViet.reading)" }
        out.append("\(head)  [Hán-Việt]")
        if !hanViet.chars.isEmpty { out.append("  " + hanViet.chars.joined(separator: " ")) }
        for sense in hanViet.senses {
            out.append(sense.source)
            out += sense.meaning.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { "  \($0)" }
        }
        out += ["  \(hanViet.url.absoluteString)", ""]
    }
    if let article {
        out.append("\(article.title)  [Wikipedia]")
        out.append("  \(article.extract)")
        out.append("  CC BY-SA 4.0 · \(article.url.absoluteString)")
    }
    var text = out.joined(separator: "\n")
    while let last = text.last, last.isWhitespace { text.removeLast() }
    return text
}
