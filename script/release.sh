#!/usr/bin/env bash
# Build, sign, notarize, package, and generate the Sparkle appcast for Since.
# Run with --unsigned for local builds without Apple or Sparkle secrets.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

UNSIGNED=0
CHECK_LATEST=0
TAG="${RELEASE_TAG:-${GITHUB_REF_NAME:-}}"
BUILD_NUMBER="${GITHUB_RUN_NUMBER:-}"
REPO="${GITHUB_REPOSITORY:-}"
OUTPUT_DIR=""
DERIVED_DATA_PATH=""
OWNED_DERIVED_DATA=0

WORK_DIR=""
KEYCHAIN_PATH=""
KEYCHAIN_CREATED=0
PREVIOUS_KEYCHAINS=()
SIGNING_IDENTITY=""
SIGNING_SUBJECT=""
SIGNING_IDENTITY_HASH=""
APP_BUNDLE_ID="io.darkdepot.since"
ICLOUD_SYNC_ENABLED=0
PROFILE_FILE=""
PROFILE_UUID=""
PROFILE_NAME=""
INSTALLED_PROFILE_PATH=""
INSTALLED_PROFILE_DEV=""
INSTALLED_PROFILE_INO=""

usage() {
  cat <<'EOF'
Usage: script/release.sh [options]

Options:
  --tag <vX.Y.Z>         Release tag (default: $RELEASE_TAG or $GITHUB_REF_NAME)
  --build-number <N>     Positive integer CFBundleVersion (default: $GITHUB_RUN_NUMBER; defaults to 1 with --unsigned)
  --repo <owner/repo>    GitHub repository slug (default: $GITHUB_REPOSITORY; required when signing)
  --output-dir <dir>     Output directory for Since.zip (and appcast.xml when signing)
  --derived-data <dir>   Optional Xcode DerivedData directory
  --unsigned             Build an unsigned Release archive and Since.zip without secrets
  --check-latest         Verify tag and build number are strictly newer than latest published GitHub Release
  -h, --help             Show this help message
EOF
}

die() {
  printf 'release.sh: error: %s\n' "$*" >&2
  exit 1
}

mask_ci_value() {
  local value="$1"
  if [ "${GITHUB_ACTIONS:-}" = "true" ] && [ -n "$value" ]; then
    printf '::add-mask::%s\n' "$value"
    local escaped_spaces
    escaped_spaces="$(printf '%s' "$value" | sed 's/ /\\ /g')"
    if [ "$escaped_spaces" != "$value" ]; then
      printf '::add-mask::%s\n' "$escaped_spaces"
    fi
    local escaped_shell
    escaped_shell="$(printf '%s' "$value" | sed 's/\([ ()]\)/\\\1/g')"
    if [ "$escaped_shell" != "$value" ] && [ "$escaped_shell" != "$escaped_spaces" ]; then
      printf '::add-mask::%s\n' "$escaped_shell"
    fi
  fi
}

run_redacted() {
  if [ "$UNSIGNED" -eq 1 ]; then
    "$@" </dev/null
    return $?
  fi
  REDACT_IDENTITY="${SIGNING_IDENTITY:-}" \
  REDACT_SUBJECT="${SIGNING_SUBJECT:-}" \
  REDACT_TEAM_ID="${APPLE_TEAM_ID:-}" \
  REDACT_ICLOUD_CONTAINER="${ICLOUD_CONTAINER:-}" \
  REDACT_PROFILE_UUID="${PROFILE_UUID:-}" \
  REDACT_PROFILE_NAME="${PROFILE_NAME:-}" \
  python3 -c '
import os, re, subprocess, sys, threading

profile_uuid = os.environ.get("REDACT_PROFILE_UUID", "")
needles = sorted(
    {
        v for v in (
            os.environ.get("REDACT_IDENTITY", ""),
            os.environ.get("REDACT_SUBJECT", ""),
            os.environ.get("REDACT_TEAM_ID", ""),
            os.environ.get("REDACT_ICLOUD_CONTAINER", ""),
            profile_uuid,
            profile_uuid.lower(),
            profile_uuid.upper(),
            os.environ.get("REDACT_PROFILE_NAME", ""),
        ) if v
    },
    key=len,
    reverse=True,
)

def build_pattern(value):
    parts = []
    for ch in value:
        if ch == "\\":
            parts.append(r"\\+")
        elif not ch.isalnum():
            parts.append(r"\\*" + re.escape(ch))
        else:
            parts.append(re.escape(ch))
    return "".join(parts)

pattern = re.compile("|".join(build_pattern(n) for n in needles)) if needles else None

def scrub(text):
    return pattern.sub("[REDACTED]", text) if pattern is not None else text

def pump(src, dst):
    try:
        while True:
            raw = src.readline()
            if not raw:
                break
            dst.write(scrub(raw.decode("utf-8", errors="replace")))
            dst.flush()
    finally:
        src.close()

proc = subprocess.Popen(
    sys.argv[1:],
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
t_out = threading.Thread(target=pump, args=(proc.stdout, sys.stdout))
t_err = threading.Thread(target=pump, args=(proc.stderr, sys.stderr))
t_out.start()
t_err.start()
rc = proc.wait()
t_out.join()
t_err.join()
sys.exit(rc if rc >= 0 else 128 - rc)
' "$@"
}

cleanup() {
  local exit_code=$?
  set +e
  if [ -n "$INSTALLED_PROFILE_PATH" ] && [ -n "$INSTALLED_PROFILE_DEV" ] && [ -n "$INSTALLED_PROFILE_INO" ]; then
    INSTALLED_PROFILE_PATH="$INSTALLED_PROFILE_PATH" \
    INSTALLED_PROFILE_DEV="$INSTALLED_PROFILE_DEV" \
    INSTALLED_PROFILE_INO="$INSTALLED_PROFILE_INO" \
    python3 -c '
import os, stat
path = os.environ["INSTALLED_PROFILE_PATH"]
expected_dev = int(os.environ["INSTALLED_PROFILE_DEV"])
expected_ino = int(os.environ["INSTALLED_PROFILE_INO"])
try:
    st = os.lstat(path)
except FileNotFoundError:
    raise SystemExit(0)
if stat.S_ISREG(st.st_mode) and st.st_dev == expected_dev and st.st_ino == expected_ino:
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
' >/dev/null 2>&1 || true
  fi
  if [ "$KEYCHAIN_CREATED" -eq 1 ]; then
    if [ "${#PREVIOUS_KEYCHAINS[@]}" -gt 0 ]; then
      security list-keychains -d user -s "${PREVIOUS_KEYCHAINS[@]}" >/dev/null 2>&1 || true
    fi
    if [ -n "$KEYCHAIN_PATH" ]; then
      security delete-keychain "$KEYCHAIN_PATH" >/dev/null 2>&1 || true
      rm -f "$KEYCHAIN_PATH"
    fi
  fi
  if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
  if [ "$OWNED_DERIVED_DATA" -eq 1 ] && [ -n "$DERIVED_DATA_PATH" ] && [ -d "$DERIVED_DATA_PATH" ]; then
    rm -rf "$DERIVED_DATA_PATH"
  fi
  exit "$exit_code"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

while [ "$#" -gt 0 ]; do
  case "$1" in
    --unsigned)
      UNSIGNED=1
      shift
      ;;
    --check-latest)
      CHECK_LATEST=1
      shift
      ;;
    --tag)
      [ "$#" -ge 2 ] || die "--tag requires a value"
      TAG="$2"
      shift 2
      ;;
    --build-number)
      [ "$#" -ge 2 ] || die "--build-number requires a value"
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --repo)
      [ "$#" -ge 2 ] || die "--repo requires a value"
      REPO="$2"
      shift 2
      ;;
    --output-dir)
      [ "$#" -ge 2 ] || die "--output-dir requires a value"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --derived-data)
      [ "$#" -ge 2 ] || die "--derived-data requires a value"
      DERIVED_DATA_PATH="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

