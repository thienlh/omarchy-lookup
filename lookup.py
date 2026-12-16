#!/usr/bin/env python3
import argparse
import gzip
import os
import re
import sqlite3
import struct
import sys
import tempfile
import textwrap
import unicodedata

# urllib.request alone costs ~17ms to import and only the network paths
# need it; tarfile and subprocess are the same story. They load on use.

APP = "omarchy-lookup"
DATA_HOME = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
APP_DIR = os.path.join(DATA_HOME, APP)
DATA_DIR = os.path.join(APP_DIR, "data")
DB = os.path.join(APP_DIR, "index.db")
HISTORY = os.path.join(APP_DIR, "history")
HISTORY_LIMIT = 100

STARDICT_EXTS = (".ifo", ".idx", ".dict.dz")

# The dictionaries are downloaded rather than shipped: they are large and their
# redistribution terms are not stated by either upstream.
DICTS = [
    {
        "name": "Anh-Việt",
        "base": "en-vi/star_anhviet",
        "headwords": "en",
        "url": "https://raw.githubusercontent.com/dynamotn/stardict-vi/master/en-vi/star_anhviet",
    },
    {
        "name": "Việt-Anh",
        "base": "vi-en/star_vietanh",
        "headwords": "vi",
        "url": "https://raw.githubusercontent.com/dynamotn/stardict-vi/master/vi-en/star_vietanh",
    },
    {
        "name": "Anh-Nhật",
        "base": "en-ja/ej-gene95",
        "headwords": "en",
        "tarball": "http://download.huzheng.org/ja/stardict-ej-gene95-2.4.2.tar.bz2",
    },
]


def normalize(s):
    s = unicodedata.normalize("NFD", s.strip().lower())
    s = "".join(c for c in s if not unicodedata.combining(c))
    return s.replace("đ", "d")


def read_stardict(base):
    with gzip.open(base + ".dict.dz", "rb") as fh:
        body = fh.read()
    with open(base + ".idx", "rb") as fh:
        idx = fh.read()
    i, n = 0, len(idx)
    while i < n:
        j = idx.find(b"\0", i)
        if j < 0 or j + 9 > n:  # some indexes carry a stray trailing byte
            break
        word = idx[i:j].decode("utf-8", "replace")
        off, size = struct.unpack(">II", idx[j + 1 : j + 9])
        yield word, body[off : off + size].decode("utf-8", "replace")
        i = j + 9


def fetch():
    import urllib.request

    for dictionary in DICTS:
        target = os.path.join(DATA_DIR, dictionary["base"])
        os.makedirs(os.path.dirname(target), exist_ok=True)
        if all(os.path.exists(target + ext) for ext in STARDICT_EXTS):
            print(f"have {dictionary['name']}", file=sys.stderr)
            continue
        print(f"downloading {dictionary['name']}", file=sys.stderr)
        if "tarball" in dictionary:
            fetch_tarball(dictionary["tarball"], target)
        else:
            for ext in STARDICT_EXTS:
                urllib.request.urlretrieve(dictionary["url"] + ext, target + ext)


def fetch_tarball(url, target):
    import tarfile
    import urllib.request

    wanted = {os.path.basename(target) + ext: target + ext for ext in STARDICT_EXTS}
    with tempfile.NamedTemporaryFile(suffix=".tar.bz2") as tmp:
        urllib.request.urlretrieve(url, tmp.name)
        with tarfile.open(tmp.name, "r:bz2") as tar:
            for member in tar.getmembers():
                # Extract by basename so a hostile path in the archive cannot escape.
                out = wanted.get(os.path.basename(member.name))
                if not member.isfile() or not out:
                    continue
                with tar.extractfile(member) as src, open(out, "wb") as dst:
                    dst.write(src.read())
    missing = [name for name, path in wanted.items() if not os.path.exists(path)]
    if missing:
        sys.exit(f"archive at {url} did not contain {', '.join(missing)}")


def setup():
    fetch()
    fetch_syllables()
    build()


