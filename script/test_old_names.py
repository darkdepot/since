"""Unit tests for script/check_old_names.py (`no-old-names` CI check)."""
from __future__ import annotations

from pathlib import Path
import plistlib
import tempfile
import unittest

import check_old_names as checker

OLD_ENGINE = "whi" + "spr"
OLD_STORE = "local" + "calls"
OLD_APP = "me" + "et"
OLD_APP_CAP = "Me" + "et"
OLD_APP_UPPER = "ME" + "ET"


class OldNamesCheckTests(unittest.TestCase):
    def _scan_temp(self, files: dict[str, str | bytes]) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel, content in files.items():
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                if isinstance(content, bytes):
                    path.write_bytes(content)
                else:
                    path.write_text(content, encoding="utf-8")
            return checker.scan_repository(root, use_git=False)

    def test_catches_forbidden_names_in_paths(self):
        bad_paths = [
            f"{OLD_APP_CAP}/Since.xcodeproj/project.pbxproj",
            f"Sources/{OLD_ENGINE.title()}Core/File.swift",
            f"data/{OLD_STORE}.sqlite",
            f"App/{OLD_APP}-mcp/main.swift",
            f"docs/{OLD_APP_CAP}Kit.md",
        ]
        for rel in bad_paths:
            with self.subTest(path=rel):
                violations = self._scan_temp({rel: "clean content\n"})
                self.assertTrue(violations, f"Expected path violation for {rel}")
                self.assertTrue(any("in path" in v for v in violations), violations)

    def test_catches_forbidden_names_in_contents(self):
        bad_lines = [
            f'let bundle = "io.darkdepot.{OLD_APP}"',
            f'let dev = "io.darkdepot.{OLD_APP}.dev"',
            f'let db = "{OLD_APP}.sqlite"',
            f'let engine = "{OLD_STORE}.sqlite"',
            f'let prefix = "{OLD_ENGINE}:"',
            f'let env = ProcessInfo.processInfo.environment["{OLD_APP_UPPER}_QA_DIR"]',
            f'let key = "{OLD_APP}FirstLaunch"',
            f'let state = "pending-{OLD_APP}"',
            f'case app = "{OLD_APP}"',
            f'let scheme = "{OLD_APP}://document/123"',
            f'let reason = "{OLD_ENGINE.title()} call recording"',
            f'let subsystem = "{OLD_APP_CAP}Kit"',
            f'let text = "Open {OLD_APP_CAP} and try again."',
            f'let folder = "Application Support/{OLD_APP_CAP} Dev"',
            f'let domain = "{OLD_APP}alk.my.id"',
        ]
        for line in bad_lines:
            with self.subTest(line=line):
                violations = self._scan_temp({"Sources/Sample.swift": line + "\n"})
                self.assertTrue(violations, f"Expected content violation for: {line}")

    def test_allows_ordinary_english_google_video_and_three_email_domains(self):
        good_files = {
            "Sources/SinceMeetings/MeetingCard.swift": (
                "struct MeetingCard {\n"
                "    let meetingsCount: Int\n"
                "    // Both paths meet in observation and people it meets are listed.\n"
                "    // License: you must meet the following conditions.\n"
                '    let brand = "Google ' + OLD_APP_CAP + '"\n'
                '    let host = "' + OLD_APP + '.google.com"\n'
                "    let icon = \"brand-google" + OLD_APP + "\"\n"
                "}\n"
            ),
            "App/SinceKit/Sources/SinceKit/Resources/Icons.xcassets/brand-google" + OLD_APP + ".imageset/Contents.json": (
                '{"images": [{"filename": "brand-google' + OLD_APP + '.svg"}]}\n'
            ),
            checker.ALLOWED_EMAIL_DOMAINS_FILE: "\n".join(sorted(checker.ALLOWED_EMAIL_DOMAINS)) + "\n",
        }
        violations = self._scan_temp(good_files)
        self.assertEqual(violations, [], "\n".join(violations))

    def test_email_domain_allowlist_applies_only_to_free_email_domains_file(self):
        domain = sorted(checker.ALLOWED_EMAIL_DOMAINS)[0]
        violations = self._scan_temp({"Sources/Other.txt": domain + "\n"})
        self.assertTrue(violations)

    def test_catches_forbidden_names_in_binary_plist(self):
        bad_plists = {
            "bundle_id": {"CFBundleIdentifier": f"io.darkdepot.{OLD_APP}"},
            "bundle_name": {"CFBundleName": OLD_APP_CAP},
            "utf16_display_name": {"CFBundleDisplayName": f"{OLD_APP_CAP} — Notes"},
            "odd_offset_utf16_be": {"CFBundleName": f"★{OLD_APP_CAP}"},
            "legacy_engine": {"Engine": OLD_ENGINE},
            "legacy_store": {"Store": OLD_STORE},
        }
        for case, payload in bad_plists.items():
            with self.subTest(case=case):
                raw = plistlib.dumps(payload, fmt=plistlib.FMT_BINARY)
                violations = self._scan_temp({"Resources/Info.plist": raw})
                self.assertTrue(violations, f"Expected binary plist violation for {case}")

    def test_catches_forbidden_names_in_utf16_and_raw_binary_bytes(self):
        samples = [
            f"io.darkdepot.{OLD_APP}",
            OLD_APP_UPPER,
            f'"{OLD_APP}"',
            OLD_ENGINE.title(),
            OLD_STORE,
        ]
        for encoding in ("utf-16-le", "utf-16-be"):
            for text in samples:
                for offset_prefix in (b"", b"\x01"):
                    with self.subTest(encoding=encoding, text=text, odd=bool(offset_prefix)):
                        raw = offset_prefix + text.encode(encoding)
                        violations = self._scan_temp({"Resources/Data.bin": raw})
                        self.assertTrue(violations, f"Expected {encoding} violation for {text!r}")

        extra_cases = {
            "nul_delimited_lowercase": b"\x00" + OLD_APP.encode("ascii") + b"\x00",
            "nul_after_8k_then_utf16": b"a" * 9000 + OLD_ENGINE.encode("utf-16-le"),
        }
        for case, raw in extra_cases.items():
            with self.subTest(case=case):
                violations = self._scan_temp({"Resources/Blob.bin": raw})
                self.assertTrue(violations, f"Expected binary violation for {case}")

    def test_allows_images_icons_and_allowed_exceptions_in_binary_files(self):
        repo_root = Path(__file__).resolve().parents[1]
        icon_paths = [
            "App/SinceApp/Assets.xcassets/AppIcon.appiconset/icon_16.png",
            "App/SinceApp/Assets.xcassets/AppIcon.appiconset/icon_1024.png",
            "App/SinceApp/Assets.xcassets/AppIcon-Dev.appiconset/icon_1024.png",
            "App/SinceKit/Sources/SinceKit/Resources/Icons.xcassets/brand-google" + OLD_APP + ".imageset/brand-google" + OLD_APP + ".svg",
        ]
        good_files: dict[str, str | bytes] = {}
        for rel in icon_paths:
            full = repo_root / rel
            self.assertTrue(full.is_file(), f"Missing expected fixture asset: {rel}")
            good_files[rel] = full.read_bytes()

        good_files["Resources/Clean.plist"] = plistlib.dumps(
            {
                "CFBundleIdentifier": "io.darkdepot.since",
                "Title": "★Meeting",
                "Summary": "Meeting — Notes",
                "Note": f"Both paths {OLD_APP} here.",
            },
            fmt=plistlib.FMT_BINARY,
        )

        allowed_text = (
            "Meeting notes\n"
            f"Both paths {OLD_APP} in observation and people it {OLD_APP}s are listed.\n"
            f"Google {OLD_APP_CAP} ({OLD_APP}.google.com)\n"
        )
        good_files["Resources/Utf16LE.strings"] = b"\xff\xfe" + allowed_text.encode("utf-16-le")
        good_files["Resources/Utf16BE.strings"] = b"\xfe\xff" + allowed_text.encode("utf-16-be")
        good_files["Resources/Utf16Odd.bin"] = b"\x01" + allowed_text.encode("utf-16-be")

        violations = self._scan_temp(good_files)
        self.assertEqual(violations, [], "\n".join(violations))

    def test_entire_repository_passes_no_old_names(self):
        repo_root = Path(__file__).resolve().parents[1]
        violations = checker.scan_repository(repo_root, use_git=True)
        self.assertEqual(violations, [], "\n".join(violations))


if __name__ == "__main__":
    unittest.main()
