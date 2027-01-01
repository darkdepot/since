"""Unit tests for script/check_old_names.py (`no-old-names` CI check)."""
from __future__ import annotations

from pathlib import Path
import tempfile
import unittest

import check_old_names as checker

OLD_ENGINE = "whi" + "spr"
OLD_STORE = "local" + "calls"
OLD_APP = "me" + "et"
OLD_APP_CAP = "Me" + "et"
OLD_APP_UPPER = "ME" + "ET"


class OldNamesCheckTests(unittest.TestCase):
    def _scan_temp(self, files: dict[str, str]) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel, content in files.items():
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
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

    def test_entire_repository_passes_no_old_names(self):
        repo_root = Path(__file__).resolve().parents[1]
        violations = checker.scan_repository(repo_root, use_git=True)
        self.assertEqual(violations, [], "\n".join(violations))


if __name__ == "__main__":
    unittest.main()
