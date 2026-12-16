import CoreServices
import Foundation

/// A dictionary backed by macOS's built-in Dictionary Services (e.g. Sanseido
/// WISDOM English–Japanese / Japanese–English). Abstracted behind a protocol so
/// tests stay hermetic and never depend on which system assets are installed.
public protocol SystemDictionaryProviding: Sendable {
    /// Whether the built-in dictionary asset is downloaded and queryable.
    var isAvailable: Bool { get }
    /// Human-readable name reported by Dictionary Services, if available.
    var displayName: String? { get }
    /// Exact or lemmatized matches for `query`.
    func lookup(_ query: String) -> [Hit]
    /// Prefix suggestions for `query`, shortest first.
    func suggestions(for query: String, limit: Int) -> [String]
    /// Which dictionary labels (`Anh-Nhật`, `Nhật-Anh`) hold `word`.
    func contains(_ word: String) -> [String]
}

/// No-op provider for hermetic tests that only exercise the StarDict index.
public struct EmptySystemDictionary: SystemDictionaryProviding {
    public init() {}
    public var isAvailable: Bool { false }
    public var displayName: String? { nil }
    public func lookup(_ query: String) -> [Hit] { [] }
    public func suggestions(for query: String, limit: Int) -> [String] { [] }
    public func contains(_ word: String) -> [String] { [] }
}

/// Dynamic bridge to `DictionaryServices.framework` so both Japanese (WISDOM)
/// and Vietnamese–English (Lạc Việt) built-in dictionaries share the lookup
/// plumbing without linking private headers.
final class DictionaryServicesBridge: @unchecked Sendable {
    static let shared = DictionaryServicesBridge()

    private static let frameworkPath =
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/DictionaryServices.framework/DictionaryServices"

    typealias CopyAvailableFn = @convention(c) () -> Unmanaged<CFSet>?
    typealias GetStringFn = @convention(c) (AnyObject) -> Unmanaged<CFString>?
    typealias GetURLFn = @convention(c) (AnyObject) -> Unmanaged<CFURL>?
    typealias CopyRecordsFn = @convention(c) (AnyObject, CFString, Int, Int) -> Unmanaged<CFArray>?
    typealias RecordCopyDataFn = @convention(c) (AnyObject, Int) -> Unmanaged<CFString>?

    struct Symbols {
        let copyAvailable: CopyAvailableFn
        let getIdentifier: GetStringFn
        let getName: GetStringFn
        let getURL: GetURLFn
        let copyRecords: CopyRecordsFn
        let recordCopyData: RecordCopyDataFn
        let recordGetHeadword: GetStringFn
    }

    let symbols: Symbols?

    private init() {
        guard let handle = dlopen(Self.frameworkPath, RTLD_LAZY),
              let sAvail = dlsym(handle, "DCSCopyAvailableDictionaries"),
              let sIdent = dlsym(handle, "DCSDictionaryGetIdentifier"),
              let sName = dlsym(handle, "DCSDictionaryGetName"),
              let sURL = dlsym(handle, "DCSDictionaryGetURL"),
              let sRecords = dlsym(handle, "DCSCopyRecordsForSearchString"),
              let sData = dlsym(handle, "DCSRecordCopyData"),
              let sHead = dlsym(handle, "DCSRecordGetHeadword")
        else {
            symbols = nil
            return
        }
        symbols = Symbols(
            copyAvailable: unsafeBitCast(sAvail, to: CopyAvailableFn.self),
            getIdentifier: unsafeBitCast(sIdent, to: GetStringFn.self),
            getName: unsafeBitCast(sName, to: GetStringFn.self),
            getURL: unsafeBitCast(sURL, to: GetURLFn.self),
            copyRecords: unsafeBitCast(sRecords, to: CopyRecordsFn.self),
            recordCopyData: unsafeBitCast(sData, to: RecordCopyDataFn.self),
            recordGetHeadword: unsafeBitCast(sHead, to: GetStringFn.self))
    }