def build():
    os.makedirs(APP_DIR, exist_ok=True)
    tmp = DB + ".tmp"
    if os.path.exists(tmp):
        os.remove(tmp)
    con = sqlite3.connect(tmp)
    try:
        con.execute("CREATE TABLE entries(dict TEXT, word TEXT, lword TEXT, norm TEXT, body TEXT)")
        for dictionary in DICTS:
            base = os.path.join(DATA_DIR, dictionary["base"])
            if not os.path.exists(base + ".idx"):
                sys.exit(f"missing dictionary data at {base} — run: {sys.argv[0]} fetch")
            name = dictionary["name"]
            rows = ((name, w, w.lower(), normalize(w), b) for w, b in read_stardict(base))
            con.executemany("INSERT INTO entries VALUES(?,?,?,?,?)", rows)
            print(f"indexed {name}", file=sys.stderr)
        con.execute("CREATE INDEX i_lword ON entries(lword)")
        con.execute("CREATE INDEX i_norm ON entries(norm)")
        con.commit()
        con.execute("VACUUM")
    finally:
        # Bailing out mid-build must not leave the connection open; the partial
        # file is discarded by the next run.
        con.close()
    os.replace(tmp, DB)
    print(f"built {DB}", file=sys.stderr)


# Tried in order, so the most specific ending wins: studies -> study, not studie.
INFLECTIONS = [
    ("ies", ["y"]),
    ("ves", ["f", "fe"]),
    ("es", ["", "e"]),
    ("s", [""]),
    ("ing", ["", "e"]),
    ("ed", ["", "e"]),
    ("iest", ["y"]),
    ("ier", ["y"]),
    ("est", ["", "e"]),
    ("er", ["", "e"]),
    ("ly", ["", "e"]),
]


def base_forms(word):
    w = word.lower()
    forms = []
    for suffix, replacements in INFLECTIONS:
        stem = w[: -len(suffix)]
        if not w.endswith(suffix) or len(stem) < 2:
            continue
        doubled = stem[-1] == stem[-2] and stem[-1] not in "aeiou"
        for rep in replacements:
            forms.append(stem + rep)
            if doubled:  # stopped -> stop, running -> run
                forms.append(stem[:-1] + rep)
    return [f for f in dict.fromkeys(forms) if len(f) > 1 and f != w]


def lookup(con, form):
    return lookup_exact(con, form) or lookup_folded(con, form)


def lookup_exact(con, form):
    return con.execute("SELECT dict, word, body FROM entries WHERE lword=?", (form.lower(),)).fetchall()


def lookup_folded(con, form):
    return con.execute("SELECT dict, word, body FROM entries WHERE norm=?", (normalize(form),)).fetchall()


DICT_ORDER = {dictionary["name"]: i for i, dictionary in enumerate(DICTS)}
# INFLECTIONS is English morphology. Applied to Vietnamese headwords it matches
# by accident: "bus" would find "bu", "this" would find "thi".
ENGLISH_HEADWORDS = {d["name"] for d in DICTS if d.get("headwords") == "en"}
VIETNAMESE_HEADWORDS = {d["name"] for d in DICTS if d.get("headwords") == "vi"}

_VI_IY_SWAP = str.maketrans("iìíỉĩịyỳýỷỹỵIÌÍỈĨỊYỲÝỶỸỴ", "yỳýỷỹỵiìíỉĩịYỲÝỶỸỴIÌÍỈĨỊ")


def vietnamese_iy_variants(query):
    """Orthographic i/y variants for Vietnamese open syllables ('đố kị' <-> 'đố kỵ',
    'kĩ năng' <-> 'kỹ năng', 'qui định' <-> 'quy định'). Diphthongs ('ai', 'oi', 'ui')
    and closed syllables ('linh') are untouched."""
    tokens = query.split()
    swappable = []
    for idx, token in enumerate(tokens):
        nfc = unicodedata.normalize("NFC", token)
        if len(nfc) < 2 or ord(nfc[-1]) not in _VI_IY_SWAP:
            continue
        stem = nfc[:-1]
        norm_stem = normalize(stem)
        if not norm_stem:
            continue
        prev = norm_stem[-1]
        if norm_stem.endswith("qu") or (prev.isalpha() and prev not in "aeiouyg"):
            swappable.append((idx, nfc, stem + nfc[-1].translate(_VI_IY_SWAP)))
    if not swappable or len(swappable) > 4:
        return []
    variants = []
    for mask in range(1, 1 << len(swappable)):
        parts = list(tokens)
        for bit, (idx, _, swapped) in enumerate(swappable):
            if mask & (1 << bit):
                parts[idx] = swapped
        variants.append(" ".join(parts))
    return variants


