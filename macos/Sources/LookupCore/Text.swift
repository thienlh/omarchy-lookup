import Foundation

/// Lowercase, strip combining marks, fold đ. Index and query both go through
/// this, so "nghien cuu" finds "nghiên cứu".
public func normalize(_ s: String) -> String {
    let lowered = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var out = String.UnicodeScalarView()
    for scalar in lowered.decomposedStringWithCanonicalMapping.unicodeScalars
    where scalar.properties.canonicalCombiningClass == .notReordered {
        out.append(scalar == "đ" ? "d" : scalar)
    }
    return String(out)
}

/// A selection often drags along quotes or sentence punctuation.
private let queryJunk = Set(" \t\"'“”‘’.,;:!?()[]{}<>…–—-")

public func cleanQuery(_ text: String) -> String {
    let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    var chars = Substring(collapsed)
    while let first = chars.first, queryJunk.contains(first) { chars.removeFirst() }
    while let last = chars.last, queryJunk.contains(last) { chars.removeLast() }
    return String(chars.prefix(80))
}

/// True when the string is a URL (e.g. a page address copied from a browser
/// when nothing is selected) rather than text to look up in a dictionary.
public func isURL(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          !trimmed.contains(where: { $0.isWhitespace })
    else { return false }
    let lowered = trimmed.lowercased()
    if lowered.hasPrefix("www.") {
        let rest = lowered.dropFirst(4)
        return rest.contains(".") && !rest.hasPrefix(".")
    }
    if let colon = lowered.firstIndex(of: ":"), colon > lowered.startIndex {
        let scheme = lowered[..<colon]
        if let first = scheme.first, first.isASCII, first.isLetter,
           scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".") })
        {
            let after = lowered[lowered.index(after: colon)...]
            if after.hasPrefix("//") {
                return after.count > 2
            }
            if urlSchemesWithoutSlashes.contains(String(scheme)) && !after.isEmpty {
                return true
            }
        }
    }
    // Scheme-less URLs with a path (e.g. "youtube.com/watch?v=..." or "youtu.be/abc").
    if let slash = lowered.firstIndex(of: "/"), slash > lowered.startIndex {
        let host = lowered[..<slash]
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count >= 2,
           let tld = labels.last, tld.count >= 2, tld.allSatisfy({ $0.isASCII && $0.isLetter }),
           labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } })
        {
            return true
        }
    }
    return false
}

private let urlSchemesWithoutSlashes: Set<String> = [
    "mailto", "tel", "about", "data", "javascript", "file", "lookup",
]

/// True when the string is a YouTube URL (full or scheme-less).
public func isYouTubeURL(_ text: String) -> Bool {
    guard isURL(text) else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
    guard let host = URL(string: candidate)?.host?.lowercased() else { return false }
    return host == "youtube.com" || host.hasSuffix(".youtube.com")
        || host == "youtu.be"
        || host == "youtube-nocookie.com" || host.hasSuffix(".youtube-nocookie.com")
}

/// True when a browser window title belongs to a YouTube page (e.g.
/// "Video Title - YouTube", "Video Title - YouTube - Google Chrome", or "(2) YouTube").
/// Rejects unrelated titles where "YouTube" appears mid-title (e.g.
/// "Notes - YouTube - Google Docs" or "YouTube - Wikipedia").
public func isYouTubeWindowTitle(_ title: String) -> Bool {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let segments = splitTitleSegments(trimmed).map { $0.lowercased() }
    guard !segments.isEmpty else { return false }
    if segments.count == 1 {
        return stripNotificationBadge(segments[0]) == "youtube"
    }
    if segments.last == "youtube" {
        return true
    }
    let lastWords = segments.last!.split(whereSeparator: { !$0.isLetter }).map(String.init)
    guard lastWords.contains(where: { browserWindowNames.contains($0) }) else { return false }
    let pageSegment = segments[segments.count - 2]
    let normalized = segments.count == 2 ? stripNotificationBadge(pageSegment) : pageSegment
    return normalized == "youtube"
}

