#!/usr/bin/env python3
import contextlib
import io
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.parse
from unittest import mock

import lookup as app


def search_response(*pages, suggestion=""):
    return {"query": {"search": [{"pageid": i, "title": t} for i, t in pages],
                      "searchinfo": {"suggestion": suggestion}}}


def article_response(title="Mario Balotelli", extract="An Italian footballer."):
    return {"query": {"pages": [{"pageid": 42, "title": title, "extract": extract}]}}


ARTICLE = {
    "title": "Mario Balotelli",
    "extract": "An Italian footballer.",
    "url": "https://en.wikipedia.org/wiki/Mario_Balotelli",
}
MATCHES = [(42, "Mario Balotelli"), (43, "Mario Balotelli (song)")]


class TestWikipediaRequest(unittest.TestCase):
    def test_encodes_query_and_sends_user_agent_and_timeout(self):
        response = io.BytesIO(json.dumps(search_response()).encode())
        with mock.patch("urllib.request.urlopen", return_value=response) as opening:
            app.wiki_request(list="search", srsearch="AC/DC & nghiên cứu")
        request = opening.call_args.args[0]
        url = urllib.parse.urlsplit(request.full_url)
        self.assertEqual((url.scheme, url.netloc, url.path), ("https", "en.wikipedia.org", "/w/api.php"))
        params = urllib.parse.parse_qs(url.query)
        self.assertEqual(params["srsearch"], ["AC/DC & nghiên cứu"])
        self.assertEqual(params["formatversion"], ["2"])
        self.assertEqual(params["maxlag"], ["5"])
        self.assertIn("omarchy-lookup", request.get_header("User-agent"))
        self.assertEqual(opening.call_args.kwargs["timeout"], app.WIKI_TIMEOUT)
        self.assertTrue(response.closed)

    def test_network_errors_are_readable(self):
        for error in (urllib.error.URLError("offline"), TimeoutError(),
                      urllib.error.HTTPError(app.WIKI_API, 429, "Too many requests", {}, None)):
            with (
                self.subTest(error=error),
                mock.patch("urllib.request.urlopen", side_effect=error),
                self.assertRaisesRegex(app.WikipediaError, "Could not reach Wikipedia"),
            ):
                app.wiki_request()

    def test_invalid_json_is_readable(self):
        with (
            mock.patch("urllib.request.urlopen", return_value=io.BytesIO(b"not JSON")),
            self.assertRaisesRegex(app.WikipediaError, "unreadable response"),
        ):
            app.wiki_request()

    def test_api_errors_and_invalid_top_level_data_are_readable(self):
        for data in ({"error": {"code": "maxlag"}}, [], None):
            with (
                self.subTest(data=data),
                mock.patch("urllib.request.urlopen", return_value=io.BytesIO(json.dumps(data).encode())),
                self.assertRaisesRegex(app.WikipediaError, "temporarily unavailable"),
            ):
                app.wiki_request()