def search(con, query):
    q = query.strip()
    rows, form_for = [], {}

    def collect(found, form, allowed=None):
        added = set()
        for row in found:
            if allowed is not None and row[0] not in allowed:
                continue
            if row[0] in form_for and row[0] not in added:
                continue
            form_for[row[0]] = form
            added.add(row[0])
            rows.append(row)

    # Exact spellings first (original query, then Vietnamese i/y variants) so
    # an exact tone match like "ắc qui" or "chí lý" beats a folded match like
    # "ác quỷ" or "chi li". Single-token ASCII words that already matched an
    # English dictionary ("by", "my", "hi") skip i/y rewriting.
    exact_q = lookup_exact(con, q)
    collect(exact_q, q)
    matched_english = any(row[0] in ENGLISH_HEADWORDS for row in exact_q)
    allow_iy = not (matched_english and " " not in q and q.isascii())
    iy_variants = vietnamese_iy_variants(q) if allow_iy else []
    for variant in iy_variants:
        collect(lookup_exact(con, variant), variant, VIETNAMESE_HEADWORDS)

    # Fall back to diacritic-folded matches only when the exact query had no hit.
    if not exact_q:
        collect(lookup_folded(con, q), q)
        for variant in iy_variants:
            collect(lookup_folded(con, variant), variant, VIETNAMESE_HEADWORDS)

    # Each English dictionary also resolves inflections independently: "things"
    # being a headword in one must not stop another from falling back to "thing".
    for form in base_forms(q):
        collect(lookup(con, form), form, ENGLISH_HEADWORDS)

    if rows:
        rows.sort(key=lambda row: DICT_ORDER.get(row[0], len(DICT_ORDER)))
        return rows, [], form_for[rows[0][0]]
    suggestions = [
        r[0]
        for r in con.execute(
            "SELECT DISTINCT word FROM entries WHERE norm LIKE ? ORDER BY length(word) LIMIT 15",
            (normalize(q) + "%",),
        )
    ]
    return [], suggestions, q


def read_history():
    try:
        with open(HISTORY, encoding="utf-8") as fh:
            return [line.strip() for line in fh if line.strip()]
    except OSError:
        return []


def record_history(query):
    """Append a search, most recent last. Never fatal: this is a convenience."""
    try:
        words = [w for w in read_history() if w.lower() != query.lower()]
        words.append(query)
        del words[:-HISTORY_LIMIT]
        os.makedirs(APP_DIR, exist_ok=True)
        tmp = HISTORY + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write("\n".join(words) + "\n")
        os.replace(tmp, HISTORY)
    except OSError:
        pass


# A selection often drags along quotes or sentence punctuation.
QUERY_JUNK = " \t\"'“”‘’.,;:!?()[]{}<>…–—-"


def clean_query(text):
    return re.sub(r"\s+", " ", text).strip(QUERY_JUNK)[:80]


BOLD, DIM, CYAN, YELLOW, RESET = "\033[1m", "\033[2m", "\033[36m", "\033[33m", "\033[0m"


def hyperlink(url, label, enabled):
    """OSC 8 terminal hyperlink. Safe because wiki_url() percent-encodes the
    whole title, so the URL can never carry an escape of its own."""
    if not enabled:
        return label
    return f"\033]8;;{url}\033\\{label}\033]8;;\033\\"


