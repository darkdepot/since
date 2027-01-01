from __future__ import annotations

import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
RELEASE_SCRIPT = REPO_ROOT / "script" / "release.sh"
CI_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "ci.yml"
RELEASE_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "release.yml"
RELEASING_DOC = REPO_ROOT / "RELEASING.md"
SINCE_ICLOUD_ENTITLEMENTS = REPO_ROOT / "App" / "SinceApp" / "Since-iCloud.entitlements"
SINCE_BASE_XCCONFIG = REPO_ROOT / "App" / "Config" / "Base.xcconfig"
SINCE_PBXPROJ = REPO_ROOT / "App" / "Since.xcodeproj" / "project.pbxproj"

REQUIRED_SECRETS = (
    "DEVELOPER_ID_CERTIFICATE_P12_BASE64",
    "DEVELOPER_ID_CERTIFICATE_PASSWORD",
    "APPLE_TEAM_ID",
    "APP_STORE_CONNECT_API_KEY_P8_BASE64",
    "APP_STORE_CONNECT_API_KEY_ID",
    "APP_STORE_CONNECT_API_ISSUER_ID",
    "SPARKLE_PRIVATE_ED_KEY",
    "SPARKLE_PUBLIC_ED_KEY",
)

OPTIONAL_ICLOUD_SECRETS = (
    "ICLOUD_CONTAINER",
    "DEVELOPER_ID_PROFILE_BASE64",
)

_DELETE = object()

DEFAULT_FAKE_CERT_DER = b"FAKE-DER-DEV-ID-CERTIFICATE-PRIMARY-0001"
DEFAULT_FAKE_CONTAINER = "iCloud.com.example.since"
DEFAULT_FAKE_PROFILE_UUID = "11111111-2222-3333-4444-555555555555"
DEFAULT_FAKE_PROFILE_NAME = "Since Developer ID (iCloud)"


def cert_der_to_sha1_and_pem(der: bytes) -> tuple[str, str]:
    sha1_hex = hashlib.sha1(der).hexdigest().upper()
    body = base64.b64encode(der).decode("ascii")
    pem = f"-----BEGIN CERTIFICATE-----\n{body}\n-----END CERTIFICATE-----\n"
    return sha1_hex, pem


def make_fake_profile_bytes(
    cert_der: bytes = DEFAULT_FAKE_CERT_DER,
    *,
    uuid: str = DEFAULT_FAKE_PROFILE_UUID,
    name: str = DEFAULT_FAKE_PROFILE_NAME,
    expiration: datetime.datetime | None = None,
    team_ids: list[str] | None = None,
    provisions_all_devices: object = True,
    provisioned_devices: object = _DELETE,
    platform: object = ("OSX",),
    developer_certs: list[bytes] | None = None,
    entitlements_overrides: dict[str, object] | None = None,
) -> bytes:
    if expiration is None:
        expiration = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=180)
    entitlements: dict[str, object] = {
        "com.apple.application-identifier": "ABCDEF1234.io.darkdepot.since",
        "com.apple.developer.team-identifier": "ABCDEF1234",
        "com.apple.developer.icloud-container-identifiers": [DEFAULT_FAKE_CONTAINER],
        "com.apple.developer.icloud-services": "*",
        "com.apple.developer.icloud-container-environment": ["Development", "Production"],
    }
    if entitlements_overrides:
        for key, value in entitlements_overrides.items():
            if value is _DELETE:
                entitlements.pop(key, None)
            else:
                entitlements[key] = value

    profile: dict[str, object] = {
        "UUID": uuid,
        "Name": name,
        "ExpirationDate": expiration,
        "TeamIdentifier": ["ABCDEF1234"] if team_ids is None else team_ids,
        "DeveloperCertificates": [cert_der] if developer_certs is None else developer_certs,
        "Entitlements": entitlements,
    }
    if provisions_all_devices is not _DELETE:
        profile["ProvisionsAllDevices"] = provisions_all_devices
    if provisioned_devices is not _DELETE:
        profile["ProvisionedDevices"] = provisioned_devices
    if platform is not _DELETE:
        profile["Platform"] = list(platform) if isinstance(platform, tuple) else platform

    return b"FAKE-CMS-HEADER\n" + plistlib.dumps(profile, fmt=plistlib.FMT_XML) + b"\nFAKE-CMS-TRAILER\n"

SHA40_RE = re.compile(r"^[^@\s]+@[0-9a-f]{40}$")
HAS_MACOS_TOOLS = sys.platform == "darwin" and Path("/usr/libexec/PlistBuddy").is_file() and shutil.which("ditto") is not None


def _has_yaml_parser() -> bool:
    if shutil.which("ruby") is not None:
        return True
    try:
        import yaml  # noqa: F401
        return True
    except ImportError:
        return False


HAS_YAML_PARSER = _has_yaml_parser()