if [ "$UNSIGNED" -eq 1 ] && [ -z "$BUILD_NUMBER" ]; then
  BUILD_NUMBER="1"
fi

if [ -z "$OUTPUT_DIR" ]; then
  OUTPUT_DIR="$REPO_ROOT/dist"
fi

validate_inputs() {
  if [ -z "$TAG" ]; then
    die "release tag is required (expected vMAJOR.MINOR.PATCH, e.g. v1.2.3)"
  fi
  if ! [[ "$TAG" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    die "invalid release tag '${TAG}': expected exact format vMAJOR.MINOR.PATCH (e.g. v1.2.3)"
  fi
  VERSION="${TAG#v}"

  if [ -z "$BUILD_NUMBER" ] || ! [[ "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]; then
    die "invalid build number '${BUILD_NUMBER}': expected a positive integer"
  fi

  if [ "$UNSIGNED" -eq 1 ]; then
    return 0
  fi

  if [ -z "$REPO" ] || ! [[ "$REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    die "invalid or missing repository slug '${REPO}': expected owner/repo"
  fi

  if [ "$CHECK_LATEST" -eq 1 ]; then
    return 0
  fi

  local missing=()
  local var_name
  for var_name in \
    DEVELOPER_ID_CERTIFICATE_P12_BASE64 \
    DEVELOPER_ID_CERTIFICATE_PASSWORD \
    APPLE_TEAM_ID \
    APP_STORE_CONNECT_API_KEY_P8_BASE64 \
    APP_STORE_CONNECT_API_KEY_ID \
    APP_STORE_CONNECT_API_ISSUER_ID \
    SPARKLE_PRIVATE_ED_KEY \
    SPARKLE_PUBLIC_ED_KEY
  do
    if [ -z "${!var_name:-}" ]; then
      missing+=("$var_name")
    fi
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    local joined
    joined="$(IFS=", "; printf '%s' "${missing[*]}")"
    die "missing required release secret(s): ${joined}"
  fi

  if ! [[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
    die "APPLE_TEAM_ID must be a 10-character uppercase alphanumeric Apple Team ID"
  fi
  mask_ci_value "$APPLE_TEAM_ID"

  if ! python3 -c '
import base64, os, sys
raw = os.environ["SPARKLE_PUBLIC_ED_KEY"].strip()
try:
    decoded = base64.b64decode(raw, validate=True)
except Exception:
    sys.exit(1)
if len(decoded) != 32:
    sys.exit(1)
'; then
    die "SPARKLE_PUBLIC_ED_KEY must be a valid 32-byte base64 Ed25519 public key"
  fi

  if ! python3 -c '
import base64, os, sys
raw = os.environ["SPARKLE_PRIVATE_ED_KEY"]
if "\n" in raw.strip() or "\r" in raw.strip():
    sys.exit(1)
try:
    decoded = base64.b64decode(raw.strip(), validate=True)
except Exception:
    sys.exit(1)
if len(decoded) < 32:
    sys.exit(1)
'; then
    die "SPARKLE_PRIVATE_ED_KEY must be a single-line base64 Ed25519 private key"
  fi

  local has_icloud_container=0 has_profile=0
  if [ -n "${ICLOUD_CONTAINER:-}" ]; then
    has_icloud_container=1
    mask_ci_value "$ICLOUD_CONTAINER"
  fi
  if [ -n "${DEVELOPER_ID_PROFILE_BASE64:-}" ]; then
    has_profile=1
  fi
  if [ "$has_icloud_container" -ne "$has_profile" ]; then
    die "ICLOUD_CONTAINER and DEVELOPER_ID_PROFILE_BASE64 must either both be set or both be unset"
  fi
  if [ "$has_icloud_container" -eq 1 ]; then
    ICLOUD_SYNC_ENABLED=1
    if ! python3 -c '
import os, sys
raw = os.environ.get("ICLOUD_CONTAINER", "")
if raw != raw.strip() or not raw.startswith("iCloud.") or "$(" in raw:
    sys.exit(1)
suffix = raw[len("iCloud."):]
if not suffix or suffix.startswith(".") or suffix.endswith(".") or ".." in suffix:
    sys.exit(1)
if not all(ch.isascii() and (ch.isalnum() or ch in ".-") for ch in suffix):
    sys.exit(1)
'; then
      die "ICLOUD_CONTAINER must be a valid iCloud container identifier (expected iCloud.<reverse-dns>)"
    fi
    if ! python3 -c '
import base64, os, sys
raw = "".join(os.environ.get("DEVELOPER_ID_PROFILE_BASE64", "").split())
if not raw:
    sys.exit(1)
try:
    decoded = base64.b64decode(raw, validate=True)
except Exception:
    sys.exit(1)
if not decoded:
    sys.exit(1)
'; then
      die "DEVELOPER_ID_PROFILE_BASE64 must be valid non-empty base64"
    fi
  fi
}

decode_secret_base64_to_file() {
  local env_var="$1"
  local dest_path="$2"
  (
    umask 077
    SECRET_ENV_VAR="$env_var" DEST_PATH="$dest_path" python3 -c '
import base64, os, sys
name = os.environ["SECRET_ENV_VAR"]
dest = os.environ["DEST_PATH"]
raw = "".join(os.environ[name].split())
try:
    data = base64.b64decode(raw, validate=True)
except Exception:
    sys.stderr.write(f"release.sh: error: {name} is not valid base64\n")
    sys.exit(1)
fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "wb") as handle:
    handle.write(data)
'
  )
}

setup_signing_keychain() {
  local p12_path="$WORK_DIR/signing.p12"
  local keychain_password
  keychain_password="$(openssl rand -hex 32)"
  KEYCHAIN_PATH="$WORK_DIR/signing.keychain-db"

  decode_secret_base64_to_file "DEVELOPER_ID_CERTIFICATE_P12_BASE64" "$p12_path"

  local line cleaned
  while IFS= read -r line; do
    cleaned="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//')"
    if [ -n "$cleaned" ]; then
      PREVIOUS_KEYCHAINS+=("$cleaned")
    fi
  done < <(security list-keychains -d user)

  KEYCHAIN_CREATED=1
  security create-keychain -p "$keychain_password" "$KEYCHAIN_PATH"
  security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
  security unlock-keychain -p "$keychain_password" "$KEYCHAIN_PATH"
  if [ "${#PREVIOUS_KEYCHAINS[@]}" -gt 0 ]; then
    security list-keychains -d user -s "$KEYCHAIN_PATH" "${PREVIOUS_KEYCHAINS[@]}"
  else
    security list-keychains -d user -s "$KEYCHAIN_PATH"
  fi

  run_redacted security import "$p12_path" \
    -k "$KEYCHAIN_PATH" \
    -P "$DEVELOPER_ID_CERTIFICATE_PASSWORD" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null
  rm -f "$p12_path"

  run_redacted security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$KEYCHAIN_PATH" >/dev/null

  local identities_output identity_meta
  identities_output="$(security find-identity -v -p codesigning "$KEYCHAIN_PATH")"
  identity_meta="$(printf '%s\n' "$identities_output" | APPLE_TEAM_ID="$APPLE_TEAM_ID" python3 -c '
import os, re, sys
team_id = os.environ["APPLE_TEAM_ID"]
matches = []
for line in sys.stdin:
    m = re.search(r"([0-9A-Fa-f]{40})\s+\"(Developer ID Application:[^\"]+)\"", line)
    if m:
        cert_hash = m.group(1).upper()
        name = m.group(2)
        if f"({team_id})" in name:
            matches.append((name, cert_hash))
if len(matches) != 1:
    sys.stderr.write(
        f"release.sh: error: expected exactly one Developer ID Application identity for the configured APPLE_TEAM_ID, found {len(matches)}\n"
    )
    sys.exit(1)
identity, cert_hash = matches[0]
subject = ""
sub_match = re.match(r"^Developer ID Application:\s*(.+?)\s*\(" + re.escape(team_id) + r"\)$", identity)
if sub_match and len(sub_match.group(1).strip()) >= 3:
    subject = sub_match.group(1).strip()
print(identity + "\t" + cert_hash + "\t" + subject)
')"
  IFS=$'\t' read -r SIGNING_IDENTITY SIGNING_IDENTITY_HASH SIGNING_SUBJECT <<< "$identity_meta"
  mask_ci_value "$SIGNING_IDENTITY"
  mask_ci_value "$SIGNING_SUBJECT"
  printf 'release.sh: loaded Developer ID Application signing identity\n'
}

setup_provisioning_profile() {
  PROFILE_FILE="$WORK_DIR/signing.provisionprofile"
  local profile_plist="$WORK_DIR/profile.plist"
  local signing_certs_pem="$WORK_DIR/signing-certs.pem"

  decode_secret_base64_to_file "DEVELOPER_ID_PROFILE_BASE64" "$PROFILE_FILE"

  if ! ( umask 077; security cms -D -i "$PROFILE_FILE" -o "$profile_plist" >/dev/null 2>&1 ); then
    die "failed to decode DEVELOPER_ID_PROFILE_BASE64 as a signed provisioning profile"
  fi

  if ! ( umask 077; security find-certificate -a -p "$KEYCHAIN_PATH" > "$signing_certs_pem" 2>/dev/null ); then
    die "failed to read Developer ID certificate from temporary keychain"
  fi

  local profile_meta
  profile_meta="$(
    PROFILE_PLIST="$profile_plist" \
    SIGNING_CERTS_PEM="$signing_certs_pem" \
    APPLE_TEAM_ID="$APPLE_TEAM_ID" \
    ICLOUD_CONTAINER="$ICLOUD_CONTAINER" \
    APP_BUNDLE_ID="$APP_BUNDLE_ID" \
    SIGNING_IDENTITY_HASH="$SIGNING_IDENTITY_HASH" \
    python3 -c '
import base64, datetime, hashlib, os, plistlib, re, sys

def fail(msg):
    sys.stderr.write(f"release.sh: error: {msg}\n")
    sys.exit(1)

try:
    with open(os.environ["PROFILE_PLIST"], "rb") as fh:
        profile = plistlib.load(fh)
except Exception:
    fail("decoded provisioning profile is not a valid plist")

if not isinstance(profile, dict):
    fail("decoded provisioning profile plist must be a dictionary")

uuid_val = profile.get("UUID")
if not isinstance(uuid_val, str) or not re.fullmatch(
    r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}",
    uuid_val,
):
    fail("provisioning profile is missing a valid UUID")

name_val = profile.get("Name")
if not isinstance(name_val, str) or not name_val.strip() or any(ch in name_val for ch in ("\r", "\n", "\t", "\x00")):
    fail("provisioning profile is missing a valid Name")

expiration = profile.get("ExpirationDate")
if not isinstance(expiration, datetime.datetime):
    fail("provisioning profile is missing ExpirationDate")
if expiration.tzinfo is None:
    expiration = expiration.replace(tzinfo=datetime.timezone.utc)
if expiration <= datetime.datetime.now(datetime.timezone.utc):
    fail("provisioning profile is expired")

team_id = os.environ["APPLE_TEAM_ID"]
teams = profile.get("TeamIdentifier")
if not isinstance(teams, list) or team_id not in teams:
    fail("provisioning profile team does not match APPLE_TEAM_ID")

if profile.get("ProvisionsAllDevices") is not True or profile.get("ProvisionedDevices"):
    fail("provisioning profile must be a Developer ID profile (ProvisionsAllDevices=true)")

platform = profile.get("Platform")
if platform is not None and (not isinstance(platform, list) or "OSX" not in platform):
    fail("provisioning profile is not for macOS")

ent = profile.get("Entitlements")
if not isinstance(ent, dict):
    fail("provisioning profile is missing Entitlements")

ent_team = ent.get("com.apple.developer.team-identifier")
if ent_team is not None and ent_team != team_id:
    fail("provisioning profile team entitlement does not match APPLE_TEAM_ID")

bundle_id = os.environ["APP_BUNDLE_ID"]
expected_app_id = f"{team_id}.{bundle_id}"
if ent.get("com.apple.application-identifier") != expected_app_id:
    fail("provisioning profile application identifier does not match the release bundle identifier")

expected_container = os.environ["ICLOUD_CONTAINER"]
containers = ent.get("com.apple.developer.icloud-container-identifiers")
if not isinstance(containers, list) or expected_container not in containers:
    fail("provisioning profile does not allow the configured ICLOUD_CONTAINER")

services = ent.get("com.apple.developer.icloud-services")
allows_cloudkit = services == "*" or (
    isinstance(services, list) and ("CloudKit" in services or "*" in services)
)
if not allows_cloudkit:
    fail("provisioning profile does not allow CloudKit")

cloud_env = ent.get("com.apple.developer.icloud-container-environment")
allows_production = cloud_env == "Production" or (
    isinstance(cloud_env, list) and "Production" in cloud_env
)
if not allows_production:
    fail("provisioning profile does not allow CloudKit Production environment")

dev_certs = profile.get("DeveloperCertificates")
if not isinstance(dev_certs, list) or not dev_certs or not all(isinstance(c, (bytes, bytearray)) for c in dev_certs):
    fail("provisioning profile is missing DeveloperCertificates")

pem_text = open(os.environ["SIGNING_CERTS_PEM"], "r", encoding="ascii", errors="ignore").read()
pem_begin = "-----BEGIN " + "CERTIFICATE-----"
pem_end = "-----END " + "CERTIFICATE-----"
pem_blocks = re.findall(
    re.escape(pem_begin) + r"\s*(.*?)\s*" + re.escape(pem_end),
    pem_text,
    flags=re.DOTALL,
)
expected_hash = os.environ["SIGNING_IDENTITY_HASH"].upper()
signing_der = None
for block in pem_blocks:
    try:
        der = base64.b64decode("".join(block.split()), validate=True)
    except Exception:
        continue
    if hashlib.sha1(der).hexdigest().upper() == expected_hash:
        signing_der = der
        break

if signing_der is None:
    fail("signing certificate not found in temporary keychain")

profile_cert_digests = {hashlib.sha256(bytes(c)).digest() for c in dev_certs}
if hashlib.sha256(signing_der).digest() not in profile_cert_digests:
    fail("provisioning profile does not include the Developer ID signing certificate")

print(uuid_val + "\t" + name_val)
'
  )"
  rm -f "$profile_plist" "$signing_certs_pem"

  IFS=$'\t' read -r PROFILE_UUID PROFILE_NAME <<< "$profile_meta"
  mask_ci_value "$PROFILE_UUID"
  mask_ci_value "$PROFILE_NAME"

  local profiles_dir="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
  mkdir -p "$profiles_dir"
  local installed_path="$profiles_dir/${PROFILE_UUID}.provisionprofile"

  local install_meta
  install_meta="$(
    PROFILE_FILE="$PROFILE_FILE" \
    INSTALLED_PATH="$installed_path" \
    python3 -c '
import errno, os, stat, sys

src_path = os.environ["PROFILE_FILE"]
dest_path = os.environ["INSTALLED_PATH"]
with open(src_path, "rb") as fh:
    payload = fh.read()

try:
    fd = os.open(dest_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
except FileExistsError:
    try:
        st = os.lstat(dest_path)
    except FileNotFoundError:
        sys.stderr.write("release.sh: error: provisioning profile disappeared during installation\n")
        sys.exit(1)
    if stat.S_ISREG(st.st_mode):
        try:
            read_fd = os.open(dest_path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
            with os.fdopen(read_fd, "rb") as existing:
                if existing.read() == payload:
                    print("reused\t\t")
                    sys.exit(0)
        except OSError:
            pass
    sys.stderr.write("release.sh: error: refusing to overwrite an existing provisioning profile on this Mac\n")
    sys.exit(1)

created_st = None
try:
    created_st = os.fstat(fd)
    os.fchmod(fd, 0o600)
    view = memoryview(payload)
    written = 0
    while written < len(view):
        n = os.write(fd, view[written:])
        if n <= 0:
            raise OSError(errno.EIO, "short write")
        written += n
except BaseException:
    try:
        os.close(fd)
    except OSError:
        pass
    if created_st is not None:
        try:
            cur = os.lstat(dest_path)
            if stat.S_ISREG(cur.st_mode) and cur.st_dev == created_st.st_dev and cur.st_ino == created_st.st_ino:
                os.unlink(dest_path)
        except OSError:
            pass
    raise
os.close(fd)
print(f"created\t{created_st.st_dev}\t{created_st.st_ino}")
'
  )"
  local install_status="" install_dev="" install_ino=""
  IFS=$'\t' read -r install_status install_dev install_ino <<< "$install_meta"
  if [ "$install_status" = "created" ]; then
    INSTALLED_PROFILE_PATH="$installed_path"
    INSTALLED_PROFILE_DEV="$install_dev"
    INSTALLED_PROFILE_INO="$install_ino"
  else
    INSTALLED_PROFILE_PATH=""
    INSTALLED_PROFILE_DEV=""
    INSTALLED_PROFILE_INO=""
  fi

  printf 'release.sh: validated and installed temporary Developer ID provisioning profile\n'
}

verify_info_plist() {
  local app_path="$1"
  local expected_feed="$2"
  local expected_key="$3"
  local expected_icloud="$4"
  local plist="$app_path/Contents/Info.plist"
  [ -f "$plist" ] || die "Info.plist missing in $app_path"

  local actual_version actual_build actual_feed actual_key actual_icloud
  actual_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
  actual_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"
  actual_feed="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$plist" 2>/dev/null || true)"
  actual_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$plist" 2>/dev/null || true)"
  actual_icloud="$(/usr/libexec/PlistBuddy -c 'Print :ICloudContainerIdentifier' "$plist" 2>/dev/null || true)"

  [ "$actual_version" = "$VERSION" ] || die "CFBundleShortVersionString mismatch: expected '$VERSION', got '$actual_version'"
  [ "$actual_build" = "$BUILD_NUMBER" ] || die "CFBundleVersion mismatch: expected '$BUILD_NUMBER', got '$actual_build'"
  [ "$actual_feed" = "$expected_feed" ] || die "SUFeedURL mismatch: expected '$expected_feed', got '$actual_feed'"
  [ "$actual_key" = "$expected_key" ] || die "SUPublicEDKey mismatch in built Info.plist"
  [ "$actual_icloud" = "$expected_icloud" ] || die "ICloudContainerIdentifier mismatch in built Info.plist"
}

verify_codesign() {
  local app_path="$1"
  local helpers_dir="$app_path/Contents/Helpers"
  [ -d "$helpers_dir" ] || die "Helpers directory missing in $app_path"

  run_redacted codesign --verify --deep --strict --verbose=2 "$app_path"

  local helper_count=0
  local helper
  while IFS= read -r -d '' helper; do
    run_redacted codesign --verify --strict --verbose=2 "$helper"
    helper_count=$((helper_count + 1))
  done < <(find "$helpers_dir" -type f \( -perm -100 -o -perm -010 -o -perm -001 \) -print0)

  [ "$helper_count" -gt 0 ] || die "no executable helpers found in $helpers_dir"
  run_redacted codesign --verify --strict --verbose=2 "$app_path/Contents/Frameworks/Sparkle.framework"

  local embedded_profile="$app_path/Contents/embedded.provisionprofile"
  if [ "$ICLOUD_SYNC_ENABLED" -eq 1 ]; then
    [ -f "$embedded_profile" ] && [ ! -L "$embedded_profile" ] \
      || die "signed iCloud release build is missing Contents/embedded.provisionprofile"
    cmp -s "$PROFILE_FILE" "$embedded_profile" \
      || die "embedded provisioning profile does not match the configured Developer ID profile"
  else
    if [ -e "$embedded_profile" ] || [ -L "$embedded_profile" ]; then
      die "release build without iCloud sync must not embed a provisioning profile"
    fi
  fi

  local entitlements_plist="$WORK_DIR/app-entitlements.plist"
  if ! ( umask 077; codesign -d --entitlements - --xml "$app_path" >"$entitlements_plist" 2>/dev/null ); then
    die "failed to inspect signed entitlements for $app_path"
  fi

  ENTITLEMENTS_PLIST="$entitlements_plist" \
  ICLOUD_SYNC_ENABLED="$ICLOUD_SYNC_ENABLED" \
  ICLOUD_CONTAINER="${ICLOUD_CONTAINER:-}" \
  python3 -c '
import os, plistlib, sys

def fail(msg):
    sys.stderr.write(f"release.sh: error: {msg}\n")
    sys.exit(1)

raw = open(os.environ["ENTITLEMENTS_PLIST"], "rb").read().strip()
icloud_enabled = os.environ["ICLOUD_SYNC_ENABLED"] == "1"

if not raw:
    ent = {}
else:
    try:
        ent = plistlib.loads(raw)
    except Exception:
        fail("failed to parse signed entitlements plist")
    if not isinstance(ent, dict):
        fail("signed entitlements plist must be a dictionary")

if "com.apple.security.get-task-allow" in ent:
    fail("release build must not include com.apple.security.get-task-allow entitlement")

if icloud_enabled:
    expected_container = os.environ["ICLOUD_CONTAINER"]
    containers = ent.get("com.apple.developer.icloud-container-identifiers")
    if not isinstance(containers, list) or len(containers) != 1 or containers[0] != expected_container:
        fail("signed entitlements must include exactly the configured ICLOUD_CONTAINER")
    services = ent.get("com.apple.developer.icloud-services")
    if not isinstance(services, list) or "CloudKit" not in services:
        fail("signed entitlements must include CloudKit in com.apple.developer.icloud-services")
    if ent.get("com.apple.developer.icloud-container-environment") != "Production":
        fail("signed entitlements must set com.apple.developer.icloud-container-environment to Production")
else:
    forbidden = sorted(
        k for k in ent
        if "icloud" in k.lower()
        or "ubiquity" in k.lower()
        or k == "com.apple.developer.aps-environment"
    )
    if forbidden:
        fail("release build without iCloud sync must not include iCloud entitlement(s): " + ", ".join(forbidden))
'
  rm -f "$entitlements_plist"
}

check_monotonic_against_latest() {
  local api_out api_err api_rc
  api_out="$WORK_DIR/latest-release.json"
  api_err="$WORK_DIR/latest-release.err"
  api_rc=0
  gh api "repos/${REPO}/releases/latest" >"$api_out" 2>"$api_err" || api_rc=$?
  if [ "$api_rc" -ne 0 ]; then
    if grep -q 'HTTP 404\|Not Found' "$api_err"; then
      printf 'release.sh: no published release yet; %s (%s) is first\n' "$TAG" "$BUILD_NUMBER"
      return 0
    fi
    cat "$api_err" >&2
    die "failed to query latest GitHub Release for ${REPO}"
  fi

  local latest_tag has_appcast
  read -r latest_tag has_appcast < <(python3 -c '
import json, sys
data = json.load(open(sys.argv[1]))
tag = data.get("tag_name", "")
has_appcast = any(a.get("name") == "appcast.xml" for a in data.get("assets", []))
print(tag, "1" if has_appcast else "0")
' "$api_out")

  local appcast_file="$WORK_DIR/latest-appcast.xml"
  if [ "$has_appcast" = "1" ]; then
    gh release download "$latest_tag" --repo "$REPO" --pattern appcast.xml --output "$appcast_file" \
      || die "failed to download appcast.xml from latest release ${latest_tag}"
  fi

  CURRENT_TAG="$TAG" \
  CURRENT_BUILD="$BUILD_NUMBER" \
  LATEST_TAG="$latest_tag" \
  APPCAST_FILE="$appcast_file" \
  HAS_APPCAST="$has_appcast" \
  python3 -c '
import os, re, sys, xml.etree.ElementTree as ET

def parse_semver(tag):
    m = re.match(r"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$", tag)
    return tuple(int(g) for g in m.groups()) if m else None

cur_tag = os.environ["CURRENT_TAG"]
cur_build = int(os.environ["CURRENT_BUILD"])
latest_tag = os.environ["LATEST_TAG"]
cur_ver = parse_semver(cur_tag)
latest_ver = parse_semver(latest_tag)

if latest_ver is not None and cur_ver <= latest_ver:
    sys.stderr.write(
        f"release.sh: error: refusing to publish stale tag {cur_tag}: latest published release is {latest_tag}\n"
    )
    sys.exit(1)

if os.environ["HAS_APPCAST"] == "1":
    ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    root = ET.parse(os.environ["APPCAST_FILE"]).getroot()
    published_builds = []
    for item in root.findall("./channel/item"):
        raw = item.findtext(f"{{{ns}}}version")
        if raw is None:
            enc = item.find("enclosure")
            raw = enc.attrib.get(f"{{{ns}}}version") if enc is not None else None
        if raw and raw.strip().isdigit():
            published_builds.append(int(raw.strip()))
    if not published_builds:
        sys.stderr.write(f"release.sh: error: latest release {latest_tag} appcast.xml has no numeric sparkle:version\n")
        sys.exit(1)
    max_build = max(published_builds)
    if cur_build <= max_build:
        sys.stderr.write(
            f"release.sh: error: refusing to publish stale build {cur_build}: latest published release {latest_tag} already has build {max_build}\n"
        )
        sys.exit(1)
'
  printf 'release.sh: monotonic check passed (%s build %s > latest %s)\n' "$TAG" "$BUILD_NUMBER" "$latest_tag"
}

notarize_and_staple() {
  local app_path="$1"
  local notary_zip="$WORK_DIR/Since-notary.zip"
  local api_key_path="$WORK_DIR/AuthKey.p8"
  local notary_result="$WORK_DIR/notary-result.json"

  ditto -c -k --keepParent "$app_path" "$notary_zip"
  decode_secret_base64_to_file "APP_STORE_CONNECT_API_KEY_P8_BASE64" "$api_key_path"

  local submit_status=0
  run_redacted xcrun notarytool submit "$notary_zip" \
    --key "$api_key_path" \
    --key-id "$APP_STORE_CONNECT_API_KEY_ID" \
    --issuer "$APP_STORE_CONNECT_API_ISSUER_ID" \
    --wait \
    --timeout 30m \
    --output-format json > "$notary_result" || submit_status=$?

  local parsed_id="" parsed_status=""
  if [ -s "$notary_result" ]; then
    IFS=$'\t' read -r parsed_id parsed_status < <(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
print(str(d.get("id", "")) + "\t" + str(d.get("status", "")))
' "$notary_result" 2>/dev/null || true)
  fi

  if [ "$submit_status" -ne 0 ] || [ "$parsed_status" != "Accepted" ]; then
    printf 'release.sh: error: Apple notarization failed (exit=%s, status=%s)\n' "$submit_status" "${parsed_status:-unknown}" >&2
    if [ -n "$parsed_id" ]; then
      run_redacted xcrun notarytool log "$parsed_id" \
        --key "$api_key_path" \
        --key-id "$APP_STORE_CONNECT_API_KEY_ID" \
        --issuer "$APP_STORE_CONNECT_API_ISSUER_ID" >&2 || true
    fi
    rm -f "$api_key_path" "$notary_zip"
    exit 1
  fi

  rm -f "$api_key_path" "$notary_zip"

  # Apple notarization tickets cannot be stapled to .zip files: staple the .app first, then re-zip.
  run_redacted xcrun stapler staple -v "$app_path"
  run_redacted xcrun stapler validate -v "$app_path"
  run_redacted codesign --verify --deep --strict --verbose=2 "$app_path"
  run_redacted spctl --assess --type execute --verbose=2 "$app_path"
}

find_generate_appcast() {
  if [ -n "${SPARKLE_GENERATE_APPCAST:-}" ]; then
    [ -x "$SPARKLE_GENERATE_APPCAST" ] || die "SPARKLE_GENERATE_APPCAST is not executable: $SPARKLE_GENERATE_APPCAST"
    printf '%s\n' "$SPARKLE_GENERATE_APPCAST"
    return 0
  fi
  local found
  found="$(find "$DERIVED_DATA_PATH/SourcePackages/artifacts" -name generate_appcast -type f -perm -u+x 2>/dev/null | head -n 1 || true)"
  [ -n "$found" ] || die "Sparkle generate_appcast tool not found under $DERIVED_DATA_PATH/SourcePackages/artifacts"
  printf '%s\n' "$found"
}

generate_sparkle_appcast() {
  local zip_path="$1"
  local appcast_out="$2"
  local tool
  tool="$(find_generate_appcast)"

  local stage_dir="$WORK_DIR/appcast-stage"
  mkdir -p "$stage_dir"
  cp "$zip_path" "$stage_dir/Since.zip"

  local download_prefix="https://github.com/${REPO}/releases/download/${TAG}/"
  local repo_url="https://github.com/${REPO}"
  local notes_url="https://github.com/${REPO}/releases/tag/${TAG}"

  # Pass the Sparkle private Ed25519 key via stdin only (never argv or disk).
  (
    cd "$stage_dir"
    printf '%s\n' "${SPARKLE_PRIVATE_ED_KEY}" | "$tool" \
      --ed-key-file - \
      --download-url-prefix "$download_prefix" \
      --link "$repo_url" \
      --full-release-notes-url "$notes_url" \
      -o "$appcast_out" \
      "$stage_dir"
  )

  [ -s "$appcast_out" ] || die "generate_appcast did not produce $appcast_out"

  APPCAST_PATH="$appcast_out" \
  EXPECTED_URL="${download_prefix}Since.zip" \
  EXPECTED_VERSION="$VERSION" \
  EXPECTED_BUILD="$BUILD_NUMBER" \
  python3 -c '
import os, sys, xml.etree.ElementTree as ET
path = os.environ["APPCAST_PATH"]
expected_url = os.environ["EXPECTED_URL"]
expected_version = os.environ["EXPECTED_VERSION"]
expected_build = os.environ["EXPECTED_BUILD"]
sparkle_ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ns = {"sparkle": sparkle_ns}
root = ET.parse(path).getroot()
items = root.findall("./channel/item")
if len(items) != 1:
    sys.stderr.write(f"release.sh: error: expected 1 item in appcast.xml, found {len(items)}\n")
    sys.exit(1)
item = items[0]
enclosure = item.find("enclosure")
if enclosure is None:
    sys.stderr.write("release.sh: error: appcast item missing enclosure\n")
    sys.exit(1)
url = enclosure.attrib.get("url", "")
sig = enclosure.attrib.get(f"{{{sparkle_ns}}}edSignature", "")
ver = item.findtext("sparkle:version", default="", namespaces=ns) or enclosure.attrib.get(f"{{{sparkle_ns}}}version", "")
short_ver = item.findtext("sparkle:shortVersionString", default="", namespaces=ns) or enclosure.attrib.get(f"{{{sparkle_ns}}}shortVersionString", "")
if url != expected_url:
    sys.stderr.write(f"release.sh: error: appcast enclosure url mismatch: {url} != {expected_url}\n")
    sys.exit(1)
if not sig:
    sys.stderr.write("release.sh: error: appcast enclosure missing sparkle:edSignature\n")
    sys.exit(1)
if ver != expected_build or short_ver != expected_version:
    sys.stderr.write(f"release.sh: error: appcast version mismatch: got ({short_ver}, {ver}), expected ({expected_version}, {expected_build})\n")
    sys.exit(1)
'
}

main() {
  validate_inputs

  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/since-release.XXXXXXXX")"
  chmod 700 "$WORK_DIR"

  if [ "$CHECK_LATEST" -eq 1 ]; then
    check_monotonic_against_latest
    return 0
  fi

  mkdir -p "$OUTPUT_DIR"
  OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

  if [ -z "$DERIVED_DATA_PATH" ]; then
    DERIVED_DATA_PATH="$(mktemp -d "${TMPDIR:-/tmp}/since-derived.XXXXXXXX")"
    OWNED_DERIVED_DATA=1
  fi

  local archive_path="$WORK_DIR/Since.xcarchive"
  local app_path="$WORK_DIR/Since.app"
  local feed_url=""
  local public_ed_key=""
  local expected_icloud_container=""

  local xcode_args=(
    -project "$REPO_ROOT/App/Since.xcodeproj"
    -scheme Since
    -configuration Release
    -destination "platform=macOS,arch=arm64"
    -archivePath "$archive_path"
    -derivedDataPath "$DERIVED_DATA_PATH"
    -skipMacroValidation
    "ARCHS=arm64"
    "MARKETING_VERSION=$VERSION"
    "CURRENT_PROJECT_VERSION=$BUILD_NUMBER"
  )

  if [ "$UNSIGNED" -eq 1 ]; then
    xcode_args+=(
      "SPARKLE_FEED_URL="
      "SPARKLE_PUBLIC_ED_KEY="
      "ICLOUD_CONTAINER="
      "SINCE_PROVISIONING_PROFILE_SPECIFIER="
      "CODE_SIGNING_ALLOWED=NO"
      "CODE_SIGNING_REQUIRED=NO"
      "CODE_SIGN_IDENTITY="
      "DEVELOPMENT_TEAM="
    )
  else
    setup_signing_keychain
    feed_url="https://github.com/${REPO}/releases/latest/download/appcast.xml"
    public_ed_key="$(printf '%s' "$SPARKLE_PUBLIC_ED_KEY" | tr -d '[:space:]')"
    xcode_args+=(
      "SPARKLE_FEED_URL=$feed_url"
      "SPARKLE_PUBLIC_ED_KEY=$public_ed_key"
      "CODE_SIGN_STYLE=Manual"
      "CODE_SIGN_IDENTITY=$SIGNING_IDENTITY"
      "DEVELOPMENT_TEAM=$APPLE_TEAM_ID"
      "OTHER_CODE_SIGN_FLAGS=--timestamp"
    )
    if [ "$ICLOUD_SYNC_ENABLED" -eq 1 ]; then
      setup_provisioning_profile
      expected_icloud_container="$ICLOUD_CONTAINER"
      xcode_args+=(
        "ICLOUD_CONTAINER=$ICLOUD_CONTAINER"
        "SINCE_PROVISIONING_PROFILE_SPECIFIER=$PROFILE_UUID"
      )
    else
      xcode_args+=(
        "ICLOUD_CONTAINER="
        "SINCE_PROVISIONING_PROFILE_SPECIFIER="
      )
    fi
  fi

  printf 'release.sh: archiving Since %s (%s)%s\n' \
    "$VERSION" \
    "$BUILD_NUMBER" \
    "$([ "$UNSIGNED" -eq 1 ] && printf ' [unsigned]' || ([ "$ICLOUD_SYNC_ENABLED" -eq 1 ] && printf ' [signed, icloud]' || printf ' [signed]'))"

  run_redacted xcodebuild "${xcode_args[@]}" archive

  local archived_app="$archive_path/Products/Applications/Since.app"
  [ -d "$archived_app" ] || die "archived app not found at $archived_app"

  ditto "$archived_app" "$app_path"
  verify_info_plist "$app_path" "$feed_url" "$public_ed_key" "$expected_icloud_container"

  local final_zip="$OUTPUT_DIR/Since.zip"
  local final_appcast="$OUTPUT_DIR/appcast.xml"
  rm -f "$final_zip" "$final_appcast"

  if [ "$UNSIGNED" -eq 1 ]; then
    if [ -e "$app_path/Contents/embedded.provisionprofile" ] || [ -L "$app_path/Contents/embedded.provisionprofile" ]; then
      die "unsigned build must not embed a provisioning profile"
    fi
    ditto -c -k --keepParent "$app_path" "$final_zip"
    printf 'release.sh: wrote unsigned archive %s\n' "$final_zip"
  else
    verify_codesign "$app_path"
    notarize_and_staple "$app_path"
    ditto -c -k --keepParent "$app_path" "$final_zip"
    generate_sparkle_appcast "$final_zip" "$final_appcast"
    printf 'release.sh: wrote signed release artifacts in %s\n' "$OUTPUT_DIR"
  fi
}

main