def render(rows, suggestions, query, matched, color, article=None, hanviet=None):
    b, d, c, y, r = (BOLD, DIM, CYAN, YELLOW, RESET) if color else ("",) * 5
    out = []
    if rows and matched.lower() != query.lower():
        out.append(f"{d}{query} → {matched}{r}")
        out.append("")
    if not rows:
        # An online hit counts, so "not found" only when nothing matched at all.
        if not article and not hanviet:
            out.append(f"{b}{query}{r} — không tìm thấy / not found")
        if suggestions:
            if out:
                out.append("")
            out.append(f"{d}Có phải bạn tìm / did you mean:{r}")
            out.extend(f"  {c}{s}{r}" for s in suggestions)
        if not article and not hanviet:
            return "\n".join(out)
        out.append("")
    for dict_name, word, body in rows:
        ipa, entry = "", []
        for line in body.splitlines():
            s = line.rstrip()
            if s.startswith("@"):
                # Compact entries put the whole definition on the headword line:
                # "@tết âm lịch - Lunar New Year". Dropping the line lost them.
                head = s[1:]
                if head.lower().startswith(word.lower()):
                    head = head[len(word) :]
                m = re.search(r"/([^/]+)/", head)
                if m:
                    ipa = m.group(1)
                    head = head[: m.start()] + head[m.end() :]
                # Only a definition is rescued. The other trailing text on these
                # lines is domain labels ("Chuyên ngành kinh tế") on 600k entries,
                # which belong to a separate decision about grouping senses.
                extra = head.strip()
                if extra.startswith("-"):
                    entry.append(f"  {b}{extra.lstrip('- ')}{r}")
            elif s.startswith("*"):
                entry.append(f"{y}{s.lstrip('* ')}{r}")
            elif s.startswith("-"):
                entry.append(f"  {b}{s.lstrip('- ')}{r}")
            elif s.startswith("="):
                example, sep, trans = s[1:].partition("+")
                tail = f" {c}→{r} {trans.strip()}" if sep else ""
                entry.append(f"    {d}{example.strip()}{r}{tail}")
            elif s:
                entry.append(f"  {s}")
        head = f"{b}{c}{word}{r}"
        if ipa:
            head += f"  {d}/{ipa}/{r}"
        out.append(f"{head}  {d}[{dict_name}]{r}")
        out.extend(entry)
        out.append("")
    if hanviet:
        head = f"{b}{c}{query}{r}"
        if hanviet["reading"]:
            head += f"  {d}âm: {hanviet['reading']}{r}"
        out.append(f"{head}  {d}[Hán-Việt]{r}")
        if hanviet.get("chars"):
            out.append("  " + " ".join(hanviet["chars"]))
        for source, meaning in hanviet["senses"]:
            out.append(f"{y}{source}{r}")
            out.extend(textwrap.fill(line, width=76, initial_indent="  ", subsequent_indent="  ")
                       for line in meaning.splitlines() if line.strip())
        out.append(f"  {d}{hyperlink(hanviet['url'], hanviet['url'], bool(color))}{r}")
        out.append("")
    if article:
        # Last, so the offline dictionaries always come first.
        out.append(f"{b}{c}{article['title']}{r}  {d}[Wikipedia]{r}")
        out.append(textwrap.fill(article["extract"], width=76, initial_indent="  ", subsequent_indent="  "))
        link = hyperlink(article["url"], article["url"], bool(color))
        out.append(f"  {d}CC BY-SA 4.0 · {link}{r}")
    return "\n".join(out).rstrip()


WIKI_API = "https://en.wikipedia.org/w/api.php"
WIKI_TIMEOUT = 10
# The inline section blocks the popup, so it gets a tighter budget and a shorter
# extract than the dedicated --wiki mode.
WIKI_INLINE_TIMEOUT = 4
WIKI_INLINE_CHARS = 600
WIKI_USER_AGENT = "omarchy-lookup/0.1.0 (https://github.com/thienlh/omarchy-lookup)"


class WikipediaError(Exception):
    pass


def wiki_text(text):
    # Remote text must not inject terminal control sequences into gum or stdout.
    return "".join(c for c in text if c in "\n\t" or not unicodedata.category(c).startswith("C"))


def wiki_url(title):
    import urllib.parse

    # Always built from the resolved title, never from a URL in the response.
    return "https://en.wikipedia.org/wiki/" + urllib.parse.quote(title.replace(" ", "_"), safe="")


