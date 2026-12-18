# omarchy-lookup

macOS-style **Lookup** for [Omarchy](https://omarchy.org). Select a word anywhere, press a
key, and the definition opens in a native floating TUI popup that follows your theme.

![Looking up "happier": the popup resolves it to "happy" and shows the Vietnamese and
Japanese entries together](docs/screenshot.png)

Three offline dictionaries, searched together:

| Dictionary | Entries | Direction |
| --- | --- | --- |
| Anh-Việt | 387,517 | English → Vietnamese |
| Việt-Anh | 42,252 | Vietnamese → English |
| Anh-Nhật | 57,369 | English → Japanese |
| Hán-Việt | online | Chinese characters → Vietnamese, and readings like `nhất` → 一 壹 弌 (hvdic.thivien.net) |

## Install

From the AUR:

```bash
omarchy pkg aur add omarchy-lookup   # or: yay -S omarchy-lookup
lookup setup                         # downloads dictionaries, builds the index
```

Or from a clone:

```bash
git clone https://github.com/thienlh/omarchy-lookup.git
cd omarchy-lookup
./install.sh
```

That installs `lookup` and `lookup-popup` into `~/.local/bin`, adds a launcher entry,
downloads the dictionaries (~12 MB) and builds a local index in
`~/.local/share/omarchy-lookup` (~105 MB, takes a few seconds).

Then bind a key in `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + ALT + D", "Dictionary", os.getenv("HOME") .. "/.local/bin/lookup-popup")
```

## Use

- **Select a word** anywhere and press your key — the definition pops up. `esc` closes it,
  `/` searches inside the entry.
- **Launch "Lookup"** from the app launcher with nothing selected and it prompts you to
  type a word.
- **From a terminal:** `lookup serendipity`

Searches are kept in `~/.local/share/omarchy-lookup/history` — the last 100 words,
most recent last, one per line. The prompt shows the previous search as its
placeholder; `lookup --last` prints it. Delete the file to clear it.

Every lookup also consults English Wikipedia and appends the top article **after** the
offline entries, the way macOS Lookup shows a dictionary and an encyclopedia in one
panel. That is what makes proper nouns work: `Google` is in no bilingual dictionary,
but the Wikipedia section answers it. The offline dictionaries always come first, and a
slow or missing network never blocks or breaks a lookup — the section is simply left
out. Pass `--no-wiki` to stay entirely offline.

The section ends with the article URL, emitted as an OSC 8 hyperlink. foot has no
click-to-open, so reach it with <kbd>ctrl</kbd>+<kbd>shift</kbd>+<kbd>o</kbd> — foot's
URL mode labels every visible link and opens the one you pick.

### Wikipedia search (online)

For browsing several candidate articles rather than the top one:

```bash
lookup --wiki "Mario Balloteli"        # numbered choices in your terminal
lookup-popup --wiki "Mario Balloteli"  # themed floating popup
lookup-popup --wiki                   # use selection/clipboard, or prompt if empty
lookup-popup --wiki ""                # always prompt; ignore selection/clipboard
```

Choose from up to five article titles, then read a short introduction. If Wikipedia
suggests a spelling correction for a query with no results, Lookup retries once and
shows the correction above the choices — it does not silently select an article.

In the Wikipedia popup, **Esc** leaves the introduction and opens an action menu:
**Open full article**, **Search again**, or **Close**. Opening the article uses your
default browser and closes the popup. Esc in a menu or input prompt cancels.
The terminal version offers the same actions as numbered choices.

Wikipedia mode requires internet access, but **does not require dictionary setup**.
Queries are sent to English Wikipedia's API and results are not cached, so word
lookups leave your machine unless you pass `--no-wiki`. Introductions are excerpts,
not full articles, and carry a source link and
[CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) attribution.

You can bind a separate key to `lookup-popup --wiki`, leaving your dictionary binding
unchanged.

## macOS

There is a native Mac app in [`macos/`](macos/): a menu bar app that reads the same three
dictionaries plus the Hán-Việt and Wikipedia sections, set the way Dictionary.app sets an
entry, in macOS 26's Liquid Glass design. It is Swift and AppKit only, with no Python,
Omarchy or Homebrew needed. It runs on macOS 26 or later and builds with Xcode 26 or later.

```bash
cd macos && ./build.sh --install     # needs Xcode; installs ~/Applications/Lookup.app
```

On first launch it offers to download the dictionaries (~12 MB) and builds its own index in
`~/Library/Application Support/Lookup` (~105 MB). After that:

- **Select a word and press <kbd>⌃⌥⌘D</kbd>.** Press it again, or <kbd>Esc</kbd>, to
  close. Reading another app's selection needs Accessibility access (Settings explains
  this). Without it the shortcut opens an empty search.