private func splitTitleSegments(_ title: String) -> [String] {
    var parts = [title]
    for separator in [" - ", " — ", " – ", " | "] {
        parts = parts.flatMap { $0.components(separatedBy: separator) }
    }
    return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
}

private func stripNotificationBadge(_ s: String) -> String {
    guard s.hasPrefix("("), let close = s.firstIndex(of: ")") else { return s }
    let inner = s[s.index(after: s.startIndex)..<close]
    guard !inner.isEmpty, inner.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "+") }) else { return s }
    return s[s.index(after: close)...].trimmingCharacters(in: .whitespaces)
}

private let browserWindowNames: Set<String> = [
    "chrome", "safari", "firefox", "arc", "dia", "brave", "edge", "vivaldi", "opera", "orion", "zen", "helium",
]

/// Drop control and format characters from remote text, keeping newlines and
/// tabs. Remote text is shown and copied; it should never carry escapes.
public func stripControl(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        if scalar == "\n" || scalar == "\t" {
            out.append(scalar)
            continue
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned:
            continue
        default:
            out.append(scalar)
        }
    }
    return String(out)
}

/// True if the text contains a Han character, in any CJK block.
public func hasHan(_ text: String) -> Bool {
    text.unicodeScalars.contains { s in
        (0x3400...0x9FFF).contains(s.value) || (0xF900...0xFAFF).contains(s.value)
            || (0x20000...0x3FFFF).contains(s.value)
    }
}

/// True if the text contains Japanese Hiragana or Katakana.
public func hasKana(_ text: String) -> Bool {
    text.unicodeScalars.contains { s in
        (0x3040...0x309F).contains(s.value) || (0x30A0...0x30FF).contains(s.value)
            || (0x31F0...0x31FF).contains(s.value) || (0xFF66...0xFF9F).contains(s.value)
    }
}

/// Percent-encode everything but the RFC 3986 unreserved set, plus `extra`.
/// `CharacterSet.alphanumerics` would let non-ASCII letters through.
func percentEncode(_ s: String, keeping extra: String = "") -> String {
    let allowed = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~" + extra)
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
}

/// Decode HTML character references: numeric ones and the named entities a
/// Vietnamese page actually uses (Latin-1 plus a few typographic ones).
public func htmlUnescape(_ s: String) -> String {
    guard s.contains("&") else { return s }
    var out = ""
    var i = s.startIndex
    while i < s.endIndex {
        let c = s[i]
        guard c == "&", let semi = s[i...].prefix(12).firstIndex(of: ";") else {
            out.append(c)
            i = s.index(after: i)
            continue
        }
        let name = s[s.index(after: i)..<semi]
        var decoded: String?
        if name.hasPrefix("#x") || name.hasPrefix("#X") {
            decoded = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
        } else if name.hasPrefix("#") {
            decoded = UInt32(name.dropFirst(), radix: 10).flatMap(Unicode.Scalar.init).map { String($0) }
        } else {
            decoded = namedEntities[String(name)]
        }
        if let decoded {
            out += decoded
            i = s.index(after: semi)
        } else {
            out.append(c)
            i = s.index(after: i)
        }
    }
    return out
}

private let namedEntities: [String: String] = {
    var table: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "ndash": "–", "mdash": "—", "hellip": "…", "lsquo": "‘", "rsquo": "’",
        "ldquo": "“", "rdquo": "”", "bull": "•", "middot": "·", "euro": "€",
    ]
    // HTML 4 Latin-1, in code point order from U+00A0.
    let latin1 = """
        nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr \
        deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest \
        Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml \
        ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig \
        agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml \
        eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
        """
    for (offset, name) in latin1.split(separator: " ").enumerated() {
        table[String(name)] = String(Unicode.Scalar(UInt32(0xA0 + offset))!)
    }
    return table
}()
