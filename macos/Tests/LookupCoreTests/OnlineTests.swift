import XCTest
@testable import LookupCore

// Shaped like a real hvdic.thivien.net page; the same fixture as test_hvdic.py.
let page = """
    <div class="hvres-details">
      <div>Âm Hán Việt: <span class="hvres-goto-link" data-goto-idx="1">học</span><br/>Tổng nét: 16</div>
      <p class="hvres-source">Âm đọc khác</p>
      <div class="hvres-meaning">Âm Quan thoại: xu&eacute;</div>
      <p class="hvres-source">Dị thể 6</p>
      <div class="hvres-meaning">学教</div>
    </div>
    <div class="hvres-details">
      <p data-duid="abc" class="hvres-source">Từ điển phổ thông</p>
      <div class="hvres-meaning han-clickable">học hành</div>
      <p data-duid="def" class="hvres-source">Từ điển Thiều Chửu</p>
      <div class="hvres-meaning han-clickable">① Bắt chước.<br />② Chỗ học.</div>
      <p class="hvres-source">Từ ghép 5</p>
      <div class="hvres-meaning">học đường</div>
    </div>
    """

let searchPage = """
    <a class="hvres-goto-link" data-goto-idx="0">一 nhất</a>
    <a class="hvres-goto-link" data-goto-idx="1">壹 nhất</a>
    <a class="hvres-goto-link" data-goto-idx="2">一 nhất</a>
    <a class="hvres-goto-link">nhất</a>
    <div class="hvres-details">
      <p class="hvres-source">Âm đọc khác</p><div class="hvres-meaning">yi1</div>
      <p class="hvres-source">Từ điển phổ thông</p><div class="hvres-meaning">một, 1</div>
    </div>
    """

final class HvdicParserTests: XCTestCase {
    func testReadsTheReadingAndKeepsOnlyDictionarySections() throws {
        let entry = try XCTUnwrap(Hvdic.parse(page))
        XCTAssertEqual(entry.reading, "học")
        XCTAssertEqual(entry.senses.map(\.source), ["Từ điển phổ thông", "Từ điển Thiều Chửu"])
        XCTAssertEqual(entry.senses[1].meaning, "① Bắt chước.\n② Chỗ học.")
    }

    func testCapsSourcesAndGlossLength() throws {
        let many = (0..<10).map { "<p class=\"hvres-source\">Từ điển \($0)</p><div class=\"hvres-meaning\">nghĩa</div>" }.joined()
        XCTAssertEqual(Hvdic.parse(many)?.senses.count, Hvdic.maxSources)
        let long = "<p class=\"hvres-source\">Từ điển dài</p><div class=\"hvres-meaning\">\(String(repeating: "a", count: 5000))</div>"
        XCTAssertEqual(Hvdic.parse(long)?.senses.first?.meaning.count, Hvdic.maxChars)
    }

    func testPartialEntriesAndRedesigns() {
        XCTAssertEqual(Hvdic.parse("Âm Hán Việt: <span>lạc</span>")?.reading, "lạc")
        XCTAssertEqual(Hvdic.parse("<p class=\"hvres-source\">Từ điển X</p><div class=\"hvres-meaning\">y</div>")?.senses.count, 1)
        for junk in ["", "<html><body>404</body></html>", "<div>not a dictionary</div>", "<<<>>>"] {
            XCTAssertNil(Hvdic.parse(junk), junk)
        }
    }

    func testControlCharactersAreStripped() throws {
        let entry = try XCTUnwrap(Hvdic.parse(
            "Âm Hán Việt: <span>h\u{1B}]0;evil\u{07}ọc</span><p class=\"hvres-source\">Từ điển X</p><div class=\"hvres-meaning\">a\u{0}b</div>"))
        XCTAssertFalse(entry.reading.contains("\u{1B}"))
        XCTAssertEqual(entry.senses[0].meaning, "ab")
    }

    func testSearchPageListsCharactersOnce() throws {
        let entry = try XCTUnwrap(Hvdic.parseSearch(searchPage))
        XCTAssertEqual(entry.chars, ["一", "壹"])
        XCTAssertEqual(entry.senses, [.init(source: "Từ điển phổ thông", meaning: "một, 1")])
        for empty in ["", "<html>no results</html>", "<a class=\"hvres-goto-link\">nhất</a>"] {
            XCTAssertNil(Hvdic.parseSearch(empty), empty)
        }
    }

