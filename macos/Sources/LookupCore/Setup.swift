import CryptoKit
import Foundation

/// First run: download the dictionaries, derive the Hán-Việt syllables, build
/// the index. Each step is skipped when its output already exists, so a
/// failed setup resumes where it stopped.
public struct Setup: Sendable {
    public struct Step: Sendable {
        public let index: Int
        public let count: Int
        public let message: String
    }

    static let unihanURL = URL(string: "https://www.unicode.org/Public/UCD/latest/ucd/Unihan.zip")!

    let paths: Paths

    public init(paths: Paths) {
        self.paths = paths
    }

    public var isComplete: Bool {
        FileManager.default.fileExists(atPath: paths.database.path)
    }

    public func run(progress: @escaping @Sendable (Step) -> Void) async throws {
        let count = DictionarySpec.all.count + 2
        for (i, dictionary) in DictionarySpec.all.enumerated() {
            let format = NSLocalizedString("setup.downloadingDictionary", bundle: .main, value: "Downloading %@…", comment: "")
            progress(Step(index: i, count: count, message: String(format: format, locale: .current, dictionary.name)))
            try await fetch(dictionary)
        }
        // Only gates the online Hán-Việt lookup of readings; Han characters
        // and the offline dictionaries work without it. Kept once fetched, so
        // rebuilding the index stays offline.
        if !FileManager.default.fileExists(atPath: paths.syllables.path) {
            let message = NSLocalizedString("setup.downloadingHanVietReadings", bundle: .main,
                                            value: "Downloading Hán-Việt readings…", comment: "")
            progress(Step(index: count - 2, count: count, message: message))
            try? await fetchSyllables()
        }
        let message = NSLocalizedString("setup.buildingIndex", bundle: .main, value: "Building the index…", comment: "")
        progress(Step(index: count - 1, count: count, message: message))
        let paths = paths
        try await Task.detached(priority: .userInitiated) { try Index.build(paths: paths) }.value
    }

    func fetch(_ dictionary: DictionarySpec) async throws {
        let fm = FileManager.default
        let target = paths.base(of: dictionary)
        if starDictExtensions.allSatisfy({ fm.fileExists(atPath: target.path + $0) }) { return }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        switch dictionary.source {
        case .files(let url):
            for ext in starDictExtensions {
                try await download(URL(string: url + ext)!, to: URL(fileURLWithPath: target.path + ext))
            }
        case .tarball(let url, let sha256):
            try await fetchTarball(URL(string: url)!, sha256: sha256, target: target)
        }
    }

    func download(_ url: URL, to destination: URL) async throws {
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (file, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: file)
            throw LookupError.download(url.absoluteString)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    func fetchTarball(_ url: URL, sha256: String, target: URL) async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let archive = scratch.appendingPathComponent("archive.tar.bz2")
        try await download(url, to: archive)
        try Setup.verify(archive, sha256: sha256)
        try Setup.extract(archive: archive, into: target)
    }

    static func verify(_ file: URL, sha256 expected: String) throws {
        let digest = SHA256.hash(data: try Data(contentsOf: file))
        let actual = digest.map { String(format: "%02x", $0) }.joined()
        guard actual == expected else {
            throw LookupError.download("\(file.lastPathComponent): checksum \(actual) ≠ \(expected)")
        }
    }

    /// Unpack into a scratch directory and keep only the three files wanted,
    /// picked by basename, so a hostile path in the archive cannot escape.
    static func extract(archive: URL, into target: URL) throws {
        let fm = FileManager.default
        let unpacked = archive.deletingLastPathComponent().appendingPathComponent("unpacked")
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try run("/usr/bin/tar", ["-xf", archive.path, "-C", unpacked.path])
        var wanted: [String: URL] = [:]
        for ext in starDictExtensions {
            wanted[target.lastPathComponent + ext] = URL(fileURLWithPath: target.path + ext)
        }
        let walker = fm.enumerator(at: unpacked, includingPropertiesForKeys: [.isRegularFileKey])
        while let file = walker?.nextObject() as? URL {
            guard let out = wanted[file.lastPathComponent],
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { continue }
            try? fm.removeItem(at: out)
            try fm.moveItem(at: file, to: out)
        }
        let missing = wanted.filter { !fm.fileExists(atPath: $0.value.path) }.keys.sorted()
        if !missing.isEmpty {
            throw LookupError.missingData("archive lacks \(missing.joined(separator: ", "))")
        }
    }

    /// The set of Hán-Việt readings, from Unihan's kVietnamese field. Only
    /// these go online, so "happy" never reaches hvdic.
    func fetchSyllables() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let zip = scratch.appendingPathComponent("Unihan.zip")
        try await download(Setup.unihanURL, to: zip)
        let readings = try Setup.run("/usr/bin/unzip", ["-p", zip.path, "Unihan_Readings.txt"])
        let syllables = Setup.syllables(fromUnihan: String(decoding: readings, as: UTF8.self))
        try FileManager.default.createDirectory(at: paths.appDir, withIntermediateDirectories: true)
        try (syllables.sorted().joined(separator: "\n") + "\n")
            .write(to: paths.syllables, atomically: true, encoding: .utf8)
    }

    static func syllables(fromUnihan text: String) -> Set<String> {
        var out = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) where line.contains("\tkVietnamese\t") {
            let fields = line.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3 else { continue }
            out.formUnion(fields[2].split(separator: " ").map { $0.lowercased() })
        }
        return out
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LookupError.corrupt("\(tool) exited \(process.terminationStatus)")
        }
        return data
    }
}
