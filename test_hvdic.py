#!/usr/bin/env python3
"""Tests for the hvdic source. The parser is the fragile part — if the site is
redesigned, PAGE below is what to re-capture and parse_hvdic is what to fix."""
import contextlib
import io
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lookup as app

# Shaped like a real hvdic.thivien.net page: metadata sections and dictionary
# sections share the same markup, and only the latter are named "Từ điển ...".
PAGE = """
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


class TestHasHan(unittest.TestCase):
    def test_detects_han(self):
        for text in ("學", "学", "學生", "漢字", "a 學 b", "𠀀"):
            self.assertTrue(app.has_han(text), text)

    def test_ignores_everything_else(self):
        for text in ("", "happy", "nghiên cứu", "ひらがな", "한글", "Ω"):
            self.assertFalse(app.has_han(text), text)


class TestParseHvdic(unittest.TestCase):
    def test_reads_the_sino_vietnamese_reading(self):
        self.assertEqual(app.parse_hvdic(PAGE)["reading"], "học")

    def test_keeps_only_the_dictionary_sections(self):
        sources = [s for s, _ in app.parse_hvdic(PAGE)["senses"]]
        self.assertEqual(sources, ["Từ điển phổ thông", "Từ điển Thiều Chửu"])
        # "Âm đọc khác", "Dị thể" and "Từ ghép" share the markup but are not glosses.
        self.assertNotIn("Âm đọc khác", sources)
        self.assertNotIn("Từ ghép 5", sources)

    def test_line_breaks_become_newlines_and_entities_are_decoded(self):
        senses = dict(app.parse_hvdic(PAGE)["senses"])
        self.assertEqual(senses["Từ điển Thiều Chửu"], "① Bắt chước.\n② Chỗ học.")

    def test_caps_the_number_of_sources(self):
        page = "".join(
            f'<p class="hvres-source">Từ điển {i}</p><div class="hvres-meaning">nghĩa {i}</div>'
            for i in range(10)
        )
        self.assertEqual(len(app.parse_hvdic(page)["senses"]), app.HVDIC_MAX_SOURCES)

    def test_caps_the_length_of_a_gloss(self):
        page = ('<p class="hvres-source">Từ điển dài</p>'
                f'<div class="hvres-meaning">{"a" * 5000}</div>')
        self.assertEqual(len(app.parse_hvdic(page)["senses"][0][1]), app.HVDIC_MAX_CHARS)

    def test_a_reading_with_no_glosses_is_still_an_entry(self):
        entry = app.parse_hvdic('Âm Hán Việt: <span>lạc</span>')
        self.assertEqual((entry["reading"], entry["senses"]), ("lạc", []))

    def test_glosses_with_no_reading_are_still_an_entry(self):
        entry = app.parse_hvdic('<p class="hvres-source">Từ điển X</p><div class="hvres-meaning">y</div>')
        self.assertEqual((entry["reading"], entry["senses"]), ("", [("Từ điển X", "y")]))

    def test_a_redesigned_page_yields_nothing_rather_than_junk(self):
        for page in ("", "<html><body>404</body></html>", "<div>not a dictionary</div>", "<<<>>>"):
            self.assertIsNone(app.parse_hvdic(page), page)

    def test_control_characters_from_the_page_are_stripped(self):
        entry = app.parse_hvdic(
            'Âm Hán Việt: <span>h\x1b]0;evil\x07ọc</span>'
            '<p class="hvres-source">Từ điển X</p><div class="hvres-meaning">a\x00b</div>'
        )
        self.assertNotIn("\x1b", entry["reading"])
        self.assertNotIn("\x00", entry["senses"][0][1])


class TestHvdicCache(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(mock.patch.object(app, "APP_DIR", tmp))
        self.enterContext(mock.patch.object(app, "HVDIC_CACHE", os.path.join(tmp, "cache.json")))

    def test_a_miss_fetches_and_a_hit_does_not(self):
        with mock.patch.object(app, "hvdic_fetch", return_value=PAGE) as fetch:
            first = app.hvdic_entry("學")
            second = app.hvdic_entry("學")
        fetch.assert_called_once_with("學")
        self.assertEqual(first, second)
        self.assertEqual(first["reading"], "học")

    def test_a_page_without_an_entry_is_not_refetched(self):
        with mock.patch.object(app, "hvdic_fetch", return_value="<html>nothing</html>") as fetch:
            self.assertIsNone(app.hvdic_entry("x"))
            self.assertIsNone(app.hvdic_entry("x"))
        fetch.assert_called_once()

    def test_bumping_the_parser_version_discards_old_entries(self):
        with mock.patch.object(app, "hvdic_fetch", return_value=PAGE) as fetch:
            app.hvdic_entry("學")
            with mock.patch.object(app, "HVDIC_PARSER", app.HVDIC_PARSER + 1):
                app.hvdic_entry("學")
        self.assertEqual(fetch.call_count, 2)

    def test_a_corrupt_cache_is_ignored(self):
        with open(app.HVDIC_CACHE, "w") as fh:
            fh.write("{not json")
        with mock.patch.object(app, "hvdic_fetch", return_value=PAGE):
            self.assertEqual(app.hvdic_entry("學")["reading"], "học")

    def test_the_cache_is_capped(self):
        with mock.patch.object(app, "HVDIC_CACHE_LIMIT", 3):
            with mock.patch.object(app, "hvdic_fetch", return_value=PAGE):
                for ch in "一二三四五":
                    app.hvdic_entry(ch)
        with open(app.HVDIC_CACHE, encoding="utf-8") as fh:
            entries = json.load(fh)["entries"]
        self.assertEqual(list(entries), ["三", "四", "五"])

    def test_a_network_failure_returns_nothing_and_is_not_cached(self):
        with mock.patch.object(app, "hvdic_fetch", side_effect=OSError("offline")) as fetch:
            self.assertIsNone(app.hvdic_entry("學"))
            self.assertIsNone(app.hvdic_entry("學"))
        self.assertEqual(fetch.call_count, 2)

    def test_an_unwritable_cache_is_not_fatal(self):
        with mock.patch.object(app.os, "makedirs", side_effect=OSError("read-only")):
            with mock.patch.object(app, "hvdic_fetch", return_value=PAGE):
                self.assertEqual(app.hvdic_entry("學")["reading"], "học")


class TestHvdicInLookup(unittest.TestCase):
    def index(self, tmp):
        db = os.path.join(tmp, "index.db")
        con = sqlite3.connect(db)
        con.execute("CREATE TABLE entries(dict TEXT, word TEXT, lword TEXT, norm TEXT, body TEXT)")
        con.commit(); con.close()
        return db

    def run_lookup(self, query):
        with tempfile.TemporaryDirectory() as tmp:
            with (
                mock.patch.object(app, "DB", self.index(tmp)),
                mock.patch.object(app, "APP_DIR", tmp),
                mock.patch.object(app, "HISTORY", os.path.join(tmp, "history")),
                mock.patch.object(app, "hvdic_entry",
                                  return_value={"reading": "học", "senses": [("Từ điển X", "học hành")],
                                                "url": "https://hvdic.thivien.net/whv/x"}) as hv,
                mock.patch.object(app, "wiki_summary", return_value=None) as wiki,
                mock.patch.object(sys, "argv", ["lookup", query]),
                contextlib.redirect_stdout(io.StringIO()) as out,
            ):
                app.main()
        return out.getvalue(), hv, wiki

    def test_han_text_is_sent_to_hvdic_and_not_to_wikipedia(self):
        text, hv, wiki = self.run_lookup("學")
        hv.assert_called_once_with("學")
        wiki.assert_not_called()
        self.assertIn("[Hán-Việt]", text)
        self.assertIn("âm: học", text)
        self.assertNotIn("không tìm thấy", text)

    def test_non_han_text_never_reaches_hvdic(self):
        _, hv, _ = self.run_lookup("happy")
        hv.assert_not_called()


if __name__ == "__main__":
    unittest.main(verbosity=2)
