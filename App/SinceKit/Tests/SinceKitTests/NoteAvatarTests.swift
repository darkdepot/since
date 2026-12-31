import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

@MainActor final class NoteAvatarTests: XCTestCase {
    func testOwnerNameMatchesCaseInsensitivelyAfterTrimming() {
        XCTAssertEqual(MeetAvatarTone.speaker("Alex Miller", ownerName: { "Alex Miller" }), .self)
        XCTAssertEqual(MeetAvatarTone.speaker("  aLEX mILLER \n", ownerName: { " Alex Miller " }), .self)
        XCTAssertNotEqual(MeetAvatarTone.speaker("Alex", ownerName: { "Alex Miller" }), .self)
        XCTAssertNotEqual(MeetAvatarTone.speaker("Speaker 1", ownerName: { "Alex Miller" }), .self)
    }
    func testEmptyNameIsNeverOwnerEvenWhenOwnerSourceIsEmpty() {
        for name in ["", "   \n"] {
            XCTAssertEqual(MeetAvatarTone.speaker(name, ownerName: { "" }), .unknown)
            XCTAssertEqual(MeetAvatarTone.speaker(name, ownerName: { "Alex Miller" }), .unknown)
        }
    }
    func testSeveralUnnamedSpeakersInOneRecordingHaveDifferentPaletteColors() throws {
        let rows = try XCTUnwrap(TranscriptUtterance.parse("""
        **Speaker 1** · 00:00
        First

        **Speaker 2** · 00:05
        Second

        **Speaker 3** · 00:10
        Third
        """))
        let tones = rows.map { MeetAvatarTone.speaker($0.speaker, ownerName: { "Owner" }) }
        XCTAssertTrue(tones.allSatisfy { $0 == nil })
        XCTAssertEqual(Set(rows.map { MeetAvatarPalette.index(for: $0.speaker) }).count, 3)
        for scheme in [ColorScheme.light, .dark] {
            let image = try XCTUnwrap(ImageRenderer(content: HStack(spacing: 12) {
                ForEach(rows) { row in MeetPersonAvatar(name: row.speaker, size: MeetSize.avatar, initials: row.initials) }
            }.environment(\.colorScheme, scheme)).cgImage)
            XCTAssertEqual(image.height, 22)
            let bitmap = NSBitmapImageRep(cgImage: image)
            let colors = try (0..<3).map { index in
                let color = try XCTUnwrap(bitmap.colorAt(x: index * 34 + 11, y: 3)?.usingColorSpace(.sRGB))
                return [color.redComponent, color.greenComponent, color.blueComponent]
            }
            XCTAssertEqual(Set(colors).count, 3)
        }
    }
}
