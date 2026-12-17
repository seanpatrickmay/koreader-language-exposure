# Language Exposure for KOReader

**Learn a language passively while reading any book on your Kindle, Kobo, PocketBook, Android, macOS, or Linux device with [KOReader](https://koreader.rocks/).**

`languageexposure.koplugin` weaves foreign-language **words, phrases, and whole sentences** directly into the reflowable books you are already reading — matching the book's font and style, adapting automatically to what you remember, and working **100% offline** with zero cloud account required.

![Language Exposure for KOReader e-ink preview](docs/preview-eink.svg)

---

## Why Language Exposure?

Flashcard apps ask you to carve out extra study time. Reading a full novel in a new language too early feels like slogging through a dictionary.

**Language Exposure bridges the gap inside the books you already love:**
- **Context-aware inline translations:** Translates words and phrases to fit the *sentence* (so *"river bank"* becomes **rive**, not **banque**). Never modifies your EPUB files; highlights and bookmarks keep the original text.
- **Tap once for meaning, hold for actions:** Tap any translated word to see its meaning, gender/pinyin reading aid, and example context — mark **✓ I know this**, **+ Save for review**, or **Keep in English**.
- **Built-in offline autopilot + FSRS spaced repetition:** Automatically scales words per page up as you read without tapping for help, backs off if you look words up often, and offers quick chapter-break review cards right on your e-reader.
- **Multi-language from day one:** Mix or solo **French**, **Mandarin (with Pinyin)**, **German**, and **Spanish** in the same book.
- **Offline-first & private:** Zero telemetry, zero mandatory account, zero background network calls unless you explicitly point it at your own sync relay.

---

## Who It's Built For (User Stories)

- **Everyday e-reader learner:** *"As a Kindle or Kobo reader in KOReader, I want to install one `.koplugin` folder and turn on French, Spanish, German, or Mandarin inside my current EPUB so I absorb vocabulary while reading for pleasure."*
- **Offline commuter / traveler:** *"As a reader who keeps Wi-Fi off for weeks of battery life, I want inline translations, tap-to-reveal definitions, and spaced-repetition flashcards to work completely offline and never drain battery."*
- **Polyglot / script learner:** *"As a Mandarin learner, I want to see characters + Pinyin (`马 (mǎ)`), switch to characters-only once I'm ready, and control exact words per page (0–30 or Auto)."*
- **Privacy-conscious self-hoster:** *"As a privacy-first user, I want my books and reading progress to stay local on my device by default, with an optional pack generator on my own computer or a relay only if I choose to enable it."*

---

## 2-Minute Install

> **Prerequisites:** Any device running [KOReader](https://github.com/koreader/koreader/releases) (Kindle, Kobo, PocketBook, Android, macOS, or Linux) and a reflowable book (EPUB, FB2, MOBI, TXT, etc.) open in **Page view** mode.

1. **Download or build the standalone plugin package.**
   - From GitHub Releases: download `languageexposure.koplugin-vX.Y.Z.zip` and unzip it.
   - Or build it locally from this repo:
     ```bash
     python3 tools/package_plugin.py --verify
     ```
     This creates a clean, verified `dist/languageexposure.koplugin/` folder and `dist/languageexposure.koplugin-v0.1.0.zip`.

2. **Copy the `languageexposure.koplugin` folder into KOReader's `plugins/` folder:**

   | Platform | KOReader `plugins/` path |
   |---|---|
   | **Kindle** | `/mnt/us/koreader/plugins/languageexposure.koplugin` |
   | **Kobo** | `.adds/koreader/plugins/languageexposure.koplugin` |
   | **PocketBook** | `applications/koreader/plugins/languageexposure.koplugin` |
   | **Android** | `/sdcard/koreader/plugins/languageexposure.koplugin` |
   | **macOS** | `~/Library/Application Support/koreader/plugins/languageexposure.koplugin` |
   | **Linux** | `~/.config/koreader/plugins/languageexposure.koplugin` |

3. **Restart KOReader** and open any reflowable book (such as an `.epub`).

4. **Enable your language(s):**
   - Tap the top of the screen to open KOReader's top menu.
   - Tap the **Tools** tab (wrench icon) → **Language exposure**.
   - Open **Languages** and check **French**, **Mandarin**, **German**, and/or **Spanish**.
   - Keep **Words per page** on **Auto** (starts around 6 words/page and adapts as you read) or choose a fixed count (0–30).

5. **How you know it worked:**
   - Open **Tools → Language exposure → Status & offline packs** to confirm your active languages and page stats.
   - Turn a page: translated words appear inline in your book's font with a subtle marker underneath. Tap any translated word to open its word card.

See **[docs/INSTALL.md](docs/INSTALL.md)** for step-by-step pack preparation, offline Wiktionary lookup dictionaries, and optional self-hosted relay setup.

---

## How Vocabulary Works (3 Progressive Tiers)

| Tier | Setup needed | What you get | Network on e-reader |
|---|---|---|---|
| **1. Built-in starter bank** | None (included) | Conservative high-confidence nouns across French, Mandarin, and Spanish on any English book right after install | **Zero** |
| **2. Book vocabulary packs** *(recommended)* | Run `preparation.cli` on your computer once per book with your own OpenAI API key (French, Mandarin, Spanish) | Context-aware word translations tailored to every passage of your EPUB | **Zero** (copy JSON into `packs/`) |
| **3. Optional offline word lists + sync** | Drop `dict_en_<lang>.lua` word lists into the plugin, and/or point it at a compatible sync relay you run | Long-press any English word for offline translation lookup + multi-device progress/FSRS sync | **Opt-in only** (requires `settings/languageexposure-relay.json`) |

### Preparing a Context-Aware Book Pack Locally (No Server Needed)

First estimate cost with zero network requests:

```bash
python3 -m preparation.cli /path/to/your-book.epub --language fr
```

Then prepare a read-ahead window (or `--whole-book`) using `OPENAI_API_KEY`:

```bash
export OPENAI_API_KEY="sk-..."
python3 -m preparation.cli /path/to/your-book.epub --language fr --live
```

The CLI prints the path of the finished pack (`local/translations/.../<book_md5>.json`). Copy that file, keeping its name, into `languageexposure.koplugin/packs/` on your device and reopen the book in KOReader. A single-language pack can also go into `koreader/settings/languageexposure/packs/` renamed to `<book_md5>-<lang>.json` (for example `…-fr.json`).

---

## Privacy & Offline Guarantee

- **Zero network requests by default:** Until you explicitly place a JSON config at `koreader/settings/languageexposure-relay.json`, the plugin never opens a socket or touches Wi-Fi.
- **Non-destructive:** Your EPUB files are never modified. Overlays are drawn at render time; KOReader highlights, notes, and bookmarks keep the original source text.
- **Local storage only:** Known words, exclusions, and FSRS review schedules live in `koreader/settings/languageexposure/` on your device.
- **Zero telemetry or analytics:** No crash reporting, tracking beacons, or third-party endpoints are bundled in the standalone `.koplugin` release.

---

## Troubleshooting

- **I don't see translated words on the page:**
  1. Check that KOReader is in **Page view** mode (bottom menu → scroll/page mode icon; continuous scroll mode is not supported).
  2. Check **Tools → Language exposure → Languages** to confirm at least one language is checked, and **Words per page** is not set to **Off (0)**.
  3. Built-in starter words only match conservative noun patterns so they never mistranslate idioms; for rich coverage on every page, prepare a local book pack (see [docs/INSTALL.md](docs/INSTALL.md)).
- **Why did a translation stay in English?**
  - Inline overlays match your book's font and size. If a foreign translation is too wide for the English word's bounding box without overlapping neighbors, the plugin leaves that word in English rather than clipping text.
- **How do I hide a specific word or turn translations off quickly?**
  - Hold a translated word's card (or long-press the word) and tap **Keep in English**, or set **Words per page → Off (English only)** in **Tools → Language exposure**.
- **Where are my settings and packs stored?**
  - `<koreader-settings-dir>/languageexposure.lua` and `<koreader-settings-dir>/languageexposure/packs/`.

---

## Building & Running Tests

The release bundle is built from `languageexposure.koplugin/` using an explicit module allowlist and checked for private paths/hosts/secrets/emails, missing modules, LuaJIT syntax, and zip layout:

```bash
# Build dist/languageexposure.koplugin/ + dist/languageexposure.koplugin-v0.1.0.zip + SHA-256 and audit it
python3 tools/package_plugin.py --verify

# Run the bundle on stubbed stock KOReader (requires LuaJIT + lpeg)
luajit tests/test_standalone_release.lua

# Run the Python packaging & pack-preparation tests
python3 -m pytest -q tests preparation
```

---

## Repository Layout

- `languageexposure.koplugin/` — KOReader plugin source (the 53 Lua modules packaged by `tools/package_plugin.py`)
- `tools/package_plugin.py` — Deterministic `.koplugin` packager + leak/dependency/syntax/layout verifier
- `preparation/` — Offline-first EPUB book-pack estimator and generator (`python3 -m preparation.cli`)
- `tests/` — Release-bundle tests (LuaJIT + pytest)
- `docs/INSTALL.md` — Full installation, pack creation, word-list, and optional sync guide

---

## License

This project is licensed under the **GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`)** — see [LICENSE](LICENSE) — matching [KOReader](https://github.com/koreader/koreader)'s license.
