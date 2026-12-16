#!/usr/bin/env python3
import contextlib
import gzip
import io
import os
import pathlib
import sqlite3
import struct
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lookup as app


def write_stardict(directory, name, entries, trailing=b""):
    base = os.path.join(directory, name)
    os.makedirs(os.path.dirname(base), exist_ok=True)
    body, idx = b"", b""
    for word, definition in entries:
        blob = definition.encode()
        idx += word.encode() + b"\0" + struct.pack(">II", len(body), len(blob))
        body += blob
    with gzip.open(base + ".dict.dz", "wb") as fh:
        fh.write(body)
    with open(base + ".idx", "wb") as fh:
        fh.write(idx + trailing)
    with open(base + ".ifo", "w") as fh:
        fh.write("StarDict's dict ifo file\n")
    return base


def memory_db(rows):
    con = sqlite3.connect(":memory:")
    con.execute("CREATE TABLE entries(dict TEXT, word TEXT, lword TEXT, norm TEXT, body TEXT)")
    con.executemany(
        "INSERT INTO entries VALUES(?,?,?,?,?)",
        [(d, w, w.lower(), app.normalize(w), b) for d, w, b in rows],
    )
    return con


class TestNormalize(unittest.TestCase):
    def test_strips_vietnamese_tone_marks(self):
        self.assertEqual(app.normalize("nghiên cứu"), "nghien cuu")
        self.assertEqual(app.normalize("hạnh phúc"), "hanh phuc")

    def test_folds_d_with_stroke(self):
        self.assertEqual(app.normalize("đường"), "duong")

    def test_lowercases_and_trims(self):
        self.assertEqual(app.normalize("  Hạnh Phúc  "), "hanh phuc")

    def test_leaves_ascii_alone(self):
        self.assertEqual(app.normalize("Running"), "running")


class TestCleanQuery(unittest.TestCase):
    def test_strips_surrounding_punctuation(self):
        self.assertEqual(app.clean_query('"serendipity,"'), "serendipity")
        self.assertEqual(app.clean_query("(character)"), "character")
        self.assertEqual(app.clean_query("word."), "word")

    def test_collapses_whitespace(self):
        self.assertEqual(app.clean_query("  nghiên   cứu \n"), "nghiên cứu")

    def test_keeps_inner_punctuation(self):
        self.assertEqual(app.clean_query("well-known"), "well-known")

    def test_caps_length(self):
        self.assertEqual(len(app.clean_query("a" * 200)), 80)

    def test_punctuation_only_yields_empty(self):
        self.assertEqual(app.clean_query("..."), "")


class TestBaseForms(unittest.TestCase):
    def assertResolves(self, word, expected):
        self.assertIn(expected, app.base_forms(word))

    def test_regular_plurals(self):
        self.assertResolves("characters", "character")
        self.assertResolves("cars", "car")
        self.assertResolves("boxes", "box")

    def test_y_plurals(self):
        self.assertResolves("studies", "study")
        self.assertResolves("flies", "fly")

    def test_f_plurals(self):
        self.assertResolves("wolves", "wolf")
        self.assertResolves("knives", "knife")

    def test_past_and_progressive(self):
        self.assertResolves("watched", "watch")
        self.assertResolves("stopped", "stop")
        self.assertResolves("running", "run")
        self.assertResolves("making", "make")

    def test_comparatives(self):
        self.assertResolves("happier", "happy")
        self.assertResolves("quickest", "quick")

    def test_adverbs(self):
        self.assertResolves("quickly", "quick")

    def test_most_specific_rule_wins(self):
        self.assertEqual(app.base_forms("studies")[0], "study")
        self.assertEqual(app.base_forms("wolves")[0], "wolf")

    def test_never_returns_the_word_itself(self):
        for word in ("characters", "running", "happier", "less"):
            self.assertNotIn(word, app.base_forms(word))

    def test_ignores_words_too_short_to_reduce(self):
        self.assertEqual(app.base_forms("is"), [])
        self.assertEqual(app.base_forms("as"), [])

    def test_no_candidate_is_a_single_character(self):
        for word in ("ties", "ads", "ing"):
            self.assertTrue(all(len(f) > 1 for f in app.base_forms(word)))


