import XCTest
import SwiftUI
import AppKit
import CryptoKit
@testable import MeetKit

final class TranscriptPresentationTests: XCTestCase {
    func testMalformedHeadingWithTenThousandBackslashesReturnsPromptly() {
        let text = "**" + String(repeating: "\\", count: 10_000)
        let clock = ContinuousClock()
        let started = clock.now
        let parsed = TranscriptUtterance.parse(text)
        let elapsed = started.duration(to: clock.now)
        XCTAssertNil(parsed)
        XCTAssertLessThan(elapsed, .milliseconds(100), "Malformed heading took \(elapsed)")
    }

    func testValidHeadingKeepsEscapedBackslashesAndStarsInSpeaker() throws {
        let source = #"**Speaker \\ Team \*Guest\*** · 00:42"# + "\nSynthetic text.\n"
        let rows = try XCTUnwrap(TranscriptUtterance.parse(source))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].speaker, "Speaker \\ Team *Guest*")
        XCTAssertEqual(rows[0].timecode, "00:42")
        XCTAssertEqual(rows[0].content, "Synthetic text.")
    }

    func testUtterancesKeepMultilineParagraphsEscapedNamesAndTimecodes() throws {
        let source = "**Speaker 1** · 00:42\nFirst paragraph.\n\nSecond paragraph.\n\n**Sam \\*Guest\\*** · 101:09\nAnother line.\n"
        let rows = try XCTUnwrap(TranscriptUtterance.parse(source))
        XCTAssertEqual(rows.map(\.speaker), ["Speaker 1", "Sam *Guest*"])
        XCTAssertEqual(rows.map(\.timecode), ["00:42", "101:09"])
        XCTAssertEqual(rows[0].content, "First paragraph.\n\nSecond paragraph.")
        XCTAssertEqual(rows[0].initials, "S1")
        XCTAssertEqual(rows[1].content, "Another line.")
    }

    func testUnknownOrEmptyTranscriptFormatUsesWholeDocumentFallback() {
        for text in ["Plain notes\n\nAnother paragraph", "A prefix\n**Speaker 1** · 00:00\nText", "**Speaker 1** · 00:00\n"] {
            XCTAssertNil(TranscriptUtterance.parse(text))
        }
    }

    func testEnglishPeriodAndCompactRelativeTime() throws {
        let start = try XCTUnwrap(PlaudTime.parseUTC("2026-09-01T00:00:00"))
        let end = try XCTUnwrap(PlaudTime.parseUTC("2026-10-19T00:00:00"))
        XCTAssertEqual(MeetDisplay.period(.init(from: start, through: end), timeZone: .gmt), "Sep 1 – Oct 19, 2026")
        XCTAssertEqual(MeetDisplay.relative(start, now: start.addingTimeInterval(3 * 3_600)), "3h ago")
    }

}