    func resolve(preferredIdentifier: String, fallbackPrefix: String) -> (AnyObject, String?)? {
        guard let symbols,
              let set = symbols.copyAvailable()?.takeRetainedValue() as? Set<AnyHashable>
        else { return nil }

        var fallback: (AnyObject, String?)?
        var chosen: (AnyObject, String?)?
        for item in set {
            let obj = item as AnyObject
            guard let ident = symbols.getIdentifier(obj)?.takeUnretainedValue() as String? else { continue }
            // A nil URL means the MobileAsset dictionary is not downloaded on disk.
            guard symbols.getURL(obj)?.takeUnretainedValue() != nil else { continue }
            let name = symbols.getName(obj)?.takeUnretainedValue() as String?
            if ident == preferredIdentifier {
                chosen = (obj, name)
                break
            }
            if ident.hasPrefix(fallbackPrefix), fallback == nil {
                fallback = (obj, name)
            }
        }
        return chosen ?? fallback
    }
}

/// Queries Apple's built-in Japanese–English dictionary (Sanseido WISDOM) via
/// `DictionaryServices.framework`. Handles both English → Japanese (`Anh-Nhật`)
/// and Japanese → English (`Nhật-Anh`), including English inflections and
/// Japanese verb/adjective conjugations.
public final class SystemJapaneseDictionary: SystemDictionaryProviding, @unchecked Sendable {
    public static let shared = SystemJapaneseDictionary()

    /// Preferred built-in dictionary bundle identifier on macOS.
    public static let preferredIdentifier = "com.apple.dictionary.ja-en.WISDOM"

    private let lock = NSLock()
    private let bridge = DictionaryServicesBridge.shared
    private var cachedDictionary: AnyObject?
    private var cachedName: String?

    public init() {}

    public var isAvailable: Bool {
        resolveDictionary() != nil
    }

    public var displayName: String? {
        _ = resolveDictionary()
        lock.lock()
        defer { lock.unlock() }
        return cachedName
    }

    /// Re-checks available dictionaries if none was found earlier, so enabling
    /// "Japanese - English" in Dictionary.app takes effect without restarting.
    private func resolveDictionary() -> AnyObject? {
        lock.lock()
        if let cached = cachedDictionary {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let result = bridge.resolve(
            preferredIdentifier: Self.preferredIdentifier,
            fallbackPrefix: "com.apple.dictionary.ja-en.")
        else { return nil }
        lock.lock()
        cachedDictionary = result.0
        cachedName = result.1
        lock.unlock()
        return result.0
    }

    public func lookup(_ query: String) -> [Hit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let symbols = bridge.symbols, let dict = resolveDictionary() else { return [] }
        guard let rawRecords = symbols.copyRecords(dict, q as CFString, 0, 20)?.takeRetainedValue() as? [AnyObject]
        else { return [] }

        var records: [WisdomRecord] = []
        var seenIDs = Set<String>()
        for rec in rawRecords {
            let headword = symbols.recordGetHeadword(rec)?.takeUnretainedValue() as String? ?? q
            if let xml = symbols.recordCopyData(rec, 0)?.takeRetainedValue() as String?, !xml.isEmpty {
                let meta = WisdomParser.metadata(xml)
                let key = meta.id ?? xml
                guard seenIDs.insert(key).inserted else { continue }
                records.append(WisdomRecord(
                    id: meta.id ?? "",
                    title: meta.title ?? Self.cleanHeadword(headword),
                    xml: xml,
                    plainFallback: nil))
            } else if let plain = symbols.recordCopyData(rec, 3)?.takeRetainedValue() as String?, !plain.isEmpty {
                let clean = Self.cleanHeadword(headword)
                guard seenIDs.insert(clean + ":" + plain).inserted else { continue }
                records.append(WisdomRecord(id: "", title: clean, xml: nil, plainFallback: plain))
            }
        }
        let ranked = WisdomParser.selectRecords(records, for: q)
        return ranked.compactMap { record -> Hit? in
            if let xml = record.xml, let entry = WisdomParser.parse(xml) {
                return Hit(dictionary: entry.dictionary, word: entry.headword, body: "", entry: entry)
            }
            if let plain = record.plainFallback {
                let dictName = hasKana(record.title) || hasHan(record.title) ? DictionarySpec.japaneseEnglish : DictionarySpec.englishJapanese
                let entry = Entry(dictionary: dictName, headword: record.title, ipa: nil, reading: nil, lines: [.text(plain)])
                return Hit(dictionary: dictName, word: record.title, body: plain, entry: entry)
            }
            return nil
        }
    }

    public func suggestions(for query: String, limit: Int = 15) -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, limit > 0, let symbols = bridge.symbols, let dict = resolveDictionary() else { return [] }
        guard let rawRecords = symbols.copyRecords(dict, q as CFString, 1, limit * 4)?.takeRetainedValue() as? [AnyObject]
        else { return [] }

        let allowAffix = q.hasPrefix("-")
        var seen = Set<String>()
        var out: [String] = []
        for rec in rawRecords {
            guard let raw = symbols.recordGetHeadword(rec)?.takeUnretainedValue() as String? else { continue }
            let word = Self.cleanHeadword(raw)
            guard !word.isEmpty else { continue }
            if !allowAffix && (word.hasPrefix("-") || word.hasSuffix("-")) { continue }
            if seen.insert(word.lowercased()).inserted {
                out.append(word)
            }
        }
        return Array(out.sorted { ($0.count, $0) < ($1.count, $1) }.prefix(limit))
    }

