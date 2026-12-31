import XCTest
import SwiftUI
@testable import SinceKit

final class DatabaseStorageSourceTests: XCTestCase {
    func testRemovedFileStorageAndDownloadUIAreAbsent() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let repository = package.deletingLastPathComponent()
        let roots = [package.appendingPathComponent("Sources"), package.appendingPathComponent("Tests")]
        // Split tokens keep this guard from matching its own forbidden vocabulary.
        let forbidden = [("Note", "Store"), ("NoteFile", "Access"), ("Coordinated", "NoteFiles"), ("Stored", "Note"),
            ("Note", "Metadata"), ("Storage", "Availability"), ("NoteFile", "Issue"), ("NoteFile", "Listing"), ("NoteStorage", "Error"),
            ("Me" + "et", "Reveal"), ("Me" + "etFilesAnd", "FoldersButton"), ("prepare", "Access"), ("NSFileProvider", "DomainUsageDescription"),
            ("iCloud Drive", " › " + "Me" + "et"), ("Downloading", " transcript")]
        var files = [repository.appendingPathComponent("SinceApp/Info.plist")]
        for root in roots {
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            files += enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        }
        for file in files {
            let source = try String(contentsOf: file)
            for (first, last) in forbidden {
                let token = first + last
                let pattern = NSRegularExpression.escapedPattern(for: token)
                XCTAssertNil(source.range(of: pattern, options: .regularExpression), "\(file.lastPathComponent): \(token)")
            }
        }
        let storage = try String(contentsOf: package.appendingPathComponent("Sources/SinceKit/Screens/StorageScreen.swift"))
        XCTAssertFalse(storage.contains("Notes are stored in " + "Me" + "et on this Mac."))
        XCTAssertTrue(storage.contains("model.noteCount"))
        // The database file's size and location, revealed in Finder (not the old iCloud folders).
        XCTAssertTrue(storage.contains("model.databaseLocation"))
    }

    @MainActor func testTopBarWithoutTranscriptHasNoMoreTrigger() throws {
        var frames: [String: CGRect] = [:]
        let view = DSWindowTopBar()
            .frame(width: 1440)
            .environment(\.dsMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(DSShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        XCTAssertNotNil(ImageRenderer(content: view).cgImage)
        XCTAssertNil(frames["note-more"], "More must be absent without a transcript action")
    }
}
