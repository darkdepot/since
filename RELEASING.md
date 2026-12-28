# Releasing Since

Releases are built, Developer ID signed, notarized by Apple, and published to GitHub Releases by `.github/workflows/release.yml` whenever a `vMAJOR.MINOR.PATCH` tag is pushed.

All build, signing, notarization, packaging, and Sparkle appcast steps live in `script/release.sh`, which also runs locally without signing secrets.

## One-time repository setup

1. In GitHub **Settings › Environments**, create a protected environment named `release`.
2. Under **Deployment branches and tags**, restrict `release` to **Selected branches and tags** matching `v*` tags only. Pull requests and forks cannot access `release` secrets.
3. Add these secrets to the `release` environment:

| Secret | Description |
| --- | --- |
| `DEVELOPER_ID_CERTIFICATE_P12_BASE64` | Base64-encoded `.p12` containing the `Developer ID Application` certificate and private key (`base64 -i cert.p12 \| tr -d '\n'`). |
| `DEVELOPER_ID_CERTIFICATE_PASSWORD` | Password used to protect the `.p12` export. |
| `APPLE_TEAM_ID` | 10-character Apple Developer Team ID. |
| `APP_STORE_CONNECT_API_KEY_P8_BASE64` | Base64-encoded App Store Connect API `.p8` key (`base64 -i AuthKey_KEYID.p8 \| tr -d '\n'`). |
| `APP_STORE_CONNECT_API_KEY_ID` | App Store Connect API Key ID. |
| `APP_STORE_CONNECT_API_ISSUER_ID` | App Store Connect API Issuer ID (UUID). |
| `SPARKLE_PRIVATE_ED_KEY` | Single-line Ed25519 private key exported with Sparkle `generate_keys -x`. Passed to `generate_appcast` via stdin only. |
| `SPARKLE_PUBLIC_ED_KEY` | Matching 32-byte base64 Ed25519 public key embedded into `Since.app` (`SUPublicEDKey`). |

## How to cut a release

1. Confirm the `CI` summary job (`.github/workflows/ci.yml`) is green on `main`; the `Release` workflow enforces this automatically and stops before accessing release secrets if the tagged commit has no successful `ci.yml` run on `main`.
2. Create and push an annotated semantic version tag (`vMAJOR.MINOR.PATCH`):

```sh
git checkout main
git pull --ff-only
git tag -a v1.0.0 -m "Since v1.0.0"
git push origin v1.0.0
```

3. The `Release` workflow first verifies that `ci.yml` passed on `main` for the tagged commit, then runs on `xcode-27` with Xcode 27.3 explicitly selected:
   - Validates the tag format (`v1.0.0` -> `CFBundleShortVersionString=1.0.0`), the monotonically increasing build number (`CFBundleVersion=$GITHUB_RUN_NUMBER`), and all required secrets before building.
   - Imports the Developer ID certificate into a temporary keychain (always deleted on exit), archives Release `Since.app` (`arm64`), and embeds `SUFeedURL=https://github.com/darkdepot/since/releases/latest/download/appcast.xml` and `SUPublicEDKey`.
   - Verifies code signatures across `Since.app`, every bundled helper in `Contents/Helpers`, and `Sparkle.framework`, submits a zip to Apple `notarytool --wait`, staples the notarization ticket to `Since.app`, and re-zips `Since.zip` after stapling.
   - Generates and signs `appcast.xml` with Sparkle `generate_appcast --ed-key-file -` (reading the private key from stdin).
   - Creates a **draft** GitHub Release with `Since.zip` and `appcast.xml`, verifies both assets are attached, and publishes the release as `latest` only in the final step. Any earlier failure leaves the release invisible to users.

## Local unsigned build

To verify the release script and inspect the packaged app locally without Apple or Sparkle secrets:

```sh
./script/release.sh --unsigned --tag v1.0.0 --build-number 1 --output-dir ./dist
```

This produces `./dist/Since.zip` with `CFBundleShortVersionString=1.0.0`, `CFBundleVersion=1`, and auto-updates disabled.

## Fixing a bad release

Never delete, re-tag, or roll back to a lower version or build number. Sparkle compares `CFBundleVersion` (`sparkle:version`) and ignores any update less than or equal to the installed build.

- **If a release failed before publishing:** Users received nothing. Delete the incomplete draft release in GitHub Releases if one was created, fix the cause, and push a new tag (or re-run on the same tag only if no published release exists).
- **If a broken release was already published:** Fix or revert the change on `main`, then tag and push a **higher** semantic version (for example, `v1.0.1`). Because `GITHUB_RUN_NUMBER` strictly increases, Sparkle automatically updates users from both the previous good release and the broken release to the new build.
