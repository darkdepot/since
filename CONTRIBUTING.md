# Contributing to Since

Thanks for helping improve Since.

## Requirements

- Apple Silicon Mac (`arm64`)
- macOS 27 or later
- Xcode 27

## Repository layout

- `Sources/` and `Tests/` — audio capture, meeting storage, on-device analysis, and model download libraries (`Package.swift`).
- `Meet/` — the macOS app (`Meet/Meet.xcodeproj`), `Meet/MeetKit/` Swift package, and the local MCP helper (`Meet/since-mcp/`).

## Build and test

Debug builds produce `Since Dev.app`, which uses an isolated data directory (`~/Library/Application Support/Meet Dev/`) so local development does not touch your release library.

From the repository root:

```sh
# Build the app (append CODE_SIGNING_ALLOWED=NO if building without a signing certificate)
xcodebuild -project Meet/Meet.xcodeproj -scheme Meet -configuration Debug -skipMacroValidation build

# Run engine package tests
swift test

# Run MeetKit package tests
swift test --package-path Meet/MeetKit

# Run hosted app tests
xcodebuild -project Meet/Meet.xcodeproj -scheme Meet -configuration Debug -skipMacroValidation test
```

## Submitting a change

1. Fork `https://github.com/darkdepot/since` and create a branch from `main`.
2. Keep changes focused and add a test for any bug fix or behavior change.
3. Use fictional names, companies, and transcripts in tests and previews—never real recordings, private notes, or credentials.
4. Run the test suite above and check formatting with `git diff --check`.
5. Open a pull request describing what changed and how you verified it.
