import XCTest
@testable import LookupCore

final class TextTests: XCTestCase {
    func testNormalizeStripsVietnameseToneMarks() {
        XCTAssertEqual(normalize("nghiên cứu"), "nghien cuu")
        XCTAssertEqual(normalize("hạnh phúc"), "hanh phuc")
    }

    func testNormalizeFoldsDWithStroke() {
        XCTAssertEqual(normalize("đường"), "duong")
        XCTAssertEqual(normalize("Đà Nẵng"), "da nang")
    }

    func testNormalizeLowercasesAndTrims() {
        XCTAssertEqual(normalize("  Hạnh Phúc  "), "hanh phuc")
        XCTAssertEqual(normalize("Running"), "running")
    }

    func testCleanQueryStripsSurroundingPunctuation() {
        XCTAssertEqual(cleanQuery("\"serendipity,\""), "serendipity")
        XCTAssertEqual(cleanQuery("(character)"), "character")
        XCTAssertEqual(cleanQuery("“word.”"), "word")
    }

    func testCleanQueryCollapsesWhitespaceAndKeepsInnerPunctuation() {
        XCTAssertEqual(cleanQuery("  nghiên   cứu \n"), "nghiên cứu")
        XCTAssertEqual(cleanQuery("well-known"), "well-known")
    }

    func testCleanQueryCapsLengthAndCanBeEmpty() {
        XCTAssertEqual(cleanQuery(String(repeating: "a", count: 200)).count, 80)
        XCTAssertEqual(cleanQuery("..."), "")
    }

    func testHasHan() {
        for text in ["學", "学", "學生", "a 學 b", "𠀀"] { XCTAssertTrue(hasHan(text), text) }
        for text in ["", "happy", "nghiên cứu", "ひらがな", "한글", "Ω"] { XCTAssertFalse(hasHan(text), text) }
    }

    func testHasKana() {
        for text in ["ひらがな", "カタカナ", "食べる", "コーヒー", "ｱｲｳ"] { XCTAssertTrue(hasKana(text), text) }
        for text in ["", "happy", "nghiên cứu", "學", "日本語", "한글"] { XCTAssertFalse(hasKana(text), text) }
    }

    func testStripControlKeepsNewlinesAndDropsEscapes() {
        XCTAssertEqual(stripControl("a\u{1B}]0;evil\u{07}b\nc\td\u{0}"), "a]0;evilb\nc\td")
    }

    func testHTMLUnescape() {
        XCTAssertEqual(htmlUnescape("xu&eacute; &amp; &#20013;&#x6587; &bogus; &"), "xué & 中文 &bogus; &")
    }

    func testIsURL() {
        for url in [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "http://example.com",
            "  https://youtu.be/abc123 \n",
            "www.youtube.com/watch?v=123",
            "youtube.com/watch?v=dQw4w9WgXcQ",
            "youtu.be/dQw4w9WgXcQ",
            "file:///Users/test/a.txt",
            "chrome://settings",
            "mailto:user@example.com",
            "about:blank",
            "lookup:serendipity",
        ] {
            XCTAssertTrue(isURL(url), url)
        }
        for text in [
            "",
            "   ",
            "serendipity",
            "nghiên cứu",
            "AC/DC",
            "C++",
            "Node.js",
            "12:30",
            "foo:bar",
            "https://",
            "www.",
            "www..com",
            "https://example.com extra words",
        ] {
            XCTAssertFalse(isURL(text), text)
        }
    }

    func testIsYouTubeURL() {
        for url in [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://m.youtube.com/shorts/abc123",
            "https://music.youtube.com/watch?v=abc",
            "youtube.com/watch?v=dQw4w9WgXcQ",
            "youtu.be/dQw4w9WgXcQ",
            "www.youtube.com/live/xyz",
        ] {
            XCTAssertTrue(isYouTubeURL(url), url)
        }
        for text in [
            "youtube",
            "https://notyoutube.com/watch?v=1",
            "https://example.com/?ref=youtube.com",
            "https://en.wikipedia.org/wiki/YouTube",
        ] {
            XCTAssertFalse(isYouTubeURL(text), text)
        }
    }

    func testIsYouTubeWindowTitle() {
        for title in [
            "YouTube",
            "(3) YouTube",
            "How CPUs Work - YouTube",
            "How CPUs Work - YouTube - Google Chrome",
            "How CPUs Work - YouTube — Mozilla Firefox",
            "(12) Live Stream - YouTube – Arc",
            "YouTube - Safari",
            "(1) YouTube - Brave",
        ] {
            XCTAssertTrue(isYouTubeWindowTitle(title), title)
        }
        for title in [
            "",
            "YouTube - Wikipedia",
            "YouTube - Wikipedia - Google Chrome",
            "About YouTube - Wikipedia",
            "Notes - YouTube - Google Docs",
            "Notes - YouTube - Google Docs - Google Chrome",
            "youtube-notes.md",
            "My YouTube Channel",
        ] {
            XCTAssertFalse(isYouTubeWindowTitle(title), title)
        }
    }
}

