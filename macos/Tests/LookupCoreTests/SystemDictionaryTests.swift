import XCTest
@testable import LookupCore

final class SystemDictionaryTests: XCTestCase {
    private let happyXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns:d="http://www.apple.com/DTDs/DictionaryService-1.0.rng"><body>
        <d:entry id="WDEJ_h0002580" d:title="happy" class="entry">
          <span class="hwg x_xh0">
            <span class="hw">hap･py </span>
            <span class="pr"> | <span class="ph ty_発音">hǽpi</span> | </span>
          </span>
          <span class="gramb x_xd0">
            <span class="x_xdh">
              <span class="ps x_rr">形容詞</span>
              <span class="frmg"><span class="frm">-pier</span>; <span class="frm">-piest </span></span>
            </span>
            <span class="semb x_xd1 hasSn">
              <span class="sn x_xdh">1 </span>
              <span class="trgg x_xd2"><span class="trg">うれしい, 幸せな</span></span>
              <span class="exg x_xd2 hasSn">
                <span class="x_xdh"><span class="sn">▸ </span><span class="ex">I'm happy to meet you.</span></span>
                <span class="trg x_xd3"><span class="trans">お目にかかれてうれしい</span></span>
              </span>
            </span>
            <span class="box x_xd1"><span class="title">語法のポイント</span><span>ignored box</span></span>
          </span>
        </d:entry>
        </body></html>
        """

    private let taberuXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns:d="http://www.apple.com/DTDs/DictionaryService-1.0.rng"><body>
        <d:entry id="WDJE16ta0013270" d:title="食べる" class="entry">
          <span class="hwg x_xh0">
            <span class="hw">たべる </span>
            <span class="hvg">【<span class="hv">食べる</span>】 </span>
          </span>
          <span class="box t_word_choice"><span>WORD CHOICE skipped</span></span>
          <span class="gramb x_xd0 hasSn">
            <span class="x_xdh"><span class="sn">1 </span><span class="ind">【食べ物を食べる】</span></span>
            <span class="semb x_xd1">
              <span class="trgg x_xd2"><span class="trg">eat* ; have*</span></span>
              <span class="exg x_xd2 hasSn">
                <span class="x_xdh"><span class="sn">▸ </span><span class="ex">朝食を食べる </span></span>
                <span class="trg x_xd3"><span class="trans">eat breakfast.</span></span>
              </span>
            </span>
            <span class="semb x_xd1">
              <span class="hv x_xdh">…を食べる</span>
              <span class="csec x_xd2">
                <span class="cwg"><span class="cw">食べ放題</span></span>
                <span class="gramb"><span class="trg">all-you-can-eat</span></span>
              </span>
            </span>
          </span>
        </d:entry>
        </body></html>
        """

    func testParsesEnglishToJapaneseEntry() throws {
        let entry = try XCTUnwrap(WisdomParser.parse(happyXML))
        XCTAssertEqual(entry.dictionary, "Anh-Nhật")
        XCTAssertEqual(entry.headword, "happy")
        XCTAssertEqual(entry.ipa, "hǽpi")
        XCTAssertNil(entry.reading)
        XCTAssertEqual(entry.lines, [
            .partOfSpeech("形容詞  -pier; -piest"),
            .definition("うれしい, 幸せな"),
            .example("I'm happy to meet you.", translation: "お目にかかれてうれしい"),
        ])
    }

    func testParsesJapaneseToEnglishEntryWithReading() throws {
        let entry = try XCTUnwrap(WisdomParser.parse(taberuXML))
        XCTAssertEqual(entry.dictionary, "Nhật-Anh")
        XCTAssertEqual(entry.headword, "食べる")
        XCTAssertNil(entry.ipa)
        XCTAssertEqual(entry.reading, "たべる")
        XCTAssertEqual(entry.lines, [
            .partOfSpeech("【食べ物を食べる】"),
            .definition("eat* ; have*"),
            .example("朝食を食べる", translation: "eat breakfast."),
            .heading("…を食べる"),
            .example("食べ放題", translation: "all-you-can-eat"),
        ])

        let hit = Hit(dictionary: entry.dictionary, word: entry.headword, body: "", entry: entry)
        let plain = renderPlain(SearchResult(query: "食べました", hits: [hit], suggestions: [], matched: "食べる"))
        XCTAssertTrue(plain.contains("食べました → 食べる"))
        XCTAssertTrue(plain.contains("食べる  たべる  [Nhật-Anh]"))
        XCTAssertTrue(plain.contains("eat* ; have*"))
    }

