# SPDX-License-Identifier: AGPL-3.0-or-later
"""Tests for tools/package_plugin.py (standalone release build + zero-leak verification)."""
from __future__ import annotations

import zipfile
from pathlib import Path

import package_plugin as pp


def test_build_and_verify_clean_standalone_bundle(tmp_path: Path) -> None:
    stage_dir, zip_path, digest = pp.build_bundle(tmp_path)
    assert stage_dir.is_dir()
    assert zip_path.is_file()
    assert len(digest) == 64

    sha_file = tmp_path / f"{zip_path.name}.sha256"
    assert sha_file.is_file()
    assert sha_file.read_text(encoding="utf-8").startswith(digest + "  ")

    # Excluded personal / shell / updater / amazon_block / engine files must never enter the release bundle.
    for forbidden in (
        "personal_compat.lua",
        "shell.lua",
        "reader_menu.lua",
        "update_install.lua",
        "checkin.lua",
        "amazon_block.lua",
        "book_review.lua",
        "engine_document.lua",
    ):
        assert not (stage_dir / forbidden).exists(), f"{forbidden} must not be in standalone bundle"
    assert not (stage_dir / "fonts").exists(), "shell fonts must not be bundled in standalone release"

    # Full verification (leaks, deps, LuaJIT syntax, zip layout) must pass cleanly.
    problems = pp.verify_bundle(stage_dir, zip_path)
    assert problems == [], f"Unexpected verification failures: {problems}"

    # Zip must be reproducible across builds.
    _, zip_path_2, digest_2 = pp.build_bundle(tmp_path)
    assert digest == digest_2, "Standalone release zip should be deterministic"
    with zipfile.ZipFile(zip_path_2) as zf:
        assert len([n for n in zf.namelist() if n.endswith(".lua")]) == len(pp.STANDALONE_LUA_FILES)


def test_leak_scanner_catches_private_data_and_secrets(tmp_path: Path) -> None:
    stage_dir, _, _ = pp.build_bundle(tmp_path)

    samples = [
        ("bad_path.lua", 'local p = "/Users/alice/Books"\n', "personal_path"),
        ("bad_url.lua", 'local u = "https://my-relay.someone.workers.dev"\n', "private_host"),
        ("bad_secret.lua", 'local k = "sk-proj1234567890abcdef1234567890"\n', "secret"),
        ("bad_email.lua", '-- contact alice@mail.test.io\n', "email"),
    ]
    for fname, body, expected_rule in samples:
        target = stage_dir / fname
        target.write_text(body, encoding="utf-8")
        try:
            hits = pp.scan_leaks(stage_dir)
            assert any(fname in h and f"[{expected_rule}]" in h for h in hits), (
                f"Expected {expected_rule} hit for {fname}, got {hits}"
            )
        finally:
            target.unlink()


def test_dependency_check_catches_unlisted_excluded_require(tmp_path: Path) -> None:
    stage_dir, _, _ = pp.build_bundle(tmp_path)
    probe = stage_dir / "probe_bad_dep.lua"
    probe.write_text('local S = require("shell")\n', encoding="utf-8")
    try:
        errs = pp.check_internal_requires(stage_dir)
        assert any("shell" in e for e in errs), f"Expected shell dep failure, got {errs}"
    finally:
        probe.unlink()
