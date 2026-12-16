import XCTest
@testable import LookupCore

/// Regressions from the review of the Mac app.
final class ReviewTests: XCTestCase {
    func testSuggestionsRankTheWholePrefixRange() throws {
        // Over 2,000 longer headwords sort before "try" in index order; the
        // old inner LIMIT dropped it before ranking by length.
        var rows = (0..<2100).map { ("Anh-Việt", "trad\(String(format: "%04d", $0))", "- x") }
        rows.append(("Anh-Việt", "try", "- thử"))
        let db = try memoryIndex(rows)
        XCTAssertEqual(try search(db, "tr").suggestions.first, "try")
    }

    func testConcurrentBuildsDoNotDestroyEachOther() throws {
        let paths = try temporaryPaths(self)
        for dictionary in DictionarySpec.all {
            try writeStarDict(paths.base(of: dictionary), (0..<3000).map { ("w\($0)", "- \(dictionary.name)") })
        }
        let errors = NSMutableArray()
        DispatchQueue.concurrentPerform(iterations: 3) { _ in
            do { try Index.build(paths: paths) } catch { errors.add(error) }
        }
        XCTAssertEqual(errors.count, 0, "\(errors)")
        XCTAssertEqual(Engine(paths: paths, systemDictionary: EmptySystemDictionary(), vietnameseDictionary: EmptySystemDictionary()).entryCount(),
                       DictionarySpec.all.count * 3000)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: paths.appDir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [])
    }

    func testTheReadingGateRecoversWhenTheSyllableFileAppears() async throws {
        let paths = try temporaryPaths(self)
        let client = HanVietClient(paths: paths, fetch: FakeNetwork().fetcher)
        let before = await client.isReading("nhất")
        XCTAssertFalse(before)
        try "nhất\n".write(to: paths.syllables, atomically: true, encoding: .utf8)
        let after = await client.isReading("nhất")
        XCTAssertTrue(after)
    }

    func testHanTextIsNeverSentToWikipediaEvenWithHvdicOff() async throws {
        let paths = try temporaryPaths(self)
        try "nhất\nui\n".write(to: paths.syllables, atomically: true, encoding: .utf8)
        let engine = Engine(paths: paths, fetch: FakeNetwork().fetcher, systemDictionary: EmptySystemDictionary(), vietnameseDictionary: EmptySystemDictionary())
        let han = SearchResult(query: "學", hits: [], suggestions: [], matched: "學")
        let reading = SearchResult(query: "nhất", hits: [], suggestions: [], matched: "nhất")
        let english = SearchResult(query: "run", hits: [Hit(dictionary: "Anh-Việt", word: "run", body: "")],
                                   suggestions: [], matched: "run")
        let vietnamese = SearchResult(query: "lợi ích", hits: [Hit(dictionary: "Việt-Anh", word: "lợi ích", body: "")],
                                      suggestions: [], matched: "lợi ích")
        let xai = SearchResult(query: "xAI", hits: [Hit(dictionary: "Việt-Anh", word: "xài", body: "")],
                               suggestions: [], matched: "xAI")
        let ui = SearchResult(query: "UI", hits: [Hit(dictionary: "Việt-Anh", word: "úi", body: "")],
                              suggestions: [], matched: "UI")
        let wikiOnly = OnlineSources(wikipedia: true, hanViet: false)
        let both = OnlineSources(wikipedia: true, hanViet: true)

        let p1 = await engine.plan(han, sources: wikiOnly)
        XCTAssertEqual(p1, OnlinePlan(hanViet: false, wikipedia: false))
        let p2 = await engine.plan(reading, sources: wikiOnly)
        XCTAssertEqual(p2, OnlinePlan(hanViet: false, wikipedia: false))
        let p3 = await engine.plan(han, sources: both)
        XCTAssertEqual(p3, OnlinePlan(hanViet: true, wikipedia: false))
        let p4 = await engine.plan(english, sources: both)
        XCTAssertEqual(p4, OnlinePlan(hanViet: false, wikipedia: true))
        let p5 = await engine.plan(vietnamese, sources: both)
        XCTAssertEqual(p5, OnlinePlan(hanViet: false, wikipedia: false))
        let p6 = await engine.plan(english, sources: .none)
        XCTAssertFalse(p6.any)
        let p7 = await engine.plan(xai, sources: both)
        XCTAssertEqual(p7, OnlinePlan(hanViet: false, wikipedia: true))
        let p8 = await engine.plan(ui, sources: both)
        XCTAssertEqual(p8, OnlinePlan(hanViet: false, wikipedia: true))
    }

    func testSavedSourcesDefaultToOnAndFollowSettings() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "lookup-tests-\(UUID().uuidString)"))
        XCTAssertEqual(OnlineSources.saved(defaults), OnlineSources(wikipedia: true, hanViet: true))
        defaults.set(false, forKey: "wikipedia")
        XCTAssertEqual(OnlineSources.saved(defaults), OnlineSources(wikipedia: false, hanViet: true))
    }

    func testWordLinksCarryAnyTextAndRoundTrip() throws {
        for word in ["//example.com", "nghiên cứu", "AC/DC", "學", "a?b#c", "100%", "C++", ":x"] {
            let url = try XCTUnwrap(WordLink.url(word), word)
            XCTAssertEqual(WordLink.word(url), word)
        }
        XCTAssertNil(WordLink.word(URL(string: "https://example.com")!))
    }

    func testTheArchiveIsCheckedBeforeItIsUnpacked() throws {
        let paths = try temporaryPaths(self)
        let file = paths.appDir.appendingPathComponent("a.tar.bz2")
        try Data("abc".utf8).write(to: file)
        XCTAssertNoThrow(try Setup.verify(file, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
        XCTAssertThrowsError(try Setup.verify(file, sha256: String(repeating: "0", count: 64)))
    }
}

final class ListSupportTests: XCTestCase {
    func testPrefixHighlightIgnoresCaseAndDiacritics() {
        XCTAssertEqual(matchedPrefixLength("nghiên cứu", "nghien"), 6)
        XCTAssertEqual(matchedPrefixLength("nghiên cứu", "nghien c"), 8)
        XCTAssertEqual(matchedPrefixLength("Đường", "duo"), 3)
        XCTAssertEqual(matchedPrefixLength("Serendipity", "seren"), 5)
        XCTAssertEqual(matchedPrefixLength("serendipity", "dip"), 0)
        XCTAssertEqual(matchedPrefixLength("tra", ""), 0)
        XCTAssertEqual(matchedPrefixLength("tra", "trade"), 0)
    }

    func testDictionariesAreListedInDictionaryOrder() throws {
        let paths = try temporaryPaths(self)
        try writeStarDict(paths.base(of: DictionarySpec.all[0]), [("run", "- chạy")])
        try writeStarDict(paths.base(of: DictionarySpec.all[1]), [("ăn", "- eat")])
        try Index.build(paths: paths)
        let system = FakeSystemDictionary(hits: [
            "run": [Hit(dictionary: "Anh-Nhật", word: "run", body: "走る")],
            "食べる": [Hit(dictionary: "Nhật-Anh", word: "食べる", body: "eat")],
        ])
        let found = Engine(paths: paths, systemDictionary: system, vietnameseDictionary: EmptySystemDictionary()).dictionaries(for: ["Run", "ăn", "食べる", "zzz"])
        XCTAssertEqual(found["Run"], ["Anh-Việt", "Anh-Nhật"])
        XCTAssertEqual(found["ăn"], ["Việt-Anh"])
        XCTAssertEqual(found["食べる"], ["Nhật-Anh"])
        XCTAssertEqual(found["zzz"], [])
    }
}