    func testSelectRecordsRanksExactCaseBeforeAcronymsAndAffixes() {
        let catRecords = [
            WisdomRecord(id: "1", title: "CAT", xml: nil, plainFallback: "scan"),
            WisdomRecord(id: "2", title: "cat", xml: nil, plainFallback: "animal"),
            WisdomRecord(id: "3", title: "cat", xml: nil, plainFallback: "caterpillar"),
        ]
        XCTAssertEqual(WisdomParser.selectRecords(catRecords, for: "cat").map(\.id), ["2", "3"])
        XCTAssertEqual(WisdomParser.selectRecords(catRecords, for: "CAT").map(\.id), ["1"])

        let manRecords = [
            WisdomRecord(id: "1", title: "advance", xml: nil, plainFallback: "sub"),
            WisdomRecord(id: "2", title: "Man", xml: nil, plainFallback: "isle"),
            WisdomRecord(id: "3", title: "man", xml: nil, plainFallback: "person"),
            WisdomRecord(id: "4", title: "-man", xml: nil, plainFallback: "suffix"),
        ]
        XCTAssertEqual(WisdomParser.selectRecords(manRecords, for: "man").map(\.id), ["3"])

        // Case-folded fallback when exact case is absent: "internet" → "Internet".
        let internetRecords = [WisdomRecord(id: "1", title: "Internet", xml: nil, plainFallback: "net")]
        XCTAssertEqual(WisdomParser.selectRecords(internetRecords, for: "internet").map(\.id), ["1"])

        // Lemmatized fallback drops affixes: "食べました" → "食べる".
        let lemmaRecords = [
            WisdomRecord(id: "1", title: "食べる", xml: nil, plainFallback: "eat"),
            WisdomRecord(id: "2", title: "-食べる", xml: nil, plainFallback: "affix"),
        ]
        XCTAssertEqual(WisdomParser.selectRecords(lemmaRecords, for: "食べました").map(\.id), ["1"])
    }

    func testCleanHeadwordStripsReadingBrackets() {
        XCTAssertEqual(SystemJapaneseDictionary.cleanHeadword("食べる【たべる】"), "食べる")
        XCTAssertEqual(SystemJapaneseDictionary.cleanHeadword("happy"), "happy")
    }

    func testEngineMergesSystemDictionaryAndIgnoresLegacySqlJapaneseRows() throws {
        let paths = try temporaryPaths(self)
        try writeStarDict(paths.base(of: DictionarySpec.all[0]), [("cat", "@cat /kæt/\n- con mèo")])
        try writeStarDict(paths.base(of: DictionarySpec.all[1]), [("mèo", "- cat")])
        try Index.build(paths: paths)
        // Simulate an un-rebuilt index that still carries legacy EJ-GENE95 rows.
        let db = try Database(path: paths.database.path)
        try db.insert("INSERT INTO entries VALUES(?,?,?,?,?)", rows: [Index.row("Anh-Nhật", "cat", "男,やつ,猫")])
        db.close()

        let wisdomEntry = try XCTUnwrap(WisdomParser.parse(happyXML))
        let catEntry = Entry(dictionary: "Anh-Nhật", headword: "cat", ipa: "kæt", lines: [.definition("ネコ")])
        let taberuEntry = try XCTUnwrap(WisdomParser.parse(taberuXML))
        let system = FakeSystemDictionary(
            hits: [
                "cat": [Hit(dictionary: "Anh-Nhật", word: "cat", body: "", entry: catEntry)],
                "happy": [Hit(dictionary: "Anh-Nhật", word: "happy", body: "", entry: wisdomEntry)],
                "食べました": [Hit(dictionary: "Nhật-Anh", word: "食べる", body: "", entry: taberuEntry)],
            ],
            prefixSuggestions: ["食べ": ["食べる", "食べ放題"]])
        let engine = Engine(paths: paths, systemDictionary: system)

        let catResult = try engine.search("cat")
        XCTAssertEqual(catResult.hits.map(\.dictionary), ["Anh-Việt", "Anh-Nhật"])
        XCTAssertEqual(Entry(catResult.hits[1]).lines, [.definition("ネコ")])

        let jaResult = try engine.search("食べました")
        XCTAssertEqual(jaResult.hits.map(\.dictionary), ["Nhật-Anh"])
        XCTAssertEqual(jaResult.matched, "食べる")

        let missResult = try engine.search("食べ")
        XCTAssertEqual(missResult.suggestions, ["食べる", "食べ放題"])

        // Legacy EJ-GENE95 row must not inflate the indexed count.
        XCTAssertEqual(engine.entryCount(), 2)
    }

    func testJapaneseKanaQueriesSkipHvdicAndWikipediaWhileKanjiKeepsHvdic() async throws {
        let paths = try temporaryPaths(self)
        let engine = Engine(paths: paths, fetch: FakeNetwork().fetcher, systemDictionary: EmptySystemDictionary())
        let both = OnlineSources(wikipedia: true, hanViet: true)

        let taberu = SearchResult(
            query: "食べる",
            hits: [Hit(dictionary: "Nhật-Anh", word: "食べる", body: "")],
            suggestions: [], matched: "食べる")
        let arigatou = SearchResult(query: "ありがとう", hits: [], suggestions: [], matched: "ありがとう")
        let neko = SearchResult(
            query: "猫",
            hits: [Hit(dictionary: "Nhật-Anh", word: "猫", body: "")],
            suggestions: [], matched: "猫")
        let internet = SearchResult(
            query: "internet",
            hits: [Hit(dictionary: "Anh-Nhật", word: "Internet", body: "")],
            suggestions: [], matched: "Internet")

        let pTaberu = await engine.plan(taberu, sources: both)
        XCTAssertEqual(pTaberu, OnlinePlan(hanViet: false, wikipedia: false))
        let pArigatou = await engine.plan(arigatou, sources: both)
        XCTAssertEqual(pArigatou, OnlinePlan(hanViet: false, wikipedia: false))
        let pNeko = await engine.plan(neko, sources: both)
        XCTAssertEqual(pNeko, OnlinePlan(hanViet: true, wikipedia: false))
        let pInternet = await engine.plan(internet, sources: both)
        XCTAssertEqual(pInternet, OnlinePlan(hanViet: false, wikipedia: true))
    }
}