final class BaseFormTests: XCTestCase {
    func testRegularAndIrregularEndings() {
        XCTAssertTrue(baseForms("characters").contains("character"))
        XCTAssertTrue(baseForms("boxes").contains("box"))
        XCTAssertTrue(baseForms("studies").contains("study"))
        XCTAssertTrue(baseForms("wolves").contains("wolf"))
        XCTAssertTrue(baseForms("knives").contains("knife"))
        XCTAssertTrue(baseForms("stopped").contains("stop"))
        XCTAssertTrue(baseForms("running").contains("run"))
        XCTAssertTrue(baseForms("making").contains("make"))
        XCTAssertTrue(baseForms("happier").contains("happy"))
        XCTAssertTrue(baseForms("quickly").contains("quick"))
    }

    func testMostSpecificRuleWins() {
        XCTAssertEqual(baseForms("studies").first, "study")
    }

    func testNeverTheWordItselfNorASingleLetter() {
        XCTAssertFalse(baseForms("bus").contains("bus"))
        XCTAssertEqual(baseForms("is"), [])
        XCTAssertFalse(baseForms("as").contains("a"))
    }
}

final class StarDictTests: XCTestCase {
    func testRoundTripsEntries() throws {
        let paths = try temporaryPaths(self)
        let base = try writeStarDict(paths.dataDir.appendingPathComponent("x/d"),
                                     [("apple", "táo"), ("đường", "road\nstreet"), ("学", "học")])
        let entries = try StarDict.entries(base: base)
        XCTAssertEqual(entries.map(\.0), ["apple", "đường", "学"])
        XCTAssertEqual(entries.map(\.1), ["táo", "road\nstreet", "học"])
    }

    func testToleratesAStrayTrailingByte() throws {
        let paths = try temporaryPaths(self)
        let base = try writeStarDict(paths.dataDir.appendingPathComponent("x/d"), [("a", "1"), ("b", "2")],
                                     trailing: Data([0x0A]))
        XCTAssertEqual(try StarDict.entries(base: base).map(\.0), ["a", "b"])
    }

    func testTruncatedDataIsAnErrorNotACrash() throws {
        let data = gzip(Data(repeating: 65, count: 100_000))
        XCTAssertThrowsError(try StarDict.gunzip(data.prefix(data.count / 2)))
    }

    func testConcatenatedMembersAreJoined() throws {
        XCTAssertEqual(try StarDict.gunzip(gzip(Data("ab".utf8)) + gzip(Data("cd".utf8))), Data("abcd".utf8))
    }
}

final class BuildTests: XCTestCase {
    func testBuildsAQueryableIndexFromTheDataDir() throws {
        let paths = try temporaryPaths(self)
        for dictionary in DictionarySpec.all {
            try writeStarDict(paths.base(of: dictionary), [("word", "@word /wɜːd/\n- \(dictionary.name)")])
        }
        try Index.build(paths: paths)
        let engine = Engine(paths: paths, systemDictionary: EmptySystemDictionary(), vietnameseDictionary: EmptySystemDictionary())
        let result = try engine.search("WORD")
        XCTAssertEqual(result.hits.map(\.dictionary), DictionarySpec.all.map(\.name))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.database.path + ".tmp"))
    }

    func testMissingDataLeavesNoIndex() throws {
        let paths = try temporaryPaths(self)
        XCTAssertThrowsError(try Index.build(paths: paths)) { error in
            guard case LookupError.missingData = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.database.path))
    }

    func testSyllablesComeFromKVietnamese() {
        let unihan = "U+4E00\tkVietnamese\tnhất\nU+4E00\tkMandarin\tyī\nU+85CD\tkVietnamese\tLam chàm\n"
        XCTAssertEqual(Setup.syllables(fromUnihan: unihan), ["nhất", "lam", "chàm"])
    }

    func testTarballKeepsOnlyTheWantedFilesByBasename() throws {
        let paths = try temporaryPaths(self)
        let source = paths.appDir.appendingPathComponent("src/stardict-ej/")
        try writeStarDict(source.appendingPathComponent("ej"), [("a", "b")])
        try Data("x".utf8).write(to: source.appendingPathComponent("README"))
        let archive = paths.appDir.appendingPathComponent("scratch/archive.tar.bz2")
        try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Setup.run("/usr/bin/tar", ["-cjf", archive.path, "-C", paths.appDir.appendingPathComponent("src").path, "."])
        let target = paths.dataDir.appendingPathComponent("en-ja/ej")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Setup.extract(archive: archive, into: target)
        let files = try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path).sorted()
        XCTAssertEqual(files, ["ej.dict.dz", "ej.idx", "ej.ifo"])
    }
}