    public func contains(_ word: String) -> [String] {
        let q = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let symbols = bridge.symbols, let dict = resolveDictionary() else { return [] }
        guard let rawRecords = symbols.copyRecords(dict, q as CFString, 0, 10)?.takeRetainedValue() as? [AnyObject],
              !rawRecords.isEmpty
        else { return [] }
        var found = Set<String>()
        for rec in rawRecords {
            guard let xml = symbols.recordCopyData(rec, 0)?.takeRetainedValue() as String? else { continue }
            let meta = WisdomParser.metadata(xml)
            guard let title = meta.title else { continue }
            let exact = title.caseInsensitiveCompare(q) == .orderedSame
            let head = symbols.recordGetHeadword(rec)?.takeUnretainedValue() as String? ?? ""
            let headClean = Self.cleanHeadword(head)
            guard exact || headClean.caseInsensitiveCompare(q) == .orderedSame else { continue }
            let dictName = (meta.id?.hasPrefix("WDJE") == true) ? DictionarySpec.japaneseEnglish : DictionarySpec.englishJapanese
            found.insert(dictName)
        }
        return [DictionarySpec.englishJapanese, DictionarySpec.japaneseEnglish].filter(found.contains)
    }

    /// Strips the reading bracket from Dictionary Services headwords like
    /// `食べる【たべる】` → `食べる`.
    static func cleanHeadword(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bracket = trimmed.firstIndex(of: "【") {
            let head = String(trimmed[..<bracket]).trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { return head }
        }
        return trimmed
    }
}

// MARK: - WISDOM XML parsing

struct WisdomRecord: Equatable {
    let id: String
    let title: String
    let xml: String?
    let plainFallback: String?
}

/// Pure parser for Sanseido WISDOM XHTML entries returned by macOS Dictionary
/// Services. Separated from `DictionaryServices` calls so unit tests exercise
/// it directly on XML fixtures.
public enum WisdomParser {
    struct Metadata {
        let id: String?
        let title: String?
    }

