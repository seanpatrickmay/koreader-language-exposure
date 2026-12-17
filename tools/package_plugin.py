#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Build and verify the standalone public languageexposure.koplugin release bundle.

Produces:
  dist/languageexposure.koplugin/                     clean KOReader plugin folder
  dist/languageexposure.koplugin-v<version>.zip       ready-to-unzip GitHub release archive
  dist/languageexposure.koplugin-v<version>.zip.sha256

Usage:
  python3 tools/package_plugin.py [--out dist] [--verify]
"""
from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PLUGIN_SRC = ROOT / "languageexposure.koplugin"
LICENSE_FILE = ROOT / "LICENSE"

# Explicit allowlist of the Lua modules that make up the release bundle.
STANDALONE_LUA_FILES: tuple[str, ...] = (
    "_meta.lua",
    "adapt_log.lua",
    "anki_study.lua",
    "autopilot.lua",
    "book_identity.lua",
    "break_log.lua",
    "chapter_study.lua",
    "companion_client.lua",
    "experiments.lua",
    "exposure_core.lua",
    "extras.lua",
    "knowledge.lua",
    "knowledge_base.lua",
    "knowledge_journal.lua",
    "knowledge_sync.lua",
    "language_toggles.lua",
    "languages.lua",
    "main.lua",
    "offline_book.lua",
    "offline_schedule.lua",
    "offline_study.lua",
    "paths.lua",
    "pronounce.lua",
    "pronounce_rules.lua",
    "reading_type.lua",
    "recall.lua",
    "recognition.lua",
    "relay_call.lua",
    "restore.lua",
    "safe_file.lua",
    "safe_https.lua",
    "sentence_layout.lua",
    "sentences.lua",
    "shelf.lua",
    "simple_lexicon.lua",
    "simple_lexicon_data.lua",
    "source_book.lua",
    "study_core.lua",
    "study_plan.lua",
    "study_stats.lua",
    "study_view.lua",
    "sync_progress.lua",
    "translation_dict.lua",
    "unit_break.lua",
    "unit_play.lua",
    "unit_screens.lua",
    "unit_steps.lua",
    "unit_text.lua",
    "units_store.lua",
    "units_view.lua",
    "watermark.lua",
    "word_place.lua",
    "word_style.lua",
)

# Optional repo-only modules that core files load behind pcall() when present.
OPTIONAL_PCALL_MODULES: frozenset[str] = frozenset({
    "amazon_block",
    "book_review",
    "book_stats",
    "checkin",
    "engine_config",
    "engine_words",
    "personal_compat",
    "reader_menu",
    "review_view",
    "sleep_art_list",
    "update_install",
})

# Regex rules for the zero-leak audit of the built bundle.
LEAK_RULES: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("personal_path", re.compile(r"/Users/|/home/", re.I)),
    ("private_host", re.compile(r"workers\.dev|ts\.net|tailscale|r2\.dev|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.|192\.168\.", re.I)),
    ("secret", re.compile(r"sk-[A-Za-z0-9]{16,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|Bearer\s+[A-Za-z0-9._-]{20,}")),
    ("email", re.compile(r"[\w.+-]+@(?!example\.(?:com|org)\b)[A-Za-z0-9-]+\.[A-Za-z]{2,}")),
)

# (file, rule, token) triples for legitimate matches; none needed today.
ALLOWED_MATCHES: tuple[tuple[str, str, str], ...] = ()

PLUGIN_QUICKSTART = """\
Language Exposure for KOReader (v{version})
==========================================

Weave foreign-language words, phrases, and sentences into any reflowable book
you read in KOReader (Kindle, Kobo, PocketBook, Android, macOS, Linux),
adapting offline to what you know.

Install (2 minutes)
-------------------
1. Copy the entire `languageexposure.koplugin` folder into your KOReader
   `plugins/` directory:
   - Kindle:  /mnt/us/koreader/plugins/languageexposure.koplugin
   - Kobo:    .adds/koreader/plugins/languageexposure.koplugin
   - Android: /sdcard/koreader/plugins/languageexposure.koplugin
   - macOS:   ~/Library/Application Support/koreader/plugins/languageexposure.koplugin
   - Linux:   ~/.config/koreader/plugins/languageexposure.koplugin