final class SearchTests: XCTestCase {
    var db: Database!

    override func setUpWithError() throws {
        db = try memoryIndex([
            ("Anh-Việt", "character", "- nhân vật"),
            ("Anh-Nhật", "character", "性格"),
            ("Việt-Anh", "nghiên cứu", "- research"),
            ("Anh-Việt", "thing", "- vật"),
            ("Anh-Nhật", "things", "事態"),
            ("Việt-Anh", "bu", "- mother"),
            ("Anh-Việt", "run", "- chạy"),
            ("Anh-Việt", "runs", "- những cuộc chạy"),
            ("Anh-Việt", "characterise", "- mô tả"),
        ])
    }

    func testExactMatchReportsTheQuery() throws {
        let result = try search(db, "character")
        XCTAssertEqual(result.matched, "character")
        XCTAssertEqual(result.hits.map(\.dictionary), ["Anh-Việt", "Anh-Nhật"])
    }

    func testMatchesWithoutDiacritics() throws {
        XCTAssertEqual(try search(db, "nghien cuu").hits.first?.word, "nghiên cứu")
    }

    func testFallsBackToABaseFormAndReportsIt() throws {
        let result = try search(db, "characters")
        XCTAssertEqual(result.matched, "character")
        XCTAssertEqual(result.hits.count, 2)
    }

    func testExactHitBeatsInflection() throws {
        XCTAssertEqual(try search(db, "runs").hits.map(\.word), ["runs"])
    }

    func testEachDictionaryResolvesTheWordIndependently() throws {
        let result = try search(db, "things")
        XCTAssertEqual(result.hits.map { "\($0.word) [\($0.dictionary)]" }, ["thing [Anh-Việt]", "things [Anh-Nhật]"])
        // Reported from the highest-priority dictionary.
        XCTAssertEqual(result.matched, "thing")
    }

    func testEnglishInflectionsNeverReachVietnameseHeadwords() throws {
        XCTAssertEqual(try search(db, "bus").hits, [])
    }

    func testVietnameseIYVariantsMatchVietAnhOnly() throws {
        let iyDB = try memoryIndex([
            ("Việt-Anh", "kỹ năng", "- skill"),
            ("Việt-Anh", "bác sĩ", "- doctor"),
            ("Việt-Anh", "quy định", "- regulation"),
            ("Việt-Anh", "ắc qui", "- battery"),
            ("Việt-Anh", "ác quỷ", "- demon"),
            ("Việt-Anh", "chí lý", "- reasonable"),
            ("Việt-Anh", "chi li", "- meticulous"),
            ("Việt-Anh", "bi", "- marble"),
            ("Việt-Anh", "mi", "- eyelash"),
            ("Việt-Anh", "hý", "- neigh"),
            ("Anh-Việt", "city", "- thành phố"),
            ("Anh-Việt", "by", "- bởi"),
            ("Anh-Việt", "my", "- của tôi"),
            ("Anh-Việt", "hi", "- chào"),
        ])
        let result = try search(iyDB, "kĩ năng")
        XCTAssertEqual(result.hits.map(\.word), ["kỹ năng"])
        XCTAssertEqual(result.matched, "kỹ năng")
        XCTAssertEqual(try search(iyDB, "bác sỹ").hits.map(\.word), ["bác sĩ"])
        XCTAssertEqual(try search(iyDB, "qui định").hits.map(\.word), ["quy định"])
        // Exact i/y variants beat diacritic-folded matches on earlier candidates.
        XCTAssertEqual(try search(iyDB, "ắc quy").hits.map(\.word), ["ắc qui"])
        XCTAssertEqual(try search(iyDB, "chý lí").hits.map(\.word), ["chí lý"])
        // Ordinary single-token English words must not pick up unrelated Việt-Anh i/y hits.
        for word in ["by", "my", "hi"] {
            XCTAssertEqual(try search(iyDB, word).hits.map { "\($0.dictionary):\($0.word)" }, ["Anh-Việt:\(word)"], word)
        }
        XCTAssertEqual(vietnameseIYVariants("đố kị"), ["đố kỵ"])
        XCTAssertEqual(vietnameseIYVariants("tài"), [])
        XCTAssertEqual(vietnameseIYVariants("lợi ích"), [])
        XCTAssertEqual(try search(iyDB, "Citi").hits, [])
    }

    func testMissesReturnPrefixSuggestionsShortestFirst() throws {
        let result = try search(db, "charac")
        XCTAssertEqual(result.hits, [])
        XCTAssertEqual(result.suggestions, ["character", "characterise"])
    }