class TestWikipediaSearch(unittest.TestCase):
    def test_preserves_result_order_and_limits_to_five(self):
        pages = [(i, f"Article {i}") for i in range(1, 8)]
        with mock.patch.object(app, "wiki_request", return_value=search_response(*pages)) as request:
            matches, matched = app.wiki_search("Article")
        self.assertEqual(matches, pages[:5])
        self.assertEqual(matched, "Article")
        self.assertEqual(request.call_args.kwargs["srlimit"], 5)
        self.assertEqual(request.call_args.kwargs["srnamespace"], 0)

    def test_retries_a_spelling_suggestion_and_reports_it(self):
        with mock.patch.object(app, "wiki_request", side_effect=[
            search_response(suggestion="mario balotelli"), search_response(*MATCHES),
        ]) as request:
            matches, matched = app.wiki_search("Mario Balloteli")
        self.assertEqual(matches, MATCHES)
        self.assertEqual(matched, "mario balotelli")
        self.assertEqual([call.kwargs["srsearch"] for call in request.call_args_list],
                         ["Mario Balloteli", "mario balotelli"])

    def test_never_retries_more_than_once(self):
        with mock.patch.object(app, "wiki_request", return_value=search_response(suggestion="other")) as request:
            self.assertEqual(app.wiki_search("missing"), ([], "other"))
        self.assertEqual(request.call_count, 2)

    def test_existing_results_win_over_a_suggestion(self):
        with mock.patch.object(app, "wiki_request", return_value=search_response(*MATCHES, suggestion="other")) as request:
            self.assertEqual(app.wiki_search("Mario"), (MATCHES, "Mario"))
        request.assert_called_once()

    def test_empty_results_without_suggestion(self):
        with mock.patch.object(app, "wiki_request", return_value={"query": {"search": []}}):
            self.assertEqual(app.wiki_search("asdfqwer"), ([], "asdfqwer"))

    def test_invalid_search_results(self):
        for data in ({}, {"query": {"search": None}}, search_response((0, "Bad ID")),
                     search_response((1, None)), {"query": {"search": [{}]}}):
            with (
                self.subTest(data=data), mock.patch.object(app, "wiki_request", return_value=data),
                self.assertRaises(app.WikipediaError),
            ):
                app.wiki_search("word")


class TestWikipediaArticle(unittest.TestCase):
    def test_requests_a_plaintext_intro_and_uses_resolved_title(self):
        with mock.patch.object(app, "wiki_request", return_value=article_response()) as request:
            self.assertEqual(app.wiki_article(42), ARTICLE)
        self.assertEqual(request.call_args.kwargs,
                         {"prop": "extracts", "pageids": 42, "redirects": 1,
                          "exintro": 1, "explaintext": 1, "exchars": 1200})

    def test_url_is_always_an_encoded_wikipedia_title(self):
        title = "AC/DC & nghiên cứu?#"
        data = article_response(title)
        data["query"]["pages"][0]["fullurl"] = "https://untrusted.example/"
        with mock.patch.object(app, "wiki_request", return_value=data):
            article = app.wiki_article(42)
        url = urllib.parse.urlsplit(article["url"])
        self.assertEqual((url.scheme, url.netloc), ("https", "en.wikipedia.org"))
        self.assertEqual(url.query, "")
        self.assertEqual(url.fragment, "")
        self.assertEqual(urllib.parse.unquote(url.path), "/wiki/AC/DC_&_nghiên_cứu?#")

    def test_empty_extract_offers_full_article(self):
        with mock.patch.object(app, "wiki_request", return_value=article_response(extract="  ")):
            self.assertIn("Open the full article", app.wiki_article(42)["extract"])

    def test_missing_or_invalid_page_is_readable(self):
        for pages in ([], [{"missing": True, "title": "Deleted"}], [None],
                      [{"title": "Bad", "extract": None}]):
            with (
                self.subTest(pages=pages),
                mock.patch.object(app, "wiki_request", return_value={"query": {"pages": pages}}),
                self.assertRaisesRegex(app.WikipediaError, "article is unavailable"),
            ):
                app.wiki_article(42)

    def test_remote_control_characters_are_removed(self):
        with mock.patch.object(app, "wiki_request", return_value=article_response(
            title="Title\x1b]2;evil\x07", extract="Hello\x00\x9b31m\nWorld\u202e",
        )):
            article = app.wiki_article(42)
        for text in (article["title"], article["extract"]):
            for control in ("\x1b", "\x07", "\x00", "\x9b", "\u202e"):
                self.assertNotIn(control, text)
        self.assertIn("\nWorld", article["extract"])

    def test_render_includes_attribution_and_link(self):
        text = app.render_wikipedia(ARTICLE, color=False)
        self.assertIn(ARTICLE["title"], text)
        self.assertIn(ARTICLE["extract"], text)
        self.assertIn(ARTICLE["url"], text)
        self.assertIn("English Wikipedia · CC BY-SA 4.0", text)
        self.assertNotIn("\033", text)
        self.assertIn("\033", app.render_wikipedia(ARTICLE, color=True))