2. Restart KOReader and open any EPUB or reflowable book (in Page view mode).
3. Open the top menu -> Tools (wrench icon) -> Language exposure.
4. Pick one or more languages (French, Mandarin, German, Spanish) and adjust
   Words per page (Auto or 0-30).

How vocabulary works (100% offline by default)
----------------------------------------------
- Starter bank: works immediately on any English book with zero setup.
- Book packs: place context-aware book packs (`<book_md5>-<lang>.json`) in
  `koreader/settings/languageexposure/packs/` or inside this plugin's `packs/`
  folder.
- Optional sync: only runs if you create
  `koreader/settings/languageexposure-relay.json` with `{{"url":"https://...","token":"..."}}`.
  Without that file, this plugin makes zero network requests.

License: GNU Affero General Public License v3.0 or later (see LICENSE).
"""


def read_version(meta_path: Path = PLUGIN_SRC / "_meta.lua") -> str:
    text = meta_path.read_text(encoding="utf-8")
    m = re.search(r'version\s*=\s*["\']([0-9]+\.[0-9]+\.[0-9]+(?:[-+.\w]*)?)["\']', text)
    if not m:
        raise ValueError(f"Could not find version in {meta_path}")
    return m.group(1)


def build_bundle(out_dir: Path, plugin_src: Path = PLUGIN_SRC, license_file: Path = LICENSE_FILE) -> tuple[Path, Path, str]:
    version = read_version(plugin_src / "_meta.lua")
    out_dir.mkdir(parents=True, exist_ok=True)
    stage_dir = out_dir / "languageexposure.koplugin"
    if stage_dir.exists():
        shutil.rmtree(stage_dir)
    stage_dir.mkdir(parents=True)

    missing = [name for name in STANDALONE_LUA_FILES if not (plugin_src / name).is_file()]
    if missing:
        raise FileNotFoundError(f"Missing standalone plugin files: {', '.join(missing)}")
    if not license_file.is_file():
        raise FileNotFoundError(f"Missing root LICENSE file: {license_file}")

    for name in STANDALONE_LUA_FILES:
        shutil.copy2(plugin_src / name, stage_dir / name)

    (stage_dir / "packs").mkdir()
    (stage_dir / "packs" / ".keep").write_text("\n", encoding="utf-8")
    shutil.copy2(license_file, stage_dir / "LICENSE")
    (stage_dir / "README.txt").write_text(PLUGIN_QUICKSTART.format(version=version), encoding="utf-8")

    zip_path = out_dir / f"languageexposure.koplugin-v{version}.zip"
    if zip_path.exists():
        zip_path.unlink()

    # Deterministic zip entries (sorted paths, fixed timestamp).
    fixed_time = (2026, 1, 1, 0, 0, 0)
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for file_path in sorted(p for p in stage_dir.rglob("*") if p.is_file()):
            rel = file_path.relative_to(out_dir).as_posix()
            info = zipfile.ZipInfo(rel, date_time=fixed_time)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            zf.writestr(info, file_path.read_bytes())

    digest = hashlib.sha256(zip_path.read_bytes()).hexdigest()
    sha_path = out_dir / f"{zip_path.name}.sha256"
    sha_path.write_text(f"{digest}  {zip_path.name}\n", encoding="utf-8")
    return stage_dir, zip_path, digest


def scan_leaks(stage_dir: Path) -> list[str]:
    findings: list[str] = []
    for path in sorted(p for p in stage_dir.rglob("*") if p.is_file()):
        if path.name == "LICENSE":
            continue
        rel = path.relative_to(stage_dir).as_posix()
        text = path.read_text(encoding="utf-8", errors="replace")
        for lineno, line in enumerate(text.splitlines(), 1):
            for rule_name, rx in LEAK_RULES:
                if not rx.search(line):
                    continue
                if any(f == rel and r == rule_name and tok in line for f, r, tok in ALLOWED_MATCHES):
                    continue
                findings.append(f"{rel}:{lineno} [{rule_name}] {line.strip()[:120]}")
    return findings


# Bare-name modules that KOReader or LuaJIT provide at runtime.
HOST_MODULES: frozenset[str] = frozenset({
    "bit", "datastorage", "device", "docsettings", "ffi", "gettext", "jit", "json", "lfs",
    "logger", "ltn12", "luasettings", "readhistory", "socket", "socketutil", "ssl", "ssl.https", "util",
})


def check_internal_requires(stage_dir: Path, plugin_src: Path = PLUGIN_SRC) -> list[str]:
    """Flag a bare require() that neither the bundle, KOReader, nor an optional pcall() covers."""
    packaged_modules = {p.stem for p in stage_dir.glob("*.lua")}
    errors: list[str] = []
    req_rx = re.compile(r"require\s*\(?\s*['\"]([A-Za-z0-9_./-]+)['\"]")
    for path in sorted(stage_dir.glob("*.lua")):
        text = path.read_text(encoding="utf-8")
        for lineno, line in enumerate(text.splitlines(), 1):
            for m in req_rx.finditer(line):
                mod = m.group(1)
                if "/" in mod or mod in packaged_modules or mod in HOST_MODULES or mod in OPTIONAL_PCALL_MODULES:
                    continue
                errors.append(f"{path.name}:{lineno} requires missing module '{mod}'")
    return errors


def check_luajit_syntax(stage_dir: Path) -> list[str]:
    luajit = shutil.which("luajit")
    if not luajit:
        return []
    errors: list[str] = []
    for path in sorted(stage_dir.glob("*.lua")):
        proc = subprocess.run(
            [luajit, "-bl", str(path), os.devnull],
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            errors.append(f"{path.name}: {proc.stderr.strip()}")
    return errors


def check_zip_layout(zip_path: Path) -> list[str]:
    errors: list[str] = []
    with zipfile.ZipFile(zip_path, "r") as zf:
        names = zf.namelist()
    if not names:
        return ["Archive is empty"]
    for n in names:
        if not n.startswith("languageexposure.koplugin/"):
            errors.append(f"Unexpected root entry: {n}")
        if ".DS_Store" in n or "__pycache__" in n:
            errors.append(f"Junk file in archive: {n}")
    for req in (
        "languageexposure.koplugin/_meta.lua",
        "languageexposure.koplugin/main.lua",
        "languageexposure.koplugin/LICENSE",
        "languageexposure.koplugin/README.txt",
        "languageexposure.koplugin/packs/.keep",
    ):
        if req not in names:
            errors.append(f"Missing required archive entry: {req}")
    return errors


def verify_bundle(stage_dir: Path, zip_path: Path, plugin_src: Path = PLUGIN_SRC) -> list[str]:
    problems: list[str] = []
    problems.extend(f"LEAK: {x}" for x in scan_leaks(stage_dir))
    problems.extend(f"DEP: {x}" for x in check_internal_requires(stage_dir, plugin_src))
    problems.extend(f"SYNTAX: {x}" for x in check_luajit_syntax(stage_dir))
    problems.extend(f"ZIP: {x}" for x in check_zip_layout(zip_path))
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Package standalone languageexposure.koplugin for public KOReader release.")
    parser.add_argument("--out", type=Path, default=ROOT / "dist", help="Output directory (default: dist/)")
    parser.add_argument("--verify", action="store_true", help="Run leak, dependency, LuaJIT syntax, and zip layout checks.")
    args = parser.parse_args(argv)

    stage_dir, zip_path, digest = build_bundle(args.out)
    lua_count = len(list(stage_dir.glob("*.lua")))
    print(f"Built {stage_dir} ({lua_count} Lua modules)")
    print(f"Archive: {zip_path} ({zip_path.stat().st_size:,} bytes)")
    print(f"SHA-256: {digest}")

    if args.verify:
        problems = verify_bundle(stage_dir, zip_path)
        if problems:
            print("VERIFICATION FAILED:", file=sys.stderr)
            for p in problems:
                print("  -", p, file=sys.stderr)
            return 1
        print("VERIFIED: no private paths/hosts/secrets/emails, clean dependencies, LuaJIT syntax OK, zip layout OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
