#!/usr/bin/env bash
# Build Since Dev with commit identity, run the three macOS UI verification scenarios
# (Feed, Meeting, Promises) against isolated synthetic data, and export one MP4 per scenario.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
PROJECT="$REPO_ROOT/App/Since.xcodeproj"

WORKSPACE=""
OUTPUT_DIR=""
KEEP_WORKSPACE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --workspace)
      WORKSPACE="$2"
      shift 2
      ;;
    --output)
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --keep-workspace)
      KEEP_WORKSPACE=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: bash App/scripts/qa-since.sh [--workspace <dir>] [--output <dir>] [--keep-workspace]

Builds Since Dev and SinceUITests (scheme SinceUITests), runs the Feed, Meeting, and
Promises scenarios with isolated synthetic data, verifies the readiness file, and
exports feed.mp4, meeting.mp4, and promises.mp4 into <output>/videos/.
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

BASE_TMP="${TMPDIR:-/tmp}"
CREATED_WORKSPACE=0
if [ -z "$WORKSPACE" ]; then
  if [ -n "${QA_WORKSPACE:-}" ]; then
    WORKSPACE="$QA_WORKSPACE"
  else
    WORKSPACE="$(mktemp -d "${BASE_TMP%/}/since-qa-ws-XXXXXX")"
    CREATED_WORKSPACE=1
  fi
fi
mkdir -p "$WORKSPACE"

# Default output directory matches qa.ready.command in .agents/mono.config.json.
if [ -z "$OUTPUT_DIR" ]; then
  if [ -n "${QA_OUTPUT_DIR:-}" ]; then
    OUTPUT_DIR="$QA_OUTPUT_DIR"
  else
    OUTPUT_DIR="${BASE_TMP%/}/since-qa-output"
  fi
fi

# Never delete or overwrite foreign files in a caller-provided output directory.
OUTPUT_MARKER="$OUTPUT_DIR/.since-qa-output"
OUTPUT_MARKER_CONTENT="since-qa-output-directory"
if [ -e "$OUTPUT_DIR" ]; then
  if [ ! -d "$OUTPUT_DIR" ] || [ -L "$OUTPUT_DIR" ]; then
    echo "Refusing output path (not a regular directory): $OUTPUT_DIR" >&2
    exit 2
  fi
  if [ -n "$(ls -A "$OUTPUT_DIR")" ]; then
    if [ ! -f "$OUTPUT_MARKER" ] || [ -L "$OUTPUT_MARKER" ] || [ "$(cat "$OUTPUT_MARKER")" != "$OUTPUT_MARKER_CONTENT" ]; then
      echo "Refusing non-empty foreign output directory: $OUTPUT_DIR" >&2
      exit 2
    fi
  fi
fi
COMMIT="${SINCE_BUILD_COMMIT:-$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo "")}"
if [ -z "$COMMIT" ]; then
  echo "Unable to determine build commit SHA (set SINCE_BUILD_COMMIT or run inside a git checkout)." >&2
  exit 2
fi

mkdir -p "$OUTPUT_DIR"
printf '%s\n' "$OUTPUT_MARKER_CONTENT" > "$OUTPUT_MARKER"

DERIVED_DATA="$WORKSPACE/DerivedData"
RUN_DIR="$(mktemp -d "$WORKSPACE/run-XXXXXX")"
# Short root under /private/tmp outside ~/Library (sandboxed XCUITest runner cannot create folders
# outside its container, and agent.sock enforces a 104-byte Unix socket path limit).
QA_ROOT="$(mktemp -d /private/tmp/sqa-XXXXXX)"
RESULT_BUNDLE="$RUN_DIR/result.xcresult"
ATTACHMENTS_DIR="$RUN_DIR/attachments"
VIDEOS_DIR="$OUTPUT_DIR/videos"
READY_OUT="$OUTPUT_DIR/ready.json"

cleanup() {
  rm -rf "$QA_ROOT" "$RUN_DIR"
  if [ "$KEEP_WORKSPACE" -eq 0 ] && [ "$CREATED_WORKSPACE" -eq 1 ]; then
    rm -rf "$WORKSPACE"
  fi
}
trap cleanup EXIT

# The signing team stays outside the repository. Without this file, set a team in Xcode.
LOCAL_SIGNING="${SINCE_SIGNING_XCCONFIG:-$HOME/.config/since/LocalSigning.xcconfig}"
SIGNING_ARGS=()
if [ -f "$LOCAL_SIGNING" ]; then
  SIGNING_ARGS=(-xcconfig "$LOCAL_SIGNING")
fi

echo "Building SinceUITests for commit $COMMIT..."
xcodebuild build-for-testing \
  ${SIGNING_ARGS[@]+"${SIGNING_ARGS[@]}"} \
  -project "$PROJECT" \
  -scheme SinceUITests \
  -configuration Debug \
  -destination "platform=macOS" \
  -skipMacroValidation \
  -derivedDataPath "$DERIVED_DATA" \
  SINCE_BUILD_COMMIT="$COMMIT"

