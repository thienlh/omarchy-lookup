import AppKit
import LookupCore

/// Turns a lookup into styled text, the way Dictionary.app sets an entry:
/// a serif headword, the part of speech in small italics, numbered senses
/// with hanging indents, examples set back beneath them.
struct Renderer {
    private let body = NSFont.systemFont(ofSize: 14)
    private let small = NSFont.systemFont(ofSize: 12)

    private func serif(_ size: CGFloat, _ weight: NSFont.Weight = .semibold) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = base.fontDescriptor.withDesign(.serif) else { return base }
        return NSFont(descriptor: descriptor, size: size) ?? base
    }

    private func italic(_ font: NSFont) -> NSFont {
        NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
    }

    private func paragraph(indent: CGFloat = 0, hanging: CGFloat = 0, before: CGFloat = 0, after: CGFloat = 2)
        -> NSParagraphStyle
    {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = indent
        style.headIndent = indent + hanging
        style.paragraphSpacingBefore = before
        style.paragraphSpacing = after
        style.lineHeightMultiple = 1.12
        if hanging > 0 {
            style.tabStops = [NSTextTab(textAlignment: .left, location: indent + hanging)]
            style.defaultTabInterval = hanging
        }
        return style
    }

    enum EmptyStatus {
        case notFound
        case pressReturn(String)
        case asking(String)
    }

    // MARK: - Sections

    func result(_ result: SearchResult, hanViet: HanVietEntry?, article: Article?,
                emptyStatus: EmptyStatus = .notFound, googleURL: URL? = nil) -> NSAttributedString
    {
        let out = NSMutableAttributedString()
        if !result.hits.isEmpty && result.matched.lowercased() != result.query.lowercased() {
            out.append(line("\(result.query) → \(result.matched)", font: small, color: .secondaryLabelColor,
                            style: paragraph(after: 10)))
        }
        if result.hits.isEmpty {
            if hanViet == nil && article == nil {
                let status = switch emptyStatus {
                case .asking(let sources) where !sources.isEmpty:
                    L("entry.askingSource", "asking %@…", sources)
                case .pressReturn(let sources) where !sources.isEmpty:
                    L("entry.pressReturnToAsk", "press ↩ for %@", sources)
                default:
                    L("entry.notFound", "not found")
                }
                let notFound = NSMutableAttributedString(
                    string: result.query, attributes: [.font: serif(22), .foregroundColor: NSColor.labelColor])
                notFound.append(NSAttributedString(
                    string: "  \(status)\n",
                    attributes: [.font: body, .foregroundColor: NSColor.secondaryLabelColor]))
                notFound.addAttribute(.paragraphStyle, value: paragraph(after: 10), range: NSRange(location: 0, length: notFound.length))
                out.append(notFound)
                if result.suggestions.isEmpty, let googleURL {
                    out.append(source(L("entry.searchGoogle", "Search on Google"), googleURL))
                }
            }
            if !result.suggestions.isEmpty {
                out.append(line(L("entry.didYouMean", "Did you mean"), font: small, color: .secondaryLabelColor,
                                style: paragraph(after: 4)))
                out.append(wordLinks(result.suggestions, style: paragraph(after: 16)))
            }
        }
        for (i, hit) in result.hits.enumerated() {
            out.append(entry(Entry(hit), first: i == 0))
        }
        if let hanViet {
            out.append(hanVietSection(result.query, hanViet, first: out.length == 0))
        }
        if let article {
            out.append(wikipedia(article, first: out.length == 0))
        }
        return out
    }

    private func header(_ word: String, ipa: String?, reading: String? = nil, tag: String, first: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString(
            string: word, attributes: [.font: serif(26), .foregroundColor: NSColor.labelColor])
        if let ipa {
            out.append(NSAttributedString(
                string: "   /\(ipa)/", attributes: [.font: body, .foregroundColor: NSColor.secondaryLabelColor]))
        } else if let reading {
            out.append(NSAttributedString(
                string: "   \(reading)", attributes: [.font: body, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        out.append(NSAttributedString(string: "\n"))
        out.addAttribute(.paragraphStyle, value: paragraph(before: first ? 0 : 22, after: 1),
                         range: NSRange(location: 0, length: out.length))
        out.append(line(tag.uppercased(), font: .systemFont(ofSize: 10, weight: .semibold),
                        color: .tertiaryLabelColor, style: paragraph(after: 8), kern: 0.8))
        return out
    }

    func entry(_ entry: Entry, first: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString:
            header(entry.headword, ipa: entry.ipa, reading: entry.reading, tag: entry.dictionary, first: first))
        var sense = 0
        var idiom = false
        for line in entry.lines {
            switch line {
            case .partOfSpeech(let s):
                sense = 0
                idiom = false
                out.append(self.line(s, font: italic(.systemFont(ofSize: 13, weight: .medium)),
                                     color: .secondaryLabelColor, style: paragraph(before: 6, after: 4)))
            case .heading(let s):
                out.append(self.line(s, font: .systemFont(ofSize: 13.5, weight: .semibold),
                                     color: .labelColor, style: paragraph(before: 6, after: 2)))
            case .definition(let s) where idiom:
                out.append(self.line(s, font: body, color: .labelColor, style: paragraph(indent: 22, after: 3)))
            case .definition(let s):
                sense += 1
                let row = NSMutableAttributedString(
                    string: "\(sense)\t", attributes: [.font: small, .foregroundColor: NSColor.tertiaryLabelColor])
                row.append(NSAttributedString(string: s + "\n", attributes: [.font: body, .foregroundColor: NSColor.labelColor]))
                row.addAttribute(.paragraphStyle, value: paragraph(hanging: 22, after: 3),
                                 range: NSRange(location: 0, length: row.length))
                out.append(row)
            case .example(let s, let translation):
                let row = NSMutableAttributedString(
                    string: s, attributes: [.font: italic(.systemFont(ofSize: 13)), .foregroundColor: NSColor.secondaryLabelColor])
                if let translation, !translation.isEmpty {
                    row.append(NSAttributedString(
                        string: "  →  ", attributes: [.font: small, .foregroundColor: NSColor.tertiaryLabelColor]))
                    row.append(NSAttributedString(
                        string: translation, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]))
                }
                row.append(NSAttributedString(string: "\n"))
                row.addAttribute(.paragraphStyle, value: paragraph(indent: 22, hanging: 12, after: 3),
                                 range: NSRange(location: 0, length: row.length))
                out.append(row)
            case .text(let s) where s.hasPrefix("!") && s.count > 1:
                // Anh-Việt marks idioms with "!"; their meanings follow as "-" lines.
                idiom = true
                out.append(self.line(String(s.dropFirst()), font: .systemFont(ofSize: 14, weight: .semibold),
                                     color: .labelColor, style: paragraph(before: 8, after: 2)))
            case .text(let s):
                out.append(self.line(s, font: body, color: .labelColor, style: paragraph(indent: sense == 0 && !idiom ? 0 : 22, after: 3)))
            }
        }
        return out
    }

    private func hanVietSection(_ query: String, _ entry: HanVietEntry, first: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: header(
            query, ipa: nil,
            tag: entry.reading.isEmpty ? "Hán-Việt" : L("entry.hanVietReading", "Hán-Việt · reading %@", entry.reading),
            first: first))
        if !entry.chars.isEmpty {
            let chars = NSMutableAttributedString()
            for (i, char) in entry.chars.enumerated() {
                if i > 0 { chars.append(NSAttributedString(string: "  ")) }
                var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 24)]
                if let link = WordLink.url(char) {
                    attributes[.link] = link
                    attributes[.toolTip] = L("entry.lookUpWord", "Look up %@", char)
                }
                chars.append(NSAttributedString(string: char, attributes: attributes))
            }
            chars.append(NSAttributedString(string: "\n"))
            chars.addAttribute(.paragraphStyle, value: paragraph(after: 8), range: NSRange(location: 0, length: chars.length))
            out.append(chars)
        }
        for sense in entry.senses {
            out.append(line(sense.source, font: italic(.systemFont(ofSize: 13, weight: .medium)),
                            color: .secondaryLabelColor, style: paragraph(before: 6, after: 4)))
            for meaning in sense.meaning.split(separator: "\n") where !meaning.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(line(String(meaning), font: body, color: .labelColor, style: paragraph(indent: 22, after: 3)))
            }
        }
        out.append(source("hvdic.thivien.net", entry.url))
        return out
    }

    private func wikipedia(_ article: Article, first: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: header(article.title, ipa: nil, tag: "Wikipedia", first: first))
        out.append(line(article.extract, font: body, color: .labelColor, style: paragraph(after: 6)))
        out.append(source(L("entry.readOnWikipedia", "Read on Wikipedia"), article.url, license: "CC BY-SA 4.0"))
        return out
    }

    private func source(_ label: String, _ url: URL, license: String? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString(string: label + " ↗", attributes: [
            .font: small, .link: url, .toolTip: url.absoluteString,
        ])
        if let license {
            out.append(NSAttributedString(string: "  ·  \(license)", attributes: [
                .font: small, .foregroundColor: NSColor.tertiaryLabelColor,
            ]))
        }
        out.append(NSAttributedString(string: "\n"))
        out.addAttribute(.paragraphStyle, value: paragraph(before: 4, after: 4), range: NSRange(location: 0, length: out.length))
        return out
    }

    // MARK: - Empty states

    func recent(_ words: [String]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if words.isEmpty {
            out.append(line(L("entry.empty.title", "Type a word to look it up"), font: body,
                            color: .secondaryLabelColor, style: paragraph(after: 6)))
            out.append(line(
                L("entry.empty.detail",
                  "Or select text anywhere and press the shortcut, or use Services › Look Up in Lookup."),
                font: small, color: .tertiaryLabelColor, style: paragraph(after: 6)))
            return out
        }
        out.append(line(L("panel.list.recent", "Recent"), font: small, color: .secondaryLabelColor, style: paragraph(after: 4)))
        out.append(wordLinks(words, style: paragraph(after: 6)))
        return out
    }

    func message(_ title: String, _ detail: String? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString()
        out.append(line(title, font: .systemFont(ofSize: 14, weight: .medium), color: .labelColor, style: paragraph(after: 6)))
        if let detail {
            out.append(line(detail, font: small, color: .secondaryLabelColor, style: paragraph(after: 6)))
        }
        return out
    }

    // MARK: - Pieces

    private func line(_ text: String, font: NSFont, color: NSColor, style: NSParagraphStyle, kern: CGFloat = 0)
        -> NSAttributedString
    {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        if kern != 0 { attributes[.kern] = kern }
        return NSAttributedString(string: text + "\n", attributes: attributes)
    }

    private func wordLinks(_ words: [String], style: NSParagraphStyle) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (i, word) in words.enumerated() {
            if i > 0 {
                out.append(NSAttributedString(string: "  ·  ", attributes: [.font: body, .foregroundColor: NSColor.tertiaryLabelColor]))
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: body]
            if let link = WordLink.url(word) { attributes[.link] = link }
            out.append(NSAttributedString(string: word, attributes: attributes))
        }
        out.append(NSAttributedString(string: "\n"))
        out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
        return out
    }
}