    static func metadata(_ xml: String) -> Metadata {
        let id = firstMatch(#"<d:entry\b[^>]*\bid="([^"]+)""#, in: xml)
        let title = firstMatch(#"<d:entry\b[^>]*\bd:title="([^"]+)""#, in: xml).map(htmlUnescape)
        return Metadata(id: id, title: title)
    }

    /// Pick the best matching records for `query`:
    /// 1. Exact case title match (`cat` → `cat`, skipping `CAT` and `advance`).
    /// 2. Case-insensitive title match (`internet` → `Internet`).
    /// 3. Non-affix lemmatized matches (`happier` → `happy`, `食べました` → `食べる`).
    /// 4. Everything else (e.g. an explicit affix lookup like `-man`).
    static func selectRecords(_ records: [WisdomRecord], for query: String) -> [WisdomRecord] {
        guard !records.isEmpty else { return [] }
        let exact = records.filter { $0.title == query }
        if !exact.isEmpty { return exact }

        let lowered = query.lowercased()
        let folded = records.filter { $0.title.lowercased() == lowered }
        if !folded.isEmpty { return folded }

        let nonAffix = records.filter { !$0.title.hasPrefix("-") && !$0.title.hasSuffix("-") }
        if !nonAffix.isEmpty { return nonAffix }

        return records
    }

    public static func parse(_ xml: String) -> Entry? {
        guard let doc = try? XMLDocument(xmlString: xml, options: []),
              let entry = findEntryElement(in: doc)
        else { return nil }

        let id = entry.attribute(forName: "id")?.stringValue ?? ""
        let isJE = id.hasPrefix("WDJE")
        let dictionary = isJE ? DictionarySpec.japaneseEnglish : DictionarySpec.englishJapanese
        let title = cleanText(entry.attribute(forName: "d:title")?.stringValue ?? "")

        var headword = title
        var ipa: String?
        var reading: String?
        var lines: [Entry.Line] = []

        if let hwg = childElements(entry).first(where: { classes($0).contains("hwg") }) {
            if let hw = firstDescendant(hwg, havingClass: "hw") {
                let hwText = cleanText(hw.stringValue ?? "")
                if isJE {
                    if headword.isEmpty { headword = hwText }
                    if !hwText.isEmpty && hwText != headword {
                        reading = hwText
                    }
                } else if headword.isEmpty {
                    headword = hwText.replacingOccurrences(of: "･", with: "")
                }
            }
            if !isJE,
               let pr = childElements(hwg).first(where: { classes($0).contains("pr") }),
               let ph = firstDescendant(pr, havingClass: "ph")
            {
                let value = cleanText(ph.stringValue ?? "")
                if !value.isEmpty { ipa = value }
            }
            if let ps = childElements(hwg).first(where: { classes($0).contains("ps") }) {
                let value = cleanText(ps.stringValue ?? "")
                if !value.isEmpty { lines.append(.partOfSpeech(value)) }
            }
        }

        for child in childElements(entry) {
            let cls = classes(child)
            if cls.contains("gramb") {
                visitGramb(child, into: &lines)
            } else if cls.contains("drvb") {
                visitDrvb(child, isJE: isJE, into: &lines)
            }
        }

        // Fallback if an unusual entry had only text outside standard gramb blocks.
        if lines.isEmpty {
            let fallback = cleanText(entry.stringValue ?? "")
            if !fallback.isEmpty { lines.append(.text(fallback)) }
        }
        guard !headword.isEmpty || !lines.isEmpty else { return nil }
        return Entry(dictionary: dictionary, headword: headword, ipa: ipa, reading: reading, lines: lines)
    }

    private static func visitGramb(_ el: XMLElement, into lines: inout [Entry.Line]) {
        for child in childElements(el) {
            let cls = classes(child)
            if cls.contains("x_xdh") {
                let ps = firstDescendant(child, havingClass: "ps").map { cleanText($0.stringValue ?? "") } ?? ""
                let frm = firstDescendant(child, havingClass: "frmg").map { cleanText($0.stringValue ?? "") } ?? ""
                let ind = firstDescendant(child, havingClass: "ind").map { cleanText($0.stringValue ?? "") } ?? ""
                if !ps.isEmpty {
                    lines.append(.partOfSpeech(frm.isEmpty ? ps : "\(ps)  \(frm)"))
                } else if !ind.isEmpty {
                    lines.append(.partOfSpeech(ind))
                }
            } else if cls.contains("semb") {
                visitSemb(child, into: &lines)
            } else if cls.contains("gramb") {
                visitGramb(child, into: &lines)
            }
        }
    }

    private static func visitSemb(_ el: XMLElement, into lines: inout [Entry.Line]) {
        var prefix = ""
        for child in childElements(el) {
            let cls = classes(child)
            if cls.contains("gr") && cls.contains("x_xdh") {
                let pos = cleanText(child.stringValue ?? "")
                if !pos.isEmpty { lines.append(.partOfSpeech(pos)) }
            } else if cls.contains("sn") {
                continue
            } else if cls.contains("hv") {
                let heading = cleanText(child.stringValue ?? "")
                if !heading.isEmpty { lines.append(.heading(heading)) }
            } else if cls.contains("ind") {
                let label = cleanText(child.stringValue ?? "")
                if !label.isEmpty {
                    prefix = prefix.isEmpty ? label : "\(prefix) \(label)"
                }
            } else if cls.contains("trgg") || cls.contains("trg") {
                let text = cleanText(child.stringValue ?? "")
                if !text.isEmpty {
                    let combined = prefix.isEmpty ? text : "\(prefix) \(text)"
                    prefix = ""
                    lines.append(.definition(combined))
                }
            } else if cls.contains("exg") {
                visitExg(child, into: &lines)
            } else if cls.contains("csec") {
                visitCsec(child, into: &lines)
            } else if cls.contains("semb") {
                if !prefix.isEmpty {
                    lines.append(.heading(prefix))
                    prefix = ""
                }
                visitSemb(child, into: &lines)
            } else if cls.contains("box") {
                // Skip callout/usage boxes to keep entries scannable.
                continue
            }
        }
        if !prefix.isEmpty {
            lines.append(.heading(prefix))
        }
    }

    private static func visitExg(_ el: XMLElement, into lines: inout [Entry.Line]) {
        let example = firstDescendant(el, havingClass: "ex").map { cleanText($0.stringValue ?? "") } ?? ""
        guard !example.isEmpty else { return }
        let translation = childElements(el)
            .first(where: { classes($0).contains("trg") })
            .map { cleanText($0.stringValue ?? "") }
        let cleanTranslation = (translation?.isEmpty == true) ? nil : translation
        lines.append(.example(example, translation: cleanTranslation))
    }

    private static func visitCsec(_ el: XMLElement, into lines: inout [Entry.Line]) {
        let cw = firstDescendant(el, havingClass: "cw").map { cleanText($0.stringValue ?? "") } ?? ""
        guard !cw.isEmpty else { return }
        let trg = firstDescendant(el, havingClass: "trg").map { cleanText($0.stringValue ?? "") }
        if let trg, !trg.isEmpty {
            lines.append(.example(cw, translation: trg))
        } else {
            lines.append(.heading(cw))
        }
    }

    /// Derivatives (`勉強(を)する`, `美しく`, `食べられる`, `serendipitous`).
    private static func visitDrvb(_ el: XMLElement, isJE: Bool, into lines: inout [Entry.Line]) {
        for sec in childElements(el) where classes(sec).contains("drvsec") {
            let drvg = childElements(sec).first(where: { classes($0).contains("drvg") })
            let drvText = drvg.map { cleanText($0.stringValue ?? "") } ?? ""
            let grambs = childElements(sec).filter { classes($0).contains("gramb") }
            if isJE {
                if !drvText.isEmpty { lines.append(.partOfSpeech(drvText)) }
                for gramb in grambs { visitGramb(gramb, into: &lines) }
            } else if !drvText.isEmpty {
                let extra = grambs.map { cleanText($0.stringValue ?? "") }.filter { !$0.isEmpty }.joined(separator: " ")
                let summary = extra.isEmpty ? drvText : "\(drvText) \(extra)"
                lines.append(.text(summary))
            }
        }
    }

    // MARK: - XML helpers

    private static func findEntryElement(in doc: XMLDocument) -> XMLElement? {
        guard let root = doc.rootElement() else { return nil }
        return firstDescendantOrSelf(root) { $0.name == "d:entry" || classes($0).contains("entry") }
    }

    private static func firstDescendantOrSelf(_ el: XMLElement, where predicate: (XMLElement) -> Bool) -> XMLElement? {
        if predicate(el) { return el }
        for child in childElements(el) {
            if let found = firstDescendantOrSelf(child, where: predicate) { return found }
        }
        return nil
    }

    private static func childElements(_ el: XMLElement) -> [XMLElement] {
        (el.children ?? []).compactMap { $0 as? XMLElement }
    }

    private static func firstDescendant(_ el: XMLElement, havingClass name: String) -> XMLElement? {
        for child in childElements(el) {
            if classes(child).contains(name) { return child }
            if let found = firstDescendant(child, havingClass: name) { return found }
        }
        return nil
    }

    private static func classes(_ el: XMLElement) -> Set<String> {
        guard let value = el.attribute(forName: "class")?.stringValue else { return [] }
        return Set(value.split(separator: " ").map(String.init))
    }

    private static func cleanText(_ s: String) -> String {
        stripControl(s).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}

// MARK: - Lạc Việt (macOS Vietnamese–English)

/// Queries Apple's built-in Vietnamese–English dictionary (Từ điển Lạc Việt)
/// via `DictionaryServices.framework` as a fallback when StarDict has no hit.
public final class SystemVietnameseDictionary: SystemDictionaryProviding, @unchecked Sendable {
    public static let shared = SystemVietnameseDictionary()

    /// Built-in Lạc Việt dictionary bundle identifier on macOS.
    public static let preferredIdentifier = "com.apple.dictionary.vi-en.oup"

    private let lock = NSLock()
    private let bridge = DictionaryServicesBridge.shared
    private var cachedDictionary: AnyObject?
    private var cachedName: String?

    public init() {}

    public var isAvailable: Bool {
        resolveDictionary() != nil
    }

    public var displayName: String? {
        _ = resolveDictionary()
        lock.lock()
        defer { lock.unlock() }
        return cachedName
    }

    private func resolveDictionary() -> AnyObject? {
        lock.lock()
        if let cached = cachedDictionary {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let result = bridge.resolve(
            preferredIdentifier: Self.preferredIdentifier,
            fallbackPrefix: "com.apple.dictionary.vi-en.")
        else { return nil }
        lock.lock()
        cachedDictionary = result.0
        cachedName = result.1
        lock.unlock()
        return result.0
    }

    public func lookup(_ query: String) -> [Hit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let symbols = bridge.symbols, let dict = resolveDictionary() else { return [] }
        let direct = queryHits(q, in: dict, symbols: symbols)
        if !direct.isEmpty { return direct }
        // Vietnamese i/y spelling fallback ("đố kị" -> "đố kỵ"), restricted to
        // Việt-Anh so English lookups like "Citi" never match "city".
        for variant in vietnameseIYVariants(q) {
            let hits = queryHits(variant, in: dict, symbols: symbols)
                .filter { $0.dictionary == DictionarySpec.vietnameseEnglish }
            if !hits.isEmpty { return hits }
        }
        return []
    }

    private func queryHits(_ q: String, in dict: AnyObject, symbols: DictionaryServicesBridge.Symbols) -> [Hit] {
        guard let rawRecords = symbols.copyRecords(dict, q as CFString, 0, 20)?.takeRetainedValue() as? [AnyObject]
        else { return [] }

        var records: [WisdomRecord] = []
        var seenIDs = Set<String>()
        for rec in rawRecords {
            let headword = symbols.recordGetHeadword(rec)?.takeUnretainedValue() as String? ?? q
            if let xml = symbols.recordCopyData(rec, 0)?.takeRetainedValue() as String?, !xml.isEmpty {
                let meta = WisdomParser.metadata(xml)
                let key = meta.id ?? xml
                guard seenIDs.insert(key).inserted else { continue }
                records.append(WisdomRecord(
                    id: meta.id ?? "",
                    title: meta.title ?? headword.trimmingCharacters(in: .whitespacesAndNewlines),
                    xml: xml,
                    plainFallback: nil))
            } else if let plain = symbols.recordCopyData(rec, 3)?.takeRetainedValue() as String?, !plain.isEmpty {
                let clean = headword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard seenIDs.insert(clean + ":" + plain).inserted else { continue }
                records.append(WisdomRecord(id: "", title: clean, xml: nil, plainFallback: plain))
            }
        }
        let ranked = WisdomParser.selectRecords(records, for: q)
        return ranked.compactMap { record -> Hit? in
            if let xml = record.xml, let entry = LacVietParser.parse(xml) {
                return Hit(dictionary: entry.dictionary, word: entry.headword, body: "", entry: entry)
            }
            if let plain = record.plainFallback {
                let isVE = normalize(record.title) != record.title.lowercased()
                let dictName = isVE ? DictionarySpec.vietnameseEnglish : DictionarySpec.englishVietnamese
                let entry = Entry(dictionary: dictName, headword: record.title, ipa: nil, reading: nil, lines: [.text(plain)])
                return Hit(dictionary: dictName, word: record.title, body: plain, entry: entry)
            }
            return nil
        }
    }

    public func suggestions(for query: String, limit: Int = 15) -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, limit > 0, let symbols = bridge.symbols, let dict = resolveDictionary() else { return [] }
        guard let rawRecords = symbols.copyRecords(dict, q as CFString, 1, limit * 4)?.takeRetainedValue() as? [AnyObject]
        else { return [] }

        let allowAffix = q.hasPrefix("-")
        var seen = Set<String>()
        var out: [String] = []
        for rec in rawRecords {
            guard let raw = symbols.recordGetHeadword(rec)?.takeUnretainedValue() as String? else { continue }
            let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else { continue }
            if !allowAffix && (word.hasPrefix("-") || word.hasSuffix("-")) { continue }
            if seen.insert(word.lowercased()).inserted {
                out.append(word)
            }
        }
        return Array(out.sorted { ($0.count, $0) < ($1.count, $1) }.prefix(limit))
    }

    public func contains(_ word: String) -> [String] {
        let q = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let symbols = bridge.symbols, let dict = resolveDictionary() else { return [] }
        return Self.resolveContains(q) { candidate in
            self.directContains(candidate, in: dict, symbols: symbols)
        }
    }

    /// Mirrors `lookup(_:)`'s Vietnamese-only i/y variant fallback so Recent
    /// rows like "đố kị" still show their `Việt-Anh` badge when Lạc Việt only
    /// indexes "đố kỵ".
    static func resolveContains(_ query: String, direct: (String) -> [String]) -> [String] {
        let exact = direct(query)
        if !exact.isEmpty { return exact }
        for variant in vietnameseIYVariants(query) {
            if direct(variant).contains(DictionarySpec.vietnameseEnglish) {
                return [DictionarySpec.vietnameseEnglish]
            }
        }
        return []
    }

    private func directContains(_ q: String, in dict: AnyObject, symbols: DictionaryServicesBridge.Symbols) -> [String] {
        guard let rawRecords = symbols.copyRecords(dict, q as CFString, 0, 10)?.takeRetainedValue() as? [AnyObject],
              !rawRecords.isEmpty
        else { return [] }
        var found = Set<String>()
        for rec in rawRecords {
            guard let xml = symbols.recordCopyData(rec, 0)?.takeRetainedValue() as String? else { continue }
            let meta = WisdomParser.metadata(xml)
            guard let title = meta.title else { continue }
            let exact = title.caseInsensitiveCompare(q) == .orderedSame
            let head = (symbols.recordGetHeadword(rec)?.takeUnretainedValue() as String? ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard exact || head.caseInsensitiveCompare(q) == .orderedSame else { continue }
            let dictName = LacVietParser.dictionaryName(id: meta.id ?? "")
            found.insert(dictName)
        }
        return [DictionarySpec.englishVietnamese, DictionarySpec.vietnameseEnglish].filter(found.contains)
    }
}

/// Pure parser for Lạc Việt (`com.apple.dictionary.vi-en.oup`) XHTML entries
/// returned by macOS Dictionary Services.
public enum LacVietParser {
    static func dictionaryName(id: String) -> String {
        (id.hasPrefix("v_") || id.contains("vi-en"))
            ? DictionarySpec.vietnameseEnglish
            : DictionarySpec.englishVietnamese
    }

    public static func parse(_ xml: String) -> Entry? {
        guard let doc = try? XMLDocument(xmlString: xml, options: []),
              let entry = findEntryElement(in: doc)
        else { return nil }

        let id = entry.attribute(forName: "id")?.stringValue ?? ""
        let dictionary = dictionaryName(id: id)
        let isVE = dictionary == DictionarySpec.vietnameseEnglish
        var headword = cleanText(entry.attribute(forName: "d:title")?.stringValue ?? "")
        var ipa: String?
        var lines: [Entry.Line] = []

        if let hwg = childElements(entry).first(where: { classes($0).contains("hwg") }) {
            if headword.isEmpty, let hw = firstDescendant(hwg, havingClass: "hw") {
                headword = cleanText(hw.stringValue ?? "")
            }
            // Vietnamese entries repeat the headword inside .ph; only English
            // entries carry phonetic pronunciation there.
            if !isVE,
               let pr = childElements(hwg).first(where: { classes($0).contains("pr") }),
               let ph = firstDescendant(pr, havingClass: "ph")
            {
                let value = cleanText(ph.stringValue ?? "")
                if !value.isEmpty && value.caseInsensitiveCompare(headword) != .orderedSame {
                    ipa = value
                }
            }
        }

        for child in childElements(entry) {
            let cls = classes(child)
            if cls.contains("gramb") {
                visitGramb(child, into: &lines)
            } else if cls.contains("idmb") {
                visitIdmb(child, into: &lines)
            }
        }

        if lines.isEmpty {
            let fallback = cleanText(entry.stringValue ?? "")
            if !fallback.isEmpty { lines.append(.text(fallback)) }
        }
        guard !headword.isEmpty || !lines.isEmpty else { return nil }
        return Entry(dictionary: dictionary, headword: headword, ipa: ipa, reading: nil, lines: lines)
    }

    private static func visitGramb(_ el: XMLElement, into lines: inout [Entry.Line]) {
        for child in childElements(el) {
            let cls = classes(child)
            if cls.contains("ps") || cls.contains("gr") || cls.contains("lg") {
                let text = cleanText(child.stringValue ?? "")
                if !text.isEmpty { lines.append(.partOfSpeech(text)) }
            } else if cls.contains("aux") {
                let text = cleanText(child.stringValue ?? "")
                if !text.isEmpty {
                    if case .partOfSpeech(let prev)? = lines.last {
                        lines[lines.count - 1] = .partOfSpeech("\(prev)  \(text)")
                    } else {
                        lines.append(.text(text))
                    }
                }
            } else if cls.contains("semb") {
                visitSemb(child, into: &lines)
            } else if cls.contains("gramb") {
                visitGramb(child, into: &lines)
            }
        }
    }

    private static func visitSemb(_ el: XMLElement, into lines: inout [Entry.Line]) {
        var prefix = ""
        for child in childElements(el) {
            let cls = classes(child)
            if cls.contains("sn") {
                continue
            } else if cls.contains("lg") || cls.contains("ind") {
                let label = cleanText(child.stringValue ?? "")
                if !label.isEmpty {
                    prefix = prefix.isEmpty ? label : "\(prefix) \(label)"
                }
            } else if cls.contains("trg") || cls.contains("xrg") {
                let text = cleanText(child.stringValue ?? "")
                if !text.isEmpty {
                    let combined = prefix.isEmpty ? text : "\(prefix) \(text)"
                    prefix = ""
                    lines.append(.definition(combined))
                }
            } else if cls.contains("exg") {
                visitExg(child, into: &lines)
            } else if cls.contains("synList") || cls.contains("antList") {
                let text = cleanText(child.stringValue ?? "")
                if !text.isEmpty { lines.append(.text(text)) }
            } else if cls.contains("semb") {
                if !prefix.isEmpty {
                    lines.append(.heading(prefix))
                    prefix = ""
                }
                visitSemb(child, into: &lines)
            }
        }
        if !prefix.isEmpty {
            lines.append(.heading(prefix))
        }
    }

    private static func visitExg(_ el: XMLElement, into lines: inout [Entry.Line]) {
        let example = firstDescendant(el, havingClass: "ex").map { cleanText($0.stringValue ?? "") } ?? ""
        guard !example.isEmpty else { return }
        let translation = childElements(el)
            .first(where: { classes($0).contains("trg") })
            .map { cleanText($0.stringValue ?? "") }
        let cleanTranslation = (translation?.isEmpty == true) ? nil : translation
        lines.append(.example(example, translation: cleanTranslation))
    }

    private static func visitIdmb(_ el: XMLElement, into lines: inout [Entry.Line]) {
        for sec in childElements(el) where classes(sec).contains("idmsec") {
            if let idm = childElements(sec).first(where: { classes($0).contains("idm") }) {
                let text = cleanText(idm.stringValue ?? "")
                if !text.isEmpty { lines.append(.heading(text)) }
            }
            for semb in childElements(sec) where classes(semb).contains("semb") {
                visitSemb(semb, into: &lines)
            }
        }
    }

    private static func findEntryElement(in doc: XMLDocument) -> XMLElement? {
        guard let root = doc.rootElement() else { return nil }
        return firstDescendantOrSelf(root) { $0.name == "d:entry" || classes($0).contains("entry") }
    }

    private static func firstDescendantOrSelf(_ el: XMLElement, where predicate: (XMLElement) -> Bool) -> XMLElement? {
        if predicate(el) { return el }
        for child in childElements(el) {
            if let found = firstDescendantOrSelf(child, where: predicate) { return found }
        }
        return nil
    }

    private static func childElements(_ el: XMLElement) -> [XMLElement] {
        (el.children ?? []).compactMap { $0 as? XMLElement }
    }

    private static func firstDescendant(_ el: XMLElement, havingClass name: String) -> XMLElement? {
        for child in childElements(el) {
            if classes(child).contains(name) { return child }
            if let found = firstDescendant(child, havingClass: name) { return found }
        }
        return nil
    }

    private static func classes(_ el: XMLElement) -> Set<String> {
        guard let value = el.attribute(forName: "class")?.stringValue else { return [] }
        return Set(value.split(separator: " ").map(String.init))
    }

    private static func cleanText(_ s: String) -> String {
        stripControl(s).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