def wiki_request(timeout=WIKI_TIMEOUT, **params):
    import json
    import urllib.error
    import urllib.parse
    import urllib.request

    params.update(action="query", format="json", formatversion=2, maxlag=5)
    request = urllib.request.Request(
        WIKI_API + "?" + urllib.parse.urlencode(params),
        headers={"User-Agent": WIKI_USER_AGENT},
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            data = json.load(response)
    except (urllib.error.URLError, OSError) as exc:
        if isinstance(exc, urllib.error.HTTPError):
            exc.close()
        raise WikipediaError("Could not reach Wikipedia. Check your connection and try again.") from exc
    except ValueError as exc:
        raise WikipediaError("Wikipedia returned an unreadable response. Try again later.") from exc
    if not isinstance(data, dict) or "error" in data:
        raise WikipediaError("Wikipedia is temporarily unavailable. Try again later.")
    return data


def wiki_search(query):
    matched = query
    # Retry once if Wikipedia offers a spelling correction for an empty result.
    for attempt in range(2):
        data = wiki_request(
            list="search", srsearch=matched, srnamespace=0,
            srlimit=5, srprop="", srinfo="suggestion",
        )
        try:
            result = data["query"]
            pages = result["search"]
            if not isinstance(pages, list):
                raise TypeError
            matches = []
            for page in pages[:5]:
                pageid, title = page["pageid"], page["title"]
                if not isinstance(pageid, int) or pageid <= 0 or not isinstance(title, str) or not title:
                    raise ValueError
                matches.append((pageid, wiki_text(title)))
            suggestion = result.get("searchinfo", {}).get("suggestion", "")
            if not isinstance(suggestion, str):
                raise TypeError
        except (KeyError, TypeError, ValueError, AttributeError) as exc:
            raise WikipediaError("Wikipedia returned invalid search results. Try again later.") from exc
        if matches or not suggestion or attempt:
            return matches, matched
        matched = wiki_text(suggestion)


def wiki_article(pageid):
    data = wiki_request(
        prop="extracts", pageids=pageid, redirects=1,
        exintro=1, explaintext=1, exchars=1200,
    )
    try:
        page = data["query"]["pages"][0]
        title, extract = page["title"], page.get("extract", "")
        if "missing" in page or not isinstance(title, str) or not title or not isinstance(extract, str):
            raise ValueError
    except (KeyError, IndexError, TypeError, ValueError, AttributeError) as exc:
        raise WikipediaError("That Wikipedia article is unavailable. Try another search.") from exc
    return {
        "title": wiki_text(title),
        "extract": wiki_text(extract).strip() or "No introduction available. Open the full article to read more.",
        "url": wiki_url(title),
    }


# --- hvdic.thivien.net ------------------------------------------------------
# The offline dictionaries hold no Han characters, so Chinese text is looked up
# online. EVERYTHING that knows the shape of that site's HTML lives in
# parse_hvdic(); if the page changes, that one function is what to fix. Bump
# HVDIC_PARSER when you do, and every cached entry from the old parser is
# dropped on the next run.
HVDIC_URL = "https://hvdic.thivien.net/whv/"
HVDIC_SEARCH = "https://hvdic.thivien.net/"
SYLLABLES = os.path.join(APP_DIR, "hanviet-syllables.txt")
UNIHAN_URL = "https://www.unicode.org/Public/UCD/latest/ucd/Unihan.zip"
HVDIC_TIMEOUT = 4
HVDIC_PARSER = 2
HVDIC_CACHE = os.path.join(APP_DIR, "hvdic-cache.json")
HVDIC_CACHE_LIMIT = 500
HVDIC_MAX_SOURCES = 3
HVDIC_MAX_CHARS = 600


def has_han(text):
    """True if the text contains a Han character, in any CJK block."""
    return any(
        "\u3400" <= c <= "\u9fff" or "\uf900" <= c <= "\ufaff" or "\U00020000" <= c <= "\U0003ffff"
        for c in text
    )


def fetch_syllables():
    """Derive the set of Hán-Việt readings from Unihan, so a lookup only goes
    online for a word that genuinely has one. Unihan is only needed here, so the
    archive is discarded once the syllables are out of it."""
    import io
    import urllib.request
    import zipfile

    print("downloading Hán-Việt syllables", file=sys.stderr)
    with urllib.request.urlopen(UNIHAN_URL, timeout=60) as response:
        archive = zipfile.ZipFile(io.BytesIO(response.read()))
    syllables = set()
    for line in archive.read("Unihan_Readings.txt").decode("utf-8").splitlines():
        if "\tkVietnamese\t" in line:
            syllables.update(s.lower() for s in line.split("\t", 2)[2].split() if s)
    os.makedirs(APP_DIR, exist_ok=True)
    tmp = SYLLABLES + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write("\n".join(sorted(syllables)) + "\n")
    os.replace(tmp, SYLLABLES)
    print(f"indexed {len(syllables)} Hán-Việt syllables", file=sys.stderr)


def load_syllables():
    global _SYLLABLES
    if _SYLLABLES is None:
        try:
            with open(SYLLABLES, encoding="utf-8") as fh:
                _SYLLABLES = {line.strip() for line in fh if line.strip()}
        except OSError:
            _SYLLABLES = set()
    return _SYLLABLES


_SYLLABLES = None


def is_hanviet_reading(query):
    """A single syllable that some Han character is actually read as.
    ASCII acronyms and mixed-case brands ('UI', 'AI', 'DAO', 'xAI') are
    excluded so they can still reach Wikipedia."""
    return (
        " " not in query
        and not _has_acronym_or_mixed_case(query)
        and query.lower() in load_syllables()
    )


def parse_hvdic(page):
    """Pull the reading and glosses out of an hvdic page. Pure, and the only
    thing here that depends on their markup. Returns None if it cannot find a
    reading or any gloss, so a redesign degrades to showing nothing."""
    import html as html_module

    def clean(fragment):
        fragment = re.sub(r"(?i)<br\s*/?>", "\n", fragment)
        fragment = re.sub(r"<[^>]+>", "", fragment)
        return wiki_text(html_module.unescape(fragment)).strip()

    reading = ""
    found = re.search(r"Âm Hán Việt:\s*(?:<[^>]+>)*([^<]+)", page)
    if found:
        reading = clean(found.group(1))
    senses = []
    for match in re.finditer(
        r'class="hvres-source"[^>]*>(.*?)</p>\s*<div[^>]*class="hvres-meaning[^"]*"[^>]*>(.*?)</div>',
        page, re.S,
    ):
        source, meaning = clean(match.group(1)), clean(match.group(2))
        # The same markup carries metadata headings ("Âm đọc khác", "Dị thể").
        # The actual dictionaries are the ones named "Từ điển ...".
        if source.startswith("Từ điển") and meaning:
            senses.append((source, meaning[:HVDIC_MAX_CHARS]))
    if not reading and not senses:
        return None
    return {"reading": reading, "senses": senses[:HVDIC_MAX_SOURCES]}


def parse_hvdic_search(page):
    """Same contract as parse_hvdic, for a search by reading. The results page
    lists each matching character in a goto-link ("一 nhất") and then repeats
    the usual source/meaning blocks for them."""
    entry = parse_hvdic(page) or {"reading": "", "senses": []}
    chars = []
    for match in re.finditer(r'class="hvres-goto-link"[^>]*>([^<]{1,24})</', page):
        text = wiki_text(match.group(1)).strip()
        head = text.split()[0] if text else ""
        if head and has_han(head) and head not in chars:
            chars.append(head)
    if not chars:
        return None
    return {"reading": "", "chars": chars, "senses": entry["senses"]}


def hvdic_fetch(query, reading=False):
    import urllib.parse
    import urllib.request

    if reading:
        url = HVDIC_SEARCH + "?" + urllib.parse.urlencode(
            {"Value": query, "Mode": "1", "Type": "3"})
    else:
        url = HVDIC_URL + urllib.parse.quote(query)
    request = urllib.request.Request(url, headers={"User-Agent": WIKI_USER_AGENT})
    with urllib.request.urlopen(request, timeout=HVDIC_TIMEOUT) as response:
        return response.read().decode("utf-8", "replace")


def hvdic_cache_read():
    import json

    try:
        with open(HVDIC_CACHE, encoding="utf-8") as fh:
            cache = json.load(fh)
        if isinstance(cache, dict) and cache.get("parser") == HVDIC_PARSER:
            entries = cache.get("entries")
            if isinstance(entries, dict):
                # JSON gives lists back; keep the shape parse_hvdic produces so a
                # cached entry is indistinguishable from a fresh one.
                for entry in entries.values():
                    if entry:
                        entry["senses"] = [tuple(pair) for pair in entry["senses"]]
                return entries
    except (OSError, ValueError):
        pass
    return {}


def hvdic_cache_write(entries):
    import json

    try:
        while len(entries) > HVDIC_CACHE_LIMIT:
            del entries[next(iter(entries))]
        os.makedirs(APP_DIR, exist_ok=True)
        tmp = HVDIC_CACHE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump({"parser": HVDIC_PARSER, "entries": entries}, fh, ensure_ascii=False)
        os.replace(tmp, HVDIC_CACHE)
    except OSError:
        pass


def hvdic_entry(query):
    """Reading and glosses for Han text, or None. Cached: a character's reading
    does not change, so the second lookup of a word costs nothing."""
    import urllib.parse

    reading = not has_han(query)
    entries = hvdic_cache_read()
    entry = entries.get(query)
    if entry is None:
        try:
            page = hvdic_fetch(query, reading=reading)
            entry = parse_hvdic_search(page) if reading else parse_hvdic(page)
        except (OSError, ValueError):
            return None
        entries[query] = entry or {}
        hvdic_cache_write(entries)
    if not entry:
        return None
    url = (HVDIC_SEARCH + "?" + urllib.parse.urlencode({"Value": query, "Mode": "1", "Type": "3"})
           if reading else HVDIC_URL + urllib.parse.quote(query))
    return {"chars": [], **entry, "url": url}


def _has_acronym_or_mixed_case(query):
    """True for ASCII queries with internal uppercase ('xAI') or single-word
    all-caps ('UI', 'TUI') — brands and acronyms that can collide with a
    Việt-Anh headword via case or diacritic folding."""
    q = query.strip()
    if not q or not q.isascii():
        return False
    tokens = q.split()
    if any(any(c.isupper() for c in t[1:]) and any(c.islower() for c in t) for t in tokens):
        return True
    letters = [c for c in q if c.isalpha()]
    return len(tokens) == 1 and len(letters) >= 2 and all(c.isupper() for c in letters)


def wants_wikipedia(rows, query=""):
    """English Wikipedia is only worth asking about English words.

    A query that resolved only in a Vietnamese-headword dictionary is a Vietnamese
    word, and English Wikipedia answers those with whatever article happens to
    mention them: "lợi ích" returns Colostrum, "hạnh phúc" returns Vietnam. A query
    that matched nothing is still worth asking about — that is the Google case.

    ASCII mixed-case brands ("xAI") and single-word acronyms ("UI", "TUI") still
    ask Wikipedia even when case or diacritic folding hits Việt-Anh ("xài", "úi").
    """
    names = {row[0] for row in rows}
    return not names or not names.isdisjoint(ENGLISH_HEADWORDS) or _has_acronym_or_mixed_case(query)


def wiki_summary(query):
    """Top article for a query, or None. Never raises: it is an optional extra."""
    try:
        data = wiki_request(
            timeout=WIKI_INLINE_TIMEOUT,
            # One round trip: search and extract in a single request, so the
            # popup is not held up by two.
            generator="search", gsrsearch=query, gsrnamespace=0, gsrlimit=1,
            prop="extracts|pageprops", ppprop="disambiguation",
            exintro=1, explaintext=1, exchars=WIKI_INLINE_CHARS,
            redirects=1,
        )
        page = data["query"]["pages"][0]
        props = page.get("pageprops")
        if isinstance(props, dict) and "disambiguation" in props:
            # "Things may refer to:" says nothing, and the runners-up for an
            # ambiguous word are unrelated: "Stranger Things" for "things".
            return None
        title, extract = page["title"], page.get("extract", "")
        if "missing" in page or not isinstance(title, str) or not title:
            return None
        if not isinstance(extract, str) or not wiki_text(extract).strip():
            return None
        return {"title": wiki_text(title), "extract": wiki_text(extract).strip(), "url": wiki_url(title)}
    except (WikipediaError, KeyError, IndexError, TypeError, ValueError, AttributeError):
        return None


def render_wikipedia(article, color):
    b, c, r = (BOLD, CYAN, RESET) if color else ("",) * 3
    link = hyperlink(article["url"], article["url"], bool(color))
    return (
        f"{b}{c}{article['title']}{r}\n\n{article['extract']}\n\n"
        f"Source: English Wikipedia · CC BY-SA 4.0\n{link}"
    )


def wiki_choose(options, header, popup):
    import subprocess

    if popup:
        result = subprocess.run(
            ["gum", "choose", "--header", header, "--", *options],
            # gum draws its UI on stderr; only capture the selected value.
            stdout=subprocess.PIPE, text=True, check=False,
        )
        if result.returncode:
            return None
        try:
            return options.index(result.stdout.strip())
        except ValueError:
            return None
    print(f"\n{header}")
    for i, option in enumerate(options, 1):
        print(f"  {i}. {option}")
    while True:
        choice = input("Choose a number (Enter to cancel): ").strip()
        if not choice:
            return None
        if choice.isascii() and choice.isdigit() and 1 <= int(choice) <= len(options):
            return int(choice) - 1
        print(f"Enter a number from 1 to {len(options)}.")


def wiki_show(text, popup):
    import subprocess

    if not popup:
        print(text)
        return True
    result = subprocess.run(
        ["gum", "pager", "--soft-wrap", "--show-line-numbers=false",
         f"--border-foreground={os.environ.get('BORDER_FOREGROUND', '240')}"],
        input=text + "\n\nEsc: return to actions", text=True, check=False,
    )
    return result.returncode == 0


def wikipedia_main(query, color, popup):
    import subprocess

    while True:
        if not query:
            if popup:
                result = subprocess.run(
                    ["gum", "input", "--prompt", "Wikipedia: ", "--placeholder", "", "--char-limit", "200"],
                    stdout=subprocess.PIPE, text=True, check=False,
                )
                if result.returncode:
                    return
                query = result.stdout
            else:
                query = input("Wikipedia: ")
        # Keep meaningful title punctuation, e.g. AC/DC or Mercury (planet).
        query = " ".join(wiki_text(query).split())[:200]
        if not query:
            return
        try:
            matches, matched = wiki_search(query)
            if not matches:
                raise WikipediaError(f"No Wikipedia articles found for: {query}")
            header = f"English Wikipedia: {query}"
            if matched != query:
                header += f" → {matched}"
            selected = wiki_choose([title for _, title in matches], header, popup)
            if selected is None:
                return
            article = wiki_article(matches[selected][0])
        except WikipediaError as exc:
            if not wiki_show(str(exc), popup):
                return
            if wiki_choose(["Search again", "Close"], "Wikipedia", popup) != 0:
                return
            query = ""
            continue
        if not wiki_show(render_wikipedia(article, color), popup):
            return
        action = wiki_choose(
            ["Open full article", "Search again", "Close"], article["title"], popup,
        )
        if action == 0:
            try:
                subprocess.run(
                    ["xdg-open", article["url"]], check=True,
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
            except (OSError, subprocess.CalledProcessError):
                wiki_show(f"Could not open the default browser. Open this link manually:\n{article['url']}", popup)
            return
        if action != 1:
            return
        query = ""


def main():
    parser = argparse.ArgumentParser(description="Offline dictionary lookup, or opt-in English Wikipedia search.")
    parser.add_argument("--wiki", action="store_true", help="search English Wikipedia (requires internet)")
    parser.add_argument("--no-wiki", action="store_true", help="skip the Wikipedia section, stay fully offline")
    parser.add_argument("--color", action="store_true", help="use ANSI colors")
    parser.add_argument("--popup", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--last", action="store_true", help="print the most recent search and exit")
    parser.add_argument("query", nargs="*", metavar="WORD", help="word, Wikipedia query, or fetch/build/setup")
    options = parser.parse_args()
    if options.popup and not options.wiki:
        parser.error("--popup requires --wiki")
    args, color = options.query, options.color
    if options.last:
        words = read_history()
        if words:
            print(words[-1])
        return
    if options.wiki:
        try:
            wikipedia_main(" ".join(args), color, options.popup)
        except (EOFError, KeyboardInterrupt):
            return
        return
    commands = {"fetch": fetch, "build": build, "setup": setup}
    if args and args[0] in commands:
        commands[args[0]]()
        return
    if not os.path.exists(DB):
        # Printed on stdout so the popup's pager shows it rather than swallowing it.
        me = os.path.basename(sys.argv[0])
        print(
            f"Chưa có dữ liệu từ điển / no dictionary index yet.\n\n"
            f"Chạy lệnh này rồi thử lại / run this, then try again:\n\n    {me} setup"
        )
        return
    query = clean_query(" ".join(args))
    if not query:
        try:
            query = clean_query(input("Tra từ / look up: "))
        except (EOFError, KeyboardInterrupt):
            return
    if not query:
        return
    record_history(query)
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    try:
        rows, suggestions, matched = search(con, query)
    finally:
        con.close()
    # Han text is answered by hvdic; English Wikipedia has nothing useful for it.
    wants_hanviet = has_han(query) or is_hanviet_reading(query)
    hanviet = hvdic_entry(query) if wants_hanviet else None
    skip_wiki = options.no_wiki or wants_hanviet or not wants_wikipedia(rows, query)
    article = None if skip_wiki else wiki_summary(query)
    print(render(rows, suggestions, query, matched, color, article, hanviet))


if __name__ == "__main__":
    main()