final class LinkDesignResourceTests: XCTestCase {
    func testAllLinkBrandsHavePinnedAssetsAndBundledLicenseAndProvenance() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MeetKit/Resources")
        XCTAssertEqual(Set(BuiltInLinkIcon.all.map(\.assetName)), Set(WonderReference.linkIcons.keys))
        for brand in BuiltInLinkIcon.all {
            let ext = brand.hex == nil ? "png" : "svg"
            let file = root.appendingPathComponent("Icons.xcassets/\(brand.assetName).imageset/\(brand.assetName).\(ext)")
            let bytes = try Data(contentsOf: file)
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(hash, WonderReference.linkIcons[brand.assetName])
            XCTAssertNotNil(MeetIcon.bundle.image(forResource: NSImage.Name(brand.assetName)))
            if ext == "png" {
                let image = try XCTUnwrap(NSBitmapImageRep(data: bytes))
                XCTAssertEqual(image.pixelsWide, 64)
                XCTAssertEqual(image.pixelsHigh, 64)
            }
        }
        let license = try String(contentsOf: XCTUnwrap(MeetIcon.bundle.url(forResource: "SimpleIcons-LICENSE", withExtension: "txt")))
        XCTAssertTrue(license.contains("CC0"))
        let sources = try String(contentsOf: XCTUnwrap(MeetIcon.bundle.url(forResource: "SOURCES", withExtension: "md")))
        XCTAssertTrue(sources.contains("Названия и значки сервисов принадлежат их владельцам; значки показываются только чтобы обозначить, куда ведёт ссылка"))
        for (asset, hash) in WonderReference.linkIcons {
            XCTAssertTrue(sources.contains(asset))
            XCTAssertTrue(sources.contains(hash))
        }
        for removed in ["brand-slack", "brand-wonder", "brand-paper", "brand-plaud", "brand-granola"] {
            let imageset = root.appendingPathComponent("Icons.xcassets/\(removed).imageset")
            XCTAssertFalse(FileManager.default.fileExists(atPath: imageset.path), "\(removed).imageset must be removed")
            XCTAssertNil(MeetIcon.bundle.image(forResource: NSImage.Name(removed)), "\(removed) must not be bundled")
            XCTAssertFalse(sources.contains(removed), "\(removed) must not remain in SOURCES.md")
        }
        XCTAssertEqual(MeetSettingsSection.integrations.icon, .objectWaveform)
    }

    func testThirdPartyNoticesCoversEveryBuildPackageVendoredEditorAssetsAndModels() throws {
        let noticesURL = try XCTUnwrap(MeetIcon.bundle.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "txt"))
        let notices = try String(contentsOf: noticesURL, encoding: .utf8)

        let meetKitRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let repoRoot = meetKitRoot.deletingLastPathComponent().deletingLastPathComponent()
        let resolvedFiles = [
            meetKitRoot.appendingPathComponent("Package.resolved"),
            repoRoot.appendingPathComponent("Package.resolved"),
            repoRoot.appendingPathComponent("Meet/Meet.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"),
        ]
        struct ResolvedFile: Decodable {
            struct Pin: Decodable {
                struct State: Decodable { let version: String?; let revision: String }
                let identity: String
                let location: String
                let state: State
            }
            let pins: [Pin]
        }

        let testOnlyPackages: Set<String> = ["swift-snapshot-testing"]
        var checkedIdentities = Set<String>()
        for file in resolvedFiles {
            let resolved = try JSONDecoder().decode(ResolvedFile.self, from: Data(contentsOf: file))
            for pin in resolved.pins where !testOnlyPackages.contains(pin.identity) {
                checkedIdentities.insert(pin.identity)
                XCTAssertTrue(notices.contains("Package:  \(pin.identity)"), "Missing package \(pin.identity) from \(file.path)")
                XCTAssertTrue(notices.contains(pin.location), "Missing URL for \(pin.identity)")
                XCTAssertTrue(notices.contains(pin.state.revision), "Missing revision \(pin.state.revision) for \(pin.identity) from \(file.path)")
                if let version = pin.state.version {
                    XCTAssertTrue(notices.contains(version), "Missing version \(version) for \(pin.identity)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(checkedIdentities.count, 15)

        // Vendored Markdown editor (Apache 2.0), AudioCap TCC preflight ABI (BSD-2-Clause),
        // and bundled FluidAudio Diarizer sub-components.
        for required in [
            "swift-markdown-engine",
            "https://github.com/nodes-app/swift-markdown-engine",
            "0.15.0",
            "Luca Chen",
            "Apache License",
            "AudioCap",
            "https://github.com/insidegui/AudioCap",
            "6f609e8",
            "BSD-2-Clause",
            "Guilherme Rambo",
            "fastcluster",
            "Daniel Müllner",
            "BUT Speech@FIT",
        ] {
            XCTAssertTrue(notices.contains(required), "Missing \(required) in THIRD_PARTY_NOTICES.txt")
        }

        // References to sibling bundled license files, and each referenced file exists in the bundle.
        for sibling in [
            "Inter-OFL.txt",
            "GeistMono-OFL.txt",
            "Lucide-LICENSE.txt",
            "SimpleIcons-LICENSE.txt",
            "Unicode-LICENSE.txt",
            "free-email-domains-LICENSE.txt",
            "WeSpeaker-LICENSE.txt",
            "SOURCES.md",
        ] {
            XCTAssertTrue(notices.contains(sibling), "Missing sibling reference \(sibling)")
            let url = URL(fileURLWithPath: sibling)
            XCTAssertNotNil(
                MeetIcon.bundle.url(forResource: url.deletingPathExtension().lastPathComponent, withExtension: url.pathExtension),
                "Sibling resource \(sibling) missing from bundle"
            )
        }

        // Downloaded models and required CC BY 4.0 attribution for WeSpeaker voice model.
        for required in [
            "GigaAM",
            "https://github.com/salute-developers/GigaAM",
            "Nemotron 3 Diarization",
            "OpenMDW",
            "Silero VAD",
            "https://github.com/snakers4/silero-vad",
            "LocalVQE",
            "https://huggingface.co/LocalAI-io/LocalVQE",
            "WeSpeaker ResNet34-LM",
            "https://github.com/wenet-e2e/wespeaker",
            "pyannote",
            "https://huggingface.co/pyannote/wespeaker-voxceleb-resnet34-LM",
            "Fluid Inference",
            "https://huggingface.co/FluidInference/speaker-diarization-coreml",
            "CC BY 4.0",
            "https://creativecommons.org/licenses/by/4.0/",
            "converted to Core ML",
        ] {
            XCTAssertTrue(notices.contains(required), "Missing model notice \(required) in THIRD_PARTY_NOTICES.txt")
        }
    }
}
