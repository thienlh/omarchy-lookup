import Foundation

/// Where downloaded data and the index live. On a Mac that is Application
/// Support, not the XDG directory the Linux tool uses, so the two never share
/// an index built by a different normaliser.
public struct Paths: Sendable {
    public let appDir: URL

    public init(appDir: URL) {
        self.appDir = appDir
    }

    /// `LOOKUP_HOME` points the app at another directory, which is how to try
    /// the first-run setup without touching the real index.
    public static var standard: Paths {
        if let home = ProcessInfo.processInfo.environment["LOOKUP_HOME"], !home.isEmpty {
            return Paths(appDir: URL(fileURLWithPath: home, isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Paths(appDir: support.appendingPathComponent("Lookup", isDirectory: true))
    }

    public var dataDir: URL { appDir.appendingPathComponent("data", isDirectory: true) }
    public var database: URL { appDir.appendingPathComponent("index.db") }
    public var history: URL { appDir.appendingPathComponent("history") }
    public var syllables: URL { appDir.appendingPathComponent("hanviet-syllables.txt") }
    public var hvdicCache: URL { appDir.appendingPathComponent("hvdic-cache.json") }

    public func base(of dictionary: DictionarySpec) -> URL {
        dataDir.appendingPathComponent(dictionary.base)
    }
}

/// A StarDict dictionary downloaded and indexed locally. Downloaded, never
/// shipped: upstream does not state redistribution terms. The Japanese–English
/// dictionary on macOS comes from Apple's built-in Dictionary Services instead.
public struct DictionarySpec: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// `url` + each of `.ifo`, `.idx`, `.dict.dz`.
        case files(String)
        /// A `.tar.bz2` holding the three files somewhere inside it, and its
        /// SHA-256.
        case tarball(String, sha256: String)
    }

    public static let englishVietnamese = "Anh-Việt"
    public static let vietnameseEnglish = "Việt-Anh"
    public static let englishJapanese = "Anh-Nhật"
    public static let japaneseEnglish = "Nhật-Anh"

    public let name: String
    public let base: String
    /// "en" when headwords are English, which is what lets English
    /// inflections apply to it.
    public let headwords: String
    public let source: Source

    public static let all: [DictionarySpec] = [
        DictionarySpec(
            name: englishVietnamese, base: "en-vi/star_anhviet", headwords: "en",
            source: .files("https://raw.githubusercontent.com/dynamotn/stardict-vi/master/en-vi/star_anhviet")),
        DictionarySpec(
            name: vietnameseEnglish, base: "vi-en/star_vietanh", headwords: "vi",
            source: .files("https://raw.githubusercontent.com/dynamotn/stardict-vi/master/vi-en/star_vietanh")),
    ]

    /// Names stored in the local SQLite index. Used to ignore legacy rows
    /// (e.g. old EJ-GENE95 entries) before the user rebuilds the index.
    public static let indexedNames: Set<String> = Set(all.map(\.name))

    /// Display order for all offline dictionaries, including macOS Dictionary Services.
    public static let displayOrder: [String] = all.map(\.name) + [englishJapanese, japaneseEnglish]

    public static let order: [String: Int] = Dictionary(
        uniqueKeysWithValues: displayOrder.enumerated().map { ($1, $0) })

    /// INFLECTIONS is English morphology. Applied to Vietnamese headwords it
    /// matches by accident: "bus" would find "bu", "this" would find "thi".
    /// Also used to gate English Wikipedia lookups.
    public static let englishHeadwords: Set<String> = Set(
        all.filter { $0.headwords == "en" }.map(\.name) + [englishJapanese])

    public static let vietnameseHeadwords: Set<String> = Set(
        all.filter { $0.headwords == "vi" }.map(\.name))
}

public let starDictExtensions = [".ifo", ".idx", ".dict.dz"]

public let userAgent = "Lookup-macOS/0.1.0 (https://github.com/thienlh/omarchy-lookup)"
