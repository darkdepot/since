#!/usr/bin/env python3
"""Check that no legacy product names exist in repository paths or file contents.

Forbidden terms are assembled from parts so this script itself stays clean.
Allowed exceptions:
- Ordinary English words: meeting(s), and plain lowercase meet / meets
  in prose (not quoted or attached to identifier/path punctuation).
- The third-party product name `Google Meet` (and `meet.google.com`).
- Three third-party domains in `free-email-domains.txt`.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import subprocess
import sys

OLD_ENGINE = "whi" + "spr"
OLD_STORE = "local" + "calls"
OLD_APP = "me" + "et"

ALLOWED_EMAIL_DOMAINS_FILE = "App/SinceKit/Sources/SinceKit/Resources/EmailData/free-email-domains.txt"
ALLOWED_EMAIL_DOMAINS = frozenset({
    OLD_APP + "alk.my.id",
    OLD_APP + "nova.my.id",
    "scoobydoo" + OLD_APP + "syou.com",
})

ENGINE_RE = re.compile(re.escape(OLD_ENGINE), re.IGNORECASE)
STORE_RE = re.compile(re.escape(OLD_STORE), re.IGNORECASE)
APP_RE = re.compile(re.escape(OLD_APP), re.IGNORECASE)

GOOGLE_APP_RE = re.compile(
    r"(?:google[\s._-]?" + re.escape(OLD_APP) + r"\b|\b" + re.escape(OLD_APP) + r"\.google\.com\b)",
    re.IGNORECASE,
)
MEETING_WORD_RE = re.compile(re.escape(OLD_APP) + r"ings?", re.IGNORECASE)


def _mask_allowed_app_uses(text: str) -> str:
    """Replace allowed non-product uses with equal-length spaces so positions stay intact."""
    def _blank(match: re.Match[str]) -> str:
        return " " * len(match.group(0))

    masked = GOOGLE_APP_RE.sub(_blank, text)
    masked = MEETING_WORD_RE.sub(_blank, masked)
    return masked


def _is_plain_english_verb(text: str, start: int, end: int) -> bool:
    """Return True only when the match is a plain lowercase English verb in prose."""
    token = text[start:end]
    if token != OLD_APP:
        return False

    after = end
    if after < len(text) and text[after] == "s":
        after += 1

    # Character before must be start-of-line, whitespace, or opening parenthesis (never quotes/path/identifier chars).
    if start > 0 and text[start - 1] not in (" ", "\t", "("):
        return False

    if after == len(text):
        return True

    ch = text[after]
    if ch in (" ", "\t", ",", ";", ")", "?", "!"):
        return True
    if ch == ".":
        # Allow end-of-sentence period, but reject dot-chained identifiers like `.sqlite` or `.dev`.
        return after + 1 == len(text) or text[after + 1] in (" ", "\t", ")", '"', "'")
    return False


def check_path(rel_path: str) -> list[str]:
    violations: list[str] = []
    if ENGINE_RE.search(rel_path):
        violations.append(f"{rel_path}: forbidden legacy engine name in path")
    if STORE_RE.search(rel_path):
        violations.append(f"{rel_path}: forbidden legacy storage name in path")

    masked = _mask_allowed_app_uses(rel_path)
    if APP_RE.search(masked):
        violations.append(f"{rel_path}: forbidden legacy app name in path")
    return violations


def check_line(rel_path: str, line_no: int, line: str) -> list[str]:
    violations: list[str] = []
    if ENGINE_RE.search(line):
        violations.append(f"{rel_path}:{line_no}: forbidden legacy engine name: {line.strip()[:120]}")
    if STORE_RE.search(line):
        violations.append(f"{rel_path}:{line_no}: forbidden legacy storage name: {line.strip()[:120]}")

    if rel_path == ALLOWED_EMAIL_DOMAINS_FILE and line.strip().lower() in ALLOWED_EMAIL_DOMAINS:
        return violations

    masked = _mask_allowed_app_uses(line)
    for match in APP_RE.finditer(masked):
        if _is_plain_english_verb(masked, match.start(), match.end()):
            continue
        violations.append(f"{rel_path}:{line_no}: forbidden legacy app name: {line.strip()[:120]}")
        break
    return violations


def _is_binary(raw: bytes) -> bool:
    return b"\x00" in raw[:8192]


def _iter_repo_files(root: Path, use_git: bool) -> list[str]:
    if use_git and (root / ".git").exists():
        res = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            capture_output=True,
            check=True,
        )
        return sorted(
            entry.decode("utf-8", errors="surrogateescape")
            for entry in res.stdout.split(b"\x00")
            if entry
        )
    files: list[str] = []
    for path in sorted(root.rglob("*")):
        if ".git" in path.parts:
            continue
        if path.is_file():
            files.append(path.relative_to(root).as_posix())
    return files


def scan_repository(root: Path, *, use_git: bool = True) -> list[str]:
    violations: list[str] = []
    for rel_path in _iter_repo_files(root, use_git=use_git):
        violations.extend(check_path(rel_path))
        full = root / rel_path
        if not full.is_file() or full.is_symlink():
            continue
        raw = full.read_bytes()
        if _is_binary(raw):
            continue
        text = raw.decode("utf-8", errors="replace")
        for line_no, line in enumerate(text.splitlines(), start=1):
            violations.extend(check_line(rel_path, line_no, line))
    return violations


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify no legacy product names exist in the repository.")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1], help="Repository root to scan.")
    parser.add_argument("--no-git", action="store_true", help="Walk the filesystem instead of querying git ls-files.")
    args = parser.parse_args(argv)

    violations = scan_repository(args.root.resolve(), use_git=not args.no_git)
    if violations:
        for item in violations:
            sys.stderr.write(item + "\n")
        sys.stderr.write(f"no-old-names: found {len(violations)} violation(s).\n")
        return 1
    print("no-old-names: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