class TestWikipediaFlow(unittest.TestCase):
    def setUp(self):
        self.search = self.patch("wiki_search", return_value=(MATCHES, "Mario"))
        self.article = self.patch("wiki_article", return_value=ARTICLE)
        self.choose = self.patch("wiki_choose", side_effect=[0, 2])
        self.show = self.patch("wiki_show", return_value=True)
        self.browser = self.enterContext(mock.patch("subprocess.run"))

    def patch(self, name, **kwargs):
        return self.enterContext(mock.patch.object(app, name, **kwargs))

    def run_flow(self, query="Mario"):
        app.wikipedia_main(query, color=True, popup=True)

    def test_user_selects_the_article_instead_of_auto_opening_first_hit(self):
        self.choose.side_effect = [1, 2]
        self.run_flow()
        self.article.assert_called_once_with(43)
        self.browser.assert_not_called()
        self.assertEqual(self.choose.call_args_list[0].args[0], [title for _, title in MATCHES])

    def test_correction_is_shown_in_result_header(self):
        self.search.return_value = (MATCHES, "Mario Balotelli")
        self.run_flow("Mario Balloteli")
        self.assertIn("Mario Balloteli → Mario Balotelli", self.choose.call_args_list[0].args[1])

    def test_cancel_selection_does_not_fetch_article(self):
        self.choose.side_effect = [None]
        self.run_flow()
        self.article.assert_not_called()
        self.browser.assert_not_called()

    def test_open_full_article_uses_default_browser_without_a_shell(self):
        self.choose.side_effect = [0, 0]
        self.run_flow()
        self.browser.assert_called_once_with(
            ["xdg-open", ARTICLE["url"]], check=True,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )

    def test_browser_failure_leaves_a_manual_link(self):
        self.choose.side_effect = [0, 0]
        self.browser.side_effect = FileNotFoundError()
        self.run_flow()
        self.assertIn("Could not open", self.show.call_args.args[0])
        self.assertIn(ARTICLE["url"], self.show.call_args.args[0])

    def test_search_again_prompts_for_a_fresh_query(self):
        self.choose.side_effect = [0, 1, 0, 2]
        self.browser.return_value = subprocess.CompletedProcess([], 0, "Mercury (planet)\n")
        self.run_flow()
        self.assertEqual([call.args[0] for call in self.search.call_args_list], ["Mario", "Mercury (planet)"])
        self.assertEqual(self.browser.call_args.args[0][:2], ["gum", "input"])
        self.assertEqual(self.browser.call_args.kwargs["stdout"], subprocess.PIPE)
        self.assertNotIn("stderr", self.browser.call_args.kwargs)
        self.assertNotIn("capture_output", self.browser.call_args.kwargs)

    def test_no_results_offers_retry_or_close(self):
        self.search.return_value = ([], "Mario")
        self.choose.side_effect = [1]
        self.run_flow()
        self.assertIn("No Wikipedia articles found", self.show.call_args.args[0])
        self.choose.assert_called_once_with(["Search again", "Close"], "Wikipedia", True)
        self.article.assert_not_called()

    def test_network_error_can_be_retried(self):
        self.search.side_effect = [app.WikipediaError("offline"), (MATCHES, "Mario")]
        self.choose.side_effect = [0, 0, 2]
        self.browser.return_value = subprocess.CompletedProcess([], 0, "Mario\n")
        self.run_flow()
        self.assertEqual(self.search.call_count, 2)
        self.assertEqual(self.show.call_args_list[0].args[0], "offline")

    def test_cancelling_pager_does_not_show_actions(self):
        self.show.return_value = False
        self.run_flow()
        self.choose.assert_called_once()

    def test_blank_prompt_or_cancel_makes_no_request(self):
        for result in (subprocess.CompletedProcess([], 0, " \n"), subprocess.CompletedProcess([], 130, "")):
            with self.subTest(result=result):
                self.browser.return_value = result
                self.run_flow("")
        self.search.assert_not_called()


