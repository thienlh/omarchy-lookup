# Working on omarchy-lookup

A dictionary popup for [Omarchy](https://omarchy.org): select a word anywhere, press a
key, read it in three offline dictionaries plus a Wikipedia summary. Read `README.md`
first for what it does; this file is about how to change it without breaking things.

## Layout

| File | Role |
| --- | --- |
| `lookup.py` | Everything: StarDict parsing, the SQLite index, search, rendering, Wikipedia, CLI |
| `lookup-popup` | Bash. Grabs the selection, hands off to `omarchy-launch-tui`, pipes into `gum pager` |
| `install.sh` | Installs both into `~/.local/bin`, writes the `.desktop` entry, runs `lookup setup` |
| `packaging/` | PKGBUILD, `.SRCINFO`, post-install message for the AUR |
| `test_*.py` | stdlib `unittest`, no third-party runner |
| `macos/` | The native Mac app: Swift package, `Info.plist`, `build.sh`. See *macOS app* below |

Data and index live in `~/.local/share/omarchy-lookup/` (`data/`, `index.db`), never in
the repo or the package.

## Rules

- **Python stdlib only.** No third-party imports in `lookup.py` or the tests. The whole
  point is that `install.sh` works with nothing but `python3`.
- **Never vendor dictionary data.** `lookup fetch` downloads it. It is large and neither
  upstream states redistribution terms.
- **User-facing strings are bilingual** (Vietnamese / English) in the Linux CLI/popup, e.g.
  `không tìm thấy / not found`. On macOS, the GUI uses standard `.lproj` localization
  (`macos/Resources/en.lproj` and `vi.lproj`) so each element renders in one language at a time;
  only `--print` stays bilingual for parity with `lookup.py`.
- **Commit messages explain why, and carry no AI attribution trailers** — no
  `Co-Authored-By`, no "generated with" footer.

## Tests

```bash
python3 -m unittest discover                      # all of it
python3 -W error::ResourceWarning -m unittest discover   # use this: it has caught real leaks
```

They are hermetic and must stay that way: synthesised StarDict files in temp dirs,
in-memory SQLite, and `urlopen` mocked. Nothing touches the network or the user's real
index — `makepkg` runs the suite in `check()`, offline.

Two real bugs came from `-W error::ResourceWarning`: unclosed files in `read_stardict`,
and `build()` leaking its connection when it `sys.exit()`s on missing data. Keep it on.

## Verifying UI changes

**Tests do not prove the popup works.** Every UI bug in this project's history got
through the suite. Drive the real thing.

There is no `wtype` or `ydotool`, so keystrokes cannot be injected into the window.
Drive it through a pty instead:

```python
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execv("/bin/bash", ["bash", "lookup-popup", "--show", "--", "Google"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 96, 0, 0))
```

That `ioctl` is not optional: `pty.fork()` gives a 0×0 terminal and `gum` panics on it
(`makeslice: len out of range`), which looks exactly like a bug in your change.

Screenshots:

```bash
hyprctl clients -j   # find the window by class TUI.float, read "at" and "size"
grim -g "<x>,<y> <w>x<h>" shot.png
```

The popup is translucent, so whatever is behind it bleeds through. Capture on an empty
workspace.

## Environment gotchas

Each of these cost real time. None are guessable.

- **`hyprctl dispatch` takes Lua.** `hyprctl dispatch workspace 4` fails *silently*.
  Use `hyprctl dispatch 'hl.dsp.focus({ workspace = "4" })'`. `closewindow class:...`
  no-ops the same way — kill popups by PID from `hyprctl clients -j` instead.
- **`hyprctl setprop` does not exist** in this Hyprland; it answers `unknown request`.
- **Do not add window rules for the popup.** The `TUI.float` app-id already gets
  Omarchy's floating treatment (float, centre, 875×600). A custom rule fights it, and
  a `size` rule resizes the window out from under the pager mid-paint.
- **`gum pager` constraints**, all verified by experiment:
  - ANSI colours and OSC 8 hyperlinks pass through, though it rewrites the OSC
    terminator `ESC \` to `BEL` — search for either when asserting on output.
  - `Esc` and `q` both exit **0**; they are indistinguishable. `Tab` is ignored
    entirely. So "different key does a different thing" is not implementable here.
  - Its footer (`↓↑ navigate · esc quit · / search`) cannot be changed or added to.
  - `--border-foreground` works but is absent from `--help`; without
    `--show-line-numbers=false` it numbers every line.
- **Never pipe into `less`** in the popup. With stdin from a pipe it paints the entry at
  the *bottom* of the window; from a real file it is fine. This is why the popup used
  `less <file>` before moving to `gum`.
- **Checking for a CJK font: `fc-list :lang=ja` reports 0 even when one is installed**
  (Source Han does not declare `ja` coverage). Probe a glyph instead:
  `fc-list ':charset=8f9e'`. Without one, Japanese renders as tofu boxes.
- **foot has no click-to-open for URLs.** Its URL mode is `ctrl+shift+o`
  (`ctrl+shift+u` is Unicode input). Do not promise clickable links.

## Dictionary data

Three StarDict dictionaries, listed in `DICTS`. The format is a `.idx` of
`word\0` + big-endian offset + length, against a gzip `.dict.dz`. Some real `.idx`
files carry a stray trailing byte, so the reader stops on a short record rather than
raising — the jmdict conversion crashed the build until it did.

Rebuild after touching the parser or schema: `lookup build` (~5s, ~105 MB index).

## Wikipedia

`wiki_summary()` is the inline section; `--wiki` is the interactive search. Both go
through `wiki_request()`. Two API behaviours to know:

- **`query.pages` is not in search-rank order.** With a `generator=search` the results
  come back in arbitrary order and each page carries an `index` field with its rank.
  Sort by it if you ever raise `gsrlimit` above 1.
- **Disambiguation pages must be filtered out**, or a lookup of `things` shows only
  "Things or The Things may refer to:". They are flagged by `pageprops.disambiguation`,
  which is why the request asks for `prop=extracts|pageprops&ppprop=disambiguation`.
  When the top hit is one, the section is dropped entirely rather than falling through
  to the next result — for ambiguous words the runners-up are unrelated ("Freddie
  Mercury" for *mercury*, "Run, Rose, Run" for *run*).

Remote text goes through `wiki_text()`, which strips control characters, and article
URLs are always rebuilt by `wiki_url()` from the resolved title rather than taken from
the response. Keep both: the URL is embedded in an OSC 8 escape, so a title carrying an
`ESC` would otherwise be an injection.

## Releasing

The PKGBUILD pins the checksum of GitHub's tag tarball, so a release is:

```bash
git tag -a vX.Y.Z -m "omarchy-lookup X.Y.Z" && git push origin vX.Y.Z
gh release create vX.Y.Z --title ... --notes ...
cd packaging && updpkgsums && makepkg --printsrcinfo > .SRCINFO   # bump pkgver first
makepkg -f          # builds and runs check(); confirm the package contents
```

Then commit `packaging/` here and push `PKGBUILD` + `.SRCINFO` to the AUR repo
(`ssh://aur@aur.archlinux.org/omarchy-lookup.git`), which needs an SSH key registered
on an AUR account. `updpkgsums` downloads the tarball into `packaging/`; it is
gitignored, leave it that way.

## Branches

`wikipedia-actions` holds a post-pager action menu (open article / search / close) that
was cut for being too much machinery. Revive it there rather than rebuilding it.

## Search resolution

`search()` resolves each dictionary independently: a word that is a headword in one
dictionary must not stop the others from trying a base form. `things` gives
`thing [Anh-Việt]` alongside `things [Anh-Nhật]`.

Two constraints hold that together:

- **`INFLECTIONS` is English morphology, so it is only applied to dictionaries whose
  headwords are English** (`headwords: "en"` in `DICTS`). Without that guard `bus`
  matches the Vietnamese `bu`, `gas` matches `ga`, and `this` matches `thi`.
- **Rows are sorted by `DICT_ORDER`**, not by the order the forms happened to match, so
  the offline dictionaries always appear in `DICTS` order.

The reported `matched` form — the one rendered as `things → thing` — is whichever form
the highest-priority dictionary used.

## When Wikipedia is consulted

`wants_wikipedia(rows, query)` gates the inline section. English Wikipedia is asked
only when the query resolved in an English-headword dictionary, or in none at all —
the second case is the point of the feature ("Google" is in no dictionary) — or when
an ASCII query has mixed-case brand or single-word acronym casing (`xAI`, `TUI`), so
folding to a Việt-Anh headword (`xài`, `tui`) does not hide Wikipedia.

A query that resolved **only** in Việt-Anh is a Vietnamese word, and English Wikipedia
answers those with whatever article happens to mention them: `lợi ích` returned
*Colostrum*, `hạnh phúc` returned *Vietnam*, `nghiên cứu` returned *Institute of Hán-Nôm
Studies*. Its full-text search always returns something, so an empty result cannot be
relied on to filter this.

Note this uses the dictionary hit rather than a script or diacritic test, which also
catches Vietnamese typed without diacritics (`nghien cuu`) and leaves diacritic-bearing
proper nouns like `Đà Nẵng` free to reach Wikipedia.

### Compact entries

Most bodies are `@headword /ipa/` followed by `*` part-of-speech, `-` definition and
`=` example lines. About a thousand put the definition on the headword line instead —
`@tết âm lịch - Lunar New Year` — so the renderer rescues text after a `-` there.

It deliberately rescues *only* that. The same lines also carry domain labels
("Chuyên ngành kinh tế") on roughly 600k Anh-Việt entries; surfacing those is a
separate decision about how senses are grouped, not a bug fix. Around 100 entries are
genuinely contentless in the source (a bracketed repeat of the headword) and still
render as a bare header.

## Search history

`~/.local/share/omarchy-lookup/history` holds the last `HISTORY_LIMIT` searches, one per
line, most recent last. A repeat moves the word to the end rather than duplicating it,
matched case-insensitively. `record_history()` swallows `OSError`: a read-only home must
never break a lookup. `lookup --last` prints the most recent, which is how the popup
fills its prompt placeholder.

Only dictionary lookups are recorded, not `--wiki` searches.

## hvdic (Hán-Việt, online)

Han text has no offline source here, so `hvdic_entry()` asks
hvdic.thivien.net. It is gated on `has_han()`, and a Han query skips Wikipedia —
English Wikipedia has nothing to say about 學.

**`parse_hvdic()` is the only function that knows their HTML.** If the site is
redesigned, fix that one function, re-capture the `PAGE` fixture in
`test_hvdic.py`, and bump `HVDIC_PARSER` so cached entries from the old parser
are discarded. It returns `None` rather than junk when it cannot find a reading
or a gloss, so a redesign degrades to showing nothing.

Two things about that page are easy to get wrong:

- `class="hvres-source"` marks metadata headings ("Âm đọc khác", "Dị thể",
  "Từ ghép") as well as dictionaries. Only sections named `Từ điển ...` are
  glosses.
- Their `robots.txt` disallows `/api/`. Use the `/whv/` page, never the API.

Results are cached in `hvdic-cache.json`, keyed by query with the parser version
alongside. A character's reading does not change, so entries never expire; the
cache is capped at `HVDIC_CACHE_LIMIT` and a miss is cached too, so a word with
no entry is not refetched. This takes a repeat lookup from ~290ms to ~70ms.

### Looking up by reading

A Hán-Việt reading ("nhất", "lam") is a word, not a character, so it goes through
hvdic's search form — `GET /?Value=..&Mode=1&Type=3` — parsed by
`parse_hvdic_search()`, the second and last function that knows their HTML. It reads
the matching characters off the `hvres-goto-link` items and reuses `parse_hvdic()` for
the glosses.

The gate is `is_hanviet_reading()`: a single token present in `hanviet-syllables.txt`,
derived at `lookup setup` from Unihan's `kVietnamese` (4,660 syllables, 27 KB). Loading
it costs ~3ms once per process and the check is free after that.

Note the set includes Nôm readings, so a few English words ("run", "a", "can") are in
it — 164 of the 4,660 collide with an English headword. Filtering those out was
tried and rejected: it also removes real readings, "lam" among them. A handful of
wasted lookups is the better trade, and they are cached after the first.

## Toggle (one popup at a time)

Pressing the key while a lookup is open closes it, like Spotlight. `close_open_popup`
in `lookup-popup` finds our windows by **exact argv elements** — one equal to this
script's resolved path, one equal to `--show` — and kills them.

Two things that look simpler and are wrong:

- **Closing every `TUI.float` window.** That app-id is shared with other Omarchy
  popups (Disk Usage uses it), so they would close too.
- **`pkill -f 'lookup-popup .*--show'`.** Substring matching hits any process whose
  command line merely mentions those words — a `grep`, an editor, and in practice
  the shell that ran the check. Exact elements do not.

Matching the resolved path is also what keeps the test suite from closing a popup
you have open while running it: the tests' copy of the script lives elsewhere.

## macOS app

`macos/` is a Swift package with two targets. `LookupCore` ports the engine from
`lookup.py`: StarDict, the index, `search()`, Wikipedia, hvdic, setup. `Lookup` is
the AppKit app: a non-activating floating panel, menu bar item, Carbon hotkey,
Services provider and SwiftUI Settings. The stdlib-only rule is about Python. Here the
equivalent is system frameworks only (`zlib` and `sqlite3` from the SDK, `tar` and
`unzip` from `/usr/bin`), with no packages.

```bash
cd macos
swift test                 # hermetic like the Python suite: temp dirs, fake Fetcher
./build.sh                 # arm64 release build -> build/Lookup.app
./build.sh --install       # copy to ~/Applications, register Services, launch
```

**It is a port, so keep the two in step.** A behaviour change to search, rendering
decisions, the Wikipedia gate or the hvdic parser belongs in both, and its tests in
both. To check that they still agree, give the Python tool the Mac app's data and diff
the outputs:

```bash
T=$(mktemp -d); mkdir -p $T/omarchy-lookup
cp -R ~/Library/Application\ Support/Lookup/data $T/omarchy-lookup/
XDG_DATA_HOME=$T python3 lookup.py build
diff <(XDG_DATA_HOME=$T python3 lookup.py --no-wiki -- things) \
     <(macos/.build/debug/Lookup --print --no-wiki things)
```

The two differ in a few deliberate ways. The Mac `--no-wiki` also skips hvdic.
Suggestions use an index range rather than `LIKE`, so ties between same-length words
can be ordered differently. The hvdic cache stores an ordered list rather than a dict,
because JSON objects do not keep order in Swift.

**Separate data directories.** The Mac app uses `~/Library/Application Support/Lookup`
and builds its own index. `normalize()` is reimplemented, and an index built by one
normaliser must not be queried by the other. `LOOKUP_HOME=/tmp/x` points the app
elsewhere, which is how to see the first-run screen without deleting anything:
`open --env LOOKUP_HOME=$(mktemp -d) macos/build/Lookup.app`.

### Driving it

As with the popup, tests do not prove the UI. On a Mac you can drive the real thing:

- `open lookup:things` shows a lookup. The URL scheme is registered as soon as the
  bundle has been opened once.
- `osascript -e 'tell application "System Events" to keystroke "nghien cuu"'` types
  into the panel, and `key code 53` is Esc. System Events can also click buttons by
  title (`click button "Download" of window 1` of process `Lookup`, or `"Tải về"` in Vietnamese).
- Test a specific UI language with `-AppleLanguages "(en)"` or `-AppleLanguages "(vi)"` on
  `macos/build/Lookup.app/Contents/MacOS/Lookup`.
- `NSPerformService("Look Up in Lookup", pasteboard)` from a small Swift script
  exercises the Services path, after `/System/Library/CoreServices/pbs -update`.
- Screenshots: find the window number with `CGWindowListCopyWindowInfo` (owner
  `Lookup`, layer 3 is the panel, layer 0 is Settings), then `screencapture -o -x -l <id>`.

### Liquid Glass and layout

The panel follows Apple's layering rule: glass is the control layer floating
above content, never the content itself. HIG Materials: "Don't use Liquid Glass
in the content layer." Its proportions follow Rex's command palette and
Spotlight. So:

- **Borderless, drawing its own shape.** `PanelBackground` paints the standard
  window background with continuous corners (`Metrics.panelRadius`) and a
  separator-coloured hairline. With no titlebar, the field sits `Metrics.inset`
  from the top edge. Do not put the text or list in glass, and do not stack glass
  on glass.
- **Only the search field is glass:** a regular-style `NSGlassEffectView`, because
  it carries text over text. It is a rounded rectangle, not a capsule: its radius
  is `panelRadius - inset`, so it nests inside the panel's corners, and the list
  highlight uses the same inset and radius. It is interactive on macOS 27, per the
  header comment on `effectIsInteractive`.
- **No titlebar means no system scroll edge effect,** so `FadingScrollView` masks
  content out as it passes under the field. Its layer has flipped geometry: unit
  y=0 is the top. The other way round silently hides the bottom rows.
- **The height follows the content, top edge fixed** (`fit()`, max 600pt). The
  user's dragged position is kept as a top-left point, not as a frame.
- **The only tinted control is the one primary action:** Download, a `.glass`
  bezel with `tintProminence = .primary`. Settings uses a stock SwiftUI `Form`,
  which adopts the design by itself. Leave it stock.

The minimum is macOS 26 because these APIs start there, and building needs
Xcode 26. Newer API is set by name: `effectIsInteractive` is macOS 27, and a
direct reference fails to compile against the 26 SDK even inside `#available`.
Keep doing that for anything newer than the minimum SDK.

### List, entry, footer

The panel shows one of three things (`LookupController.Mode`):

- **An entry** whenever there is something to read: a dictionary hit, or an
  online section that has arrived.
- **A list** when there is a choice instead. With an empty field it shows Recent.
  When nothing matches, it shows the headwords the query is a prefix of. Online
  sources (Wikipedia and hvdic) only fetch on commit (selection lookup, clicking a
  suggestion, or pressing ↩), not while typing. The typed prefix is highlighted with
  `matchedPrefixLength`, which ignores diacritics. The right-hand column comes from
  `Engine.dictionaries(for:)`.
- **Setup** until the index exists.

Typing focus never leaves the field. ↑↓ drive the list (or scroll an entry), ↩
opens the selected row, ⌘↩ searches Google for any non-empty query, and ⌘⇧↩ opens
the online section's page. The list highlight is a muted accent with normal text
colour. It deliberately avoids the emphasized
row style: that turns text white, which is unreadable on the pale tint in light
mode. Cells are told directly when they are highlighted, so the matched letters
drop their tint there.

The footer shows what the keys do right now. An action that doesn't apply is
dimmed and announced to VoiceOver as unavailable, not hidden, so the layout
doesn't jump.

### Rules the review settled

- **Online sources go through `Engine.plan`**, shared by the panel and `--print`.
  It decides whether a query *is* Hán-Việt before applying the switches. Turning
  hvdic off must not send 學 to English Wikipedia instead.
- **Online sections are re-filtered on every lookup**, not only when the word
  changes. A source switched off must not keep showing its earlier answer.
- **The EJ-GENE95 tarball is pinned by SHA-256** in `DictionarySpec`, because it
  only comes over plain HTTP. If upstream ever republishes it, verify the new
  file before updating the digest.
- **Index builds each write their own temporary file**, so the first-run panel,
  Settings and the CLI can overlap without destroying each other's index.
- **`WordLink` percent-encodes the whole word** into an opaque URL. Path-style
  URLs return nil for input like `//example.com`, which was a crash.
- **The shortcut recorder requires ⌃ or ⌥.** Bare ⌘ or ⌘⇧ combinations are app
  commands; a global ⌘W would hijack Close Window everywhere. A shortcut is saved
  only after Carbon accepts it.
- **The ⌘C fallback refuses anything it cannot attribute** to the frontmost app:
  more than one pasteboard change, `org.nspasteboard.ConcealedType`, or an
  `org.nspasteboard.source` naming another app. It restores the clipboard only if
  nobody wrote after it. Every app measured (TextEdit, Chrome, `pbcopy`) bumps the
  change count by exactly one per copy.

### Gotchas

- **A borderless panel has no close button,** so `performClose:` only beeps; ⌘W
  calls `close()` directly.
- **Force light mode for screenshots** with
  `Lookup -NSRequiresAquaSystemAppearance YES` instead of changing the system
  setting.
- **`pkill -x Lookup` also kills the installed copy.** Relaunch it when you're done.
- **An exclusive hotkey never reaches the recorder.** Carbon delivers it to its
  owner first, so a conflict cannot be reproduced by typing into Settings.
- **SwiftUI's Settings controls are not visible to System Events** here. To drive
  them, click by position, using the window bounds from `CGWindowListCopyWindowInfo`.
- **An installed copy steals the URL scheme.** With `~/Applications/Lookup.app`
  present, `open lookup:x` goes to it, not to your build. Use
  `open -a macos/build/Lookup.app lookup:x`, and quit the installed copy so only one
  instance registers the hotkey. To print debug output, run the binary inside the
  bundle directly. `print` is buffered when redirected, so write to stderr.

- **The panel is non-activating**, so it can take keys without pulling focus away
  from the app whose selection you looked up. The catch is that the main menu does not
  see key equivalents while another app is active. `LookupPanel.performKeyEquivalent`
  routes ⌘C/⌘A/⌘F/⌘W/⌘, by hand. Remove that and copying from the panel silently stops.
- **`Esc` must be caught in the field delegate.** An `NSTextField` editor swallows
  `cancelOperation:` before the panel sees it.
- **The status item is not exposed as `menu bar 2`** to System Events on this macOS,
  and on a crowded, auto-hidden menu bar it is easy to miss. It is there. To check,
  reveal the bar with a synthetic mouse move to y=0 and capture that strip.
- **ATS:** EJ-GENE95 is only served over plain HTTP, hence the `download.huzheng.org`
  exception in `Info.plist`. A bare CLI binary is not subject to ATS, so `--setup`
  working from `.build/` does not prove the app's download works.
- **Accessibility permission is tied to the code signature.** `build.sh` signs ad hoc,
  so every rebuild looks like a new app to TCC and has to be allowed again. Services
  and the URL scheme need no permission.
- **The default shortcut is ⌃⌥⌘D.** ⌃⌘D is the system's own Look Up, ⌥⌘D toggles the
  Dock, and ⌃⌥D is a common window-manager binding.
