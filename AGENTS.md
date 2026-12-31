# Since: rules for coding agents

Since is a native macOS app that records meetings, transcribes them on the Mac and keeps notes, people and promises. Read `CONTRIBUTING.md` for requirements, layout and build commands. Code, comments, commits and pull requests are in English.

## Checks

- Run `git status --short` before editing and keep changes you did not make.
- Engine tests: `swift test`. App package tests: `swift test --package-path Meet/MeetKit`. Both must pass before a pull request is ready.
- Window scenarios: `bash Meet/scripts/qa-since.sh`. They use fictional data in a temporary directory. Look at the screen first: if a system prompt from another app is open, do not start, because the test runner can dismiss it.
- Window scenarios need a signing team. Keep it outside the repository in `~/.config/since/LocalSigning.xcconfig` (one line, `DEVELOPMENT_TEAM = ...`) or point `SINCE_SIGNING_XCCONFIG` to another file.
- Every fixed bug gets a test that failed before the fix. Finish with `git diff --check`.
- Report what you ran separately from what still needs a check on a Mac.

## Architecture

- Swift 6, SwiftPM, macOS 27 or later, Apple Silicon.
- `Package.swift` is the audio and speech engine. `Meet/MeetKit` holds almost all app code. The engine does not depend on the app.
- `WhisprCore` contains values and deterministic rules only: no SwiftUI, AppKit, database or model imports.
- UI is SwiftUI with Observation, and UI state lives on the main actor. Audio callbacks never touch UI, files, network or inference.
- Pass dependencies through initializers. Avoid new singletons, base classes and dependency containers. A new package must solve a current need and have a compatible license.

## Invariants

- Recording starts only after an explicit user action. The microphone and Mac audio are separate tracks on one time scale. If a source is unavailable, tell the user.
- Close the source recording safely before running models. An analysis failure must never destroy audio, and a new recording never overwrites an old one.
- Time is `Int64` microseconds, intervals are `[start, end)`. A pause is cut out, lost data stays a gap.
- User corrections are stored separately from recognized words. A manual edit of one line wins over a group name.
- Tests must not touch an installed Since, its data folders, the Keychain, calendars, the microphone or the production iCloud container.

## Privacy

This repository is public. Never commit or paste into issues, logs or pull requests: real recordings or transcripts, real people or companies, voice data, account, team or device identifiers, internal links, home directory paths, keys, certificates or profiles. Commit with a GitHub noreply address, never a personal email. Tests and previews use fictional people and companies only.