- **Services › Look Up in Lookup** (right-click a selection, or the app menu) works in most
  apps with no permission at all. You can bind a key to it in System Settings › Keyboard ›
  Keyboard Shortcuts › Services.
- **Type into the panel.** Offline results update as you type; pressing <kbd>↩</kbd>
  (or looking up a selection) also fetches Wikipedia and hvdic. With nothing typed it
  lists your recent words, and when a word isn't in any dictionary it lists the headwords
  it starts. <kbd>↑</kbd><kbd>↓</kbd> move through the list, <kbd>↩</kbd> opens,
  <kbd>⌘↩</kbd> searches Google for any query, <kbd>⌘⇧↩</kbd> opens the Wikipedia or
  hvdic page, and the footer always shows which keys apply.
- **From anywhere else:** `open lookup:serendipity` works from Shortcuts, Raycast, Alfred
  or a script.

Settings (<kbd>⌘,</kbd>) changes the shortcut, turns either online source off, opens the
app at login and rebuilds the index. `Lookup.app/Contents/MacOS/Lookup --print WORD` prints
the plain-text entry, like `lookup WORD`.

## What it handles

- **Diacritics are optional** — `nghien cuu` finds *nghiên cứu*, so you can look up
  Vietnamese without switching input methods.
- **Inflected forms** — `characters` → *character*, `studies` → *study*, `stopped` → *stop*.
  Exact matches always win, and the popup shows `characters → character` so you know why
  the headword differs.
- **Punctuation** from a sloppy selection (`"serendipity,"`) is stripped.
- **Near misses** fall back to prefix suggestions.

## Requirements

- Omarchy (uses `omarchy-launch-tui`, `gum`, and the `TUI.float` window treatment)
- `wl-clipboard`, `python3` — no third-party Python packages, stdlib only
- Optional: `xdg-utils` (`xdg-open`) to open Wikipedia articles in the default browser
- Japanese needs a CJK font, or it renders as tofu boxes:

  ```bash
  omarchy pkg add adobe-source-han-sans-jp-fonts
  ```

## Dictionary data

The dictionaries are **downloaded at install time, not redistributed here**. The Vietnamese
pair comes from the [Open Vietnamese Dictionary Project](https://github.com/dynamotn/stardict-vi)
and the English–Japanese one is [EJ-GENE95](http://download.huzheng.org/ja/), both in
StarDict format. Neither upstream states redistribution terms, so check them yourself before
mirroring the data.

## Development

```bash
python3 -m unittest discover      # dictionary, Wikipedia, and popup tests; no network
lookup setup                      # fetch + build, the first-run step
lookup fetch                      # re-download dictionaries only
lookup build                      # rebuild the index only
```

To review Wikipedia mode from a clone without installing anything:

```bash
python3 lookup.py --wiki "Mario Balloteli"
./lookup-popup --wiki "Mario Balloteli"
```

## Uninstall

```bash
rm -f ~/.local/bin/lookup ~/.local/bin/lookup-popup
rm -f ~/.local/share/applications/omarchy-lookup.desktop
rm -rf ~/.local/share/omarchy-lookup
```

## License

MIT for the code in this repository. Dictionary data and Wikipedia content are not
covered by this license — see above.
