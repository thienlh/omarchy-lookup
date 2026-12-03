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

/// One of the three StarDict dictionaries. Downloaded, never shipped: neither
/// upstream states redistribution terms.
public struct DictionarySpec: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// `url` + each of `.ifo`, `.idx`, `.dict.dz`.
        case files(String)
        /// A `.tar.bz2` holding the three files somewhere inside it, and its
        /// SHA-256. It is only served over plain HTTP, so the digest is what
        /// stops a tampered archive from becoming definitions in the index.
        case tarball(String, sha256: String)
    }

    public let name: String
    public let base: String
    /// "en" when headwords are English, which is what lets English
    /// inflections apply to it.
    public let headwords: String
    public let source: Source

    public static let all: [DictionarySpec] = [
        DictionarySpec(
            name: "Anh-Việt", base: "en-vi/star_anhviet", headwords: "en",
            source: .files("https://raw.githubusercontent.com/dynamotn/stardict-vi/master/en-vi/star_anhviet")),
        DictionarySpec(
            name: "Việt-Anh", base: "vi-en/star_vietanh", headwords: "vi",
            source: .files("https://raw.githubusercontent.com/dynamotn/stardict-vi/master/vi-en/star_vietanh")),
        DictionarySpec(
            name: "Anh-Nhật", base: "en-ja/ej-gene95", headwords: "en",
            source: .tarball("http://download.huzheng.org/ja/stardict-ej-gene95-2.4.2.tar.bz2",
                             sha256: "e7bf6b4ec27883dadec000ffa084b2cc2a591886ee71195bcc9024ac254ca4e1")),
    ]

    public static let order: [String: Int] = Dictionary(
        uniqueKeysWithValues: all.enumerated().map { ($1.name, $0) })

    /// INFLECTIONS is English morphology. Applied to Vietnamese headwords it
    /// matches by accident: "bus" would find "bu", "this" would find "thi".
    public static let englishHeadwords: Set<String> = Set(all.filter { $0.headwords == "en" }.map(\.name))
}

public let starDictExtensions = [".ifo", ".idx", ".dict.dz"]

public let userAgent = "Lookup-macOS/0.1.0 (https://github.com/thienlh/omarchy-lookup)"
