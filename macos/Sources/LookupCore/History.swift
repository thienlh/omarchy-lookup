import Foundation

/// The last searches, one per line, most recent last. A repeat moves to the
/// end rather than duplicating, matched case-insensitively.
public struct History: Sendable {
    public static let limit = 100
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func read() -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Never throws: a read-only home must never break a lookup.
    public func record(_ query: String) {
        var words = read().filter { $0.lowercased() != query.lowercased() }
        words.append(query)
        words = Array(words.suffix(Self.limit))
        write(words)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: url)
    }

    private func write(_ words: [String]) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (words.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
