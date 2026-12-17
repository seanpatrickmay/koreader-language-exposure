"""Provider-independent book identity, passages, validation, and cost estimates."""
from __future__ import annotations

import hashlib
import json
import math
import re
from pathlib import Path

from preparation.book_import import import_book
from .chapters import chapter_ranges, chapter_at

FORMAT = "language-exposure-pack"
VERSION = 1
CONTEXT_WORDS = 6
MAX_ENTRIES = 60000
MAX_PACK_BYTES = 32 * 1024 * 1024
TOKEN = re.compile(r"[A-Za-z]+")
# Standard short-context USD per million tokens, checked 2026-11-03.
# These are estimates, not an assertion about comparative translation quality.
PRICES = {"gpt-6-luna": (0.10, 0.50), "gpt-6.1-sol": (2.00, 10.00),
          "gpt-6-astra": (10.00, 50.00)}
PRICE_DATE = "2026-11-03"
STOP = set("a an the and or but if as at by for from in into of on onto to with without is am are was were be been being it its i you he she we they me him her us them my your his our their this that these those not no yes do does did have has had will would shall should can could may might must s t re ve ll d".split())


def tokens(text):
    """Matches the native Lua normalizer: ASCII words, punctuation as separators."""
    return [m.group().lower() for m in TOKEN.finditer(text)]


SENTENCE_END = re.compile(r"[.!?…][\"'”’)\]]*\s+|\n+")


