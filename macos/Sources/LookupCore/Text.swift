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
