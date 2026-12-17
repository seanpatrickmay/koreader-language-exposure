# Installation & Setup Guide — Language Exposure for KOReader

This guide walks through installing the standalone `languageexposure.koplugin` on any KOReader device, generating context-aware book packs offline on your computer, adding optional offline Wiktionary lookup dictionaries, and optionally connecting a self-hosted sync relay.

---

## 1. Install the Plugin (2 Minutes)

### Before you start
- Confirm [KOReader](https://koreader.rocks/) is installed and opens EPUB/reflowable books on your device.
- Confirm you have USB or file-manager access to KOReader's `plugins/` directory.

### Steps
1. **Get the standalone bundle.**
   - Download `languageexposure.koplugin-vX.Y.Z.zip` from Releases and extract it so you have a single folder named `languageexposure.koplugin/` containing `_meta.lua` and `main.lua`.
   - Or build it locally from source:
     ```bash
     python3 tools/package_plugin.py --verify
     ```
     The verified folder is written to `dist/languageexposure.koplugin/`.

2. **Copy `languageexposure.koplugin/` into KOReader's `plugins/` directory:**
   - **Kindle:** `/mnt/us/koreader/plugins/languageexposure.koplugin`
   - **Kobo:** `.adds/koreader/plugins/languageexposure.koplugin`
   - **PocketBook:** `applications/koreader/plugins/languageexposure.koplugin`
   - **Android:** `/sdcard/koreader/plugins/languageexposure.koplugin`
   - **macOS:** `~/Library/Application Support/koreader/plugins/languageexposure.koplugin`
   - **Linux:** `~/.config/koreader/plugins/languageexposure.koplugin`

3. **Restart KOReader completely** (Top menu → Gear/Power → Restart KOReader).

4. **Open any reflowable book** (EPUB, FB2, MOBI, TXT) and make sure **Page view** mode is active (not continuous Scroll view).

5. **Open the plugin menu:**
   - Tap the top edge of the screen → **Tools** (wrench icon) → **Language exposure**.
   - Select **Languages** and toggle on **French**, **Mandarin**, **German**, or **Spanish**.
   - Leave **Words per page** on **Auto** (or pick an exact number from 0 to 30).

### How you know it worked
- **Tools → Language exposure → Status & offline packs** displays your enabled languages and current page match/draw counts.
- Tapping a translated word opens a white e-ink word card with its English meaning, grammar note/reading aid, and **✓ I know this** / **+ Save for review** buttons.

---

## 2. Prepare Full Context-Aware Book Packs (Offline on Your Computer)

Out of the box, the plugin includes a small conservative starter lexicon (`simple_lexicon_data.lua`) so you can verify everything works immediately. For rich, context-accurate translations on every page of your book, prepare a local pack for that EPUB:

1. **Dry-run estimate (zero network requests):**
   ```bash
   python3 -m preparation.cli "/path/to/book.epub" --language fr
   ```
   Supported `--language` values: `fr`, `zh`, `es`, `both` (`fr`+`zh`, the default), or `all`.

2. **Generate a read-ahead window (or the whole book) with your own OpenAI API key:**
   ```bash
   export OPENAI_API_KEY="sk-..."
   python3 -m preparation.cli "/path/to/book.epub" --language fr --live --window-passages 8
   ```
   Add `--whole-book` to prepare every passage, or `--budget 1.50` to cap spend.

3. **Copy the generated pack onto your e-reader:**
   - The CLI prints the finished pack's path: `local/translations/<book>/<model>/<policy>/<book_md5>.json`.
   - Copy that file, keeping its name, into `<plugins-dir>/languageexposure.koplugin/packs/`.
   - Or, for a single-language pack, copy it into `<koreader-settings-dir>/languageexposure/packs/` renamed to `<book_md5>-<lang>.json` (for example `…-fr.json`).
   - Reopen the book in KOReader. Check **Tools → Language exposure → Status & offline packs** — it will report `X/Y passages; N prepared occurrences`.

---

## 3. Optional: Offline Long-Press Word Lists

Long-pressing an untranslated English word can show an offline translation card (with "+ Save for review") before falling back to KOReader's regular dictionary.

1. Put a word list named `dict_en_fr.lua`, `dict_en_es.lua`, `dict_en_zh.lua`, or `dict_en_de.lua` into `languageexposure.koplugin/`. Each file is one byte-sorted line per lowercase English word, `word<TAB>json`, where the JSON is `[[pos, gloss, [[translation, extra], ...], lemma?], ...]` (`extra` is the gender letter `m`/`f`/`n` or the reading, e.g. pinyin). The first line is a header comment that opens a Lua long comment (e.g. `--[=====[ Wiktionary word list`) and the last line closes it starting with `~` (e.g. `~ ]=====]`), so the file sorts correctly and is harmless if loaded as Lua. Wiktionary extracts from [kaikki.org](https://kaikki.org/dictionary/English/) (CC BY-SA 4.0) are a good source. A builder for these lists is not part of this repository.
2. Restart KOReader. Long-pressing an English word now checks your prepared book pack first, then the offline word list, then KOReader's native dictionary.

---

## 4. Optional: Sync Relay

Without configuration, `languageexposure.koplugin` is **100% offline** and makes zero network requests.

If you run a compatible sync relay for multi-device known-word/FSRS sync or automatic book preparation (a reference relay is not part of this repository; the client side is `companion_client.lua`):

1. Create `<koreader-settings-dir>/languageexposure-relay.json` on your device with restrictive permissions (`0600`):
   ```json
   {
     "url": "https://your-relay.example.com",
     "token": "replace-with-your-32-plus-char-device-bearer-token"
   }
   ```
   > **Security note:** Only HTTPS URLs (`https://...`) with a bearer token of at least 32 characters are accepted. HTTP URLs and redirects are rejected by `companion_client.lua` and `safe_https.lua`.

2. Restart KOReader. **Tools → Language exposure → Sync now** becomes active and syncs in a background subprocess without blocking page turns.

---

## 5. Uninstall

1. Delete the `languageexposure.koplugin` folder from KOReader's `plugins/` directory.
2. *(Optional)* Remove saved progress and packs by deleting `<koreader-settings-dir>/languageexposure.lua` and `<koreader-settings-dir>/languageexposure/`.
3. Restart KOReader. Your books, highlights, and reading positions remain completely untouched.
