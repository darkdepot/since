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
| `ICLOUD_CONTAINER` | Optional (paired with `DEVELOPER_ID_PROFILE_BASE64`). CloudKit container identifier (for Since: `iCloud.io.darkdepot.since`). Leave both unset to build without iCloud sync. |
| `DEVELOPER_ID_PROFILE_BASE64` | Optional (paired with `ICLOUD_CONTAINER`). Base64-encoded macOS Developer ID provisioning profile (`base64 -i Since_Developer_ID.provisionprofile \| tr -d '\n'`). |

## Optional iCloud sync setup

Set both `ICLOUD_CONTAINER` and `DEVELOPER_ID_PROFILE_BASE64` in the `release` environment to ship Since with iCloud sync enabled. Leave both empty to build without iCloud sync; setting only one fails before archiving.

### 1. Create the Developer ID provisioning profile

1. In the Apple Developer portal (**Certificates, Identifiers & Profiles › Identifiers**), open the explicit macOS App ID for Since (`io.darkdepot.since`), enable **iCloud** with **CloudKit**, attach the Since iCloud container (`iCloud.io.darkdepot.since`), and enable **Push Notifications** (required for the `com.apple.developer.aps-environment` entitlement used by CloudKit sync).
2. Under **Profiles**, create a **Developer ID** provisioning profile for macOS targeting that App ID and select the same `Developer ID Application` certificate stored in `DEVELOPER_ID_CERTIFICATE_P12_BASE64`.
3. Download the `.provisionprofile` file, encode it without newlines (`base64 -i Since_Developer_ID.provisionprofile | tr -d '\n'`), and save it to `DEVELOPER_ID_PROFILE_BASE64` alongside `ICLOUD_CONTAINER`.

During a release build, `script/release.sh` validates the profile before archiving (not expired, matches `APPLE_TEAM_ID`, Developer ID with `ProvisionsAllDevices`, matches the app bundle ID, allows `ICLOUD_CONTAINER`, `CloudKit`, and `Production`, and contains the signing certificate), installs it temporarily for the app target only, verifies the built app embeds the same profile and `Production` CloudKit entitlements, and removes the temporary profile on exit (both on success and on error) without touching other profiles on the Mac.

### 2. Deploy the CloudKit schema to Production

Signed iCloud releases explicitly set `com.apple.developer.icloud-container-environment` to `Production`, so the `Meeting`, `Audio`, and `Item` record types must exist in Production before the first iCloud-enabled release. Since stores records only in each user's private database (in custom zones `content` and `audio` created automatically by the app).

1. Create a CloudKit Management Token in **CloudKit Console** (**Tokens › CloudKit Management Tokens**) and save it locally:

```sh
xcrun cktool save-token
```

2. Save the schema below to `since-schema.ckdb`:

```text
DEFINE SCHEMA

    RECORD TYPE Meeting (
        "___createTime" TIMESTAMP,
        "___createdBy"  REFERENCE,
        "___etag"       STRING,
        "___modTime"    TIMESTAMP,
        "___modifiedBy" REFERENCE,
        "___recordID"   REFERENCE QUERYABLE,
        audio           ENCRYPTED STRING,
        baseRevision    ENCRYPTED INT64,
        baseWriter      ENCRYPTED STRING,
        content         ASSET,
        contentSHA256   ENCRYPTED STRING,
        deletedAt       ENCRYPTED STRING,
        format          ENCRYPTED INT64,
        minReader       ENCRYPTED INT64,
        revision        ENCRYPTED INT64,
        writer          ENCRYPTED STRING
    );

    RECORD TYPE Audio (
        "___createTime" TIMESTAMP,
        "___createdBy"  REFERENCE,
        "___etag"       STRING,
        "___modTime"    TIMESTAMP,
        "___modifiedBy" REFERENCE,
        "___recordID"   REFERENCE QUERYABLE,
        bytes           ENCRYPTED INT64,
        file            ASSET,
        format          ENCRYPTED INT64,
        frames          ENCRYPTED INT64,
        sha256          ENCRYPTED STRING
    );

    RECORD TYPE Item (
        "___createTime" TIMESTAMP,
        "___createdBy"  REFERENCE,
        "___etag"       STRING,
        "___modTime"    TIMESTAMP,
        "___modifiedBy" REFERENCE,
        "___recordID"   REFERENCE QUERYABLE,
        baseRevision    ENCRYPTED INT64,
        baseWriter      ENCRYPTED STRING,
        content         ASSET,
        contentSHA256   ENCRYPTED STRING,
        deletedAt       ENCRYPTED STRING,
        format          ENCRYPTED INT64,
        kind            ENCRYPTED STRING,
        minReader       ENCRYPTED INT64,
        payload         ENCRYPTED BYTES,
        revision        ENCRYPTED INT64,
        writer          ENCRYPTED STRING
    );
```

3. Import the schema into **Development** with `cktool`:

```sh
xcrun cktool import-schema \
  --team-id "<APPLE_TEAM_ID>" \
  --container-id "<ICLOUD_CONTAINER>" \
  --environment development \
  --validate \
  --file since-schema.ckdb
```

4. Open **CloudKit Console** for your container, verify `Meeting`, `Audio`, and `Item` record types in **Development**, and choose **Deploy Schema Changes…** to copy the schema from **Development** to **Production**.
5. Repeat these steps whenever a future release introduces new record types or fields (CloudKit Production schema deployments are additive).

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
   - Creates a **draft** GitHub Release with `Since.zip` and `appcast.xml`, verifies both assets are attached, and publishes the release as `latest` only in the final step (unless `RELEASE_HOLD` is set to `true`). Any earlier failure leaves the release invisible to users.

## Holding a release as a draft (`RELEASE_HOLD`)

If you want to build, sign, notarize, and upload a release without publishing it to automatic Sparkle updates yet (for example, while migrating existing Macs to a new bundle identifier or iCloud container):

1. In GitHub **Settings › Secrets and variables › Actions › Variables** (at the repository level or in the `release` environment), create a variable named `RELEASE_HOLD` with the value `true`.
2. Tag and push the release as usual (`vMAJOR.MINOR.PATCH`). The workflow runs `script/release.sh`, signs and notarizes `Since.app`, generates `appcast.xml`, and creates the **draft** GitHub Release with both assets attached, then skips the **Publish release** step so the release stays a draft and does not become `latest`.
3. Download `Since.zip` directly from the draft release for staged installation.
4. Once all Macs are ready to receive updates, publish the draft release as `latest` on GitHub and delete the `RELEASE_HOLD` variable (or unset it) so future releases publish automatically again.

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
