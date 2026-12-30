#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 RenPlay Contributors
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify AI help guide, embedded script parity, docs links, and privacy hygiene."""

from __future__ import annotations

import ast
from pathlib import Path
import re
import sys
import textwrap

ROOT = Path(__file__).resolve().parents[1]

GUIDE_REL = Path("Resources/Give-to-AI-with-logs.txt")
XTOOL_YML = ROOT / "xtool.yml"
AI_HELP_SWIFT = ROOT / "Sources/RenPlay/AIHelp.swift"
ENGINE_LAUNCHER_SWIFT = ROOT / "Sources/RenPlay/EngineLauncher.swift"

DOC_FILES = [
    Path("README.md"),
    Path("AGENTS.md"),
    Path("CLAUDE.md"),
    Path("BUILDING.md"),
    Path("THIRD-PARTY-NOTICES.md"),
    Path("llms.txt"),
    Path("docs/ARCHITECTURE.md"),
    Path("docs/INPUT_AND_OVERLAY.md"),
    Path("docs/STORAGE_SAVES_AND_SMB.md"),
]

TEXT_EXTENSIONS = {
    ".swift", ".m", ".mm", ".c", ".h", ".py", ".rpy",
    ".sh", ".yml", ".yaml", ".md", ".txt", ".toml", ".plist",
}

SKIP_DIRS = {
    ".git", ".build", ".xtool-tmp", "xtool", "BundleResources",
    "LICENSES", "dist", "repack",
}

# Build sensitive patterns via concatenation so this script holds no bare literals.
LEAK_PATTERNS = [
    ("local mount prefix", re.compile(r"/mn" + r"t/")),
    ("developer home path", re.compile(r"/ho" + r"me/sin" + r"gh")),
    ("personal username", re.compile(r"\bsin" + r"gh\b", re.IGNORECASE)),
    ("local disk label", re.compile(r"\bac" + r"er\b", re.IGNORECASE)),
    ("local token file", re.compile(r"pa" + r"t\.txt")),
    ("internal tool handle", re.compile(r"anti" + r"gravity", re.IGNORECASE)),
    ("internal thread prefix", re.compile(r"\b(cmsg|chan)_[A-Za-z0-9]+")),
    ("third-party app reference (s)", re.compile(r"\bsp" + r"ark\b", re.IGNORECASE)),
    ("third-party app reference (m)", re.compile(r"\bmad" + r"eira\b", re.IGNORECASE)),
    ("meta phrase", re.compile(r"\bhuman\s+de" + r"vs\b", re.IGNORECASE)),
]

failures = 0


def check(condition: bool, message: str) -> None:
    global failures
    print(("PASS: " if condition else "FAIL: ") + message)
    if not condition:
        failures += 1


def collect_code_corpus() -> str:
    parts: list[str] = []
    for folder in ("Sources", "scripts"):
        base = ROOT / folder
        if not base.exists():
            continue
        for path in base.rglob("*"):
            if not path.is_file():
                continue
            if "CSMB2/upstream" in path.as_posix():
                continue
            if path.suffix in {".swift", ".m", ".mm", ".c", ".h", ".py", ".rpy", ".sh"}:
                parts.append(path.read_text(encoding="utf-8", errors="replace"))
    return "\n".join(parts)


def check_ai_guide(code_corpus: str) -> None:
    guide_path = ROOT / GUIDE_REL
    check(guide_path.is_file(), f"{GUIDE_REL} exists")
    if not guide_path.is_file():
        return

    raw_bytes = guide_path.read_bytes()
    text = raw_bytes.decode("utf-8", errors="strict")
    check(len(raw_bytes) <= 32768, f"{GUIDE_REL} size {len(raw_bytes)} <= 32768 bytes")
    check(text.isascii(), f"{GUIDE_REL} is plain ASCII")

    long_lines = [idx + 1 for idx, line in enumerate(text.splitlines()) if len(line) > 76]
    check(not long_lines, f"{GUIDE_REL} lines <= 76 chars (violations: {long_lines[:5]})")

    xtool_text = XTOOL_YML.read_text(encoding="utf-8")
    check("Resources/Give-to-AI-with-logs.txt" in xtool_text, "xtool.yml lists Give-to-AI-with-logs.txt")

    ai_help_text = AI_HELP_SWIFT.read_text(encoding="utf-8")
    check('fileName = "Give-to-AI-with-logs.txt"' in ai_help_text, "AIHelp.swift references Give-to-AI-with-logs.txt")

    guide_vars = sorted(set(re.findall(r"\bRENPY_[A-Z0-9_]+\b", text)))
    missing_guide = [v for v in guide_vars if v not in code_corpus]
    check(bool(guide_vars) and not missing_guide, f"all {len(guide_vars)} RENPY_* vars in AI guide exist in code (missing: {missing_guide})")


def check_script_parity() -> None:
    launcher_text = ENGINE_LAUNCHER_SWIFT.read_text(encoding="utf-8")
    xtool_text = XTOOL_YML.read_text(encoding="utf-8")

    file_main = (ROOT / "scripts/engine_main.py").read_text(encoding="utf-8")
    ast.parse(file_main)
    check("scripts/engine_main.py" in xtool_text, "xtool.yml bundles scripts/engine_main.py")
    check('"engine_main"' in launcher_text, "EngineLauncher loads bundled engine_main.py")
    check("private static let engineMainScript =" not in launcher_text, "EngineLauncher has no duplicated engineMainScript literal")

    file_ov = (ROOT / "scripts/99renplay_overrides.rpy").read_text(encoding="utf-8")
    ov_early, ov_py = re.split(r"init 999 python(?:\s+hide)?:\n", file_ov, maxsplit=1)
    ast.parse(textwrap.dedent(ov_early.split("init -1400 python hide:\n", 1)[1]))
    ast.parse(textwrap.dedent(ov_py))
    check("scripts/99renplay_overrides.rpy" in xtool_text, "xtool.yml bundles scripts/99renplay_overrides.rpy")
    check('"99renplay_overrides"' in launcher_text, "EngineLauncher loads bundled 99renplay_overrides.rpy")
    check("private static let runtimeOverridesScript =" not in launcher_text, "EngineLauncher has no duplicated runtimeOverridesScript literal")


def check_docs_links_and_vars(code_corpus: str) -> None:
    link_re = re.compile(r"\[[^\]]+\]\(([^)#?\s]+)(?:#[^)]*)?\)")
    for rel in DOC_FILES:
        path = ROOT / rel
        check(path.is_file(), f"doc exists: {rel}")
        if not path.is_file():
            continue
        text = path.read_text(encoding="utf-8")

        for match in link_re.finditer(text):
            target = match.group(1)
            if target.startswith(("http://", "https://", "mailto:", "file://")):
                continue
            resolved = (path.parent / target).resolve()
            check(resolved.exists(), f"{rel} link resolves: {target}")

        if rel.parts[0] == "docs":
            doc_vars = sorted(set(re.findall(r"\bRENPY_[A-Z0-9_]+\b", text)))
            missing = [v for v in doc_vars if v not in code_corpus]
            check(not missing, f"{rel} RENPY_* vars exist in code (missing: {missing})")


def check_keymap_specifiers() -> None:
    ov_path = ROOT / "scripts/99renplay_overrides.rpy"
    text = ov_path.read_text(encoding="utf-8")

    queued = set(re.findall(r'renpy\.queue_event\(\s*"([^"]+)"\s*\)', text))
    builtin_events = {
        "game_menu",
        "rollback",
        "toggle_skip",
        "toggle_afm",
        "hide_windows",
        "screenshot",
    }
    registered_custom = set(re.findall(r'config\.keymap\.setdefault\(\s*"([^"]+)"\s*,\s*\[\s*\]\s*\)', text))
    # Also detect `for _ev_key in (...): config.keymap.setdefault(_ev_key, [])`.
    ov_py = textwrap.dedent(re.split(r"init 999 python(?:\s+hide)?:\n", text, maxsplit=1)[1])
    for node in ast.walk(ast.parse(ov_py)):
        if isinstance(node, ast.For) and isinstance(node.iter, (ast.Tuple, ast.List)):
            body_src = "\n".join(ast.unparse(s) for s in node.body)
            if "config.keymap.setdefault(" in body_src:
                for elt in node.iter.elts:
                    if isinstance(elt, ast.Constant) and isinstance(elt.value, str):
                        registered_custom.add(elt.value)

    # Every Keymap(...) kwarg in 99renplay_overrides must be in config.keymap or built-in.
    keymap_match = re.search(r"renpy\.Keymap\((.*?)\)", text, re.S)
    keymap_keys: set[str] = set()
    if keymap_match:
        keymap_keys = set(re.findall(r"^\s*([a-zA-Z_][a-zA-Z0-9_]*)\s*=", keymap_match.group(1), re.M))
        keymap_keys -= {"replaces", "activate_sound", "capture"}

    all_used = queued | keymap_keys
    unregistered = sorted(k for k in all_used if k not in builtin_events and k not in registered_custom)
    check(not unregistered, f"all Keymap/queue_event specifiers registered in config.keymap (missing: {unregistered})")

    engines_dir = ROOT / "BundleResources/Engines"
    if engines_dir.is_dir():
        import zipfile
        for zip_path in sorted(engines_dir.glob("*.zip")):
            with zipfile.ZipFile(zip_path) as zf:
                km = zf.read("base/renpy/common/00keymap.rpy").decode("utf-8", "replace")
                missing_builtin = sorted(e for e in (queued & builtin_events) if f"{e} =" not in km and f"{e}=" not in km)
                check(not missing_builtin, f"{zip_path.name} defines built-in keymap events (missing: {missing_builtin})")


def check_privacy_and_hygiene() -> None:
    leaks: list[str] = []
    for path in ROOT.rglob("*"):
        if not path.is_file():
            continue
        rel_parts = set(path.relative_to(ROOT).parts)
        if rel_parts & SKIP_DIRS:
            continue
        if "CSMB2/upstream" in path.as_posix():
            continue
        if path.suffix not in TEXT_EXTENSIONS:
            continue
        content = path.read_text(encoding="utf-8", errors="replace")
        for label, pattern in LEAK_PATTERNS:
            if pattern.search(content):
                leaks.append(f"{path.relative_to(ROOT)} ({label})")
    check(not leaks, f"no private paths or disallowed terms in repo files (found: {leaks})")


def main() -> int:
    corpus = collect_code_corpus()
    check_ai_guide(corpus)
    check_script_parity()
    check_keymap_specifiers()
    check_docs_links_and_vars(corpus)
    check_privacy_and_hygiene()
    print("PASS" if failures == 0 else f"FAIL ({failures})")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
