import Foundation
import XCTest
import zlib
@testable import LookupCore

/// A scratch application directory, removed after the test.
func temporaryPaths(_ test: XCTestCase) throws -> Paths {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lookup-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    test.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return Paths(appDir: dir)
}

func gzip(_ data: Data) -> Data {
    var stream = z_stream()
    deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY,
                  zlibVersion(), Int32(MemoryLayout<z_stream>.size))
    defer { deflateEnd(&stream) }
    var input = [UInt8](data)
    var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(input.count))) + 64)
    let count = input.withUnsafeMutableBufferPointer { inBuf in
        output.withUnsafeMutableBufferPointer { outBuf -> Int in
            stream.next_in = inBuf.baseAddress
            stream.avail_in = uInt(inBuf.count)
            stream.next_out = outBuf.baseAddress
            stream.avail_out = uInt(outBuf.count)
            deflate(&stream, Z_FINISH)
            return outBuf.count - Int(stream.avail_out)
        }
    }
    return Data(output.prefix(count))
}

/// Synthesise a StarDict triple, the way the Python tests do.
@discardableResult
func writeStarDict(_ base: URL, _ entries: [(String, String)], trailing: Data = Data()) throws -> URL {
    try FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
    var body = Data(), idx = Data()
    for (word, definition) in entries {
        let blob = Data(definition.utf8)
        idx.append(Data(word.utf8))
        idx.append(0)
        for value in [UInt32(body.count), UInt32(blob.count)] {
            withUnsafeBytes(of: value.bigEndian) { idx.append(contentsOf: $0) }
        }
        body.append(blob)
    }
    try gzip(body).write(to: URL(fileURLWithPath: base.path + ".dict.dz"))
    try (idx + trailing).write(to: URL(fileURLWithPath: base.path + ".idx"))
    try Data("StarDict's dict ifo file\n".utf8).write(to: URL(fileURLWithPath: base.path + ".ifo"))
    return base
}

func memoryIndex(_ rows: [(String, String, String)]) throws -> Database {
    let db = try Database.inMemory()
    try db.execute(Index.schema)
    try db.insert("INSERT INTO entries VALUES(?,?,?,?,?)", rows: rows.map { Index.row($0.0, $0.1, $0.2) })
    return db
}

/// A Fetcher that answers from a table and counts its calls.
final class FakeNetwork: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URL] = []
    var responses: [String: (Int, String)] = [:]
    var fails = false

    var requests: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    var fetcher: Fetcher {
        { [self] request in
            let url = request.url!
            lock.lock()
            _requests.append(url)
            lock.unlock()
            if fails { throw URLError(.notConnectedToInternet) }
            let key = responses.keys.first { url.absoluteString.contains($0) }
            let (status, body) = key.map { responses[$0]! } ?? (404, "")
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

/// Hermetic substitute for macOS Dictionary Services in unit tests.
struct FakeSystemDictionary: SystemDictionaryProviding {
    var isAvailable: Bool = true
    var displayName: String? = "Fake WISDOM"
    var hits: [String: [Hit]] = [:]
    var prefixSuggestions: [String: [String]] = [:]

    func lookup(_ query: String) -> [Hit] {
        hits[query] ?? hits[query.lowercased()] ?? []
    }

    func suggestions(for query: String, limit: Int) -> [String] {
        Array((prefixSuggestions[query] ?? prefixSuggestions[query.lowercased()] ?? []).prefix(limit))
    }

    func contains(_ word: String) -> [String] {
        let matched = lookup(word)
        let names = Set(matched.map(\.dictionary))
        return [DictionarySpec.englishJapanese, DictionarySpec.japaneseEnglish].filter(names.contains)
    }
}
