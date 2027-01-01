# Since

Local macOS app for recording meetings, transcribing and identifying speakers on-device, taking Markdown notes and meeting documents, tracking people, companies, and promises, and connecting local AI agents via MCP.

Everything is stored locally on your Mac. If you turn on **Sync with iCloud**, your meetings also go to your own private iCloud database. Since has no account, server, or telemetry of its own.

## Requirements

- macOS 27 or later
- Apple Silicon Mac (`arm64`)

## Install

1. Download `Since.zip` from [GitHub Releases](https://github.com/darkdepot/since/releases).
2. Unzip the archive and move `Since.app` to `/Applications`.
3. Open Since and click **Prepare** in **Settings › Recording** to download the on-device speech models (recording will not start until they are ready).

Release builds are signed and notarized with Apple Developer ID. Configured release builds check for updates automatically via Sparkle (with system profiling disabled), download them in the background, and install on quit—if a recording is starting, active, paused, or saving, relaunch waits until it is saved. You can also check manually from **Since › Check for Updates…**. Developer (`Since Dev`) and unconfigured local builds never check for updates and hide that menu item.

## Permissions

Recording only starts when you explicitly start it. Since requests up to three macOS permissions:

- **Microphone** — records your voice during a meeting recording.
- **System Audio Recording** — captures audio from other apps on your Mac (calls, music, notifications) during a recording. Since's own audio is excluded.
- **Calendars** (optional) — macOS asks for Full Calendar Access, though Since only reads events to show upcoming meetings, send start reminders, and link recordings; it never creates or edits calendar events.

If you have already granted macOS Contacts access, Since may read your "Me" card name on launch to suggest an initial profile name (never overwriting a name you set); it never prompts for Contacts access.

## Where data lives

All data stays on your Mac:

- `~/Library/Application Support/Since/` — SQLite database (`since.sqlite`) for notes, transcripts, documents, links, people, companies, and promises, plus the local agent socket (`agent.sock`), instance lock (`agent.lock`), and the `Recordings/` folder (`recordings.sqlite`, `Meetings/`, and downloaded on-device models in `Models/`).
- `~/Library/Application Support/Since Shared/` — shared Mac-wide recording lock (`recording.lock`) used by both `Since` and `Since Dev` so a single recording runs at a time without `Since Dev` creating or modifying `~/Library/Application Support/Since/`.
- `~/Library/Caches/Since/favicons/` — cached website favicons.

Debug builds (`Since Dev`) use separate folders (`~/Library/Application Support/Since Dev/`, including `Recordings/`, and `~/Library/Caches/Since Dev/favicons/`) and share only `~/Library/Application Support/Since Shared/recording.lock`, so development never creates or touches your release library. Preferences are stored in macOS UserDefaults.

## Network access

Since sends your recordings and transcripts over the network only when you turn on **Sync with iCloud**, and only to your own iCloud. If you connect an AI agent via MCP, that agent receives the meeting text you allow it to read, and how it handles or transmits that text is governed by the agent client. Since makes outbound network requests only in these cases:

- **On-device speech and voice models** (`https://huggingface.co`, redirects restricted to `*.hf.co`) — core models (speech recognition, speaker diarization, VAD, echo removal) download only when you click **Prepare** in **Settings › Recording**. Once core models are ready, the WeSpeaker speaker-embedding model downloads in the background for voice naming. Every file is verified by SHA-256 and runs offline afterward.
- **iCloud sync** (optional, off by default, release builds with iCloud configured) — when you turn on **Settings › General › Sync with iCloud**, Since stores meeting sound, transcripts, and speaker names in the private CloudKit database of the Apple Account signed in on your Mac and downloads them on your other Macs. The data counts toward your iCloud storage. Turning the switch off stops the exchange.
- **Website favicons** — when showing a non-built-in HTTP(S) link or a company domain without a custom logo, Since fetches the site's root HTML `<head>` and icon over HTTPS (public hosts only, no cookies or credentials, cached locally for 7 days).
- **Agent image URLs** (optional) — when a connected MCP agent passes an `https://` image URL to `save_person` or `save_company`, Since fetches that image over HTTPS (public hosts only, up to 5 MB, no cookies). Local files do not use the network.
- **Plaud import** (optional, off by default for new installs) — if you enable Plaud under **Settings › Integrations** and install Node.js 20+ and `@plaud-ai/mcp@0.3.14` yourself, Since invokes that local tool over stdio to check sign-in status. Once you sign in under **Settings › Integrations** (OAuth via `localhost:8199`; tokens stay in `~/.plaud/tokens-mcp.json`), Since checks for new Plaud recordings on launch, every 15 minutes while automatic sync is enabled in **Settings › Integrations** (turning it off disables only periodic polling; launch checks still run), and whenever you sync or import manually. When Plaud is switched off in **Settings › Integrations**, Since does not invoke the tool at all while keeping previously imported meetings intact. Since never installs npm packages or runs `npx`.
- **Automatic updates** (configured release builds only) — Sparkle checks the configured HTTPS update feed and downloads Ed25519-signed release archives, with system profiling disabled. `Since Dev` and unconfigured local builds make no update requests.

Since has no analytics or crash reporting.

## Connect AI agents (MCP)

`Since.app` bundles a local stdio MCP helper at `/Applications/Since.app/Contents/Helpers/since-mcp`. It reads stored meetings, transcripts, notes, documents, people, companies, and promises directly from SQLite even while Since is closed. Writes and live upcoming calendar meetings go through running Since over its local Unix socket (`agent.sock`). Connected agents receive the meeting text they request, and are responsible for how they process or transmit it. Pass `--agent <Name>` to identify the agent in promise history and comments.

**Claude Code:**

```sh
claude mcp add since -- /Applications/Since.app/Contents/Helpers/since-mcp --agent Claude
```

**Codex** (`config.toml`):

```toml
[mcp_servers.since]
command = "/Applications/Since.app/Contents/Helpers/since-mcp"
args = ["--agent", "Codex"]
```

## Build from source

Requires an Apple Silicon Mac running macOS 27+ and Xcode 27. From the repository root (`App/`, `Sources/`, `Tests/`):

```sh
# Build the Debug app (Since Dev.app, isolated data directory)
xcodebuild -project App/Since.xcodeproj -scheme Since -configuration Debug -skipMacroValidation build

# Build the Release app (Since.app)
xcodebuild -project App/Since.xcodeproj -scheme Since -configuration Release -skipMacroValidation build
```

You can also open `App/Since.xcodeproj` in Xcode, select the **Since** scheme, and choose your signing team under **Signing & Capabilities**. To build locally from the command line without a signing certificate, append `CODE_SIGNING_ALLOWED=NO`.

For test commands and contribution guidelines, see [CONTRIBUTING.md](CONTRIBUTING.md#build-and-test).

## Third-party licenses

- **Swift packages and incorporated code:** GRDB.swift (MIT), SQLiteData (MIT), FluidAudio (Apache-2.0), swift-markdown-engine (Apache-2.0, vendored in `App/SinceKit/Vendor/swift-markdown-engine/`), Sparkle (MIT), AudioCap TCC preflight ABI (BSD-2-Clause), and their transitive SwiftPM dependencies (MIT / Apache-2.0); full notices in `App/SinceKit/Sources/SinceKit/Resources/Licenses/THIRD_PARTY_NOTICES.txt`.
- **Bundled fonts, icons, and data** (full notices in `App/SinceKit/Sources/SinceKit/Resources/Licenses/`): Inter Variable and Geist Mono Variable (SIL OFL 1.1), Lucide icons (ISC / MIT), Simple Icons (CC0 1.0), Unicode CLDR and Emoji data (Unicode-3.0), and `free-email-domains` (MIT).
- **On-device models** (downloaded on demand, not bundled): WeSpeaker ResNet34-LM Core ML (`wespeaker_v2.mlmodelc`, source: [FluidInference/speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml)) is licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), attributed to WeSpeaker, pyannote, and Fluid Inference (Core ML conversion); see `App/SinceKit/Sources/SinceKit/Resources/Licenses/WeSpeaker-LICENSE.txt`.

## License

Licensed under the [Apache License, Version 2.0](LICENSE) (see [NOTICE](NOTICE)). This license does not grant trademark rights to the Since name or logo.