echo "Running Feed, Meeting, and Promises scenarios..."
# Per `man xcodebuild`, TEST_RUNNER_* must be passed as environment variables before xcodebuild.
TEST_RUNNER_SINCE_QA_ROOT="$QA_ROOT" \
TEST_RUNNER_SINCE_QA_EXPECTED_COMMIT="$COMMIT" \
xcodebuild test-without-building \
  -project "$PROJECT" \
  -scheme SinceUITests \
  -configuration Debug \
  -destination "platform=macOS" \
  -derivedDataPath "$DERIVED_DATA" \
  -resultBundlePath "$RESULT_BUNDLE" \
  -only-testing:SinceUITests/SinceUITests/testFeedScenario \
  -only-testing:SinceUITests/SinceUITests/testMeetingScenario \
  -only-testing:SinceUITests/SinceUITests/testPromisesScenario

echo "Exporting screen recordings from $RESULT_BUNDLE..."
mkdir -p "$ATTACHMENTS_DIR" "$VIDEOS_DIR"
xcrun xcresulttool export attachments \
  --path "$RESULT_BUNDLE" \
  --output-path "$ATTACHMENTS_DIR"

python3 - "$QA_ROOT" "$ATTACHMENTS_DIR" "$VIDEOS_DIR" "$READY_OUT" "$COMMIT" <<'PY'
import json
import os
import pathlib
import shutil
import sys

qa_root = pathlib.Path(sys.argv[1])
attachments_dir = pathlib.Path(sys.argv[2])
videos_dir = pathlib.Path(sys.argv[3])
ready_out_path = pathlib.Path(sys.argv[4])
expected_commit = sys.argv[5]

scenarios = {
    "testFeedScenario": "feed.mp4",
    "testMeetingScenario": "meeting.mp4",
    "testPromisesScenario": "promises.mp4",
}

ready_files = sorted(qa_root.glob("*/ready.json"))
if len(ready_files) != len(scenarios):
    sys.exit(f"Expected {len(scenarios)} readiness files under {qa_root}, found {len(ready_files)}")

verified_ready = None
verified_ready_path = None
for ready_path in ready_files:
    ready = json.loads(ready_path.read_text(encoding="utf-8"))
    for field in ("app", "bundleIdentifier", "version", "build", "commit"):
        if not str(ready.get(field, "")).strip():
            sys.exit(f"Readiness file {ready_path} missing required field: {field}")
    if ready["bundleIdentifier"] != "io.darkdepot.since.dev":
        sys.exit(f"Unexpected bundleIdentifier in {ready_path}: {ready['bundleIdentifier']}")
    if ready["commit"] != expected_commit:
        sys.exit(f"Readiness commit mismatch in {ready_path}: got {ready['commit']}, expected {expected_commit}")
    verified_ready = ready
    verified_ready_path = ready_path

manifest_path = attachments_dir / "manifest.json"
if not manifest_path.is_file():
    sys.exit(f"Missing xcresulttool attachments manifest: {manifest_path}")
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
if not isinstance(manifest, list):
    sys.exit(f"Unexpected attachments manifest format in {manifest_path}")

found = {}
for entry in manifest:
    test_id = str(entry.get("testIdentifier", ""))
    for test_name, target_name in scenarios.items():
        if test_name in test_id:
            mp4s = []
            for att in entry.get("attachments", []):
                exported = str(att.get("exportedFileName", ""))
                if exported.lower().endswith(".mp4"):
                    candidate = attachments_dir / exported
                    if candidate.is_file() and candidate.stat().st_size > 0:
                        mp4s.append(candidate)
            if len(mp4s) != 1:
                sys.exit(f"Expected exactly 1 non-empty MP4 for {test_id}, found {len(mp4s)}")
            if target_name in found:
                sys.exit(f"Duplicate manifest entry for scenario {test_name}")
            found[target_name] = mp4s[0]

missing = [name for name in scenarios.values() if name not in found]
if missing:
    sys.exit(f"Missing manifest-attributed MP4 videos for scenarios: {', '.join(missing)}")

for target_name, src in sorted(found.items()):
    dst = videos_dir / target_name
    tmp = videos_dir / f".{target_name}.{os.getpid()}.tmp"
    shutil.copy2(src, tmp)
    os.replace(tmp, dst)
    print(f"video: {dst} ({dst.stat().st_size} bytes)")

tmp_ready = ready_out_path.with_name(f".ready.{os.getpid()}.tmp")
shutil.copy2(verified_ready_path, tmp_ready)
os.replace(tmp_ready, ready_out_path)
print(
    f"ready: {ready_out_path} "
    f"(version={verified_ready['version']} build={verified_ready['build']} commit={verified_ready['commit']})"
)
PY