class TestWikipediaUI(unittest.TestCase):
    def test_cli_choice_reprompts_until_valid(self):
        with (
            mock.patch("builtins.input", side_effect=["bad", "0", "3", "2"]),
            contextlib.redirect_stdout(io.StringIO()) as out,
        ):
            self.assertEqual(app.wiki_choose(["First", "Second"], "Articles", False), 1)
        self.assertIn("2. Second", out.getvalue())
        self.assertIn("Enter a number", out.getvalue())

    def test_cli_choice_can_be_cancelled(self):
        with mock.patch("builtins.input", return_value=""), contextlib.redirect_stdout(io.StringIO()):
            self.assertIsNone(app.wiki_choose(["Article"], "Articles", False))

    def test_popup_choice_passes_titles_as_literal_arguments(self):
        result = subprocess.CompletedProcess([], 0, "--header=not-a-flag\n")
        with mock.patch("subprocess.run", return_value=result) as run:
            self.assertEqual(app.wiki_choose(["--header=not-a-flag"], "Articles", True), 0)
        self.assertEqual(run.call_args.args[0], ["gum", "choose", "--header", "Articles", "--", "--header=not-a-flag"])
        self.assertEqual(run.call_args.kwargs["stdout"], subprocess.PIPE)
        self.assertNotIn("stderr", run.call_args.kwargs)
        self.assertNotIn("capture_output", run.call_args.kwargs)

    def test_popup_choice_cancellation(self):
        with mock.patch("subprocess.run", return_value=subprocess.CompletedProcess([], 130, "")):
            self.assertIsNone(app.wiki_choose(["Article"], "Articles", True))

    def test_popup_pager_includes_action_hint_and_theme(self):
        with (
            mock.patch.dict(os.environ, {"BORDER_FOREGROUND": "#123456"}),
            mock.patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0)) as run,
        ):
            self.assertTrue(app.wiki_show("Introduction", True))
        self.assertIn("--border-foreground=#123456", run.call_args.args[0])
        self.assertIn("Esc: return to actions", run.call_args.kwargs["input"])


def summary_response(title="Google", extract="An American company.", disambiguation=False):
    page = {"title": title, "extract": extract}
    if disambiguation:
        page["pageprops"] = {"disambiguation": ""}
    return {"query": {"pages": [page]}}


class TestWikiSummary(unittest.TestCase):
    def test_returns_the_top_article(self):
        with mock.patch.object(app, "wiki_request", return_value=summary_response()):
            self.assertEqual(app.wiki_summary("Google"), {
                "title": "Google", "extract": "An American company.",
                "url": "https://en.wikipedia.org/wiki/Google",
            })

    def test_skips_disambiguation_pages(self):
        # "things" resolves to a page whose whole body is "Things may refer to:".
        with mock.patch.object(app, "wiki_request", return_value=summary_response(
            "The Things", "Things or The Things may refer to:", disambiguation=True,
        )):
            self.assertIsNone(app.wiki_summary("things"))

    def test_asks_for_the_flag_and_uses_the_short_timeout(self):
        with mock.patch.object(app, "wiki_request", return_value=summary_response()) as request:
            app.wiki_summary("Google")
        self.assertEqual(request.call_args.kwargs["ppprop"], "disambiguation")
        self.assertIn("pageprops", request.call_args.kwargs["prop"])
        self.assertEqual(request.call_args.kwargs["timeout"], app.WIKI_INLINE_TIMEOUT)
        self.assertEqual(request.call_args.kwargs["gsrlimit"], 1)

    def test_an_unreachable_or_broken_wikipedia_is_not_an_error(self):
        for failure in (app.WikipediaError("offline"), KeyError("query"), TypeError):
            with self.subTest(failure=failure):
                with mock.patch.object(app, "wiki_request", side_effect=failure):
                    self.assertIsNone(app.wiki_summary("Google"))

    def test_missing_page_or_empty_extract_is_dropped(self):
        for data in ({"query": {"pages": [{"missing": True, "title": "Gone"}]}},
                     summary_response(extract="   "),
                     summary_response(title=""),
                     {"query": {"pages": []}}):
            with self.subTest(data=data):
                with mock.patch.object(app, "wiki_request", return_value=data):
                    self.assertIsNone(app.wiki_summary("Google"))


