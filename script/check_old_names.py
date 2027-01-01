#!/usr/bin/env python3
"""Check that no legacy product names exist in repository paths or file contents.

Forbidden terms are assembled from parts so this script itself stays clean.
Both text and binary files are scanned (UTF-8/ASCII, UTF-16 LE, and UTF-16 BE).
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

BINARY_ENCODINGS = ("utf-8", "utf-16-le", "utf-16-be")
BINARY_CONTEXT_CHARS = 32


def _compile_byte_patterns(term: str) -> dict[str, re.Pattern[bytes]]:
    return {
        encoding: re.compile(re.escape(term.encode(encoding)), re.IGNORECASE)
        for encoding in BINARY_ENCODINGS
    }


ENGINE_BYTE_RES = _compile_byte_patterns(OLD_ENGINE)
STORE_BYTE_RES = _compile_byte_patterns(OLD_STORE)
APP_BYTE_RES = _compile_byte_patterns(OLD_APP)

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


def _decode_binary_context(raw: bytes, start: int, end: int, encoding: str) -> tuple[str, int, int]:
    """Decode a line-bounded context window aligned to the match's byte offset."""
    unit = 1 if encoding == "utf-8" else 2
    before_chars = min(start // unit, BINARY_CONTEXT_CHARS)
    after_chars = min((len(raw) - end) // unit, BINARY_CONTEXT_CHARS)
    win_start = start - before_chars * unit
    win_end = end + after_chars * unit

    before = raw[win_start:start].decode(encoding, errors="replace")
    matched = raw[start:end].decode(encoding, errors="replace")
    after = raw[end:win_end].decode(encoding, errors="replace")

    if win_start > 0 and before_chars == 0:
        before = "\ufffd"
    if win_end < len(raw) and after_chars == 0:
        after = "\ufffd"

    before = before.rsplit("\n", 1)[-1].rsplit("\r", 1)[-1]
    after = after.split("\n", 1)[0].split("\r", 1)[0]
    context = before + matched + after
    rel_start = len(before)
    return context, rel_start, rel_start + len(matched)


def _format_binary_snippet(context: str) -> str:
    cleaned = "".join(ch if ch.isprintable() else "." for ch in context)
    return cleaned.strip()[:120]


def _is_allowed_binary_app_match(raw: bytes, start: int, end: int, encoding: str) -> tuple[bool, str]:
    context, rel_start, rel_end = _decode_binary_context(raw, start, end, encoding)
    masked = _mask_allowed_app_uses(context)
    if masked[rel_start:rel_end] == " " * (rel_end - rel_start):
        return True, ""
    if _is_plain_english_verb(masked, rel_start, rel_end):
        return True, ""
    return False, _format_binary_snippet(context)


def check_binary_bytes(rel_path: str, raw: bytes) -> list[str]:
    violations: list[str] = []

    for label, patterns in (("engine", ENGINE_BYTE_RES), ("storage", STORE_BYTE_RES)):
        best: tuple[int, int, str] | None = None
        for encoding in BINARY_ENCODINGS:
            match = patterns[encoding].search(raw)
            if match is not None and (best is None or match.start() < best[0]):
                best = (match.start(), match.end(), encoding)
        if best is not None:
            start, end, encoding = best
            context, _, _ = _decode_binary_context(raw, start, end, encoding)
            snippet = _format_binary_snippet(context)
            violations.append(
                f"{rel_path}: byte {start} ({encoding}): forbidden legacy {label} name: {snippet}"
            )

    for match in APP_BYTE_RES["utf-8"].finditer(raw):
        allowed, snippet = _is_allowed_binary_app_match(raw, match.start(), match.end(), "utf-8")
        if not allowed:
            violations.append(
                f"{rel_path}: byte {match.start()} (utf-8): forbidden legacy app name: {snippet}"
            )
            break

    utf16_groups: dict[int, list[tuple[int, int, str]]] = {}
    for encoding, letter_delta in (("utf-16-be", 1), ("utf-16-le", 0)):
        for match in APP_BYTE_RES[encoding].finditer(raw):
            letter_offset = match.start() + letter_delta
            utf16_groups.setdefault(letter_offset, []).append((match.start(), match.end(), encoding))

    for letter_offset in sorted(utf16_groups):
        candidates = sorted(utf16_groups[letter_offset], key=lambda item: item[0])
        first_violation: tuple[int, str, str] | None = None
        allowed = False
        for start, end, encoding in candidates:
            is_ok, snippet = _is_allowed_binary_app_match(raw, start, end, encoding)
            if is_ok:
                allowed = True
                break
            if first_violation is None:
                first_violation = (start, encoding, snippet)
        if not allowed and first_violation is not None:
            start, encoding, snippet = first_violation
            violations.append(
                f"{rel_path}: byte {start} ({encoding}): forbidden legacy app name: {snippet}"
            )
            break

    return violations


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
        if b"\x00" in raw:
            violations.extend(check_binary_bytes(rel_path, raw))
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