    func testTotalMissReturnsNothing() throws {
        let result = try search(db, "zzzz")
        XCTAssertEqual(result.hits, [])
        XCTAssertEqual(result.suggestions, [])
    }

    func testWantsWikipedia() {
        for query in ["", "lợi ích", "Lợi ích", "LỢI ÍCH", "nghien cuu", "Nghien Cuu", "NGHIEN CUU", "xài", "XÀI", "xai", "Xai"] {
            XCTAssertFalse(wantsWikipedia(["Việt-Anh"], query: query), query)
        }
        for query in ["xAI", "XAI", "UI", "TUI", "OpenAI"] {
            XCTAssertTrue(wantsWikipedia(["Việt-Anh"], query: query), query)
        }
        XCTAssertFalse(wantsWikipedia(["Nhật-Anh"]))
        XCTAssertFalse(wantsWikipedia(["Nhật-Anh"], query: "食べる"))
        XCTAssertTrue(wantsWikipedia(["Anh-Việt"]))
        XCTAssertTrue(wantsWikipedia([]))
        XCTAssertTrue(wantsWikipedia(["Việt-Anh", "Anh-Nhật"]))
    }
}

final class EntryTests: XCTestCase {
    func render(_ hits: [Hit], query: String = "x", matched: String? = nil, suggestions: [String] = []) -> String {
        renderPlain(SearchResult(query: query, hits: hits, suggestions: suggestions, matched: matched ?? query))
    }

    func testNotFoundAndSuggestions() {
        XCTAssertTrue(render([], query: "asdfqwer").contains("asdfqwer — không tìm thấy / not found"))
        XCTAssertTrue(render([], query: "charac", suggestions: ["characterise"]).contains("did you mean"))
    }

    func testHintWhenABaseFormWasUsed() {
        let hit = Hit(dictionary: "Anh-Việt", word: "character", body: "- nhân vật")
        XCTAssertTrue(render([hit], query: "characters", matched: "character").contains("characters → character"))
        XCTAssertFalse(render([hit], query: "character").contains("→"))
    }

    func testPronunciationMovesIntoTheHeader() {
        let entry = Entry(Hit(dictionary: "Anh-Việt", word: "run", body: "@run /rʌn/\n- chạy"))
        XCTAssertEqual(entry.ipa, "rʌn")
        XCTAssertEqual(entry.lines, [.definition("chạy")])
    }

    func testADefinitionOnTheHeadwordLineIsNotLost() {
        let entry = Entry(Hit(dictionary: "Việt-Anh", word: "tết âm lịch", body: "@tết âm lịch - Lunar New Year"))
        XCTAssertEqual(entry.lines, [.definition("Lunar New Year")])
    }

    func testAHeadwordLineRepeatingItselfAddsNothing() {
        let entry = Entry(Hit(dictionary: "Việt-Anh", word: "anh em cọc chèo", body: "@anh em cọc chèo [anh em cọc chèo]"))
        XCTAssertEqual(entry.lines, [])
    }

    func testPartsOfSpeechAndExamples() {
        let entry = Entry(Hit(dictionary: "Anh-Việt", word: "run", body: "* danh từ\n- sự chạy\n=at a run+đang chạy\n=at a run\n辞典"))
        XCTAssertEqual(entry.lines, [
            .partOfSpeech("danh từ"), .definition("sự chạy"),
            .example("at a run", translation: "đang chạy"), .example("at a run", translation: nil), .text("辞典"),
        ])
    }

    func testOnlineSectionsComeLastAndCountAsFound() {
        let article = Article(title: "Google", extract: "A company.", url: Wikipedia.articleURL("Google"))
        let out = renderPlain(SearchResult(query: "Google", hits: [], suggestions: [], matched: "Google"), article: article)
        XCTAssertFalse(out.contains("not found"))
        XCTAssertTrue(out.hasSuffix("CC BY-SA 4.0 · https://en.wikipedia.org/wiki/Google"))
    }
}

final class HistoryTests: XCTestCase {
    func testRecordsMostRecentLastAndMovesRepeats() throws {
        let history = History(url: try temporaryPaths(self).history)
        XCTAssertEqual(history.read(), [])
        for word in ["one", "two", "One", "nghiên cứu"] { history.record(word) }
        XCTAssertEqual(history.read(), ["two", "One", "nghiên cứu"])
    }

    func testKeepsOnlyTheLimit() throws {
        let history = History(url: try temporaryPaths(self).history)
        for i in 0..<(History.limit + 5) { history.record("w\(i)") }
        XCTAssertEqual(history.read().count, History.limit)
        XCTAssertEqual(history.read().last, "w\(History.limit + 4)")
    }

    func testAnUnwritableLocationIsNotFatal() {
        History(url: URL(fileURLWithPath: "/nonexistent/dir/history")).record("word")
    }
}