class TestWikipediaCLI(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(mock.patch.object(app, "APP_DIR", tmp))
        self.enterContext(mock.patch.object(app, "HISTORY", os.path.join(tmp, "history")))

    def test_wikipedia_needs_no_dictionary_index_and_bypasses_setup_commands(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            mock.patch.object(app, "DB", os.path.join(tmp, "absent.db")),
            mock.patch.object(app, "wikipedia_main") as wiki,
            mock.patch.object(app, "setup") as setup,
            mock.patch.object(sys, "argv", ["lookup", "--wiki", "setup"]),
        ):
            app.main()
        wiki.assert_called_once_with("setup", False, False)
        setup.assert_not_called()

    def test_popup_flags_and_multiword_query(self):
        with (
            mock.patch.object(app, "wikipedia_main") as wiki,
            mock.patch.object(sys, "argv", ["lookup", "--wiki", "--popup", "--color", "Mario", "Balotelli"]),
        ):
            app.main()
        wiki.assert_called_once_with("Mario Balotelli", True, True)

    def test_eof_and_interrupt_exit_without_traceback(self):
        for error in (EOFError, KeyboardInterrupt):
            with (
                mock.patch.object(app, "wikipedia_main", side_effect=error),
                mock.patch.object(sys, "argv", ["lookup", "--wiki"]),
            ):
                app.main()

    def dictionary_index(self, tmp):
        db = os.path.join(tmp, "index.db")
        con = sqlite3.connect(db)
        con.execute("CREATE TABLE entries(dict TEXT, word TEXT, lword TEXT, norm TEXT, body TEXT)")
        # An English-headword dictionary: Wikipedia is only consulted for those.
        con.execute("INSERT INTO entries VALUES('Anh-Việt', 'word', 'word', 'word', 'Definition')")
        con.commit()
        con.close()
        return db

    def test_dictionary_lookup_appends_wikipedia_after_the_offline_entries(self):
        article = {"title": "Word", "extract": "A unit of language.",
                   "url": "https://en.wikipedia.org/wiki/Word"}
        with tempfile.TemporaryDirectory() as tmp:
            with (
                mock.patch.object(app, "DB", self.dictionary_index(tmp)),
                mock.patch.object(app, "wiki_summary", return_value=article) as summary,
                mock.patch.object(sys, "argv", ["lookup", "word"]),
                contextlib.redirect_stdout(io.StringIO()) as out,
            ):
                app.main()
            summary.assert_called_once_with("word")
        text = out.getvalue()
        self.assertIn("Definition", text)
        # Offline first: Wikipedia is the lowest-priority source.
        self.assertLess(text.index("Definition"), text.index("[Wikipedia]"))

    def test_mixed_case_brand_colliding_with_viet_anh_still_shows_wikipedia(self):
        article = {"title": "xAI", "extract": "An artificial intelligence company.",
                   "url": "https://en.wikipedia.org/wiki/xAI"}
        with tempfile.TemporaryDirectory() as tmp:
            db = os.path.join(tmp, "index.db")
            con = sqlite3.connect(db)
            con.execute("CREATE TABLE entries(dict TEXT, word TEXT, lword TEXT, norm TEXT, body TEXT)")
            con.execute("INSERT INTO entries VALUES('Việt-Anh', 'xài', 'xài', 'xai', '- to spend')")
            con.commit()
            con.close()
            with (
                mock.patch.object(app, "DB", db),
                mock.patch.object(app, "SYLLABLES", os.path.join(tmp, "absent.txt")),
                mock.patch.object(app, "_SYLLABLES", None),
                mock.patch.object(app, "wiki_summary", return_value=article) as summary,
                mock.patch.object(sys, "argv", ["lookup", "xAI"]),
                contextlib.redirect_stdout(io.StringIO()) as out,
            ):
                app.main()
            summary.assert_called_once_with("xAI")
        text = out.getvalue()
        self.assertIn("xài", text)
        self.assertIn("[Wikipedia]", text)
        self.assertLess(text.index("[Việt-Anh]"), text.index("[Wikipedia]"))

    def test_ascii_acronym_colliding_with_syllable_list_still_asks_wikipedia(self):
        article = {"title": "User interface", "extract": "The point of interaction.",
                   "url": "https://en.wikipedia.org/wiki/User_interface"}
        with tempfile.TemporaryDirectory() as tmp:
            db = os.path.join(tmp, "index.db")
            con = sqlite3.connect(db)
            con.execute("CREATE TABLE entries(dict TEXT, word TEXT, lword TEXT, norm TEXT, body TEXT)")
            con.execute("INSERT INTO entries VALUES('Việt-Anh', 'úi', 'úi', 'ui', '- ouch')")
            con.commit()
            con.close()
            syllables = os.path.join(tmp, "hanviet-syllables.txt")
            with open(syllables, "w", encoding="utf-8") as fh:
                fh.write("ui\nnhất\n")
            with (
                mock.patch.object(app, "DB", db),
                mock.patch.object(app, "SYLLABLES", syllables),
                mock.patch.object(app, "_SYLLABLES", None),
                mock.patch.object(app, "hvdic_entry") as hvdic,
                mock.patch.object(app, "wiki_summary", return_value=article) as summary,
                mock.patch.object(sys, "argv", ["lookup", "UI"]),
                contextlib.redirect_stdout(io.StringIO()) as out,
            ):
                app.main()
            hvdic.assert_not_called()
            summary.assert_called_once_with("UI")
        self.assertIn("[Wikipedia]", out.getvalue())

    def test_no_wiki_flag_stays_fully_offline(self):
        with tempfile.TemporaryDirectory() as tmp:
            with (
                mock.patch.object(app, "DB", self.dictionary_index(tmp)),
                mock.patch.object(app, "wiki_request") as request,
                mock.patch.object(sys, "argv", ["lookup", "--no-wiki", "word"]),
                contextlib.redirect_stdout(io.StringIO()) as out,
            ):
                app.main()
            request.assert_not_called()
        self.assertIn("Definition", out.getvalue())
        self.assertNotIn("[Wikipedia]", out.getvalue())

    def test_an_unreachable_wikipedia_never_breaks_a_lookup(self):
        with tempfile.TemporaryDirectory() as tmp:
            with (
                mock.patch.object(app, "DB", self.dictionary_index(tmp)),
                mock.patch.object(app, "wiki_request", side_effect=app.WikipediaError("offline")),
                mock.patch.object(sys, "argv", ["lookup", "word"]),
                contextlib.redirect_stdout(io.StringIO()) as out,
            ):
                app.main()
        self.assertIn("Definition", out.getvalue())
        self.assertNotIn("[Wikipedia]", out.getvalue())

    def test_literal_wiki_flag_is_not_an_online_opt_in(self):
        with (
            mock.patch.object(app.os.path, "exists", return_value=False),
            mock.patch.object(app, "wikipedia_main") as wiki,
            mock.patch.object(sys, "argv", ["lookup", "--", "--wiki"]),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            app.main()
        wiki.assert_not_called()


if __name__ == "__main__":
    unittest.main(verbosity=2)
