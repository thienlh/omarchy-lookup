import Foundation
import zlib

public enum LookupError: Error, Equatable, LocalizedError {
    case corrupt(String)
    case missingData(String)
    case database(String)
    case download(String)

    public var errorDescription: String? {
        switch self {
        case .corrupt(let what):
            String(format: NSLocalizedString("error.corrupt", bundle: .main, value: "Corrupt data: %@", comment: ""),
                   locale: .current, what)
        case .missingData(let what):
            String(format: NSLocalizedString("error.missingData", bundle: .main, value: "Missing dictionary data: %@", comment: ""),
                   locale: .current, what)
        case .database(let what):
            String(format: NSLocalizedString("error.database", bundle: .main, value: "Database error: %@", comment: ""),
                   locale: .current, what)
        case .download(let what):
            String(format: NSLocalizedString("error.download", bundle: .main, value: "Download failed: %@", comment: ""),
                   locale: .current, what)
        }
    }
}

public enum StarDict {
    /// Inflate gzip (and dictzip, which is gzip with an extra header field).
    /// Concatenated members are joined, as `gzip -d` would.
    public static func gunzip(_ input: Data) throws -> Data {
        if input.isEmpty { return Data() }
        var stream = z_stream()
        // 15 window bits + 32: detect gzip or zlib headers.
        guard inflateInit2_(&stream, 15 + 32, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw LookupError.corrupt("zlib")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        if input.count >= 4 {
            // The gzip trailer holds the size mod 2^32: a good capacity hint.
            let size = input.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            output.reserveCapacity(Int(UInt32(littleEndian: size)))
        }
        let chunk = 1 << 20
        var buffer = [UInt8](repeating: 0, count: chunk)
        try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: Bytef.self).baseAddress!)
            stream.avail_in = uInt(raw.count)
            while true {
                var status: Int32 = Z_OK
                let produced = buffer.withUnsafeMutableBufferPointer { out -> Int in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunk)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return chunk - Int(stream.avail_out)
                }
                output.append(buffer, count: produced)
                switch status {
                case Z_STREAM_END:
                    if stream.avail_in == 0 { return }
                    inflateReset(&stream)  // another gzip member follows
                case Z_OK:
                    if stream.avail_in == 0 && produced < chunk { throw LookupError.corrupt("truncated gzip") }
                default:
                    throw LookupError.corrupt("gzip (\(status))")
                }
            }
        }
        return output
    }

    /// Walk a StarDict pair: `.idx` is `word\0` + big-endian offset + length
    /// into the inflated `.dict.dz`.
    public static func forEachEntry(base: URL, _ body: (String, String) throws -> Void) throws {
        let dict = try gunzip(Data(contentsOf: URL(fileURLWithPath: base.path + ".dict.dz")))
        let idx = try Data(contentsOf: URL(fileURLWithPath: base.path + ".idx"))
        try dict.withUnsafeBytes { (text: UnsafeRawBufferPointer) in
            try idx.withUnsafeBytes { (index: UnsafeRawBufferPointer) in
                let n = index.count
                var i = 0
                while i < n {
                    guard let nul = memchr(index.baseAddress! + i, 0, n - i) else { break }
                    let j = index.baseAddress!.distance(to: UnsafeRawPointer(nul))
                    // Some real indexes carry a stray trailing byte; stop on a
                    // short record rather than failing the whole build.
                    if j + 9 > n { break }
                    let word = String(decoding: UnsafeRawBufferPointer(rebasing: index[i..<j]), as: UTF8.self)
                    let offset = Int(bigEndian32(index, j + 1))
                    let length = Int(bigEndian32(index, j + 5))
                    let start = min(offset, text.count)
                    let end = min(offset + length, text.count)
                    let definition = String(decoding: UnsafeRawBufferPointer(rebasing: text[start..<end]), as: UTF8.self)
                    try body(word, definition)
                    i = j + 9
                }
            }
        }
    }

    public static func entries(base: URL) throws -> [(String, String)] {
        var out: [(String, String)] = []
        try forEachEntry(base: base) { out.append(($0, $1)) }
        return out
    }

    private static func bigEndian32(_ p: UnsafeRawBufferPointer, _ at: Int) -> UInt32 {
        UInt32(p[at]) << 24 | UInt32(p[at + 1]) << 16 | UInt32(p[at + 2]) << 8 | UInt32(p[at + 3])
    }
}