def parse_yaml_file(path: Path) -> dict:
    if shutil.which("ruby") is not None:
        result = subprocess.run(
            [
                "ruby",
                "-ryaml",
                "-rjson",
                "-e",
                "data = YAML.safe_load_file(ARGV[0], permitted_classes: [], aliases: true); puts JSON.generate(data)",
                str(path),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(f"YAML syntax error in {path}: {result.stderr}")
        return json.loads(result.stdout)
    import yaml  # type: ignore[import-not-found]
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def make_valid_secret_env() -> dict[str, str]:
    return {
        "DEVELOPER_ID_CERTIFICATE_P12_BASE64": base64.b64encode(b"FAKE-P12-SECRET-PAYLOAD-DO-NOT-LEAK").decode("ascii"),
        "DEVELOPER_ID_CERTIFICATE_PASSWORD": "SuperSecretP12Password!99",
        "APPLE_TEAM_ID": "ABCDEF1234",
        "APP_STORE_CONNECT_API_KEY_P8_BASE64": base64.b64encode(b"FAKE-ASC-P8-SECRET-PAYLOAD-DO-NOT-LEAK").decode("ascii"),
        "APP_STORE_CONNECT_API_KEY_ID": "KEYID12345",
        "APP_STORE_CONNECT_API_ISSUER_ID": "11111111-2222-3333-4444-555555555555",
        "SPARKLE_PRIVATE_ED_KEY": base64.b64encode(bytes(range(64))).decode("ascii"),
        "SPARKLE_PUBLIC_ED_KEY": base64.b64encode(bytes(range(32))).decode("ascii"),
    }


def write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


class ReleasePipelineTests(unittest.TestCase):
    def make_minimal_env(self, extra_path: Path | None = None, overrides: dict[str, str] | None = None) -> dict[str, str]:
        parts = [str(extra_path)] if extra_path else []
        py_dir = str(Path(sys.executable).resolve().parent)
        if py_dir not in ("/usr/bin", "/bin"):
            parts.append(py_dir)
        parts.extend(["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
        if overrides and "HOME" in overrides:
            home_dir = overrides["HOME"]
        else:
            isolated_home = tempfile.TemporaryDirectory()
            self.addCleanup(isolated_home.cleanup)
            home_dir = isolated_home.name
        env = {
            "PATH": ":".join(parts),
            "HOME": home_dir,
            "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
        }
        if overrides:
            env.update(overrides)
        return env

    def run_release(
        self,
        args: list[str],
        *,
        bin_dir: Path | None = None,
        env_overrides: dict[str, str] | None = None,
        cwd: Path | None = None,
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(RELEASE_SCRIPT), *args],
            env=self.make_minimal_env(bin_dir, env_overrides),
            cwd=str(cwd) if cwd else None,
            capture_output=True,
            text=True,
            check=False,
        )

    def read_calls(self, call_log: Path) -> list[dict]:
        return [json.loads(line) for line in call_log.read_text(encoding="utf-8").splitlines() if line.strip()]

    def test_script_and_workflow_syntax(self):
        self.assertTrue(RELEASE_SCRIPT.is_file(), "script/release.sh must exist")
        self.assertTrue(os.access(RELEASE_SCRIPT, os.X_OK), "script/release.sh must be executable")
        syntax = subprocess.run(["bash", "-n", str(RELEASE_SCRIPT)], capture_output=True, text=True, check=False)
        self.assertEqual(syntax.returncode, 0, f"bash -n failed: {syntax.stderr}")
        if HAS_YAML_PARSER:
            self.assertIn("jobs", parse_yaml_file(CI_WORKFLOW))
            self.assertIn("jobs", parse_yaml_file(RELEASE_WORKFLOW))

    @unittest.skipUnless(HAS_YAML_PARSER, "requires Ruby or PyYAML to parse workflow YAML")
    def test_workflows_pin_actions_and_select_xcode_27_3(self):
        ubuntu_gate_jobs = {
            CI_WORKFLOW.name: {"ci", "no-old-names"},
            RELEASE_WORKFLOW.name: {"verify-ci"},
        }
        for wf_path in (CI_WORKFLOW, RELEASE_WORKFLOW):
            raw = wf_path.read_text(encoding="utf-8")
            data = parse_yaml_file(wf_path)
            self.assertNotIn("set -x", raw)
            self.assertNotIn("actions/cache", raw)
            macos_jobs = 0
            for job_name, job in data["jobs"].items():
                steps = job.get("steps", [])
                run_text = "\n".join(s.get("run", "") for s in steps)
                self.assertNotIn("${{", run_text, f"{wf_path.name}:{job_name} must pass expressions via env, not run")
                uses_steps = [s["uses"] for s in steps if "uses" in s]
                for ref in uses_steps:
                    self.assertRegex(ref, SHA40_RE, f"{wf_path.name} action must be pinned by 40-char SHA: {ref}")
                    self.assertTrue(ref.startswith("actions/checkout@"), f"unexpected third-party action in {wf_path.name}: {ref}")
                if job_name in ubuntu_gate_jobs[wf_path.name]:
                    self.assertEqual(job.get("runs-on"), "ubuntu-latest", f"{wf_path.name}:{job_name} must use ubuntu-latest")
                else:
                    macos_jobs += 1
                    self.assertEqual(job.get("runs-on"), "xcode-27", f"{wf_path.name}:{job_name} must use xcode-27")
                    self.assertIn("/Applications/Xcode_27.3.app", run_text)
                    self.assertTrue(uses_steps)
            self.assertLessEqual(macos_jobs, 5, f"{wf_path.name} must not exceed 5 concurrent macOS jobs")

    @unittest.skipUnless(HAS_YAML_PARSER, "requires Ruby or PyYAML to parse workflow YAML")
    def test_ci_workflow_is_read_only_secret_free_and_parallel(self):
        raw = CI_WORKFLOW.read_text(encoding="utf-8")
        data = parse_yaml_file(CI_WORKFLOW)
        self.assertEqual(data.get("permissions"), {"contents": "read"})
        self.assertNotIn("secrets.", raw)
        jobs = data["jobs"]
        expected_parallel = {"since-engine", "sincekit-a-m", "sincekit-n-r", "sincekit-rest", "build-unsigned", "no-old-names"}
        self.assertEqual(set(jobs) - {"ci"}, expected_parallel)

        for job_name, job in jobs.items():
            self.assertNotIn("environment", job)
            if "permissions" in job:
                self.assertEqual(job["permissions"], {"contents": "read"})
            if job_name in expected_parallel:
                self.assertNotIn("needs", job, f"ci.yml:{job_name} must run independently without waiting on other jobs")

        engine_run = "\n".join(s.get("run", "") for s in jobs["since-engine"]["steps"])
        self.assertIn("swift test", engine_run)
        old_names_run = "\n".join(s.get("run", "") for s in jobs["no-old-names"]["steps"])
        self.assertIn("script/check_old_names.py", old_names_run)
        build_run = "\n".join(s.get("run", "") for s in jobs["build-unsigned"]["steps"])
        self.assertIn("./script/release.sh", build_run)
        self.assertIn("--unsigned", build_run)

    @unittest.skipUnless(HAS_YAML_PARSER, "requires Ruby or PyYAML to parse workflow YAML")
    def test_ci_sincekit_shards_partition_all_suites_exactly_once(self):
        data = parse_yaml_file(CI_WORKFLOW)
        jobs = data["jobs"]

        def parse_shard_flags(job_name: str) -> tuple[list[str], list[str]]:
            run_lines = [
                line.strip()
                for s in jobs[job_name]["steps"]
                for line in s.get("run", "").splitlines()
                if "swift test --package-path App/SinceKit" in line
            ]
            self.assertEqual(len(run_lines), 1, f"{job_name} must invoke swift test --package-path App/SinceKit once")
            tokens = shlex.split(run_lines[0])
            filters: list[str] = []
            skips: list[str] = []
            i = 0
            while i < len(tokens):
                if tokens[i] == "--filter":
                    filters.append(tokens[i + 1])
                    i += 2
                elif tokens[i] == "--skip":
                    skips.append(tokens[i + 1])
                    i += 2
                else:
                    i += 1
            return filters, skips

        f1, s1 = parse_shard_flags("sincekit-a-m")
        f2, s2 = parse_shard_flags("sincekit-n-r")
        f3, s3 = parse_shard_flags("sincekit-rest")

        self.assertEqual(len(f1), 1)
        self.assertEqual(s1, [])
        self.assertEqual(len(f2), 1)
        self.assertEqual(s2, [])
        self.assertEqual(f3, [], "third SinceKit shard must not use its own --filter letter list")
        self.assertEqual(s3, [f1[0], f2[0]], "third SinceKit shard must skip the exact first two shard patterns")

        shards = [
            ("sincekit-a-m", [re.compile(p) for p in f1], [re.compile(p) for p in s1]),
            ("sincekit-n-r", [re.compile(p) for p in f2], [re.compile(p) for p in s2]),
            ("sincekit-rest", [re.compile(p) for p in f3], [re.compile(p) for p in s3]),
        ]

        def matches_shard(spec: str, filters: list[re.Pattern[str]], skips: list[re.Pattern[str]]) -> bool:
            included = True if not filters else any(p.search(spec) for p in filters)
            excluded = any(p.search(spec) for p in skips)
            return included and not excluded

        corpus = [f"SinceKitTests.{chr(code)}SampleTests/testCase" for code in range(ord("A"), ord("Z") + 1)]
        corpus.extend([
            "SinceKitTests.alphaTests/testLowercaseA",
            "SinceKitTests.zebraTests/testLowercaseZ",
            "SinceKitTests._InternalTests/testUnderscore",
            "SinceKitTests.99BottlesTests/testLeadingDigit",
            "SinceKitTests.UnicodeЁлкаTests/testUnicode",
            "SinceKitTests.AlphaTests.Nested/testNestedAM",
            "SinceKitTests.SigmaTests.Nested/testNestedOther",
            "SinceKitExtraTests.BetaTests/testNewTargetAM",
            "SinceKitExtraTests.OmegaTests/testNewTargetNR",
            "SinceKitExtraTests.ZetaTests/testNewTargetOther",
            "SinceKitTests/topLevelSwiftTestingFunc()",
        ])

        counts_per_shard = {name: 0 for name, _, _ in shards}
        for spec in corpus:
            owners = [name for name, flt, skp in shards if matches_shard(spec, flt, skp)]
            self.assertEqual(len(owners), 1, f"{spec} must belong to exactly one shard, got {owners}")
            counts_per_shard[owners[0]] += 1

        for name, count in counts_per_shard.items():
            self.assertGreater(count, 0, f"shard {name} must not be empty")

        for code in range(ord("A"), ord("M") + 1):
            spec = f"SinceKitTests.{chr(code)}SampleTests/testCase"
            self.assertTrue(matches_shard(spec, shards[0][1], shards[0][2]), f"{spec} must land in A-M")
        for code in range(ord("N"), ord("R") + 1):
            spec = f"SinceKitTests.{chr(code)}SampleTests/testCase"
            self.assertTrue(matches_shard(spec, shards[1][1], shards[1][2]), f"{spec} must land in N-R")
        for spec in (
            "SinceKitTests.SSampleTests/testCase",
            "SinceKitTests.ZSampleTests/testCase",
            "SinceKitTests.alphaTests/testLowercaseA",
            "SinceKitTests._InternalTests/testUnderscore",
            "SinceKitTests.99BottlesTests/testLeadingDigit",
            "SinceKitTests/topLevelSwiftTestingFunc()",
        ):
            self.assertTrue(matches_shard(spec, shards[2][1], shards[2][2]), f"{spec} must land in sincekit-rest")

    @unittest.skipUnless(HAS_YAML_PARSER, "requires Ruby or PyYAML to parse workflow YAML")
    def test_ci_summary_job_fails_on_any_non_success_upstream_job(self):
        data = parse_yaml_file(CI_WORKFLOW)
        jobs = data["jobs"]
        ci_job = jobs["ci"]
        self.assertEqual(ci_job.get("name"), "CI")
        self.assertEqual(ci_job.get("runs-on"), "ubuntu-latest")
        expected_needs = set(jobs) - {"ci"}
        self.assertEqual(set(ci_job.get("needs", [])), expected_needs)
        self.assertIn("always()", str(ci_job.get("if", "")))

        step = ci_job["steps"][0]
        self.assertEqual(step.get("env", {}).get("NEEDS_JSON"), "${{ toJSON(needs) }}")
        script = step["run"]

        def run_summary(needs_payload: dict) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                ["bash", "-euo", "pipefail", "-c", script],
                env=self.make_minimal_env(overrides={"NEEDS_JSON": json.dumps(needs_payload)}),
                capture_output=True,
                text=True,
                check=False,
            )

        all_green = {name: {"result": "success"} for name in expected_needs}
        res_ok = run_summary(all_green)
        self.assertEqual(res_ok.returncode, 0, res_ok.stderr)

        for target_job in sorted(expected_needs):
            for bad_state in ("failure", "cancelled", "skipped"):
                with self.subTest(job=target_job, state=bad_state):
                    payload = {**all_green, target_job: {"result": bad_state}}
                    res = run_summary(payload)
                    self.assertNotEqual(res.returncode, 0, f"CI summary must fail when {target_job} is {bad_state}")
                    self.assertIn(target_job, res.stderr)
                    self.assertIn(bad_state, res.stderr)

            with self.subTest(missing_job=target_job):
                payload = {k: v for k, v in all_green.items() if k != target_job}
                res = run_summary(payload)
                self.assertNotEqual(res.returncode, 0, f"CI summary must fail when {target_job} is missing")
                self.assertIn(target_job, res.stderr)

        res_empty = run_summary({})
        self.assertNotEqual(res_empty.returncode, 0)

    @unittest.skipUnless(HAS_YAML_PARSER, "requires Ruby or PyYAML to parse workflow YAML")
    def test_release_workflow_serializes_protects_secrets_and_publishes_last(self):
        raw = RELEASE_WORKFLOW.read_text(encoding="utf-8")
        data = parse_yaml_file(RELEASE_WORKFLOW)
        self.assertEqual(data.get("permissions"), {"contents": "read"})
        self.assertEqual(data.get("concurrency"), {"group": "release", "cancel-in-progress": False})

        trigger = data.get("on", data.get(True, data.get("true")))
        self.assertEqual(trigger["push"]["tags"], ["v*"])

        self.assertEqual(set(data["jobs"]), {"verify-ci", "release"})
        gate_job = data["jobs"]["verify-ci"]
        self.assertEqual(gate_job.get("runs-on"), "ubuntu-latest")
        self.assertEqual(gate_job.get("if"), "github.ref_type == 'tag'")
        self.assertEqual(gate_job.get("permissions"), {"actions": "read"})
        self.assertNotIn("environment", gate_job)
        self.assertNotIn("secrets.", json.dumps(gate_job))

        job = data["jobs"]["release"]
        needs = job.get("needs")
        self.assertIn("verify-ci", [needs] if isinstance(needs, str) else list(needs or []))
        self.assertIn("needs.verify-ci.result == 'success'", str(job.get("if", "")))
        self.assertIn("github.ref_type == 'tag'", str(job.get("if", "")))
        self.assertEqual(job.get("environment"), "release")
        self.assertEqual(job.get("permissions"), {"contents": "write"})
        self.assertNotIn("env", job)

        steps = job["steps"]
        build_steps = [s for s in steps if "./script/release.sh" in s.get("run", "") and "--check-latest" not in s.get("run", "")]
        self.assertEqual(len(build_steps), 1)
        build_env = build_steps[0].get("env", {})
        for secret in (*REQUIRED_SECRETS, *OPTIONAL_ICLOUD_SECRETS):
            self.assertEqual(build_env.get(secret), f"${{{{ secrets.{secret} }}}}")
        for step in steps:
            if step is not build_steps[0]:
                self.assertNotIn("secrets.", json.dumps(step))

        draft_idx = next(i for i, s in enumerate(steps) if "--draft" in s.get("run", "") and "gh release create" in s.get("run", ""))
        publish_idx = next(i for i, s in enumerate(steps) if "--draft=false" in s.get("run", "") and "gh release edit" in s.get("run", ""))
        self.assertLess(draft_idx, publish_idx)
        self.assertEqual(publish_idx, len(steps) - 1)
        self.assertIn("--latest", steps[publish_idx]["run"])
        self.assertIn("--check-latest", steps[publish_idx]["run"])
        self.assertTrue(any("--check-latest" in s.get("run", "") for s in steps[:draft_idx]))
        self.assertNotIn("softprops/", raw)

    @unittest.skipUnless(HAS_YAML_PARSER, "requires Ruby or PyYAML to parse workflow YAML")
    def test_release_verify_ci_gate_blocks_missing_or_non_green_main_runs(self):
        data = parse_yaml_file(RELEASE_WORKFLOW)
        gate_step = data["jobs"]["verify-ci"]["steps"][0]
        step_env = gate_step.get("env", {})
        self.assertEqual(step_env.get("GITHUB_REPOSITORY"), "${{ github.repository }}")
        self.assertEqual(step_env.get("COMMIT_SHA"), "${{ github.sha }}")
        self.assertEqual(step_env.get("RELEASE_TAG"), "${{ github.ref_name }}")
        self.assertEqual(step_env.get("GH_TOKEN"), "${{ github.token }}")
        script = gate_step["run"]

        target_sha = "a" * 40
        other_sha = "b" * 40
        valid_run = {
            "id": 4242,
            "head_sha": target_sha,
            "head_branch": "main",
            "event": "push",
            "path": ".github/workflows/ci.yml",
            "status": "completed",
            "conclusion": "success",
        }
        cases = [
            ("green_push_on_main", 0, [{"workflow_runs": [valid_run]}], True),
            (
                "paginated_failed_then_green",
                0,
                [
                    {"workflow_runs": [{**valid_run, "id": 4241, "conclusion": "failure"}]},
                    {"workflow_runs": [valid_run]},
                ],
                True,
            ),
            ("no_runs", 0, [{"workflow_runs": []}], False),
            ("failed_run", 0, [{"workflow_runs": [{**valid_run, "conclusion": "failure"}]}], False),
            ("cancelled_run", 0, [{"workflow_runs": [{**valid_run, "conclusion": "cancelled"}]}], False),
            ("in_progress_run", 0, [{"workflow_runs": [{**valid_run, "status": "in_progress", "conclusion": None}]}], False),
            ("wrong_branch", 0, [{"workflow_runs": [{**valid_run, "head_branch": "feature"}]}], False),
            ("pull_request_event_on_main", 0, [{"workflow_runs": [{**valid_run, "event": "pull_request"}]}], False),
            ("wrong_sha", 0, [{"workflow_runs": [{**valid_run, "head_sha": other_sha}]}], False),
            ("wrong_workflow_path", 0, [{"workflow_runs": [{**valid_run, "path": ".github/workflows/other.yml"}]}], False),
            ("api_error_fails_closed", 1, [], False),
        ]

        for name, gh_rc, pages, should_pass in cases:
            with self.subTest(case=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                bin_dir = Path(tmp.name) / "bin"
                bin_dir.mkdir()
                args_log = Path(tmp.name) / "gh-args.json"
                write_executable(
                    bin_dir / "gh",
                    f"""#!/usr/bin/env python3
import json, sys
open({str(args_log)!r}, "w").write(json.dumps(sys.argv[1:]))
if {gh_rc} != 0:
    sys.stderr.write("gh: Forbidden (HTTP 403)\\n")
    sys.exit({gh_rc})
print(json.dumps({pages!r}))
""",
                )
                res = subprocess.run(
                    ["bash", "-c", script],
                    env=self.make_minimal_env(
                        bin_dir,
                        {
                            "GH_TOKEN": "fake-token",
                            "GITHUB_REPOSITORY": "acme/since",
                            "COMMIT_SHA": target_sha,
                            "RELEASE_TAG": "v1.0.0",
                        },
                    ),
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertTrue(args_log.is_file(), f"gh was not invoked for {name}")
                gh_args = json.loads(args_log.read_text(encoding="utf-8"))
                self.assertEqual(gh_args[:3], ["api", "--paginate", "--slurp"])
                self.assertIn("repos/acme/since/actions/workflows/ci.yml/runs?", gh_args[3])
                self.assertIn(f"head_sha={target_sha}", gh_args[3])
                self.assertIn("branch=main", gh_args[3])
                self.assertIn("event=push", gh_args[3])
                if should_pass:
                    self.assertEqual(res.returncode, 0, res.stderr)
                else:
                    self.assertNotEqual(res.returncode, 0, f"expected {name} to fail")
                    self.assertIn("ci.yml", res.stderr)

        # Invalid repo or SHA must fail before invoking gh.
        for bad_env in (
            {"GITHUB_REPOSITORY": "", "COMMIT_SHA": target_sha},
            {"GITHUB_REPOSITORY": "acme/since", "COMMIT_SHA": "not-a-sha"},
        ):
            with self.subTest(bad_env=bad_env):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                bin_dir = Path(tmp.name) / "bin"
                bin_dir.mkdir()
                sentinel = Path(tmp.name) / "gh-called"
                write_executable(bin_dir / "gh", f"#!/bin/sh\ntouch '{sentinel}'\nexit 99\n")
                res = subprocess.run(
                    ["bash", "-c", script],
                    env=self.make_minimal_env(bin_dir, {"GH_TOKEN": "fake", "RELEASE_TAG": "v1.0.0", **bad_env}),
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertFalse(sentinel.exists())

    def test_releasing_doc_covers_secrets_flow_and_recovery(self):
        text = RELEASING_DOC.read_text(encoding="utf-8")
        for needle in (
            *REQUIRED_SECRETS,
            *OPTIONAL_ICLOUD_SECRETS,
            "release",
            "https://github.com/darkdepot/since/releases/latest/download/appcast.xml",
            "--unsigned",
            "Fixing a bad release",
            "GITHUB_RUN_NUMBER",
            "ci.yml",
            "Developer ID",
            "Push Notifications",
            "com.apple.developer.aps-environment",
            "CloudKit",
            "Production",
            "cktool save-token",
            "cktool import-schema",
            "--environment development",
            "DEFINE SCHEMA",
            "RECORD TYPE Meeting",
            "RECORD TYPE Audio",
            "Deploy Schema Changes",
            "minReader",
            "baseRevision",
            "baseWriter",
            "deletedAt",
            "contentSHA256",
            "frames",
        ):
            self.assertIn(needle, text)
        self.assertNotIn("OWNER/REPO", text)
        self.assertNotIn("<owner>/<repo>", text)
        for public_file in (RELEASE_SCRIPT, CI_WORKFLOW, RELEASE_WORKFLOW, RELEASING_DOC):
            self.assertNotIn("me" + "et" + "-mcp", public_file.read_text(encoding="utf-8"), f"{public_file.name} must not reference legacy helper name")
        self.assertNotIn("since-mcp", RELEASE_SCRIPT.read_text(encoding="utf-8"), "release.sh must not hardcode a helper filename")
        self.assertNotIn("darkdepot/since", RELEASE_SCRIPT.read_text(encoding="utf-8"), "release.sh must take repo from environment/flag")
        self.assertNotIn("darkdepot/since", RELEASE_WORKFLOW.read_text(encoding="utf-8"), "release.yml must take repo from github.repository")

    def test_yaml_boolean_on_key_is_accepted_for_pyyaml(self):
        pyyaml_like = {True: {"push": {"tags": ["v*"]}}}
        trigger = pyyaml_like.get("on", pyyaml_like.get(True, pyyaml_like.get("true")))
        self.assertEqual(trigger["push"]["tags"], ["v*"])

    def test_invalid_tag_and_missing_secret_stop_before_build(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        bin_dir = Path(tmp.name) / "bin"
        bin_dir.mkdir()
        sentinel = Path(tmp.name) / "tool-invoked.log"
        for tool in ("xcodebuild", "security", "xcrun", "codesign"):
            write_executable(bin_dir / tool, f"#!/bin/sh\necho '{tool}' >> '{sentinel}'\nexit 99\n")

        valid_secrets = make_valid_secret_env()
        out_dir = Path(tmp.name) / "out"

        for bad_tag in ("", "1.2.3", "v1.2", "v1.2.3.4", "v01.2.3", "v1.2.3-beta.1", "v1.2.3;id"):
            with self.subTest(bad_tag=bad_tag):
                args = ["--build-number", "5", "--repo", "acme/since", "--output-dir", str(out_dir)]
                if bad_tag:
                    args += ["--tag", bad_tag]
                res = self.run_release(args, bin_dir=bin_dir, env_overrides=valid_secrets)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("tag", res.stderr.lower())
                self.assertFalse(sentinel.exists())

        for bad_build in ("0", "-1", "abc", "01"):
            with self.subTest(bad_build=bad_build):
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", bad_build, "--repo", "acme/since", "--output-dir", str(out_dir)],
                    bin_dir=bin_dir,
                    env_overrides=valid_secrets,
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("build number", res.stderr.lower())
                self.assertFalse(sentinel.exists())

        for missing_secret in REQUIRED_SECRETS:
            with self.subTest(missing_secret=missing_secret):
                partial = {k: v for k, v in valid_secrets.items() if k != missing_secret}
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "5", "--repo", "acme/since", "--output-dir", str(out_dir)],
                    bin_dir=bin_dir,
                    env_overrides=partial,
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(missing_secret, res.stderr)
                self.assertFalse(sentinel.exists())
                for k, v in partial.items():
                    if k not in ("APPLE_TEAM_ID", "APP_STORE_CONNECT_API_KEY_ID", "APP_STORE_CONNECT_API_ISSUER_ID"):
                        self.assertNotIn(v, res.stdout + res.stderr)

        bad_pub = {**valid_secrets, "SPARKLE_PUBLIC_ED_KEY": base64.b64encode(b"short").decode("ascii")}
        res = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "5", "--repo", "acme/since", "--output-dir", str(out_dir)],
            bin_dir=bin_dir,
            env_overrides=bad_pub,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("SPARKLE_PUBLIC_ED_KEY", res.stderr)
        self.assertFalse(sentinel.exists())

    def test_check_latest_enforces_monotonic_tag_and_build_number(self):
        cases = [
            ("first_release_404", "v1.0.0", "1", None, None, 404, True),
            ("newer_tag_and_build", "v1.0.1", "42", "v1.0.0", "41", 200, True),
            ("stale_tag_delayed_run", "v1.0.0", "41", "v1.0.1", "42", 200, False),
            ("equal_tag_rejected", "v1.0.1", "43", "v1.0.1", "42", 200, False),
            ("rerun_lower_build_rejected", "v1.0.2", "41", "v1.0.1", "42", 200, False),
            ("rerun_equal_build_rejected", "v1.0.2", "42", "v1.0.1", "42", 200, False),
            ("api_error_fails_closed", "v1.0.2", "43", None, None, 500, False),
        ]
        for name, cur_tag, cur_build, latest_tag, latest_build, status, should_pass in cases:
            with self.subTest(case=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                bin_dir = Path(tmp.name) / "bin"
                bin_dir.mkdir()
                write_executable(
                    bin_dir / "gh",
                    f"""#!/usr/bin/env python3
import json, sys
from pathlib import Path
args = sys.argv[1:]
if args[0] == "api":
    if {status} == 404:
        sys.stderr.write("gh: Not Found (HTTP 404)\\n")
        sys.exit(1)
    if {status} != 200:
        sys.stderr.write("gh: Internal Server Error (HTTP 500)\\n")
        sys.exit(1)
    print(json.dumps({{"tag_name": {latest_tag!r}, "assets": [{{"name": "appcast.xml"}}]}}))
elif args[0] == "release" and args[1] == "download":
    out = Path(args[args.index("--output") + 1])
    out.write_text(
        '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">'
        '<channel><item><sparkle:version>{latest_build}</sparkle:version></item></channel></rss>',
        encoding="utf-8",
    )
""",
                )
                res = self.run_release(
                    ["--check-latest", "--tag", cur_tag, "--build-number", cur_build, "--repo", "acme/since"],
                    bin_dir=bin_dir,
                )
                if should_pass:
                    self.assertEqual(res.returncode, 0, res.stderr)
                else:
                    self.assertNotEqual(res.returncode, 0, f"expected {name} to fail")

    def make_fake_toolchain(
        self,
        root: Path,
        *,
        fail_step: str | None = None,
        helpers: tuple[str, ...] | None = ("since-mcp",),
        helper_modes: dict[str, int] | None = None,
        bad_helper_signature: str | None = None,
        identity_org: str = "Acme Apps Inc.",
        identity_count: int = 1,
        signing_cert_der: bytes = DEFAULT_FAKE_CERT_DER,
        embed_profile: bool | bytes | None = None,
        signed_entitlements: dict[str, object] | None = None,
        info_icloud_override: str | None = None,
        xcode_log_extra: tuple[str, ...] = (),
        create_profile_on_cms: bytes | None = None,
        replace_profile_during_build: bytes | None = None,
    ) -> tuple[Path, Path, Path]:
        bin_dir = root / "fake-bin"
        bin_dir.mkdir()
        call_log = root / "calls.jsonl"
        sparkle_tool = root / "fake-generate-appcast"
        log_helper = f"def record(obj):\n    open({str(call_log)!r}, 'a').write(json.dumps(obj) + '\\n')\n"
        fake_identity = f"Developer ID Application: {identity_org} (ABCDEF1234)"
        cert_sha1, cert_pem = cert_der_to_sha1_and_pem(signing_cert_der)

        create_on_cms_b64 = (
            base64.b64encode(create_profile_on_cms).decode("ascii")
            if create_profile_on_cms is not None
            else ""
        )
        replace_during_build_b64 = (
            base64.b64encode(replace_profile_during_build).decode("ascii")
            if replace_profile_during_build is not None
            else ""
        )

        write_executable(
            bin_dir / "security",
            f"""#!/usr/bin/env python3
import base64, json, os, plistlib, stat, sys
from pathlib import Path
{log_helper}
args = sys.argv[1:]
cmd = args[0] if args else ""
entry = {{"tool": "security", "cmd": cmd, "args": list(args)}}
if cmd == "import":
    entry["p12_mode"] = oct(stat.S_IMODE(os.stat(args[1]).st_mode))
for flag in ("-P", "-p", "-k"):
    if flag in entry["args"]:
        idx = entry["args"].index(flag) + 1
        if idx < len(entry["args"]) and not entry["args"][idx].startswith("-"):
            entry["args"][idx] = "<redacted>"
record(entry)
if cmd == "list-keychains" and "-s" not in args:
    print('    "/Users/fake/Library/Keychains/login.keychain-db"')
elif cmd == "find-identity":
    for idx in range({identity_count}):
        print(f'  {{idx + 1}}) {cert_sha1} "{fake_identity}"')
elif cmd == "find-certificate":
    sys.stdout.write({cert_pem!r})
elif cmd == "cms":
    if "-D" not in args or "-i" not in args:
        sys.exit(1)
    in_path = Path(args[args.index("-i") + 1])
    raw = in_path.read_bytes()
    header = b"FAKE-CMS-HEADER\\n"
    trailer = b"\\nFAKE-CMS-TRAILER\\n"
    if not raw.startswith(header) or not raw.endswith(trailer):
        sys.stderr.write("security: CMSDecoderCopyContent failed\\n")
        sys.exit(1)
    inner = raw[len(header):-len(trailer)]
    if "-o" in args:
        Path(args[args.index("-o") + 1]).write_bytes(inner)
    else:
        sys.stdout.buffer.write(inner)
    create_b64 = {create_on_cms_b64!r}
    if create_b64:
        decoded_plist = plistlib.loads(inner)
        uuid_val = decoded_plist.get("UUID")
        if uuid_val:
            pdir = Path(os.environ.get("HOME", "")) / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
            pdir.mkdir(parents=True, exist_ok=True)
            (pdir / f"{{uuid_val}}.provisionprofile").write_bytes(base64.b64decode(create_b64))
""",
        )

        embed_mode = "auto" if embed_profile is None else ("bytes" if isinstance(embed_profile, bytes) else ("copy" if embed_profile else "none"))
        embed_bytes_b64 = base64.b64encode(embed_profile).decode("ascii") if isinstance(embed_profile, bytes) else ""
        signed_ent_b64 = (
            base64.b64encode(plistlib.dumps(signed_entitlements, fmt=plistlib.FMT_XML)).decode("ascii")
            if signed_entitlements is not None
            else ""
        )

        write_executable(
            bin_dir / "xcodebuild",
            f"""#!/usr/bin/env python3
import base64, json, os, plistlib, shutil, stat, sys
from pathlib import Path
{log_helper}
args = sys.argv[1:]
archive_path = Path(args[args.index("-archivePath") + 1])
kv = dict(a.split("=", 1) for a in args if "=" in a)
profiles_dir = Path(os.environ.get("HOME", "")) / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
spec = kv.get("SINCE_PROVISIONING_PROFILE_SPECIFIER", "")
installed_profiles = {{}}
if spec:
    target_profile = profiles_dir / f"{{spec}}.provisionprofile"
    if target_profile.is_file():
        installed_profiles[target_profile.name] = oct(stat.S_IMODE(target_profile.stat().st_mode))
record({{
    "tool": "xcodebuild",
    "args": args,
    "kv": kv,
    "p12_exists": (archive_path.parent / "signing.p12").exists(),
    "installed_profiles": installed_profiles,
}})
escaped_spaces_identity = {fake_identity!r}.replace(" ", "\\\\ ")
escaped_shell_identity = (
    {fake_identity!r}
    .replace(" ", "\\\\ ")
    .replace("(", "\\\\(")
    .replace(")", "\\\\)")
)
escaped_punct_identity = escaped_shell_identity.replace(",", "\\\\,")
escaped_org = {identity_org!r}.replace(" ", "\\\\ ")
print("XCODEBUILD_LOG Signing Identity: {fake_identity}")
print(f"XCODEBUILD_LOG export CODE_SIGN_IDENTITY={{escaped_spaces_identity}}")
print(f"XCODEBUILD_LOG /usr/bin/codesign --force --sign {{escaped_shell_identity}} /tmp/Since.app")
print(f"XCODEBUILD_LOG export EXPANDED_CODE_SIGN_IDENTITY_NAME={{escaped_punct_identity}}")
print(f"XCODEBUILD_LOG Organization: {{escaped_org}}")
print("XCODEBUILD_LOG Development Team: ABCDEF1234")
for extra_line in {list(xcode_log_extra)!r}:
    print(extra_line)
if {fail_step!r} == "xcodebuild":
    sys.stderr.write("xcodebuild error: failed signing with {fake_identity} for {identity_org} (ABCDEF1234)\\n")
    sys.stderr.write(
        f"xcodebuild error: codesign failed for {{escaped_shell_identity}} ({{escaped_org}})\\n"
    )
    sys.stderr.write("Command CodeSign failed with a nonzero exit code\\n")
    sys.exit(65)
app = archive_path / "Products" / "Applications" / "Since.app"
for sub in ("Contents/MacOS", "Contents/Frameworks/Sparkle.framework"):
    (app / sub).mkdir(parents=True, exist_ok=True)
(app / "Contents/MacOS/Since").write_text("#!/bin/sh\\nexit 0\\n")
(app / "Contents/MacOS/Since").chmod(0o755)
helpers_list = {list(helpers) if helpers is not None else None!r}
helper_modes_map = {dict(helper_modes or {})!r}
if helpers_list is not None:
    (app / "Contents/Helpers").mkdir(parents=True, exist_ok=True)
    for helper_name in helpers_list:
        hp = app / "Contents/Helpers" / helper_name
        hp.write_text("#!/bin/sh\\nexit 0\\n")
        hp.chmod(helper_modes_map.get(helper_name, 0o755))
info_icloud = {info_icloud_override!r}
if info_icloud is None:
    info_icloud = kv.get("ICLOUD_CONTAINER", "")
with open(app / "Contents/Info.plist", "wb") as pf:
    plistlib.dump({{
        "CFBundleShortVersionString": kv.get("MARKETING_VERSION", ""),
        "CFBundleVersion": kv.get("CURRENT_PROJECT_VERSION", ""),
        "SUFeedURL": kv.get("SPARKLE_FEED_URL", ""),
        "SUPublicEDKey": kv.get("SPARKLE_PUBLIC_ED_KEY", ""),
        "ICloudContainerIdentifier": info_icloud,
    }}, pf)
embed_mode = {embed_mode!r}
spec = kv.get("SINCE_PROVISIONING_PROFILE_SPECIFIER", "")
if embed_mode == "bytes":
    (app / "Contents/embedded.provisionprofile").write_bytes(base64.b64decode({embed_bytes_b64!r}))
elif embed_mode in ("auto", "copy") and spec:
    src_profile = profiles_dir / f"{{spec}}.provisionprofile"
    if src_profile.is_file():
        shutil.copyfile(src_profile, app / "Contents/embedded.provisionprofile")
elif embed_mode == "copy":
    (app / "Contents/embedded.provisionprofile").write_bytes(b"UNEXPECTED-PROFILE")
replace_b64 = {replace_during_build_b64!r}
if replace_b64 and spec:
    target_profile = profiles_dir / f"{{spec}}.provisionprofile"
    replacement_tmp = profiles_dir / f".{{spec}}.other-process.tmp"
    replacement_tmp.write_bytes(base64.b64decode(replace_b64))
    os.replace(replacement_tmp, target_profile)
""",
        )

        write_executable(
            bin_dir / "codesign",
            f"""#!/usr/bin/env python3
import base64, json, plistlib, sys
from pathlib import Path
{log_helper}
args = sys.argv[1:]
record({{"tool": "codesign", "args": args}})
bad_helper = {bad_helper_signature!r}
if bad_helper and "--verify" in args and Path(args[-1]).name == bad_helper:
    sys.stderr.write(f"{{args[-1]}}: invalid signature for {fake_identity}\\n")
    sys.exit(1)
if "--verify" in args:
    sys.stderr.write(f"Authority={fake_identity}\\nTeamIdentifier=ABCDEF1234\\n")
if "--entitlements" in args:
    custom_b64 = {signed_ent_b64!r}
    if custom_b64:
        sys.stdout.buffer.write(base64.b64decode(custom_b64))
    else:
        app_path = Path(args[-1])
        info = plistlib.loads((app_path / "Contents/Info.plist").read_bytes())
        container = info.get("ICloudContainerIdentifier", "")
        ent = {{
            "com.apple.security.app-sandbox": False,
            "com.apple.security.device.audio-input": True,
            "com.apple.security.personal-information.calendars": True,
        }}
        if container:
            ent["com.apple.developer.icloud-container-identifiers"] = [container]
            ent["com.apple.developer.icloud-services"] = ["CloudKit"]
            ent["com.apple.developer.icloud-container-environment"] = "Production"
            ent["com.apple.developer.aps-environment"] = "production"
        sys.stdout.buffer.write(plistlib.dumps(ent, fmt=plistlib.FMT_XML))
""",
        )

        write_executable(
            bin_dir / "spctl",
            f"""#!/usr/bin/env python3
import json, sys
{log_helper}
record({{"tool": "spctl", "args": sys.argv[1:]}})
sys.stderr.write("origin={fake_identity}\\nteam=ABCDEF1234\\n")
""",
        )

        write_executable(
            bin_dir / "xcrun",
            f"""#!/usr/bin/env python3
import json, os, stat, sys
from pathlib import Path
{log_helper}
args = sys.argv[1:]
sub = args[0]
entry = {{"tool": "xcrun", "sub": sub, "args": args}}
if sub == "notarytool" and args[1] == "submit":
    entry["key_mode"] = oct(stat.S_IMODE(os.stat(args[args.index("--key") + 1]).st_mode))
    record(entry)
    sys.stderr.write("Conducting pre-submission checks for {identity_org} (ABCDEF1234)\\n")
    print(json.dumps({{"id": "sub-1", "status": "Invalid" if {fail_step!r} == "notarytool" else "Accepted"}}))
elif sub == "notarytool" and args[1] == "log":
    record(entry)
    print(json.dumps({{"status": "Invalid", "developer": "{fake_identity}", "teamId": "ABCDEF1234"}}))
elif sub == "stapler":
    target = Path(args[-1])
    record(entry)
    if target.suffix != ".app":
        sys.exit(1)
    print("The staple and validate action worked for {identity_org} (ABCDEF1234)!")
    ticket = target / "Contents/CodeTicket.stapled"
    if args[1] == "staple":
        ticket.write_text("ticket-ok\\n")
    elif not ticket.is_file():
        sys.exit(1)
else:
    sys.exit(1)
""",
        )

        write_executable(
            sparkle_tool,
            f"""#!/usr/bin/env python3
import json, plistlib, sys, zipfile
from pathlib import Path
{log_helper}
args = sys.argv[1:]
stdin_key = sys.stdin.read().strip()
out_path = Path(args[args.index("-o") + 1])
prefix = args[args.index("--download-url-prefix") + 1]
zip_file = Path(args[-1]) / "Since.zip"
with zipfile.ZipFile(zip_file) as zf:
    plist = plistlib.loads(zf.read("Since.app/Contents/Info.plist"))
    has_ticket = "Since.app/Contents/CodeTicket.stapled" in zf.namelist()
record({{
    "tool": "generate_appcast",
    "args": args,
    "stdin_matches_expected": stdin_key == {make_valid_secret_env()["SPARKLE_PRIVATE_ED_KEY"]!r},
    "has_ticket_in_zip": has_ticket,
}})
out_path.write_text(
    f'<?xml version="1.0" standalone="yes"?>'
    f'<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel><item>'
    f'<sparkle:version>{{plist["CFBundleVersion"]}}</sparkle:version>'
    f'<sparkle:shortVersionString>{{plist["CFBundleShortVersionString"]}}</sparkle:shortVersionString>'
    f'<enclosure url="{{prefix}}Since.zip" length="{{zip_file.stat().st_size}}" type="application/octet-stream" sparkle:edSignature="FAKE_SIG=="/>'
    f'</item></channel></rss>',
    encoding="utf-8",
)
""",
        )
        return bin_dir, call_log, sparkle_tool

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_signed_release_flow_order_relative_output_stdin_staple_and_cleanup(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(root)
        secrets = make_valid_secret_env()

        # Pass a relative --output-dir to verify signed mode resolves it before chdir into appcast stage.
        res = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", "./rel-out"],
            bin_dir=bin_dir,
            env_overrides={**secrets, "SPARKLE_GENERATE_APPCAST": str(sparkle_tool)},
            cwd=root,
        )
        self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")

        combined = res.stdout + res.stderr
        for key in (
            "DEVELOPER_ID_CERTIFICATE_P12_BASE64",
            "DEVELOPER_ID_CERTIFICATE_PASSWORD",
            "APPLE_TEAM_ID",
            "APP_STORE_CONNECT_API_KEY_P8_BASE64",
            "SPARKLE_PRIVATE_ED_KEY",
        ):
            self.assertNotIn(secrets[key], combined)
        for sensitive in (
            "Developer ID Application: Acme Apps Inc. (ABCDEF1234)",
            "Acme Apps Inc.",
            "ABCDEF1234",
        ):
            self.assertNotIn(sensitive, combined)

        out_dir = root / "rel-out"
        self.assertTrue((out_dir / "Since.zip").is_file())
        self.assertTrue((out_dir / "appcast.xml").is_file())
        with zipfile.ZipFile(out_dir / "Since.zip") as zf:
            self.assertIn("Since.app/Contents/CodeTicket.stapled", zf.namelist())

        calls = self.read_calls(call_log)
        order = [f"{c['tool']}:{c.get('cmd', c.get('sub', ''))}" if c["tool"] in ("security", "xcrun") else c["tool"] for c in calls]
        self.assertEqual(next(c for c in calls if c["tool"] == "security" and c["cmd"] == "import")["p12_mode"], "0o600")
        xcode_call = next(c for c in calls if c["tool"] == "xcodebuild")
        self.assertFalse(xcode_call["p12_exists"])
        self.assertEqual(xcode_call["kv"]["MARKETING_VERSION"], "1.2.3")
        self.assertEqual(xcode_call["kv"]["CURRENT_PROJECT_VERSION"], "42")
        self.assertEqual(xcode_call["kv"]["OTHER_CODE_SIGN_FLAGS"], "--timestamp")
        self.assertEqual(xcode_call["kv"]["SPARKLE_FEED_URL"], "https://github.com/acme/since/releases/latest/download/appcast.xml")

        notary_idx = order.index("xcrun:notarytool")
        staple_idx = order.index("xcrun:stapler")
        appcast_idx = order.index("generate_appcast")
        delete_idx = order.index("security:delete-keychain")
        self.assertLess(notary_idx, staple_idx)
        self.assertLess(staple_idx, appcast_idx)
        self.assertLess(appcast_idx, delete_idx)
        self.assertEqual(calls[notary_idx]["key_mode"], "0o600")

        appcast_call = calls[appcast_idx]
        self.assertEqual(appcast_call["args"][appcast_call["args"].index("--ed-key-file") + 1], "-")
        self.assertNotIn(secrets["SPARKLE_PRIVATE_ED_KEY"], " ".join(appcast_call["args"]))
        self.assertTrue(appcast_call["stdin_matches_expected"])
        self.assertTrue(appcast_call["has_ticket_in_zip"])
        verified_helpers = [Path(c["args"][-1]).name for c in calls if c["tool"] == "codesign" and "--verify" in c["args"] and "Contents/Helpers/" in c["args"][-1]]
        self.assertEqual(verified_helpers, ["since-mcp"])

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_verify_codesign_checks_all_helpers_and_fails_on_missing_empty_or_bad_helper(self):
        cases = [
            ("missing_helpers_dir", None, None, "Helpers directory missing"),
            ("empty_helpers_dir", (), None, "no executable helpers found"),
            ("one_of_two_helpers_bad_signature", ("since-mcp", "extra-helper"), "extra-helper", "invalid signature"),
        ]
        for name, helpers, bad_sig, expected_err in cases:
            with self.subTest(case=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(
                    root, helpers=helpers, bad_helper_signature=bad_sig
                )
                out_dir = root / "out"
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(out_dir)],
                    bin_dir=bin_dir,
                    env_overrides={**make_valid_secret_env(), "SPARKLE_GENERATE_APPCAST": str(sparkle_tool)},
                )
                self.assertNotEqual(res.returncode, 0, f"expected {name} to fail")
                self.assertIn(expected_err, res.stderr)
                calls = self.read_calls(call_log)
                self.assertTrue(any(c["tool"] == "security" and c["cmd"] == "delete-keychain" for c in calls))
                self.assertFalse(any(c["tool"] == "xcrun" for c in calls))
                if bad_sig:
                    verified = [Path(c["args"][-1]).name for c in calls if c["tool"] == "codesign" and "--verify" in c["args"] and "Contents/Helpers/" in c["args"][-1]]
                    self.assertIn("extra-helper", verified)

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_verify_codesign_checks_helpers_with_0750_and_0700_modes(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(
            root,
            helpers=("helper-750", "helper-700", "readme.txt"),
            helper_modes={"helper-750": 0o750, "helper-700": 0o700, "readme.txt": 0o644},
        )
        res = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
            bin_dir=bin_dir,
            env_overrides={**make_valid_secret_env(), "SPARKLE_GENERATE_APPCAST": str(sparkle_tool)},
        )
        self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        calls = self.read_calls(call_log)
        verified = sorted(
            Path(c["args"][-1]).name
            for c in calls
            if c["tool"] == "codesign" and "--verify" in c["args"] and "Contents/Helpers/" in c["args"][-1]
        )
        self.assertEqual(verified, ["helper-700", "helper-750"])

        for mode_name, mode in (("0750", 0o750), ("0700", 0o700)):
            with self.subTest(bad_mode=mode_name):
                sub_root = root / f"bad-{mode_name}"
                sub_root.mkdir()
                helper_name = f"helper-{mode_name}"
                sub_bin, sub_log, sub_sparkle = self.make_fake_toolchain(
                    sub_root,
                    helpers=(helper_name,),
                    helper_modes={helper_name: mode},
                    bad_helper_signature=helper_name,
                )
                sub_res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(sub_root / "out")],
                    bin_dir=sub_bin,
                    env_overrides={**make_valid_secret_env(), "SPARKLE_GENERATE_APPCAST": str(sub_sparkle)},
                )
                self.assertNotEqual(sub_res.returncode, 0)
                self.assertIn("invalid signature", sub_res.stderr)
                sub_calls = self.read_calls(sub_log)
                sub_verified = [
                    Path(c["args"][-1]).name
                    for c in sub_calls
                    if c["tool"] == "codesign" and "--verify" in c["args"] and "Contents/Helpers/" in c["args"][-1]
                ]
                self.assertEqual(sub_verified, [helper_name])

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_keychain_is_deleted_on_build_and_notarization_failure(self):
        for fail_step in ("xcodebuild", "notarytool"):
            with self.subTest(fail_step=fail_step):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(root, fail_step=fail_step)
                out_dir = root / "out"
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(out_dir)],
                    bin_dir=bin_dir,
                    env_overrides={**make_valid_secret_env(), "SPARKLE_GENERATE_APPCAST": str(sparkle_tool)},
                )
                self.assertNotEqual(res.returncode, 0)
                combined = res.stdout + res.stderr
                for sensitive in (
                    "Developer ID Application: Acme Apps Inc. (ABCDEF1234)",
                    "Acme Apps Inc.",
                    "ABCDEF1234",
                ):
                    self.assertNotIn(sensitive, combined)
                calls = self.read_calls(call_log)
                self.assertTrue(any(c["tool"] == "security" and c["cmd"] == "delete-keychain" for c in calls))
                self.assertFalse(any(c["tool"] == "generate_appcast" for c in calls))
                self.assertFalse((out_dir / "Since.zip").exists())
                self.assertFalse((out_dir / "appcast.xml").exists())
                if fail_step == "notarytool":
                    self.assertTrue(any(c["tool"] == "xcrun" and c["sub"] == "notarytool" and "log" in c["args"] for c in calls))

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_github_actions_emits_add_mask_before_tool_output_and_hides_identity_on_missing_cert(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        bin_dir, _, sparkle_tool = self.make_fake_toolchain(root)
        secrets = make_valid_secret_env()
        out_dir = root / "ga-out"
        res = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(out_dir)],
            bin_dir=bin_dir,
            env_overrides={**secrets, "GITHUB_ACTIONS": "true", "SPARKLE_GENERATE_APPCAST": str(sparkle_tool)},
        )
        self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        lines = res.stdout.splitlines()
        team_mask = "::add-mask::ABCDEF1234"
        id_mask = "::add-mask::Developer ID Application: Acme Apps Inc. (ABCDEF1234)"
        subj_mask = "::add-mask::Acme Apps Inc."
        for mask in (team_mask, id_mask, subj_mask):
            self.assertIn(mask, lines)
        first_tool_idx = next(i for i, line in enumerate(lines) if "XCODEBUILD_LOG" in line or "archiving Since" in line)
        for mask in (team_mask, id_mask, subj_mask):
            self.assertLess(lines.index(mask), first_tool_idx, f"{mask} must be emitted before first build output")

        non_mask_output = "\n".join(line for line in lines if not line.startswith("::add-mask::")) + "\n" + res.stderr
        for sensitive in (
            "Developer ID Application: Acme Apps Inc. (ABCDEF1234)",
            "Acme Apps Inc.",
            "ABCDEF1234",
        ):
            self.assertNotIn(sensitive, non_mask_output)

        # Missing certificate error must also never print APPLE_TEAM_ID.
        empty_root = root / "empty-cert"
        empty_root.mkdir()
        empty_bin, _, empty_sparkle = self.make_fake_toolchain(empty_root, identity_count=0)
        res_missing = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(empty_root / "out")],
            bin_dir=empty_bin,
            env_overrides={**secrets, "SPARKLE_GENERATE_APPCAST": str(empty_sparkle)},
        )
        self.assertNotEqual(res_missing.returncode, 0)
        self.assertNotIn("ABCDEF1234", res_missing.stdout + res_missing.stderr)

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_redacts_plain_and_backslash_escaped_certificate_and_preserves_error_and_exit_code(self):
        org = "Northwind Labs, LLC"
        identity = f"Developer ID Application: {org} (ABCDEF1234)"
        identity_spaces = identity.replace(" ", r"\ ")
        identity_shell = identity_spaces.replace("(", r"\(").replace(")", r"\)")
        identity_punct = identity_shell.replace(",", r"\,")
        org_spaces = org.replace(" ", r"\ ")
        org_punct = org_spaces.replace(",", r"\,")
        escaped_variants = (
            identity,
            identity_spaces,
            identity_shell,
            identity_punct,
            org,
            org_spaces,
            org_punct,
            "Northwind",
            "ABCDEF1234",
        )

        # Passing signed build: stdout/stderr must hide plain and backslash-escaped identity/org.
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        bin_dir, _, sparkle_tool = self.make_fake_toolchain(root, identity_org=org)
        secrets = make_valid_secret_env()
        res_ok = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "ok-out")],
            bin_dir=bin_dir,
            env_overrides={**secrets, "GITHUB_ACTIONS": "true", "SPARKLE_GENERATE_APPCAST": str(sparkle_tool)},
        )
        self.assertEqual(res_ok.returncode, 0, f"STDOUT:\n{res_ok.stdout}\nSTDERR:\n{res_ok.stderr}")
        lines = res_ok.stdout.splitlines()
        first_tool_idx = next(i for i, line in enumerate(lines) if "XCODEBUILD_LOG" in line or "archiving Since" in line)
        for expected_mask in (
            f"::add-mask::{identity}",
            f"::add-mask::{identity_spaces}",
            f"::add-mask::{identity_shell}",
            f"::add-mask::{org}",
            f"::add-mask::{org_spaces}",
        ):
            self.assertIn(expected_mask, lines)
            self.assertLess(lines.index(expected_mask), first_tool_idx)

        non_mask_output = "\n".join(line for line in lines if not line.startswith("::add-mask::")) + "\n" + res_ok.stderr
        for sensitive in escaped_variants:
            self.assertNotIn(sensitive, non_mask_output)

        # Failing signed build: must still hide plain/escaped certificate, keep build error text, and preserve exit code 65.
        fail_root = root / "fail-build"
        fail_root.mkdir()
        fail_bin, _, fail_sparkle = self.make_fake_toolchain(fail_root, fail_step="xcodebuild", identity_org=org)
        res_fail = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(fail_root / "out")],
            bin_dir=fail_bin,
            env_overrides={**secrets, "SPARKLE_GENERATE_APPCAST": str(fail_sparkle)},
        )
        self.assertEqual(res_fail.returncode, 65)
        combined_fail = res_fail.stdout + res_fail.stderr
        for sensitive in escaped_variants:
            self.assertNotIn(sensitive, combined_fail)
        self.assertIn("xcodebuild error: failed signing with [REDACTED] for [REDACTED] ([REDACTED])", res_fail.stderr)
        self.assertIn("xcodebuild error: codesign failed for [REDACTED] ([REDACTED])", res_fail.stderr)
        self.assertIn("Command CodeSign failed with a nonzero exit code", res_fail.stderr)

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_unsigned_mode_works_without_secrets_or_keychain(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        bin_dir, call_log, _ = self.make_fake_toolchain(root)
        out_dir = root / "out"
        res = self.run_release(
            ["--unsigned", "--tag", "v2.5.0", "--build-number", "17", "--output-dir", str(out_dir)],
            bin_dir=bin_dir,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertTrue((out_dir / "Since.zip").is_file())
        self.assertFalse((out_dir / "appcast.xml").exists())
        calls = self.read_calls(call_log)
        self.assertEqual([c["tool"] for c in calls], ["xcodebuild"])
        self.assertEqual(calls[0]["kv"]["CODE_SIGNING_ALLOWED"], "NO")
        self.assertEqual(calls[0]["kv"]["MARKETING_VERSION"], "2.5.0")
        self.assertEqual(calls[0]["kv"]["CURRENT_PROJECT_VERSION"], "17")
        self.assertEqual(calls[0]["kv"]["ICLOUD_CONTAINER"], "")
        self.assertEqual(calls[0]["kv"]["SINCE_PROVISIONING_PROFILE_SPECIFIER"], "")

    def test_icloud_build_configuration_entitlements_and_target_scoped_profile_setting(self):
        ent = plistlib.loads(SINCE_ICLOUD_ENTITLEMENTS.read_bytes())
        self.assertEqual(ent.get("com.apple.developer.icloud-container-identifiers"), ["$(ICLOUD_CONTAINER)"])
        self.assertEqual(ent.get("com.apple.developer.icloud-services"), ["CloudKit"])
        self.assertEqual(ent.get("com.apple.developer.icloud-container-environment"), "Production")
        self.assertEqual(ent.get("com.apple.developer.aps-environment"), "production")

        xcconfig_lines = {}
        for line in SINCE_BASE_XCCONFIG.read_text(encoding="utf-8").splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith("//") or "=" not in stripped:
                continue
            k, v = stripped.split("=", 1)
            xcconfig_lines[k.strip()] = v.strip()
        self.assertEqual(xcconfig_lines.get("ICLOUD_CONTAINER"), "")
        self.assertEqual(xcconfig_lines.get("SINCE_PROVISIONING_PROFILE_SPECIFIER"), "")

        pbxproj = SINCE_PBXPROJ.read_text(encoding="utf-8")
        spec_matches = re.findall(r'PROVISIONING_PROFILE_SPECIFIER\s*=\s*"([^"]*)";', pbxproj)
        self.assertEqual(spec_matches, ["$(SINCE_PROVISIONING_PROFILE_SPECIFIER)"])
        release_cfg = re.search(
            r'A00000000000000000000093\s*=\s*\{[^}]*buildSettings\s*=\s*\{([^}]*)\};',
            pbxproj,
        )
        self.assertIsNotNone(release_cfg)
        self.assertIn('PROVISIONING_PROFILE_SPECIFIER = "$(SINCE_PROVISIONING_PROFILE_SPECIFIER)";', release_cfg.group(1))

        script_text = RELEASE_SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("-allowProvisioningUpdates", script_text)
        self.assertNotIn('"PROVISIONING_PROFILE_SPECIFIER=', script_text)

    def test_partial_or_malformed_icloud_env_stops_before_keychain_and_build(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        bin_dir = Path(tmp.name) / "bin"
        bin_dir.mkdir()
        sentinel = Path(tmp.name) / "tool-invoked.log"
        for tool in ("xcodebuild", "security", "xcrun", "codesign"):
            write_executable(bin_dir / tool, f"#!/bin/sh\necho '{tool}' >> '{sentinel}'\nexit 99\n")

        valid_secrets = make_valid_secret_env()
        valid_profile_b64 = base64.b64encode(make_fake_profile_bytes()).decode("ascii")
        out_dir = Path(tmp.name) / "out"

        cases = [
            ("only_container", {"ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER}, "both"),
            ("only_profile", {"DEVELOPER_ID_PROFILE_BASE64": valid_profile_b64}, "both"),
            ("bad_container_no_prefix", {"ICLOUD_CONTAINER": "com.example.since", "DEVELOPER_ID_PROFILE_BASE64": valid_profile_b64}, "ICLOUD_CONTAINER"),
            ("bad_container_empty_suffix", {"ICLOUD_CONTAINER": "iCloud.", "DEVELOPER_ID_PROFILE_BASE64": valid_profile_b64}, "ICLOUD_CONTAINER"),
            ("bad_container_double_dot", {"ICLOUD_CONTAINER": "iCloud.com..since", "DEVELOPER_ID_PROFILE_BASE64": valid_profile_b64}, "ICLOUD_CONTAINER"),
            ("bad_container_whitespace", {"ICLOUD_CONTAINER": "iCloud.com.example.since ", "DEVELOPER_ID_PROFILE_BASE64": valid_profile_b64}, "ICLOUD_CONTAINER"),
            ("bad_profile_base64", {"ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER, "DEVELOPER_ID_PROFILE_BASE64": "not!valid!base64"}, "DEVELOPER_ID_PROFILE_BASE64"),
        ]
        for name, extra_env, expected_err in cases:
            with self.subTest(case=name):
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "5", "--repo", "acme/since", "--output-dir", str(out_dir)],
                    bin_dir=bin_dir,
                    env_overrides={**valid_secrets, **extra_env},
                )
                self.assertNotEqual(res.returncode, 0, f"expected {name} to fail")
                self.assertIn(expected_err, res.stderr)
                self.assertFalse(sentinel.exists(), f"{name} must fail before invoking signing/build tools")
                combined = res.stdout + res.stderr
                for sensitive in (DEFAULT_FAKE_CONTAINER, valid_profile_b64, "ABCDEF1234"):
                    self.assertNotIn(sensitive, combined)

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_signed_icloud_release_validates_installs_masks_and_cleans_up_profile(self):
        variants = [
            ("array_env_wildcard_services", {"com.apple.developer.icloud-container-environment": ["Development", "Production"], "com.apple.developer.icloud-services": "*"}),
            ("string_env_explicit_cloudkit", {"com.apple.developer.icloud-container-environment": "Production", "com.apple.developer.icloud-services": ["CloudKit"]}),
        ]
        for name, ent_overrides in variants:
            with self.subTest(case=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                fake_home = root / "home"
                profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
                profiles_dir.mkdir(parents=True)
                foreign_profile = profiles_dir / "99999999-8888-7777-6666-555555555555.provisionprofile"
                foreign_profile.write_bytes(b"FOREIGN-PROFILE-KEEP-INTACT")

                escaped_profile_name = DEFAULT_FAKE_PROFILE_NAME.replace(" ", r"\ ").replace("(", r"\(").replace(")", r"\)")
                bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(
                    root,
                    xcode_log_extra=(
                        f"XCODEBUILD_LOG ICLOUD_CONTAINER={DEFAULT_FAKE_CONTAINER}",
                        f"XCODEBUILD_LOG Provisioning Profile: {DEFAULT_FAKE_PROFILE_NAME} ({DEFAULT_FAKE_PROFILE_UUID})",
                        f"XCODEBUILD_LOG Escaped Profile: {escaped_profile_name}",
                    ),
                )
                profile_bytes = make_fake_profile_bytes(entitlements_overrides=ent_overrides)
                profile_b64 = base64.b64encode(profile_bytes).decode("ascii")
                secrets = {
                    **make_valid_secret_env(),
                    "HOME": str(fake_home),
                    "GITHUB_ACTIONS": "true",
                    "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                    "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                    "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
                }
                out_dir = root / "out"
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(out_dir)],
                    bin_dir=bin_dir,
                    env_overrides=secrets,
                )
                self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
                self.assertTrue((out_dir / "Since.zip").is_file())
                self.assertTrue((out_dir / "appcast.xml").is_file())

                with zipfile.ZipFile(out_dir / "Since.zip") as zf:
                    self.assertEqual(zf.read("Since.app/Contents/embedded.provisionprofile"), profile_bytes)
                    info = plistlib.loads(zf.read("Since.app/Contents/Info.plist"))
                    self.assertEqual(info["ICloudContainerIdentifier"], DEFAULT_FAKE_CONTAINER)

                calls = self.read_calls(call_log)
                xcode_call = next(c for c in calls if c["tool"] == "xcodebuild")
                self.assertEqual(xcode_call["kv"]["CODE_SIGN_STYLE"], "Manual")
                self.assertEqual(xcode_call["kv"]["ICLOUD_CONTAINER"], DEFAULT_FAKE_CONTAINER)
                self.assertEqual(xcode_call["kv"]["SINCE_PROVISIONING_PROFILE_SPECIFIER"], DEFAULT_FAKE_PROFILE_UUID)
                self.assertNotIn("PROVISIONING_PROFILE_SPECIFIER", xcode_call["kv"])
                self.assertNotIn("-allowProvisioningUpdates", xcode_call["args"])
                self.assertEqual(
                    xcode_call["installed_profiles"].get(f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile"),
                    "0o600",
                )

                # Temporary profile removed on exit; foreign profile untouched.
                self.assertFalse((profiles_dir / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile").exists())
                self.assertEqual(foreign_profile.read_bytes(), b"FOREIGN-PROFILE-KEEP-INTACT")

                # Masking & redaction check.
                lines = res.stdout.splitlines()
                first_tool_idx = next(i for i, line in enumerate(lines) if "XCODEBUILD_LOG" in line or "archiving Since" in line)
                for expected_mask in (
                    f"::add-mask::{DEFAULT_FAKE_CONTAINER}",
                    f"::add-mask::{DEFAULT_FAKE_PROFILE_UUID}",
                    f"::add-mask::{DEFAULT_FAKE_PROFILE_NAME}",
                    f"::add-mask::{escaped_profile_name}",
                ):
                    self.assertIn(expected_mask, lines)
                    self.assertLess(lines.index(expected_mask), first_tool_idx)

                non_mask = "\n".join(line for line in lines if not line.startswith("::add-mask::")) + "\n" + res.stderr
                for sensitive in (
                    "ABCDEF1234",
                    DEFAULT_FAKE_CONTAINER,
                    DEFAULT_FAKE_PROFILE_UUID,
                    DEFAULT_FAKE_PROFILE_NAME,
                    escaped_profile_name,
                    profile_b64,
                    "FAKE-CMS-HEADER",
                ):
                    self.assertNotIn(sensitive, non_mask)

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_prebuild_profile_validation_rejects_invalid_profiles_before_build_and_apple(self):
        other_cert_der = b"FAKE-DER-DEV-ID-CERTIFICATE-OTHER-9999"
        past = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=1)
        cases = [
            ("invalid_cms", b"NOT-A-CMS-ENVELOPE", "decode"),
            ("expired_profile", make_fake_profile_bytes(expiration=past), "expired"),
            ("foreign_team", make_fake_profile_bytes(team_ids=["ZZZZZZ9999"]), "team"),
            ("provisions_all_devices_false", make_fake_profile_bytes(provisions_all_devices=False), "ProvisionsAllDevices"),
            ("provisioned_devices_present", make_fake_profile_bytes(provisioned_devices=["UDID-1234"]), "ProvisionsAllDevices"),
            ("wrong_platform", make_fake_profile_bytes(platform=("iOS",)), "macOS"),
            ("wrong_bundle_id", make_fake_profile_bytes(entitlements_overrides={"com.apple.application-identifier": "ABCDEF1234.io.darkdepot.other"}), "bundle identifier"),
            ("missing_container", make_fake_profile_bytes(entitlements_overrides={"com.apple.developer.icloud-container-identifiers": ["iCloud.com.example.other"]}), "ICLOUD_CONTAINER"),
            ("missing_cloudkit_service", make_fake_profile_bytes(entitlements_overrides={"com.apple.developer.icloud-services": ["CloudDocuments"]}), "CloudKit"),
            ("missing_production_env", make_fake_profile_bytes(entitlements_overrides={"com.apple.developer.icloud-container-environment": ["Development"]}), "Production"),
            ("missing_signing_cert", make_fake_profile_bytes(developer_certs=[other_cert_der]), "signing certificate"),
        ]

        for name, profile_bytes, expected_err in cases:
            with self.subTest(case=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                fake_home = root / "home"
                profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
                profiles_dir.mkdir(parents=True)
                foreign_profile = profiles_dir / "existing-other.provisionprofile"
                foreign_profile.write_bytes(b"KEEP-ME")

                bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(root)
                profile_b64 = base64.b64encode(profile_bytes).decode("ascii")
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
                    bin_dir=bin_dir,
                    env_overrides={
                        **make_valid_secret_env(),
                        "HOME": str(fake_home),
                        "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                        "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                        "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
                    },
                )
                self.assertNotEqual(res.returncode, 0, f"expected {name} to fail")
                self.assertIn(expected_err, res.stderr)
                calls = self.read_calls(call_log)
                self.assertFalse(any(c["tool"] == "xcodebuild" for c in calls), f"{name} must fail before xcodebuild")
                self.assertFalse(any(c["tool"] == "xcrun" for c in calls), f"{name} must fail before Apple notarization")
                self.assertTrue(any(c["tool"] == "security" and c["cmd"] == "delete-keychain" for c in calls))
                self.assertFalse((profiles_dir / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile").exists())
                self.assertEqual(foreign_profile.read_bytes(), b"KEEP-ME")
                combined = res.stdout + res.stderr
                for sensitive in ("ABCDEF1234", DEFAULT_FAKE_CONTAINER, DEFAULT_FAKE_PROFILE_UUID, DEFAULT_FAKE_PROFILE_NAME, profile_b64):
                    self.assertNotIn(sensitive, combined)

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_postbuild_icloud_verification_rejects_bad_bundle_before_notarization(self):
        base_icloud_ent = {
            "com.apple.security.app-sandbox": False,
            "com.apple.developer.icloud-container-identifiers": [DEFAULT_FAKE_CONTAINER],
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.icloud-container-environment": "Production",
        }
        icloud_cases = [
            ("missing_embedded_profile", {"embed_profile": False}, "embedded.provisionprofile"),
            ("mismatched_embedded_profile", {"embed_profile": b"DIFFERENT-PROFILE-CONTENT"}, "does not match"),
            ("two_containers", {"signed_entitlements": {**base_icloud_ent, "com.apple.developer.icloud-container-identifiers": [DEFAULT_FAKE_CONTAINER, "iCloud.com.example.extra"]}}, "ICLOUD_CONTAINER"),
            ("wrong_container", {"signed_entitlements": {**base_icloud_ent, "com.apple.developer.icloud-container-identifiers": ["iCloud.com.example.other"]}}, "ICLOUD_CONTAINER"),
            ("missing_cloudkit", {"signed_entitlements": {**base_icloud_ent, "com.apple.developer.icloud-services": ["CloudDocuments"]}}, "CloudKit"),
            ("development_env", {"signed_entitlements": {**base_icloud_ent, "com.apple.developer.icloud-container-environment": "Development"}}, "Production"),
            ("missing_env", {"signed_entitlements": {k: v for k, v in base_icloud_ent.items() if k != "com.apple.developer.icloud-container-environment"}}, "Production"),
            ("get_task_allow", {"signed_entitlements": {**base_icloud_ent, "com.apple.security.get-task-allow": True}}, "get-task-allow"),
            ("info_plist_mismatch", {"info_icloud_override": "iCloud.com.example.wrong"}, "ICloudContainerIdentifier"),
        ]
        profile_b64 = base64.b64encode(make_fake_profile_bytes()).decode("ascii")
        for name, kwargs, expected_err in icloud_cases:
            with self.subTest(case=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                fake_home = root / "home"
                profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
                profiles_dir.mkdir(parents=True)
                foreign_profile = profiles_dir / "keep-other.provisionprofile"
                foreign_profile.write_bytes(b"FOREIGN")

                bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(root, **kwargs)
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
                    bin_dir=bin_dir,
                    env_overrides={
                        **make_valid_secret_env(),
                        "HOME": str(fake_home),
                        "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                        "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                        "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
                    },
                )
                self.assertNotEqual(res.returncode, 0, f"expected {name} to fail")
                self.assertIn(expected_err, res.stderr)
                calls = self.read_calls(call_log)
                self.assertFalse(any(c["tool"] == "xcrun" for c in calls), f"{name} must stop before Apple notarization")
                self.assertFalse(any(c["tool"] == "generate_appcast" for c in calls))
                self.assertTrue(any(c["tool"] == "security" and c["cmd"] == "delete-keychain" for c in calls))
                self.assertFalse((profiles_dir / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile").exists())
                self.assertEqual(foreign_profile.read_bytes(), b"FOREIGN")

        non_icloud_cases = [
            ("non_icloud_embedded_profile", {"embed_profile": True}, "must not embed a provisioning profile"),
            ("non_icloud_entitlements", {"signed_entitlements": base_icloud_ent}, "must not include iCloud entitlement"),
            ("non_icloud_info_plist", {"info_icloud_override": DEFAULT_FAKE_CONTAINER}, "ICloudContainerIdentifier"),
        ]
        for name, kwargs, expected_err in non_icloud_cases:
            with self.subTest(case=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(root, **kwargs)
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
                    bin_dir=bin_dir,
                    env_overrides={**make_valid_secret_env(), "SPARKLE_GENERATE_APPCAST": str(sparkle_tool)},
                )
                self.assertNotEqual(res.returncode, 0, f"expected {name} to fail")
                self.assertIn(expected_err, res.stderr)
                calls = self.read_calls(call_log)
                self.assertFalse(any(c["tool"] == "xcrun" for c in calls))

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_temporary_profile_cleanup_on_errors_and_preserves_existing_profiles(self):
        profile_bytes = make_fake_profile_bytes()
        profile_b64 = base64.b64encode(profile_bytes).decode("ascii")

        for fail_step in ("xcodebuild", "notarytool"):
            with self.subTest(fail_step=fail_step):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                fake_home = root / "home"
                profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
                profiles_dir.mkdir(parents=True)
                foreign = profiles_dir / "foreign-uuid.provisionprofile"
                foreign.write_bytes(b"FOREIGN-KEEP")

                bin_dir, _, sparkle_tool = self.make_fake_toolchain(root, fail_step=fail_step)
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
                    bin_dir=bin_dir,
                    env_overrides={
                        **make_valid_secret_env(),
                        "HOME": str(fake_home),
                        "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                        "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                        "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
                    },
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertFalse((profiles_dir / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile").exists())
                self.assertEqual(foreign.read_bytes(), b"FOREIGN-KEEP")

        # Identical pre-existing profile on the Mac must be preserved (not deleted on exit).
        with self.subTest(case="identical_preexisting_preserved"):
            tmp = tempfile.TemporaryDirectory()
            self.addCleanup(tmp.cleanup)
            root = Path(tmp.name)
            fake_home = root / "home"
            profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
            profiles_dir.mkdir(parents=True)
            preexisting = profiles_dir / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile"
            preexisting.write_bytes(profile_bytes)

            bin_dir, _, sparkle_tool = self.make_fake_toolchain(root)
            res = self.run_release(
                ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
                bin_dir=bin_dir,
                env_overrides={
                    **make_valid_secret_env(),
                    "HOME": str(fake_home),
                    "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                    "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                    "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
                },
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(preexisting.read_bytes(), profile_bytes)

        # Different pre-existing file with the same UUID must not be overwritten or deleted.
        with self.subTest(case="conflicting_preexisting_refused"):
            tmp = tempfile.TemporaryDirectory()
            self.addCleanup(tmp.cleanup)
            root = Path(tmp.name)
            fake_home = root / "home"
            profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
            profiles_dir.mkdir(parents=True)
            preexisting = profiles_dir / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile"
            preexisting.write_bytes(b"DIFFERENT-EXISTING-PROFILE")

            bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(root)
            res = self.run_release(
                ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
                bin_dir=bin_dir,
                env_overrides={
                    **make_valid_secret_env(),
                    "HOME": str(fake_home),
                    "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                    "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                    "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
                },
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("refusing to overwrite", res.stderr)
            self.assertEqual(preexisting.read_bytes(), b"DIFFERENT-EXISTING-PROFILE")
            calls = self.read_calls(call_log)
            self.assertFalse(any(c["tool"] == "xcodebuild" for c in calls))

        # Another process creating a profile with the same UUID right before installation
        # (during setup_provisioning_profile) must never have its file removed on exit.
        for race_name, peer_bytes, expect_ok in (
            ("concurrent_conflicting_before_install", b"PEER-PROCESS-PROFILE", False),
            ("concurrent_identical_before_install", profile_bytes, True),
        ):
            with self.subTest(case=race_name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                fake_home = root / "home"
                profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
                profiles_dir.mkdir(parents=True)
                target = profiles_dir / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile"

                bin_dir, _, sparkle_tool = self.make_fake_toolchain(root, create_profile_on_cms=peer_bytes)
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
                    bin_dir=bin_dir,
                    env_overrides={
                        **make_valid_secret_env(),
                        "HOME": str(fake_home),
                        "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                        "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                        "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
                    },
                )
                if expect_ok:
                    self.assertEqual(res.returncode, 0, res.stderr)
                else:
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("refusing to overwrite", res.stderr)
                self.assertTrue(target.is_file(), f"{race_name}: peer profile must remain in place")
                self.assertEqual(target.read_bytes(), peer_bytes)

        # Another process replacing the profile with the same UUID during the release run
        # (new inode) must remain in place when this release cleans up on success or failure.
        for fail_step in (None, "notarytool"):
            with self.subTest(case=f"replaced_by_other_process_during_build_{fail_step or 'ok'}"):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name)
                fake_home = root / "home"
                profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
                profiles_dir.mkdir(parents=True)
                target = profiles_dir / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile"
                peer_bytes = b"REPLACED-BY-ANOTHER-PROCESS-DURING-RELEASE"

                bin_dir, _, sparkle_tool = self.make_fake_toolchain(
                    root,
                    fail_step=fail_step,
                    replace_profile_during_build=peer_bytes,
                )
                res = self.run_release(
                    ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out")],
                    bin_dir=bin_dir,
                    env_overrides={
                        **make_valid_secret_env(),
                        "HOME": str(fake_home),
                        "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                        "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                        "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
                    },
                )
                if fail_step is None:
                    self.assertEqual(res.returncode, 0, res.stderr)
                else:
                    self.assertNotEqual(res.returncode, 0)
                self.assertTrue(target.is_file(), "profile created by another process during release must stay in place")
                self.assertEqual(target.read_bytes(), peer_bytes)

    @unittest.skipUnless(HAS_MACOS_TOOLS, "requires macOS ditto and PlistBuddy")
    def test_fake_xcodebuild_never_lists_provisioning_profiles_directory(self):
        # Default test environment must isolate HOME from the host Mac.
        default_env = self.make_minimal_env()
        self.assertNotEqual(Path(default_env["HOME"]).resolve(), Path(os.environ.get("HOME", "")).resolve())

        # Non-iCloud build must not touch Provisioning Profiles even if it is unreadable/unsearchable.
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        fake_home = root / "home-non-icloud"
        profiles_dir = fake_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
        profiles_dir.mkdir(parents=True)
        (profiles_dir / "host-real-profile.provisionprofile").write_bytes(b"HOST-PROFILE")
        profiles_dir.chmod(0o000)
        self.addCleanup(lambda: profiles_dir.chmod(0o700))

        non_icloud_root = root / "non-icloud"
        non_icloud_root.mkdir()
        bin_dir, call_log, sparkle_tool = self.make_fake_toolchain(non_icloud_root)
        res = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out1")],
            bin_dir=bin_dir,
            env_overrides={
                **make_valid_secret_env(),
                "HOME": str(fake_home),
                "SPARKLE_GENERATE_APPCAST": str(sparkle_tool),
            },
        )
        self.assertEqual(res.returncode, 0, f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        xcode_call = next(c for c in self.read_calls(call_log) if c["tool"] == "xcodebuild")
        self.assertEqual(xcode_call["installed_profiles"], {})

        # iCloud build must only look up the requested profile UUID directly, never list the directory.
        icloud_home = root / "home-icloud"
        icloud_profiles = icloud_home / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles"
        icloud_profiles.mkdir(parents=True)
        foreign = icloud_profiles / "host-foreign-profile.provisionprofile"
        foreign.write_bytes(b"HOST-FOREIGN")
        # 0o300 (wx only, no read): direct path open/stat/unlink works, but iterdir()/readdir() raises PermissionError.
        icloud_profiles.chmod(0o300)
        self.addCleanup(lambda: icloud_profiles.chmod(0o700))

        icloud_root = root / "icloud"
        icloud_root.mkdir()
        bin_dir2, call_log2, sparkle_tool2 = self.make_fake_toolchain(icloud_root)
        profile_b64 = base64.b64encode(make_fake_profile_bytes()).decode("ascii")
        res2 = self.run_release(
            ["--tag", "v1.2.3", "--build-number", "42", "--repo", "acme/since", "--output-dir", str(root / "out2")],
            bin_dir=bin_dir2,
            env_overrides={
                **make_valid_secret_env(),
                "HOME": str(icloud_home),
                "ICLOUD_CONTAINER": DEFAULT_FAKE_CONTAINER,
                "DEVELOPER_ID_PROFILE_BASE64": profile_b64,
                "SPARKLE_GENERATE_APPCAST": str(sparkle_tool2),
            },
        )
        self.assertEqual(res2.returncode, 0, f"STDOUT:\n{res2.stdout}\nSTDERR:\n{res2.stderr}")
        xcode_call2 = next(c for c in self.read_calls(call_log2) if c["tool"] == "xcodebuild")
        self.assertEqual(
            xcode_call2["installed_profiles"],
            {f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile": "0o600"},
        )
        self.assertEqual(foreign.read_bytes(), b"HOST-FOREIGN")
        self.assertFalse((icloud_profiles / f"{DEFAULT_FAKE_PROFILE_UUID}.provisionprofile").exists())


    @unittest.skipUnless(HAS_YAML_PARSER, "requires Ruby or PyYAML to parse workflow YAML")
    def test_release_hold_keeps_signed_release_as_draft_and_skips_publish(self):
        data = parse_yaml_file(RELEASE_WORKFLOW)
        steps = data["jobs"]["release"]["steps"]
        draft_idx = next(i for i, s in enumerate(steps) if "--draft" in s.get("run", "") and "gh release create" in s.get("run", ""))
        hold_steps = [s for s in steps if "RELEASE_HOLD == 'true'" in str(s.get("if", ""))]
        self.assertEqual(len(hold_steps), 1, "release.yml must have a step reporting RELEASE_HOLD=true")
        publish_step = steps[-1]
        self.assertIn("--draft=false", publish_step["run"])
        self.assertEqual(publish_step.get("if"), "vars.RELEASE_HOLD != 'true'")
        self.assertEqual(publish_step.get("env", {}).get("RELEASE_HOLD"), "${{ vars.RELEASE_HOLD }}")
        self.assertGreater(steps.index(hold_steps[0]), draft_idx)

        # Dry-run the publish step script with fake gh/release.sh:
        # 1) With RELEASE_HOLD=true, neither check-latest nor gh release edit runs.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            calls_log = root / "calls.log"
            write_executable(bin_dir / "gh", f"#!/bin/sh\necho \"gh $*\" >> '{calls_log}'\n")
            fake_repo = root / "repo"
            (fake_repo / "script").mkdir(parents=True)
            write_executable(fake_repo / "script" / "release.sh", f"#!/bin/sh\necho \"release.sh $*\" >> '{calls_log}'\n")

            res_held = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", publish_step["run"]],
                cwd=str(fake_repo),
                env=self.make_minimal_env(bin_dir, {
                    "GH_TOKEN": "fake",
                    "RELEASE_TAG": "v1.2.0",
                    "GITHUB_RUN_NUMBER": "42",
                    "GITHUB_REPOSITORY": "acme/since",
                    "RELEASE_HOLD": "true",
                }),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res_held.returncode, 0, res_held.stderr)
            self.assertIn("skipping publish", res_held.stdout)
            self.assertFalse(calls_log.exists(), "Publish commands must not run when RELEASE_HOLD=true")

            # 2) Without RELEASE_HOLD, both check-latest and gh release edit --draft=false --latest run.
            res_pub = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", publish_step["run"]],
                cwd=str(fake_repo),
                env=self.make_minimal_env(bin_dir, {
                    "GH_TOKEN": "fake",
                    "RELEASE_TAG": "v1.2.0",
                    "GITHUB_RUN_NUMBER": "42",
                    "GITHUB_REPOSITORY": "acme/since",
                }),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res_pub.returncode, 0, res_pub.stderr)
            logged = calls_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(logged), 2, logged)
            self.assertIn("--check-latest", logged[0])
            self.assertIn("gh release edit v1.2.0 --draft=false --latest", logged[1])

        # RELEASING.md must document RELEASE_HOLD and the permanent identifiers.
        doc = RELEASING_DOC.read_text(encoding="utf-8")
        self.assertIn("RELEASE_HOLD", doc)
        self.assertIn("io.darkdepot.since", doc)
        self.assertIn("iCloud.io.darkdepot.since", doc)

if __name__ == "__main__":
    unittest.main()