def sentence_around(text, start, end, limit=180):
    """The sentence holding text[start:end], as written, for the study card cue."""
    lo = max(0, start - 600)
    for m in SENTENCE_END.finditer(text, max(0, start - 600), start):
        lo = m.end()
    hi = SENTENCE_END.search(text, end, end + 600)
    hi = hi.start() + (1 if hi and text[hi.start()] in ".!?…" else 0) if hi else min(len(text), end + 600)
    sentence = " ".join(text[lo:hi].split())
    if len(sentence) <= limit:
        return sentence
    # Too long: keep a window around the word, cut at spaces.
    word_at = len(" ".join(text[lo:start].split())) + (1 if text[lo:start].strip() and text[start - 1].isspace() else 0)
    a = max(0, word_at - limit // 2)
    b = min(len(sentence), a + limit)
    a = max(0, b - limit)
    if a > 0:
        a = sentence.find(" ", a) + 1 or a
    if b < len(sentence):
        b = sentence.rfind(" ", a, b) if sentence.rfind(" ", a, b) > word_at else b
    return ("…" if a > 0 else "") + sentence[a:b].strip() + ("…" if b < len(sentence) else "")


def koreader_md5(data):
    digest = hashlib.md5()
    for offset in [0] + [1024 << (2 * i) for i in range(11)]:
        part = data[offset:offset + 1024]
        if not part:
            break
        digest.update(part)
    return digest.hexdigest()


def compact(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def plan_book(path, chunk_words=400, max_entries_per_passage=None):
    if not 100 <= chunk_words <= 800:
        raise ValueError("Passages must contain 100–800 words.")
    if max_entries_per_passage is not None and (type(max_entries_per_passage) is not int
                                               or not 1 <= max_entries_per_passage <= 80):
        raise ValueError("Word allowance must be an integer from 1 to 80.")
    path = Path(path)
    if path.stat().st_size > 30 * 1024 * 1024:
        raise ValueError("Book must be smaller than 30 MB.")
    data = path.read_bytes()
    book = import_book(path.name, data)
    text = "\n\n".join(p for c in book["chapters"] for p in c["paragraphs"])
    matches = list(TOKEN.finditer(text))
    words = [m.group().lower() for m in matches]
    if not words:
        raise ValueError("No English words were found in this book.")
    chunks = []
    for start in range(0, len(words), chunk_words):
        stop = min(start + chunk_words, len(words))
        lo, hi = max(0, start - 30), min(len(words), stop + 30)
        candidates, sentences = [], {}
        for i in range(start, stop):
            m = matches[i]
            # A fragment of an apostrophe/hyphenated word must not be replaced.
            left = text[m.start() - 1:m.start()] if m.start() else ""
            right = text[m.end():m.end() + 1]
            if words[i] in STOP or len(words[i]) < 3 or left in ("'", "’", "-") or right in ("'", "’", "-"):
                continue
            candidates.append({"index": i, "english": m.group()})
            sentences[str(i)] = sentence_around(text, m.start(), m.end())
        allowance = min(len(candidates), math.ceil((stop - start) * .20))
        if max_entries_per_passage is not None:
            allowance = min(allowance, max_entries_per_passage)
        chunks.append({"number": len(chunks), "start": start, "stop": stop,
                       "passage": text[matches[lo].start():matches[hi - 1].end()],
                       "candidates": candidates, "sentences": sentences,
                       "max_entries": allowance})
    return {"book": {"title": book["title"], "author": book["author"],
                     "koreader_md5": koreader_md5(data), "sha256": hashlib.sha256(data).hexdigest(),
                     "word_count": len(words)}, "words": words, "chunks": chunks,
            "chapters": chapter_ranges(path, book)}


def clean_string(value, maximum, empty=False):
    if not isinstance(value, str) or len(value) > maximum or (not value.strip() and not empty):
        raise ValueError("Translation contains a missing or overlong field.")
    if any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise ValueError("Translation contains control characters.")
    return value.strip()


def validate_result(result, chunk, words, languages=("fr", "zh")):
    """Derive location/context ourselves; never trust model-provided coordinates."""
    if not isinstance(result, dict) or set(result) != {"entries"} or not isinstance(result["entries"], list):
        raise ValueError("Translation response has an invalid shape.")
    if len(result["entries"]) > chunk["max_entries"]:
        raise ValueError("Translation response exceeded this passage's word allowance.")
    allowed = {c["index"]: c["english"] for c in chunk["candidates"]}
    entries, seen = [], set()
    languages = normalize_languages(languages)
    required = {"index", "english", "gloss"}
    if "fr" in languages: required.update(("fr", "fr_note"))
    if "es" in languages: required.update(("es", "es_note"))
    if "zh" in languages: required.update(("zh", "pinyin", "zh_note"))
    for raw in result["entries"]:
        if not isinstance(raw, dict) or set(raw) != required:
            raise ValueError("Translation entry has an invalid shape.")
        index = raw["index"]
        if type(index) is not int or index not in allowed or index in seen:
            raise ValueError("Translation points to an invalid or repeated source word.")
        if raw["english"] != allowed[index]:
            raise ValueError("Translation changed its source word.")
        seen.add(index)
        gloss = clean_string(raw["gloss"], 160)
        translated = {}
        if "fr" in languages:
            translated["fr"] = {"text": clean_string(raw["fr"], 60), "note": clean_string(raw["fr_note"], 200, True)}
        if "es" in languages:
            translated["es"] = {"text": clean_string(raw["es"], 60), "note": clean_string(raw["es_note"], 200, True)}
        if "zh" in languages:
            zh, pinyin = clean_string(raw["zh"], 24), clean_string(raw["pinyin"], 100)
            if not re.search(r"[\u3400-\u9fff]", zh) or not re.search(r"[a-zA-Zāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜü]", pinyin):
                raise ValueError("Mandarin entry must contain Chinese characters and pinyin.")
            translated["zh"] = {"text": zh, "pinyin": pinyin, "note": clean_string(raw["zh_note"], 200, True)}
        before = " ".join(words[max(0, index - CONTEXT_WORDS):index])
        after = " ".join(words[index + 1:index + 1 + CONTEXT_WORDS])
        key = "|".join((words[index], before, after))
        entry = {"id": hashlib.sha256(key.encode()).hexdigest()[:24],
                 "word": words[index], "before": before, "after": after,
                 "source_index": index, "gloss": gloss, **translated}
        sentence = chunk.get("sentences", {}).get(str(index))
        # Same bound the Kindle checks (bytes), and no control characters.
        if sentence and len(sentence.encode()) <= 400 and not any(ord(c) < 32 or ord(c) == 127 for c in sentence):
            entry["sentence"] = sentence  # display only; matching uses before/after
        entries.append(entry)
    return entries


def normalize_languages(languages):
    languages = tuple(sorted(set(languages)))
    if not languages or any(x not in ("fr", "zh", "es") for x in languages):
        raise ValueError("Choose French, Mandarin, Spanish, or a combination.")
    return languages


def validate_partial_result(result, chunk, words, languages=("fr", "zh")):
    """Keep individually valid occurrences; a bad word must stay in English.

    Structural failures and wholly invalid nonempty responses still stop the
    request. No coordinates or source spellings are repaired or guessed.
    """
    if (not isinstance(result, dict) or set(result) != {"entries"}
            or not isinstance(result["entries"], list)):
        return validate_result(result, chunk, words, languages), []
    # One word too many is no reason to lose the passage: the first
    # max_entries valid words are kept, the rest stay in English.
    entries, rejected, seen = [], [], set()
    for raw in result["entries"]:
        try:
            if len(entries) >= chunk["max_entries"]:
                raise ValueError("Translation response exceeded this passage's word allowance.")
            entry = validate_result({"entries": [raw]}, chunk, words, languages)[0]
            if entry["source_index"] in seen:
                raise ValueError("Translation repeats a source word.")
            seen.add(entry["source_index"])
            entries.append(entry)
        except (ValueError, TypeError, KeyError) as exc:
            rejected.append(str(exc))
    if rejected and not entries:
        raise ValueError("No valid word occurrences in this translation response.")
    return entries, rejected


def make_pack(plan, results, provider, model, languages=("fr", "zh")):
    languages = normalize_languages(languages)
    by_context, conflicts = {}, set()
    for entries in results.values():
        for entry in entries:
            key = entry["id"]
            previous = by_context.get(key)
            if previous and any(previous.get(k) != entry.get(k) for k in ("gloss", "fr", "zh", "es")):
                conflicts.add(key)
            by_context[key] = entry
    entries = [entry for key, entry in by_context.items() if key not in conflicts]
    for entry in entries:
        chapter = chapter_at(plan.get('chapters', []), entry['source_index'])
        if chapter:
            entry['chapter_index'] = chapter['index']
    if len(entries) > MAX_ENTRIES:
        raise ValueError("This book exceeds the native cache's 60,000-entry limit.")
    pack = {"format": FORMAT, "version": VERSION if languages == ("fr", "zh") else 2, "book": plan["book"],
            "provider": provider, "model": model, "context_words": CONTEXT_WORDS,
            "languages": list(languages), "chapters": plan.get('chapters', []),
            "prepared_passages": sorted(int(k) for k in results),
            "prepared_sections": len(results), "total_sections": len(plan["chunks"]),
            "complete": len(results) == len(plan["chunks"]), "conflicting_contexts_skipped": len(conflicts),
            "entries": entries}
    if len(compact(pack).encode()) > MAX_PACK_BYTES:
        raise ValueError("This book exceeds the native cache's 32 MB limit.")
    return pack


def estimate(plan, model, passage_numbers=None, languages=("fr", "zh")):
    """Explicit scenario range, not a measured token count or spending guarantee."""
    ir, outr = PRICES[model]
    # Includes instruction/schema overhead and indexed candidates. Output dominates:
    # a bilingual entry contains French, Hanzi, pinyin, gloss, notes and JSON keys.
    chunks = plan["chunks"] if passage_numbers is None else [
        c for c in plan["chunks"] if c["number"] in passage_numbers]
    # Display sentences stay local; count only what is sent.
    input_tokens = sum(math.ceil(len(compact({k: v for k, v in c.items() if k != "sentences"}).encode()) / 3) + 650
                       for c in chunks)
    entries = sum(c["max_entries"] for c in chunks)
    languages = normalize_languages(languages)
    factor = 1 if languages == ("fr", "zh") else .35 + sum(.40 if x=="zh" else .25 for x in languages)
    low_output, high_output = math.ceil(entries * 70 * factor), math.ceil(entries * 140 * factor) + len(chunks) * 1024
    return {"model": model, "price_checked": PRICE_DATE,
            "passages": len(chunks), "maximum_prepared_occurrences": entries,
            "estimated_input_tokens": input_tokens,
            "assumed_output_tokens": [low_output, high_output],
            "estimated_usd": [round((input_tokens * ir + low_output * outr) / 1e6, 4),
                              round((input_tokens * ir + high_output * outr) / 1e6, 4)],
            "includes": ", ".join(languages) + "; selected passage word allowances; Mandarin includes pinyin",
            "excludes": "Tax, retries, extra quality review, changed provider pricing; not a quote"}