class TestReadStardict(unittest.TestCase):
    def test_round_trips_entries(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = write_stardict(tmp, "d/d", [("run", "chạy"), ("walk", "đi bộ")])
            self.assertEqual(list(app.read_stardict(base)), [("run", "chạy"), ("walk", "đi bộ")])

    def test_handles_non_ascii_headwords(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = write_stardict(tmp, "d/d", [("nghiên cứu", "to study"), ("辞書", "dictionary")])
            self.assertEqual([w for w, _ in app.read_stardict(base)], ["nghiên cứu", "辞書"])

    def test_tolerates_stray_trailing_byte(self):
        # jmdict-en-ja ends with a newline after the last entry; that used to crash the build.
        with tempfile.TemporaryDirectory() as tmp:
            base = write_stardict(tmp, "d/d", [("run", "chạy")], trailing=b"\n")
            self.assertEqual(list(app.read_stardict(base)), [("run", "chạy")])


class TestFetchTarball(unittest.TestCase):
    def make_tarball(self, directory, members):
        path = os.path.join(directory, "dict.tar.bz2")
        with tarfile.open(path, "w:bz2") as tar:
            for name, content in members.items():
                blob = content.encode()
                info = tarfile.TarInfo(name)
                info.size = len(blob)
                tar.addfile(info, io.BytesIO(blob))
        return pathlib.Path(path).as_uri()

    def test_extracts_the_three_stardict_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            url = self.make_tarball(
                tmp,
                {
                    "stardict-ej-2.4.2/ej.ifo": "ifo",
                    "stardict-ej-2.4.2/ej.idx": "idx",
                    "stardict-ej-2.4.2/ej.dict.dz": "dict",
                },
            )
            target = os.path.join(tmp, "out", "ej")
            os.makedirs(os.path.dirname(target))
            app.fetch_tarball(url, target)
            self.assertEqual(pathlib.Path(target + ".ifo").read_text(), "ifo")
            self.assertEqual(pathlib.Path(target + ".idx").read_text(), "idx")
            self.assertEqual(pathlib.Path(target + ".dict.dz").read_text(), "dict")

    def test_ignores_paths_that_escape_the_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            url = self.make_tarball(
                tmp,
                {
                    "../../escaped.txt": "evil",
                    "pkg/ej.ifo": "ifo",
                    "pkg/ej.idx": "idx",
                    "pkg/ej.dict.dz": "dict",
                },
            )
            target = os.path.join(tmp, "out", "ej")
            os.makedirs(os.path.dirname(target))
            app.fetch_tarball(url, target)
            self.assertFalse(os.path.exists(os.path.join(tmp, "escaped.txt")))
            self.assertFalse(os.path.exists(os.path.abspath(os.path.join(tmp, "..", "escaped.txt"))))
            self.assertTrue(os.path.exists(target + ".ifo"))

    def test_reports_an_incomplete_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            url = self.make_tarball(tmp, {"pkg/ej.ifo": "ifo"})
            target = os.path.join(tmp, "out", "ej")
            os.makedirs(os.path.dirname(target))
            with self.assertRaises(SystemExit):
                app.fetch_tarball(url, target)


class TestSearch(unittest.TestCase):
    def setUp(self):
        self.con = memory_db(
            [
                ("Anh-Việt", "character", "@character\n- nhân vật"),
                ("Anh-Nhật", "character", "登場人物"),
                ("Anh-Việt", "characterise", "- mô tả"),
                ("Việt-Anh", "nghiên cứu", "- to study"),
                ("Anh-Việt", "less", "- ít hơn"),
            ]
        )
        self.addCleanup(self.con.close)

    def test_exact_match_reports_the_query_as_matched(self):
        rows, suggestions, matched = app.search(self.con, "character")
        self.assertEqual(matched, "character")
        self.assertEqual(suggestions, [])
        self.assertEqual(len(rows), 2)

    def test_returns_every_dictionary_holding_the_word(self):
        rows, _, _ = app.search(self.con, "character")
        self.assertEqual([r[0] for r in rows], ["Anh-Việt", "Anh-Nhật"])

    def test_matches_without_diacritics(self):
        rows, _, matched = app.search(self.con, "nghien cuu")
        self.assertEqual(rows[0][1], "nghiên cứu")
        self.assertEqual(matched, "nghien cuu")

    def test_falls_back_to_base_form_and_reports_it(self):
        rows, _, matched = app.search(self.con, "characters")
        self.assertEqual(matched, "character")
        self.assertEqual(len(rows), 2)

    def test_exact_hit_beats_inflection(self):
        # "less" must not be reduced to "les" when it is a headword itself.
        rows, _, matched = app.search(self.con, "less")
        self.assertEqual(matched, "less")
        self.assertEqual(rows[0][1], "less")

    def test_ignores_surrounding_whitespace(self):
        _, _, matched = app.search(self.con, "  character  ")
        self.assertEqual(matched, "character")

    def test_each_dictionary_resolves_the_word_independently(self):
        # "things" is a headword in one dictionary; that must not stop the other
        # from falling back to "thing".
        con = memory_db([("Anh-Việt", "thing", "- cái"), ("Anh-Nhật", "things", "事態")])
        self.addCleanup(con.close)
        rows, _, matched = app.search(con, "things")
        self.assertEqual([(r[0], r[1]) for r in rows],
                         [("Anh-Việt", "thing"), ("Anh-Nhật", "things")])
        self.assertEqual(matched, "thing")

    def test_results_follow_dictionary_priority_not_insertion_order(self):
        con = memory_db([("Anh-Nhật", "things", "事態"), ("Anh-Việt", "thing", "- cái")])
        self.addCleanup(con.close)
        rows, _, _ = app.search(con, "things")
        self.assertEqual([r[0] for r in rows], ["Anh-Việt", "Anh-Nhật"])

    def test_english_inflections_are_never_applied_to_vietnamese_headwords(self):
        # Stripping the plural of "bus" would otherwise match the Vietnamese "bu".
        con = memory_db([("Việt-Anh", "bu", "- mother")])
        self.addCleanup(con.close)
        self.assertEqual(app.search(con, "bus")[0], [])
        self.assertEqual(app.search(con, "bu")[0][0][1], "bu")

    def test_vietnamese_iy_variants_match_viet_anh_but_not_english(self):
        con = memory_db([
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
        self.addCleanup(con.close)
        rows, _, matched = app.search(con, "kĩ năng")
        self.assertEqual([(r[0], r[1]) for r in rows], [("Việt-Anh", "kỹ năng")])
        self.assertEqual(matched, "kỹ năng")
        self.assertEqual(app.search(con, "bác sỹ")[0][0][1], "bác sĩ")
        self.assertEqual(app.search(con, "qui định")[0][0][1], "quy định")
        # Exact i/y variants beat diacritic-folded matches on earlier candidates.
        self.assertEqual([(r[0], r[1]) for r in app.search(con, "ắc quy")[0]], [("Việt-Anh", "ắc qui")])
        self.assertEqual([(r[0], r[1]) for r in app.search(con, "chý lí")[0]], [("Việt-Anh", "chí lý")])
        # Ordinary single-token English words must not pick up unrelated Việt-Anh i/y hits.
        for word in ("by", "my", "hi"):
            with self.subTest(word=word):
                self.assertEqual([(r[0], r[1]) for r in app.search(con, word)[0]], [("Anh-Việt", word)])
        # Diphthongs and closed syllables must not be swapped, and English must not use i/y fallback.
        self.assertEqual(app.vietnamese_iy_variants("tài"), [])
        self.assertEqual(app.vietnamese_iy_variants("lợi ích"), [])
        self.assertEqual(app.vietnamese_iy_variants("đố kị"), ["đố kỵ"])
        self.assertEqual(app.search(con, "Citi")[0], [])

    def test_misses_return_prefix_suggestions(self):
        rows, suggestions, _ = app.search(self.con, "charac")
        self.assertEqual(rows, [])
        self.assertEqual(suggestions, ["character", "characterise"])

    def test_total_miss_returns_nothing(self):
        rows, suggestions, _ = app.search(self.con, "asdfqwer")
        self.assertEqual((rows, suggestions), ([], []))


class TestRender(unittest.TestCase):
    def render(self, rows, suggestions=(), query="x", matched=None):
        return app.render(rows, list(suggestions), query, matched or query, color=False)

    def test_not_found_message(self):
        out = self.render([], query="asdfqwer")
        self.assertIn("asdfqwer", out)
        self.assertIn("not found", out)

    def test_suggestions_are_listed(self):
        out = self.render([], suggestions=["character", "characterise"], query="charac")
        self.assertIn("did you mean", out)
        self.assertIn("characterise", out)

    def test_shows_hint_when_a_base_form_was_used(self):
        out = self.render([("Anh-Việt", "character", "- nhân vật")], query="characters", matched="character")
        self.assertIn("characters → character", out)

    def test_no_hint_on_a_direct_hit(self):
        out = self.render([("Anh-Việt", "character", "- nhân vật")], query="character")
        self.assertNotIn("→ character", out)

    def test_pronunciation_moves_into_the_header(self):
        out = self.render([("Anh-Việt", "run", "@run /rʌn/\n- chạy")])
        self.assertIn("run  /rʌn/  [Anh-Việt]", out)
        self.assertNotIn("@run", out)

    def test_a_definition_on_the_headword_line_is_not_lost(self):
        # Compact entries carry the whole definition on the "@" line.
        out = self.render([("Việt-Anh", "tết âm lịch", "@tết âm lịch - Lunar New Year")])
        self.assertIn("Lunar New Year", out)

    def test_a_headword_line_carrying_only_pronunciation_adds_nothing(self):
        out = self.render([("Anh-Việt", "run", "@run /rʌn/\n- chạy")])
        self.assertEqual([line for line in out.splitlines() if line.strip()],
                         ["run  /rʌn/  [Anh-Việt]", "  chạy"])

    def test_a_headword_line_repeating_itself_adds_nothing(self):
        out = self.render([("Việt-Anh", "anh em cọc chèo", "@anh em cọc chèo [anh em cọc chèo]")])
        self.assertEqual([line for line in out.splitlines() if line.strip()],
                         ["anh em cọc chèo  [Việt-Anh]"])

    def test_examples_are_split_on_the_separator(self):
        out = self.render([("Anh-Việt", "run", "=at a run+đang chạy")])
        self.assertIn("at a run → đang chạy", out)

    def test_example_without_translation_still_renders(self):
        out = self.render([("Anh-Việt", "run", "=at a run")])
        self.assertIn("at a run", out)
        self.assertNotIn("→", out)

    def test_plain_body_is_kept(self):
        out = self.render([("Anh-Nhật", "dictionary", "辞典,辞書")])
        self.assertIn("辞典,辞書", out)

    def test_no_escape_codes_when_color_is_off(self):
        out = app.render(
            [("Anh-Việt", "run", "@run /rʌn/\n* danh từ\n- chạy\n=at a run+đang chạy")],
            [],
            "runs",
            "run",
            color=False,
        )
        self.assertNotIn("\033", out)

    def test_escape_codes_when_color_is_on(self):
        out = app.render([("Anh-Việt", "run", "- chạy")], [], "run", "run", color=True)
        self.assertIn("\033", out)

    def test_wikipedia_is_rendered_after_the_dictionaries(self):
        article = {"title": "Happiness", "extract": "A state of well-being.",
                   "url": "https://en.wikipedia.org/wiki/Happiness"}
        out = app.render([("Anh-Việt", "happy", "- vui")], [], "happy", "happy", False, article)
        self.assertLess(out.index("[Anh-Việt]"), out.index("[Wikipedia]"))
        self.assertIn("A state of well-being.", out)
        self.assertIn("CC BY-SA 4.0", out)

    def test_a_wikipedia_only_hit_is_not_reported_as_not_found(self):
        article = {"title": "Google", "extract": "An American company.",
                   "url": "https://en.wikipedia.org/wiki/Google"}
        out = app.render([], [], "Google", "Google", False, article)
        self.assertNotIn("not found", out)
        self.assertIn("[Wikipedia]", out)

    def test_still_reports_not_found_when_nothing_matched_anywhere(self):
        out = app.render([], [], "asdfqwer", "asdfqwer", False, None)
        self.assertIn("not found", out)

    def test_wikipedia_url_is_an_osc8_hyperlink_in_color_mode(self):
        article = {"title": "Google", "extract": "A company.",
                   "url": "https://en.wikipedia.org/wiki/Google"}
        out = app.render([], [], "Google", "Google", True, article)
        self.assertIn("\033]8;;https://en.wikipedia.org/wiki/Google\033\\", out)
        self.assertIn("\033]8;;\033\\", out)  # closed, so the link cannot bleed into later text

    def test_plain_output_keeps_the_url_bare(self):
        article = {"title": "Google", "extract": "A company.",
                   "url": "https://en.wikipedia.org/wiki/Google"}
        out = app.render([], [], "Google", "Google", False, article)
        self.assertIn("https://en.wikipedia.org/wiki/Google", out)
        self.assertNotIn("\033", out)


class TestHistory(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(mock.patch.object(app, "APP_DIR", tmp))
        self.enterContext(mock.patch.object(app, "HISTORY", os.path.join(tmp, "history")))

    def test_missing_file_reads_as_empty(self):
        self.assertEqual(app.read_history(), [])

    def test_records_most_recent_last(self):
        for word in ("happy", "serendipity", "thing"):
            app.record_history(word)
        self.assertEqual(app.read_history(), ["happy", "serendipity", "thing"])

    def test_repeating_a_search_moves_it_to_the_end(self):
        for word in ("happy", "serendipity", "happy"):
            app.record_history(word)
        self.assertEqual(app.read_history(), ["serendipity", "happy"])

    def test_repeats_are_matched_regardless_of_case(self):
        app.record_history("Google")
        app.record_history("google")
        self.assertEqual(app.read_history(), ["google"])

    def test_keeps_only_the_most_recent_hundred(self):
        for i in range(app.HISTORY_LIMIT + 25):
            app.record_history(f"word{i}")
        history = app.read_history()
        self.assertEqual(len(history), app.HISTORY_LIMIT)
        self.assertEqual(history[-1], f"word{app.HISTORY_LIMIT + 24}")
        self.assertEqual(history[0], "word25")

    def test_an_unwritable_directory_is_not_fatal(self):
        with mock.patch.object(app.os, "makedirs", side_effect=OSError("read-only")):
            app.record_history("happy")  # must not raise
        self.assertEqual(app.read_history(), [])

    def test_vietnamese_survives_a_round_trip(self):
        app.record_history("nghiên cứu")
        self.assertEqual(app.read_history(), ["nghiên cứu"])

    def test_last_flag_prints_the_most_recent_search(self):
        app.record_history("happy")
        app.record_history("thing")
        out = io.StringIO()
        with mock.patch.object(sys, "argv", ["lookup", "--last"]):
            with contextlib.redirect_stdout(out):
                app.main()
        self.assertEqual(out.getvalue().strip(), "thing")

    def test_last_flag_prints_nothing_without_history(self):
        out = io.StringIO()
        with mock.patch.object(sys, "argv", ["lookup", "--last"]):
            with contextlib.redirect_stdout(out):
                app.main()
        self.assertEqual(out.getvalue(), "")


class TestWantsWikipedia(unittest.TestCase):
    def test_vietnamese_only_matches_are_not_sent_to_english_wikipedia(self):
        # "lợi ích" otherwise comes back as Colostrum.
        rows = [("Việt-Anh", "lợi ích", "- benefit")]
        for query in ("", "lợi ích", "Lợi ích", "LỢI ÍCH", "nghien cuu", "Nghien Cuu", "NGHIEN CUU", "xài", "XÀI", "xai", "Xai"):
            with self.subTest(query=query):
                self.assertFalse(app.wants_wikipedia(rows, query))

    def test_mixed_case_brands_and_acronyms_still_ask_despite_vietnamese_collision(self):
        # "xAI" folds to "xài" / "xái" in Việt-Anh; acronyms like "TUI" hit "tui".
        rows = [("Việt-Anh", "xài", "- to spend")]
        for query in ("xAI", "XAI", "UI", "TUI", "OpenAI"):
            with self.subTest(query=query):
                self.assertTrue(app.wants_wikipedia(rows, query))

    def test_english_matches_are(self):
        self.assertTrue(app.wants_wikipedia([("Anh-Việt", "happy", "- vui")], "happy"))
        self.assertTrue(app.wants_wikipedia([("Anh-Nhật", "happy", "幸福な")], "happy"))

    def test_unknown_words_are_the_whole_point(self):
        self.assertTrue(app.wants_wikipedia([], "Google"))

    def test_a_word_in_both_still_asks(self):
        self.assertTrue(app.wants_wikipedia(
            [("Anh-Việt", "ta", "- we"), ("Việt-Anh", "ta", "- we")], "ta"))


class TestHyperlink(unittest.TestCase):
    def test_wraps_the_label(self):
        self.assertEqual(
            app.hyperlink("https://example.org/a", "click", True),
            "\033]8;;https://example.org/a\033\\click\033]8;;\033\\",
        )

    def test_disabled_returns_the_label_untouched(self):
        self.assertEqual(app.hyperlink("https://example.org/a", "click", False), "click")

    def test_generated_urls_can_never_carry_an_escape(self):
        # hyperlink() trusts wiki_url(); this is the invariant that makes it safe.
        hostile = "Evil\033]8;;http://attacker.example\033\\ Title"
        self.assertNotIn("\033", app.wiki_url(hostile))
        self.assertNotIn(";", app.wiki_url(hostile).removeprefix("https://en.wikipedia.org/wiki/"))


class TestBuild(unittest.TestCase):
    def test_builds_a_queryable_index_from_the_data_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_stardict(tmp, "en-vi/en", [("character", "- nhân vật")])
            write_stardict(tmp, "vi-en/vi", [("nghiên cứu", "- to study")])
            db = os.path.join(tmp, "index.db")
            dicts = [
                {"name": "Anh-Việt", "base": "en-vi/en"},
                {"name": "Việt-Anh", "base": "vi-en/vi"},
            ]
            with mock.patch.multiple(app, DB=db, DATA_DIR=tmp, APP_DIR=tmp, DICTS=dicts):
                with contextlib.redirect_stderr(io.StringIO()):
                    app.build()
                self.assertTrue(os.path.exists(db))
                con = sqlite3.connect(db)
                self.addCleanup(con.close)
                self.assertEqual(
                    con.execute("SELECT dict, word, norm FROM entries ORDER BY dict").fetchall(),
                    [
                        ("Anh-Việt", "character", "character"),
                        ("Việt-Anh", "nghiên cứu", "nghien cuu"),
                    ],
                )
                self.assertEqual(app.search(con, "characters")[2], "character")

    def test_missing_data_tells_the_user_to_fetch(self):
        with tempfile.TemporaryDirectory() as tmp:
            dicts = [{"name": "Anh-Việt", "base": "en-vi/en"}]
            with mock.patch.multiple(app, DB=os.path.join(tmp, "i.db"), DATA_DIR=tmp, APP_DIR=tmp, DICTS=dicts):
                with contextlib.redirect_stderr(io.StringIO()):
                    with self.assertRaises(SystemExit) as caught:
                        app.build()
            self.assertIn("fetch", str(caught.exception))


class TestFirstRun(unittest.TestCase):
    def test_missing_index_prints_the_setup_hint_on_stdout(self):
        # stdout, not stderr: the popup pipes stdout into the pager and would
        # otherwise show an empty window on a fresh install.
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(app, "DB", os.path.join(tmp, "absent.db")):
                with mock.patch.object(sys, "argv", ["lookup", "character"]):
                    with contextlib.redirect_stdout(out):
                        app.main()
        self.assertIn("no dictionary index", out.getvalue())
        self.assertIn("lookup setup", out.getvalue())

    def test_setup_fetches_then_builds(self):
        calls = []
        with mock.patch.object(app, "fetch", lambda: calls.append("fetch")):
            with mock.patch.object(app, "fetch_syllables", lambda: calls.append("syllables")):
                with mock.patch.object(app, "build", lambda: calls.append("build")):
                    app.setup()
        # The index must be built last, and nothing here may touch the network.
        self.assertEqual(calls, ["fetch", "syllables", "build"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