    func testURLs() {
        XCTAssertEqual(Hvdic.url(for: "學").absoluteString, "https://hvdic.thivien.net/whv/%E5%AD%B8")
        XCTAssertEqual(Hvdic.url(for: "nhất").absoluteString, "https://hvdic.thivien.net/?Value=nh%E1%BA%A5t&Mode=1&Type=3")
    }
}

final class HanVietClientTests: XCTestCase {
    func client(_ network: FakeNetwork, syllables: [String] = ["nhất", "lam", "a", "ui"]) throws -> (HanVietClient, Paths) {
        let paths = try temporaryPaths(self)
        try (syllables.joined(separator: "\n") + "\n").write(to: paths.syllables, atomically: true, encoding: .utf8)
        return (HanVietClient(paths: paths, fetch: network.fetcher), paths)
    }

    func testTheGate() async throws {
        let (hv, _) = try client(FakeNetwork())
        for word in ["nhất", "lam", "NHẤT", "ui", "學"] {
            let wants = await hv.wants(word)
            XCTAssertTrue(wants, word)
        }
        for word in ["happy", "lợi ích", "nhất lam", "UI", "xAI", ""] {
            let wants = await hv.wants(word)
            XCTAssertFalse(wants, word)
        }
    }

    func testAMissingSyllableFileOnlyDisablesReadings() async {
        let hv = HanVietClient(paths: Paths(appDir: URL(fileURLWithPath: "/nonexistent")), fetch: FakeNetwork().fetcher)
        let reading = await hv.wants("nhất")
        let han = await hv.wants("學")
        XCTAssertFalse(reading)
        XCTAssertTrue(han)
    }

    func testAMissFetchesAndAHitDoesNot() async throws {
        let network = FakeNetwork()
        network.responses["whv/"] = (200, page)
        let (hv, paths) = try client(network)
        let first = await hv.entry("學")
        XCTAssertEqual(first?.reading, "học")
        // A fresh client reads the cache file: no second request.
        let again = await HanVietClient(paths: paths, fetch: network.fetcher).entry("學")
        XCTAssertEqual(again, first)
        XCTAssertEqual(network.requests.count, 1)
    }

    func testAPageWithoutAnEntryIsCachedAsAMiss() async throws {
        let network = FakeNetwork()
        network.responses["whv/"] = (200, "<html>nothing</html>")
        let (hv, _) = try client(network)
        let first = await hv.entry("學")
        let second = await hv.entry("學")
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(network.requests.count, 1)
    }

    func testNetworkFailuresAndErrorPagesAreNotCached() async throws {
        let network = FakeNetwork()
        network.fails = true
        let (hv, _) = try client(network)
        let offline = await hv.entry("學")
        XCTAssertNil(offline)
        network.fails = false
        network.responses["whv/"] = (503, page)
        let erroring = await hv.entry("學")
        XCTAssertNil(erroring)
        network.responses["whv/"] = (200, page)
        let recovered = await hv.entry("學")
        XCTAssertNotNil(recovered)
        XCTAssertEqual(network.requests.count, 3)
    }

    func testAReadingUsesTheSearchForm() async throws {
        let network = FakeNetwork()
        network.responses["Value="] = (200, searchPage)
        let (hv, _) = try client(network)
        let entry = await hv.entry("nhất")
        XCTAssertEqual(entry?.chars, ["一", "壹"])
        XCTAssertTrue(network.requests[0].absoluteString.contains("Mode=1&Type=3"))
    }

