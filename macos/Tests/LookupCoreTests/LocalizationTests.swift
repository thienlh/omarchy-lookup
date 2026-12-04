import Foundation
import XCTest
@testable import LookupCore

final class LocalizationTests: XCTestCase {
    private var macosRoot: URL {
        // .../macos/Tests/LookupCoreTests/LocalizationTests.swift -> .../macos
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func loadStrings(locale: String, table: String) throws -> [String: String] {
        let url = macosRoot
            .appendingPathComponent("Resources/\(locale).lproj/\(table).strings")
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(plist as? [String: String], "\(locale).lproj/\(table).strings")
    }

    func testEnglishAndVietnameseTablesHaveMatchingKeysAndPlaceholders() throws {
        for table in ["Localizable", "InfoPlist", "ServicesMenu"] {
            let en = try loadStrings(locale: "en", table: table)
            let vi = try loadStrings(locale: "vi", table: table)
            XCTAssertEqual(Set(en.keys), Set(vi.keys), "Key mismatch in \(table).strings")
            for (key, enValue) in en {
                let viValue = try XCTUnwrap(vi[key])
                XCTAssertFalse(enValue.isEmpty, "Empty en value for \(key)")
                XCTAssertFalse(viValue.isEmpty, "Empty vi value for \(key)")
                XCTAssertFalse(enValue.contains(" / "), "Bilingual slash in en \(table).strings[\(key)]: \(enValue)")
                XCTAssertEqual(
                    enValue.components(separatedBy: "%@").count,
                    viValue.components(separatedBy: "%@").count,
                    "Placeholder count mismatch for \(key)")
            }
        }
    }

    func testEveryLocalizationKeyUsedInSourcesExistsInBothLocales() throws {
        let en = try loadStrings(locale: "en", table: "Localizable")
        let vi = try loadStrings(locale: "vi", table: "Localizable")
        let sources = macosRoot.appendingPathComponent("Sources")
        let pattern = try NSRegularExpression(pattern: #"(?:\bL\(|NSLocalizedString\()\s*"([^"]+)""#)
        var used = Set<String>()
        let walker = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let file = walker?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(text.startIndex..., in: text)
            for match in pattern.matches(in: text, range: range) {
                if let keyRange = Range(match.range(at: 1), in: text) {
                    used.insert(String(text[keyRange]))
                }
            }
        }
        XCTAssertFalse(used.isEmpty)
        let missingEn = used.subtracting(en.keys).sorted()
        let missingVi = used.subtracting(vi.keys).sorted()
        let unused = Set(en.keys).subtracting(used).sorted()
        XCTAssertEqual(missingEn, [], "Keys missing in en.lproj/Localizable.strings")
        XCTAssertEqual(missingVi, [], "Keys missing in vi.lproj/Localizable.strings")
        XCTAssertEqual(unused, [], "Unused keys in Localizable.strings")
    }

    func testLookupErrorDefaultsToSingleLanguageEnglishOutsideAppBundle() {
        XCTAssertEqual(LookupError.download("x").errorDescription, "Download failed: x")
        XCTAssertEqual(LookupError.corrupt("y").errorDescription, "Corrupt data: y")
    }
}