    func testOldParserEntriesAndCorruptCachesAreIgnored() async throws {
        let network = FakeNetwork()
        network.responses["whv/"] = (200, page)
        let (_, paths) = try client(network)
        try Data(#"{"parser": 1, "entries": [{"query": "學", "entry": null}]}"#.utf8).write(to: paths.hvdicCache)
        let fromOld = await HanVietClient(paths: paths, fetch: network.fetcher).entry("學")
        XCTAssertNotNil(fromOld)
        try Data("not json".utf8).write(to: paths.hvdicCache)
        let fromCorrupt = await HanVietClient(paths: paths, fetch: network.fetcher).entry("學")
        XCTAssertNotNil(fromCorrupt)
    }

    func testTheCacheIsCapped() async throws {
        let network = FakeNetwork()
        network.responses["whv/"] = (200, "<html></html>")
        let (hv, paths) = try client(network)
        let base = 0x4E00
        for i in 0..<(Hvdic.cacheLimit + 3) {
            _ = await hv.entry(String(Unicode.Scalar(UInt32(base + i))!))
        }
        let data = try Data(contentsOf: paths.hvdicCache)
        let file = try JSONDecoder().decode(HanVietClient.CacheFile.self, from: data)
        XCTAssertEqual(file.entries.count, Hvdic.cacheLimit)
        XCTAssertEqual(file.entries.first?.query, String(Unicode.Scalar(UInt32(base + 3))!))
    }
}

final class WikipediaTests: XCTestCase {
    func json(_ page: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["query": ["pages": [page]]]), as: UTF8.self)
    }

    func testReturnsTheTopArticle() async throws {
        let network = FakeNetwork()
        network.responses["api.php"] = (200, json(["title": "Google", "extract": "Google LLC is…", "index": 1]))
        let article = await Wikipedia.summary("Google", using: network.fetcher)
        XCTAssertEqual(article, Article(title: "Google", extract: "Google LLC is…",
                                        url: URL(string: "https://en.wikipedia.org/wiki/Google")!))
    }

    func testDisambiguationPagesAreDropped() async {
        let network = FakeNetwork()
        network.responses["api.php"] = (200, json(["title": "Things", "extract": "Things may refer to:",
                                                    "pageprops": ["disambiguation": ""]]))
        let article = await Wikipedia.summary("things", using: network.fetcher)
        XCTAssertNil(article)
    }

    func testMissingEmptyBrokenAndUnreachableAllYieldNothing() async {
        for body in [json(["title": "X", "missing": true]), json(["title": "X", "extract": "  "]),
                     "{\"error\": {}}", "not json", "{}"]
        {
            let network = FakeNetwork()
            network.responses["api.php"] = (200, body)
            let article = await Wikipedia.summary("x", using: network.fetcher)
            XCTAssertNil(article, body)
        }
        let down = FakeNetwork()
        down.fails = true
        let article = await Wikipedia.summary("x", using: down.fetcher)
        XCTAssertNil(article)
    }

    func testRemoteTextCannotCarryEscapesAndTheURLIsRebuilt() async throws {
        let network = FakeNetwork()
        network.responses["api.php"] = (200, json(["title": "Evil\u{1B}]8;;x\u{07} Title", "extract": "a\u{1B}[31mb"]))
        let article = try await XCTUnwrapAsync(await Wikipedia.summary("x", using: network.fetcher))
        XCTAssertFalse(article.title.contains("\u{1B}"))
        XCTAssertEqual(article.extract, "a[31mb")
        XCTAssertFalse(article.url.absoluteString.contains("\u{1B}"))
        XCTAssertTrue(article.url.absoluteString.hasPrefix("https://en.wikipedia.org/wiki/Evil%1B"))
    }

    func testTheRequestEncodesPlusAndAsksForDisambiguationFlags() {
        let url = Wikipedia.summaryURL("C++").absoluteString
        XCTAssertTrue(url.contains("gsrsearch=C%2B%2B"))
        XCTAssertTrue(url.contains("ppprop=disambiguation"))
        XCTAssertTrue(url.contains("gsrlimit=1"))
    }

    func testArticleURLsEscapeEverything() {
        XCTAssertEqual(Wikipedia.articleURL("AC/DC").absoluteString, "https://en.wikipedia.org/wiki/AC%2FDC")
        XCTAssertEqual(Wikipedia.articleURL("Đà Nẵng").absoluteString, "https://en.wikipedia.org/wiki/%C4%90%C3%A0_N%E1%BA%B5ng")
    }
}

final class GoogleTests: XCTestCase {
    func testSearchURLEncodesSpecialCharactersAndUnicode() {
        XCTAssertEqual(Google.searchURL(for: "omarchy")?.absoluteString, "https://www.google.com/search?q=omarchy")
        XCTAssertEqual(Google.searchURL(for: "  C++ & Swift?  ")?.absoluteString,
                       "https://www.google.com/search?q=C%2B%2B%20%26%20Swift%3F")
        XCTAssertEqual(Google.searchURL(for: "Đà Nẵng")?.absoluteString,
                       "https://www.google.com/search?q=%C4%90%C3%A0%20N%E1%BA%B5ng")
        XCTAssertEqual(Google.searchURL(for: "學")?.absoluteString,
                       "https://www.google.com/search?q=%E5%AD%B8")
    }

    func testBlankInputHasNoSearchURL() {
        XCTAssertNil(Google.searchURL(for: ""))
        XCTAssertNil(Google.searchURL(for: "   \n\t  "))
    }
}

func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}
