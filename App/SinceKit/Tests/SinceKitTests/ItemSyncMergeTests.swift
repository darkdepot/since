import Foundation
import XCTest
@testable import SinceKit

final class ItemSyncMergeTests: XCTestCase {

    // MARK: - AC4: Kill-switch constant

    func testItemSyncKillSwitchIsDisabledWithoutSetting() {
        XCTAssertFalse(ItemSync.enabled, "ItemSync.enabled must remain false until T11 enables it")
    }

    // MARK: - AC1: Full two-side action matrix (U14)

    private enum MatrixAction: CaseIterable, CustomStringConvertible {
        case none
        case fieldDifferent
        case fieldSame
        case text
        case child
        case delete

        var description: String {
            switch self {
            case .none: return "none"
            case .fieldDifferent: return "fieldDifferent"
            case .fieldSame: return "fieldSame"
            case .text: return "text"
            case .child: return "child"
            case .delete: return "delete"
            }
        }
    }

    private enum DeliveryMode: CaseIterable, CustomStringConvertible {
        case aUploadsFirst
        case bUploadsFirst
        case aUploadsFirstLostResponse
        case bUploadsFirstLostResponse

        var description: String {
            switch self {
            case .aUploadsFirst: return "aUploadsFirst"
            case .bUploadsFirst: return "bUploadsFirst"
            case .aUploadsFirstLostResponse: return "aUploadsFirstLostResponse"
            case .bUploadsFirstLostResponse: return "bUploadsFirstLostResponse"
            }
        }
    }

    func testFullTwoSideActionMatrixConvergesAcrossOrdersAndLostResponses() {
        let baseVersion = ItemSyncVersion(revision: 1, writer: "mac-seed")
        var base = ItemRecord(kind: "note", id: "item-1", version: baseVersion)
        base.setField("title", value: .string("Quarterly Review"), at: 100, writer: "mac-seed")
        base.setField("status", value: .string("open"), at: 100, writer: "mac-seed")
        base.setField("owner", value: .string("Nora Lin"), at: 100, writer: "mac-seed")
        base.setText("body", "Agenda: roadmap")
        base.upsertChild(
            "voiceLabels",
            strategy: .byID,
            row: ItemChildRow(
                id: "voice-1",
                fields: ["name": ItemField(value: .string("Owen Park"), stamp: .edited(updatedAt: 100, writer: "mac-seed"))]
            )
        )

        func apply(_ action: MatrixAction, to record: inout ItemRecord, writer: String, timestamp: Int64, sideTag: String) {
            switch action {
            case .none:
                break
            case .fieldDifferent:
                let key = writer == "mac-a" ? "status" : "owner"
                let val = writer == "mac-a" ? "in-progress" : "Maya Sato"
                record.setField(key, value: .string(val), at: timestamp, writer: writer)
            case .fieldSame:
                record.setField("title", value: .string("Title-\(sideTag)"), at: timestamp, writer: writer)
            case .text:
                record.setText("body", "Notes from \(sideTag)")
            case .child:
                record.upsertChild(
                    "voiceLabels",
                    strategy: .byID,
                    row: ItemChildRow(
                        id: "voice-\(sideTag)",
                        fields: ["name": ItemField(value: .string("Speaker \(sideTag)"), stamp: .edited(updatedAt: timestamp, writer: writer))]
                    )
                )
            case .delete:
                record.markDeleted(at: timestamp, writer: writer)
            }
        }

        for actionA in MatrixAction.allCases {
            for actionB in MatrixAction.allCases {
                for mode in DeliveryMode.allCases {
                    let context = "A=\(actionA) B=\(actionB) mode=\(mode)"
                    let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b"], initialRecord: base)

                    // Give mac-b a strictly later timestamp so same-field conflicts have a unique winner
                    // independent of delivery order.
                    apply(actionA, to: &sim.nodes["mac-a"]!.local, writer: "mac-a", timestamp: 200, sideTag: "A")
                    apply(actionB, to: &sim.nodes["mac-b"]!.local, writer: "mac-b", timestamp: 300, sideTag: "B")

                    switch mode {
                    case .aUploadsFirst:
                        _ = sim.upload("mac-a", loseResponse: false)
                        sim.fetch("mac-b")
                        _ = sim.upload("mac-b", loseResponse: false)
                        sim.fetch("mac-a")
                    case .bUploadsFirst:
                        _ = sim.upload("mac-b", loseResponse: false)
                        sim.fetch("mac-a")
                        _ = sim.upload("mac-a", loseResponse: false)
                        sim.fetch("mac-b")
                    case .aUploadsFirstLostResponse:
                        _ = sim.upload("mac-a", loseResponse: true)
                        sim.fetch("mac-b")
                        _ = sim.upload("mac-b", loseResponse: false)
                        sim.fetch("mac-a")
                    case .bUploadsFirstLostResponse:
                        _ = sim.upload("mac-b", loseResponse: true)
                        sim.fetch("mac-a")
                        _ = sim.upload("mac-a", loseResponse: false)
                        sim.fetch("mac-b")
                    }

                    sim.drainUntilQuiescent()

                    let finalA = sim.nodes["mac-a"]!.local
                    let finalB = sim.nodes["mac-b"]!.local
                    let server = sim.server!

                    // Both Macs must converge identically to the server.
                    XCTAssertEqual(finalA.isDeleted, finalB.isDeleted, context)
                    XCTAssertEqual(finalA.tombstone, finalB.tombstone, context)
                    XCTAssertEqual(finalA.content, finalB.content, context)
                    XCTAssertEqual(finalA.content, server.content, context)
                    XCTAssertEqual(finalA.tombstone, server.tombstone, context)

                    // Check semantic invariants per matrix cell.
                    switch (actionA, actionB) {
                    case (.delete, .none), (.none, .delete), (.delete, .delete):
                        XCTAssertTrue(finalA.isDeleted, "Uncontested or double delete must delete: \(context)")

                    case (.delete, _):
                        XCTAssertFalse(finalA.isDeleted, "Delete must yield to concurrent edit on B: \(context)")
                        verifySideEditPresent(actionB, in: finalA, sideTag: "B", writer: "mac-b", context: context)

                    case (_, .delete):
                        XCTAssertFalse(finalA.isDeleted, "Delete must yield to concurrent edit on A: \(context)")
                        verifySideEditPresent(actionA, in: finalA, sideTag: "A", writer: "mac-a", context: context)

                    case (.fieldSame, .fieldSame):
                        XCTAssertFalse(finalA.isDeleted, context)
                        XCTAssertEqual(finalA.content.fields["title"]?.value, .string("Title-B"), "Later timestamp wins: \(context)")

                    case (.text, .text):
                        XCTAssertFalse(finalA.isDeleted, context)
                        let body = finalA.content.texts["body"] ?? ""
                        XCTAssertTrue(body.contains("Notes from A"), "Text A must survive: \(context)")
                        XCTAssertTrue(body.contains("Notes from B"), "Text B must survive: \(context)")
                        XCTAssertTrue(body.contains("\n\n"), "Both versions separated by blank line: \(context)")

                    default:
                        XCTAssertFalse(finalA.isDeleted, context)
                        if actionA != .none {
                            verifySideEditPresent(actionA, in: finalA, sideTag: "A", writer: "mac-a", context: context)
                        }
                        if actionB != .none {
                            verifySideEditPresent(actionB, in: finalA, sideTag: "B", writer: "mac-b", context: context)
                        }
                    }

                    // AC3: Repeated sync writes nothing and changes nothing.
                    let writesAfterQuiescence = sim.syncRoundWithoutEdits()
                    XCTAssertEqual(writesAfterQuiescence, 0, "Repeated sync must not write: \(context)")
                    XCTAssertEqual(sim.nodes["mac-a"]!.local.content, finalA.content, context)
                    XCTAssertEqual(sim.nodes["mac-b"]!.local.content, finalB.content, context)
                }
            }
        }
    }

    private func verifySideEditPresent(
        _ action: MatrixAction,
        in record: ItemRecord,
        sideTag: String,
        writer: String,
        context: String
    ) {
        switch action {
        case .none, .delete:
            break
        case .fieldDifferent:
            if writer == "mac-a" {
                XCTAssertEqual(record.content.fields["status"]?.value, .string("in-progress"), context)
            } else {
                XCTAssertEqual(record.content.fields["owner"]?.value, .string("Maya Sato"), context)
            }
        case .fieldSame:
            XCTAssertEqual(record.content.fields["title"]?.value, .string("Title-\(sideTag)"), context)
        case .text:
            XCTAssertTrue((record.content.texts["body"] ?? "").contains("Notes from \(sideTag)"), context)
        case .child:
            XCTAssertEqual(
                record.content.children["voiceLabels"]?.rows["voice-\(sideTag)"]?.fields["name"]?.value,
                .string("Speaker \(sideTag)"),
                context
            )
        }
    }

    // MARK: - Field Merge Rules (U5, U11, U1)

    func testFieldMergeDifferentFieldsAndLWWAndWriterTieBreak() {
        let accepted = ItemField(value: .string("Nora"), stamp: .edited(updatedAt: 100, writer: "mac-a"))
        let localLater = ItemField(value: .string("Nora Lin"), stamp: .edited(updatedAt: 300, writer: "mac-a"))
        let serverEarlier = ItemField(value: .string("Nora L."), stamp: .edited(updatedAt: 200, writer: "mac-z"))

        XCTAssertEqual(
            ItemSyncMerge.mergeField(accepted: accepted, local: localLater, server: serverEarlier),
            localLater
        )
        XCTAssertEqual(
            ItemSyncMerge.mergeField(accepted: accepted, local: serverEarlier, server: localLater),
            localLater
        )

        // Equal timestamps break ties by lexicographically larger writer.
        let writerA = ItemField(value: .string("From A"), stamp: .edited(updatedAt: 250, writer: "mac-a"))
        let writerB = ItemField(value: .string("From B"), stamp: .edited(updatedAt: 250, writer: "mac-b"))
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: accepted, local: writerA, server: writerB), writerB)
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: accepted, local: writerB, server: writerA), writerB)

        // Equal timestamps and equal writer break ties by larger canonical bytes.
        let small = ItemField(value: .string("Alpha"), stamp: .edited(updatedAt: 250, writer: "mac-a"))
        let large = ItemField(value: .string("Beta"), stamp: .edited(updatedAt: 250, writer: "mac-a"))
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: accepted, local: small, server: large), large)
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: accepted, local: large, server: small), large)
    }

    func testFieldMergeClockSkewThreeWayPreservesSingleSideEdit() {
        let accepted = ItemField(value: .string("Draft"), stamp: .edited(updatedAt: 1_000, writer: "mac-fast-clock"))
        let serverSkewed = ItemField(value: .string("Final"), stamp: .edited(updatedAt: 500, writer: "mac-slow-clock"))

        // Local did not change -> server wins despite earlier clock timestamp.
        XCTAssertEqual(
            ItemSyncMerge.mergeField(accepted: accepted, local: accepted, server: serverSkewed),
            serverSkewed
        )
        // Server did not change -> local wins despite earlier clock timestamp.
        XCTAssertEqual(
            ItemSyncMerge.mergeField(accepted: accepted, local: serverSkewed, server: accepted),
            serverSkewed
        )
    }

    func testFieldMergeExplicitClearWhenOnlyOneSideChanges() {
        let accepted = ItemField(value: .string("+1-555-0100"), stamp: .edited(updatedAt: 100, writer: "mac-a"))
        let cleared = ItemField(value: .null, stamp: .edited(updatedAt: 200, writer: "mac-b"))

        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: accepted, local: accepted, server: cleared), cleared)
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: accepted, local: cleared, server: accepted), cleared)
    }

    func testPreSyncU11PriorityAndThreeMacOrderIndependence() {
        // 1. Filled beats empty even when empty has later updatedAt and owner source.
        let filledFactory = ItemField(value: .string("Northwind"), stamp: .preSync(source: .automaticOrFactory, updatedAt: nil))
        let emptyOwner = ItemField(value: .string(""), stamp: .preSync(source: .owner, updatedAt: 999))
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: filledFactory, server: emptyOwner), filledFactory)
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: emptyOwner, server: filledFactory), filledFactory)

        // 2. Owner-chosen beats automatic/factory even when automatic has later updatedAt.
        let ownerChoice = ItemField(value: .string("Custom Tag"), stamp: .preSync(source: .owner, updatedAt: 100))
        let factoryChoice = ItemField(value: .string("Default Tag"), stamp: .preSync(source: .automaticOrFactory, updatedAt: 999))
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: ownerChoice, server: factoryChoice), ownerChoice)
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: factoryChoice, server: ownerChoice), ownerChoice)

        // 3. Field with updatedAt beats field without updatedAt (e.g. updatedAt == createdAt).
        let withTime = ItemField(value: .string("A"), stamp: .preSync(source: .owner, updatedAt: 50))
        let withoutTime = ItemField(value: .string("Z"), stamp: .preSync(source: .owner, updatedAt: nil))
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: withTime, server: withoutTime), withTime)
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: withoutTime, server: withTime), withTime)

        // 4. Later updatedAt beats earlier updatedAt.
        let older = ItemField(value: .string("Z"), stamp: .preSync(source: .owner, updatedAt: 50))
        let newer = ItemField(value: .string("A"), stamp: .preSync(source: .owner, updatedAt: 60))
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: older, server: newer), newer)
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: newer, server: older), newer)

        // 5. Equal updatedAt (or both nil) breaks ties by larger UTF-8 bytes.
        let bytesSmall = ItemField(value: .string("Alpha"), stamp: .preSync(source: .owner, updatedAt: nil))
        let bytesLarge = ItemField(value: .string("Omega"), stamp: .preSync(source: .owner, updatedAt: nil))
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: bytesSmall, server: bytesLarge), bytesLarge)
        XCTAssertEqual(ItemSyncMerge.mergeField(accepted: nil, local: bytesLarge, server: bytesSmall), bytesLarge)

        // 6. All 6 connection orders of 3 Macs with mixed preSync + K2 fields converge identically.
        let candidates: [ItemField] = [
            ItemField(value: .string("Factory"), stamp: .preSync(source: .automaticOrFactory, updatedAt: 500)),
            ItemField(value: .string("OwnerNoTime"), stamp: .preSync(source: .owner, updatedAt: nil)),
            ItemField(value: .string("OwnerTimed"), stamp: .preSync(source: .owner, updatedAt: 100))
        ]
        let perms = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        let winners = perms.map { p in
            let firstTwo = ItemSyncMerge.mergeField(accepted: nil, local: candidates[p[0]], server: candidates[p[1]])
            return ItemSyncMerge.mergeField(accepted: nil, local: firstTwo, server: candidates[p[2]])
        }
        XCTAssertTrue(winners.allSatisfy { $0 == candidates[2] })
    }

    func testUnknownFutureFieldsAndChildCollectionsPreserved() {
        var accepted = ItemRecord(kind: "person", id: "p-1", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        accepted.setField("name", value: .string("Nora"), at: 100, writer: "mac-a")

        var local = accepted
        local.setField("name", value: .string("Nora Lin"), at: 200, writer: "mac-a")

        var server = accepted
        server.version = ItemSyncVersion(revision: 2, writer: "mac-future")
        server.setField("futureBadge", value: .string("vip"), at: 150, writer: "mac-future")
        server.upsertChild(
            "futureSubtable",
            strategy: .byID,
            row: ItemChildRow(
                id: "f-1",
                fields: ["flag": ItemField(value: .bool(true), stamp: .edited(updatedAt: 150, writer: "mac-future"))]
            )
        )

        let outcome = ItemSyncMerge.merge(
            baseline: ItemSyncBaseline(accepted: accepted),
            local: local,
            server: server
        )
        XCTAssertEqual(outcome.merged.content.fields["name"]?.value, .string("Nora Lin"))
        XCTAssertEqual(outcome.merged.content.fields["futureBadge"]?.value, .string("vip"))
        XCTAssertEqual(
            outcome.merged.content.children["futureSubtable"]?.rows["f-1"]?.fields["flag"]?.value,
            .bool(true)
        )
        XCTAssertTrue(outcome.needsUpload)
    }

    func testItemSyncValueJSONRoundTripAndCanonicalOrdering() throws {
        let values: [ItemSyncValue] = [
            .null,
            .bool(false),
            .bool(true),
            .int(-1_000_000),
            .int(0),
            .int(1),
            .int(42),
            .double(-42.0),
            .double(-1.5),
            .double(0.0),
            .double(0.5),
            .double(1.0),
            .double(3.25),
            .string(""),
            .string("Alpha"),
            .string("Привет"),
            .blob(Data([0x00, 0x01, 0x7F, 0xFF]))
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for value in values {
            let data = try encoder.encode(value)
            let decoded = try decoder.decode(ItemSyncValue.self, from: data)
            XCTAssertEqual(decoded, value)
        }
        // Integral doubles stay distinct from integers across JSON round-trips.
        let decodedDouble = try decoder.decode(ItemSyncValue.self, from: try encoder.encode(ItemSyncValue.double(1.0)))
        let decodedInt = try decoder.decode(ItemSyncValue.self, from: try encoder.encode(ItemSyncValue.int(1)))
        XCTAssertEqual(decodedDouble, .double(1.0))
        XCTAssertEqual(decodedInt, .int(1))
        XCTAssertNotEqual(decodedDouble, decodedInt)

        // Canonical bytes: -0.0 equals +0.0, negative ints precede positive ints, UTF-8 byte order preserved.
        XCTAssertEqual(ItemSyncValue.double(-0.0).canonicalBytes, ItemSyncValue.double(0.0).canonicalBytes)
        XCTAssertTrue(ItemSyncValue.int(-5).canonicalBytes.lexicographicallyPrecedes(ItemSyncValue.int(5).canonicalBytes))
        XCTAssertTrue(ItemSyncValue.double(-2.5).canonicalBytes.lexicographicallyPrecedes(ItemSyncValue.double(2.5).canonicalBytes))
        XCTAssertTrue(ItemSyncValue.string("A").canonicalBytes.lexicographicallyPrecedes(ItemSyncValue.string("B").canonicalBytes))
        XCTAssertFalse(ItemSyncValue.null.isFilled)
        XCTAssertFalse(ItemSyncValue.string("").isFilled)
        XCTAssertFalse(ItemSyncValue.blob(Data()).isFilled)
        XCTAssertTrue(ItemSyncValue.bool(false).isFilled)
        XCTAssertTrue(ItemSyncValue.int(0).isFilled)
    }

    // MARK: - Long Text Merge & Lost Response Recognition (U6, R3, AE1, AC3)

    func testLongTextMergeContainmentEmptyAndConcatenation() {
        // One-sided edits.
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "v1", local: "v1", server: "v2"), "v2")
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "v1", local: "v2", server: "v1"), "v2")
        // Identical concurrent edits do not duplicate.
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "v1", local: "same", server: "same"), "same")
        // Containment keeps the larger version without duplication.
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "v1", local: "hello", server: "hello world"), "hello world")
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "v1", local: "hello world", server: "hello"), "hello world")
        // Independent edits keep both full versions: server + blank line + local.
        XCTAssertEqual(
            ItemSyncMerge.mergeLongText(accepted: "base", local: "local note", server: "server note"),
            "server note\n\nlocal note"
        )
        // Clearing on one side while the other edits keeps the non-empty edit without stray blank lines.
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "base", local: "", server: "edited"), "edited")
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "base", local: "edited", server: ""), "edited")
        // Uncontested clearing works.
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "base", local: "", server: "base"), "")
        XCTAssertEqual(ItemSyncMerge.mergeLongText(accepted: "base", local: "base", server: ""), "")
    }

    func testThreeMacTextMergeDoesNotDuplicateSharedVersion() {
        var rev1 = ItemRecord(kind: "note", id: "n-3mac-text", version: ItemSyncVersion(revision: 1, writer: "mac-seed"))
        rev1.setText("body", "Исходный")

        let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b", "mac-c"], initialRecord: rev1)
        sim.nodes["mac-a"]!.local.setText("body", "Альфа")
        sim.nodes["mac-b"]!.local.setText("body", "Бета")
        sim.nodes["mac-c"]!.local.setText("body", "Гамма")

        // A uploads rev 2; both B and C fetch rev 2 before either uploads.
        XCTAssertTrue(sim.upload("mac-a", loseResponse: false))
        sim.fetch("mac-b")
        sim.fetch("mac-c")
        XCTAssertEqual(sim.nodes["mac-b"]!.local.content.texts["body"], "Альфа\n\nБета")
        XCTAssertEqual(sim.nodes["mac-c"]!.local.content.texts["body"], "Альфа\n\nГамма")

        // B uploads "Альфа\n\nБета", then C fetches it and merges without duplicating "Альфа".
        XCTAssertTrue(sim.upload("mac-b", loseResponse: false))
        sim.fetch("mac-c")
        XCTAssertEqual(sim.nodes["mac-c"]!.local.content.texts["body"], "Альфа\n\nБета\n\nГамма")

        sim.drainUntilQuiescent()
        for writer in ["mac-a", "mac-b", "mac-c"] {
            let body = sim.nodes[writer]!.local.content.texts["body"] ?? ""
            XCTAssertEqual(body, "Альфа\n\nБета\n\nГамма")
            XCTAssertEqual(body.components(separatedBy: "Альфа").count - 1, 1)
        }

        // Substring inside a different word must not be stripped as a shared block.
        XCTAssertEqual(
            ItemSyncMerge.mergeLongText(accepted: "Alpha", local: "Alpha\n\nGamma", server: "XAlphaY\n\nBeta"),
            "XAlphaY\n\nBeta\n\nAlpha\n\nGamma"
        )

        // Standalone remainder after a shared prefix must NOT be dropped when it is only a
        // substring of a different server block (e.g. "подписывать" vs "не подписывать").
        XCTAssertEqual(
            ItemSyncMerge.mergeLongText(
                accepted: "Контракт",
                local: "Контракт\n\nподписывать",
                server: "Контракт\n\nне подписывать"
            ),
            "Контракт\n\nне подписывать\n\nподписывать"
        )
    }

    func testCascadedThreeMacTextConflictDoesNotDuplicateEarlierSharedVersions() {
        var rev1 = ItemRecord(kind: "note", id: "n-3mac-cascade", version: ItemSyncVersion(revision: 1, writer: "mac-seed"))
        rev1.setText("body", "Исходный")

        let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b", "mac-c"], initialRecord: rev1)
        sim.nodes["mac-a"]!.local.setText("body", "Альфа")
        sim.nodes["mac-b"]!.local.setText("body", "Бета")
        sim.nodes["mac-c"]!.local.setText("body", "Гамма")

        // Round 1 conflict: A uploads "Альфа"; B and C fetch it -> "Альфа\n\nБета" and "Альфа\n\nГамма".
        XCTAssertTrue(sim.upload("mac-a", loseResponse: false))
        sim.fetch("mac-b")
        sim.fetch("mac-c")

        // Round 2 conflict before B or C upload: A overwrites to "Дельта" and uploads; B and C fetch it.
        sim.nodes["mac-a"]!.local.setText("body", "Дельта")
        XCTAssertTrue(sim.upload("mac-a", loseResponse: false))
        sim.fetch("mac-b")
        sim.fetch("mac-c")
        XCTAssertEqual(sim.nodes["mac-b"]!.local.content.texts["body"], "Дельта\n\nАльфа\n\nБета")
        XCTAssertEqual(sim.nodes["mac-c"]!.local.content.texts["body"], "Дельта\n\nАльфа\n\nГамма")

        // B uploads its merged text, then C fetches it -> neither "Дельта" nor "Альфа" is duplicated!
        XCTAssertTrue(sim.upload("mac-b", loseResponse: false))
        sim.fetch("mac-c")
        XCTAssertEqual(sim.nodes["mac-c"]!.local.content.texts["body"], "Дельта\n\nАльфа\n\nБета\n\nГамма")

        sim.drainUntilQuiescent()
        for writer in ["mac-a", "mac-b", "mac-c"] {
            let body = sim.nodes[writer]!.local.content.texts["body"] ?? ""
            XCTAssertEqual(body, "Дельта\n\nАльфа\n\nБета\n\nГамма")
            XCTAssertEqual(body.components(separatedBy: "Дельта").count - 1, 1)
            XCTAssertEqual(body.components(separatedBy: "Альфа").count - 1, 1)
        }
    }

    func testLostResponseRecognizedByRevisionAndWriterWithoutTextDuplication() {
        let rev1 = ItemRecord(
            kind: "note",
            id: "n-1",
            version: ItemSyncVersion(revision: 1, writer: "mac-b"),
            content: ItemContent(texts: ["body": "Initial"])
        )
        var local = rev1
        local.setText("body", "Draft from A")

        let baseline1 = ItemSyncBaseline(accepted: rev1)
        let prepared = ItemSyncMerge.prepareUpload(baseline: baseline1, local: local, writer: "mac-a")!
        XCTAssertEqual(prepared.outgoing.version, ItemSyncVersion(revision: 2, writer: "mac-a"))

        // Upload succeeds on server, but response is lost! Mac A stores pendingUpload.
        let baselineWithPending = ItemSyncBaseline(accepted: rev1, pendingUpload: prepared.pending)

        // Subcase 1: Mac A made NO further edits and fetches its own rev 2 from server.
        let outcome1 = ItemSyncMerge.merge(
            baseline: baselineWithPending,
            local: local,
            server: prepared.outgoing
        )
        XCTAssertTrue(outcome1.recognizedPendingUpload)
        XCTAssertFalse(outcome1.needsUpload)
        XCTAssertEqual(outcome1.merged.content.texts["body"], "Draft from A")
        XCTAssertNil(outcome1.baseline?.pendingUpload)

        // Subcase 2: Before fetching rev 2, Mac A rewrote the text completely (does NOT contain "Draft from A").
        // Recognizing (revision, writer) uses rev 2 as effective baseline and does NOT duplicate "Draft from A".
        var furtherEdited = local
        furtherEdited.setText("body", "Rewritten by A")
        let outcome2 = ItemSyncMerge.merge(
            baseline: baselineWithPending,
            local: furtherEdited,
            server: prepared.outgoing
        )
        XCTAssertTrue(outcome2.recognizedPendingUpload)
        XCTAssertTrue(outcome2.needsUpload)
        XCTAssertEqual(outcome2.merged.content.texts["body"], "Rewritten by A")

        // Subcase 3: Mac B fetched Mac A's rev 2, rewrote it to "Polished by B", and uploaded rev 3.
        // Mac A (still having local == "Draft from A" and pendingUpload snapshot) fetches rev 3 ->
        // recognizes rev 2 was incorporated into rev 3 and adopts "Polished by B" without duplication!
        var macBLocal = prepared.outgoing
        macBLocal.setText("body", "Polished by B")
        let rev3 = ItemSyncMerge.prepareUpload(
            baseline: ItemSyncBaseline(accepted: prepared.outgoing),
            local: macBLocal,
            writer: "mac-b"
        )!.outgoing

        let outcome3 = ItemSyncMerge.merge(
            baseline: baselineWithPending,
            local: local,
            server: rev3
        )
        XCTAssertTrue(outcome3.recognizedPendingUpload)
        XCTAssertFalse(outcome3.needsUpload)
        XCTAssertEqual(outcome3.merged.content.texts["body"], "Polished by B")
    }

    func testLostResponseFollowedByLocalClearAndRemoteOtherFieldEditPreservesClear() {
        var rev1 = ItemRecord(kind: "note", id: "n-lost-clear", version: ItemSyncVersion(revision: 1, writer: "mac-seed"))
        rev1.setField("title", value: .string("Old Title"), at: 100, writer: "mac-seed")
        rev1.setText("body", "")

        // Mac A writes "Draft" and uploads rev 2, losing the response.
        var macALocal = rev1
        macALocal.setText("body", "Draft")
        let prepared = ItemSyncMerge.prepareUpload(
            baseline: ItemSyncBaseline(accepted: rev1),
            local: macALocal,
            writer: "mac-a"
        )!
        let macABaseline = ItemSyncBaseline(accepted: rev1, pendingUpload: prepared.pending)

        // Mac A then clears the text back to "".
        macALocal.setText("body", "")

        // Mac B fetches rev 2 ("Draft"), edits only the title, and uploads rev 3.
        var macBLocal = prepared.outgoing
        macBLocal.setField("title", value: .string("New Title"), at: 200, writer: "mac-b")
        let rev3 = ItemSyncMerge.prepareUpload(
            baseline: ItemSyncBaseline(accepted: prepared.outgoing),
            local: macBLocal,
            writer: "mac-b"
        )!.outgoing

        // Mac A fetches rev 3: recognizes rev 2 via pendingUpload.snapshot so clearing "" survives
        // alongside Mac B's new title.
        let outcome = ItemSyncMerge.merge(baseline: macABaseline, local: macALocal, server: rev3)
        XCTAssertTrue(outcome.recognizedPendingUpload)
        XCTAssertTrue(outcome.needsUpload)
        XCTAssertEqual(outcome.merged.content.fields["title"]?.value, .string("New Title"))
        XCTAssertEqual(outcome.merged.content.texts["body"], "")
    }

    func testUnconfirmedPendingUploadStaysUnchangedAcrossSubsequentLocalEditsAndRetries() {
        // Exact B1 repro: A edits job title -> rev 2 accepted (answer lost); A edits phone and
        // calls prepareUpload again (must return exact stored rev 2, even if local reverted);
        // B fetches rev 2, edits name, uploads rev 3; A fetches rev 3 -> phone survives everywhere.
        var start = ItemRecord(kind: "person", id: "p-b1", version: ItemSyncVersion(revision: 1, writer: "init"))
        start.setField("name", value: .string("Нора"), at: 100, writer: "init")

        let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b"], initialRecord: start)

        // 1. Mac A edits job title and uploads rev 2 (accepted on server, response lost).
        sim.nodes["mac-a"]!.local.setField("title", value: .string("Директор"), at: 200, writer: "mac-a")
        XCTAssertTrue(sim.upload("mac-a", loseResponse: true))
        let firstPending = try! XCTUnwrap(sim.nodes["mac-a"]!.baseline?.pendingUpload)

        // Even if local temporarily reverts back to the accepted copy, prepareUpload must still
        // return the stored unconfirmed attempt unchanged (and merge with nil/duplicate needsUpload).
        let revertedCheck = ItemSyncMerge.prepareUpload(baseline: sim.nodes["mac-a"]!.baseline, local: start, writer: "mac-a")
        XCTAssertEqual(revertedCheck?.pending, firstPending)
        XCTAssertEqual(revertedCheck?.outgoing, firstPending.snapshot)
        XCTAssertTrue(ItemSyncMerge.merge(baseline: sim.nodes["mac-a"]!.baseline, local: start, server: nil).needsUpload)
        XCTAssertTrue(ItemSyncMerge.merge(baseline: sim.nodes["mac-a"]!.baseline, local: start, server: start).needsUpload)

        // 2. Mac A edits phone and attempts a second upload before any fetch (rejected, response lost).
        sim.nodes["mac-a"]!.local.setField("phone", value: .string("+1 555 0100"), at: 300, writer: "mac-a")
        let secondPrepared = ItemSyncMerge.prepareUpload(baseline: sim.nodes["mac-a"]!.baseline, local: sim.nodes["mac-a"]!.local, writer: "mac-a")
        XCTAssertEqual(secondPrepared?.pending, firstPending, "One (revision, writer) pair must never carry two different contents")
        XCTAssertFalse(sim.upload("mac-a", loseResponse: true))
        XCTAssertEqual(sim.nodes["mac-a"]!.baseline?.pendingUpload, firstPending)

        // 3. Mac B fetches rev 2, edits name, uploads rev 3.
        sim.fetch("mac-b")
        sim.nodes["mac-b"]!.local.setField("name", value: .string("Нора Лин"), at: 400, writer: "mac-b")
        XCTAssertTrue(sim.upload("mac-b", loseResponse: false))

        // 4. Mac A fetches rev 3 -> recognizes its first rev 2, keeps phone edit, uploads rev 4.
        sim.drainUntilQuiescent()
        for writer in ["mac-a", "mac-b"] {
            let fields = sim.nodes[writer]!.local.content.fields
            XCTAssertEqual(fields["name"]?.value, .string("Нора Лин"), writer)
            XCTAssertEqual(fields["title"]?.value, .string("Директор"), writer)
            XCTAssertEqual(fields["phone"]?.value, .string("+1 555 0100"), writer)
        }
        XCTAssertEqual(sim.syncRoundWithoutEdits(), 0)
    }

    func testUnconfirmedPendingUploadPreservesSubsequentChildLongTextAndAppendOnlyEdits() {
        var start = ItemRecord(kind: "note", id: "n-b1-rich", version: ItemSyncVersion(revision: 1, writer: "init"))
        start.setField("name", value: .string("Нора"), at: 100, writer: "init")
        start.setText("body", "Начало")

        let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b"], initialRecord: start)

        // 1. Mac A edits title and uploads rev 2 (accepted, response lost).
        sim.nodes["mac-a"]!.local.setField("title", value: .string("План"), at: 200, writer: "mac-a")
        XCTAssertTrue(sim.upload("mac-a", loseResponse: true))

        // 2. Mac A adds a child row, edits long text, appends an appendOnly event, and retries upload.
        sim.nodes["mac-a"]!.local.upsertChild(
            "tags",
            strategy: .byID,
            row: ItemChildRow(id: "t-1", fields: ["label": ItemField(value: .string("Важно"), stamp: .edited(updatedAt: 300, writer: "mac-a"))])
        )
        sim.nodes["mac-a"]!.local.setText("body", "Начало и правка A")
        sim.nodes["mac-a"]!.local.upsertChild(
            "events",
            strategy: .appendOnly,
            row: ItemChildRow(id: "ev-a", fields: ["kind": ItemField(value: .string("checked"), stamp: .edited(updatedAt: 310, writer: "mac-a"))])
        )
        XCTAssertFalse(sim.upload("mac-a", loseResponse: true))

        // 3. Mac B fetches rev 2, edits name, uploads rev 3.
        sim.fetch("mac-b")
        sim.nodes["mac-b"]!.local.setField("name", value: .string("Нора Лин"), at: 400, writer: "mac-b")
        XCTAssertTrue(sim.upload("mac-b", loseResponse: false))

        // 4. All unsent edits (child row, long text, appendOnly event) must survive on both Macs.
        sim.drainUntilQuiescent()
        for writer in ["mac-a", "mac-b"] {
            let content = sim.nodes[writer]!.local.content
            XCTAssertEqual(content.fields["name"]?.value, .string("Нора Лин"), writer)
            XCTAssertEqual(content.fields["title"]?.value, .string("План"), writer)
            XCTAssertEqual(content.children["tags"]?.rows["t-1"]?.fields["label"]?.value, .string("Важно"), writer)
            XCTAssertEqual(content.texts["body"], "Начало и правка A", writer)
            XCTAssertEqual(content.children["events"]?.rows["ev-a"]?.fields["kind"]?.value, .string("checked"), writer)
        }
        XCTAssertEqual(sim.syncRoundWithoutEdits(), 0)
    }

    func testUnconfirmedPendingUploadSubsequentEditBeatsRemoteDelete() {
        var start = ItemRecord(kind: "person", id: "p-b1-del", version: ItemSyncVersion(revision: 1, writer: "init"))
        start.setField("name", value: .string("Нора"), at: 100, writer: "init")

        let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b"], initialRecord: start)

        // 1. Mac A edits job title and uploads rev 2 (accepted, response lost).
        sim.nodes["mac-a"]!.local.setField("title", value: .string("Директор"), at: 200, writer: "mac-a")
        XCTAssertTrue(sim.upload("mac-a", loseResponse: true))

        // 2. Mac A edits phone and attempts a second upload (must keep rev 2 snapshot without phone).
        sim.nodes["mac-a"]!.local.setField("phone", value: .string("+1 555 0100"), at: 300, writer: "mac-a")
        XCTAssertFalse(sim.upload("mac-a", loseResponse: true))

        // 3. Mac B fetches rev 2 and deletes the record (uploads rev 3 tombstone).
        sim.fetch("mac-b")
        sim.nodes["mac-b"]!.local.markDeleted(at: 400, writer: "mac-b")
        XCTAssertTrue(sim.upload("mac-b", loseResponse: false))

        // 4. Mac A's unsent phone edit must defeat Mac B's deletion on both Macs!
        sim.drainUntilQuiescent()
        for writer in ["mac-a", "mac-b"] {
            let record = sim.nodes[writer]!.local
            XCTAssertFalse(record.isDeleted, "Unsent phone edit must beat remote delete (\(writer))")
            XCTAssertEqual(record.content.fields["title"]?.value, .string("Директор"), writer)
            XCTAssertEqual(record.content.fields["phone"]?.value, .string("+1 555 0100"), writer)
        }
        XCTAssertEqual(sim.syncRoundWithoutEdits(), 0)
    }

    func testLostResponseRecognizedForDeletionBothUncontestedAndContested() {
        var rev1 = ItemRecord(kind: "promise", id: "pr-1", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        rev1.setField("title", value: .string("Send deck"), at: 100, writer: "mac-a")

        var localDeleted = rev1
        localDeleted.markDeleted(at: 200, writer: "mac-a")

        let baseline1 = ItemSyncBaseline(accepted: rev1)
        let prepared = ItemSyncMerge.prepareUpload(baseline: baseline1, local: localDeleted, writer: "mac-a")!
        let baselinePending = ItemSyncBaseline(accepted: rev1, pendingUpload: prepared.pending)

        // Uncontested lost response: server returns rev 2 (deleted, mac-a) -> recognized, no re-upload.
        let uncontested = ItemSyncMerge.merge(
            baseline: baselinePending,
            local: localDeleted,
            server: prepared.outgoing
        )
        XCTAssertTrue(uncontested.recognizedPendingUpload)
        XCTAssertTrue(uncontested.merged.isDeleted)
        XCTAssertFalse(uncontested.needsUpload)

        // Contested lost response: Mac B edited rev 1, fetched rev 2 (deleted), resurrected as rev 3.
        var macBLocal = rev1
        macBLocal.setField("title", value: .string("Send final deck"), at: 250, writer: "mac-b")
        let bMerged = ItemSyncMerge.merge(
            baseline: ItemSyncBaseline(accepted: rev1),
            local: macBLocal,
            server: prepared.outgoing
        )
        XCTAssertFalse(bMerged.merged.isDeleted)
        let rev3 = ItemSyncMerge.prepareUpload(
            baseline: bMerged.baseline,
            local: bMerged.merged,
            writer: "mac-b"
        )!.outgoing

        let contested = ItemSyncMerge.merge(
            baseline: baselinePending,
            local: localDeleted,
            server: rev3
        )
        XCTAssertTrue(contested.recognizedPendingUpload)
        XCTAssertFalse(contested.merged.isDeleted)
        XCTAssertFalse(contested.needsUpload)
        XCTAssertEqual(contested.merged.content.fields["title"]?.value, .string("Send final deck"))
    }

    func testStaleAndDuplicateServerDeliveriesIgnoredWithoutDuplicationOrLosingPendingUpload() {
        let rev1 = ItemRecord(
            kind: "note",
            id: "n-2",
            version: ItemSyncVersion(revision: 1, writer: "mac-a"),
            content: ItemContent(texts: ["body": "Old version"])
        )
        let rev2 = ItemRecord(
            kind: "note",
            id: "n-2",
            version: ItemSyncVersion(revision: 2, writer: "mac-b"),
            incorporatedVersions: ["mac-a": 1, "mac-b": 2],
            content: ItemContent(texts: ["body": "Current version"])
        )

        var local = rev2
        local.setText("body", "Local edit on rev2")
        let baseline2 = ItemSyncBaseline(accepted: rev2)
        let prepared = ItemSyncMerge.prepareUpload(baseline: baseline2, local: local, writer: "mac-a")!
        let baselineWithPending = ItemSyncBaseline(accepted: rev2, pendingUpload: prepared.pending)

        // Stale rev1 arrives late -> ignored completely, pendingUpload preserved!
        let staleOutcome = ItemSyncMerge.merge(baseline: baselineWithPending, local: local, server: rev1)
        XCTAssertEqual(staleOutcome.merged.content.texts["body"], "Local edit on rev2")
        XCTAssertEqual(staleOutcome.baseline?.accepted?.version, rev2.version)
        XCTAssertEqual(staleOutcome.baseline?.pendingUpload, prepared.pending)
        XCTAssertTrue(staleOutcome.needsUpload)

        // Exact duplicate of rev2 arrives -> pendingUpload still preserved!
        let dupOutcome = ItemSyncMerge.merge(baseline: baselineWithPending, local: local, server: rev2)
        XCTAssertEqual(dupOutcome.merged.content.texts["body"], "Local edit on rev2")
        XCTAssertEqual(dupOutcome.baseline?.pendingUpload, prepared.pending)
        XCTAssertTrue(dupOutcome.needsUpload)

        // Finally, our own rev3 arrives -> recognized cleanly!
        let finalOutcome = ItemSyncMerge.merge(baseline: dupOutcome.baseline, local: local, server: prepared.outgoing)
        XCTAssertTrue(finalOutcome.recognizedPendingUpload)
        XCTAssertFalse(finalOutcome.needsUpload)
        XCTAssertEqual(finalOutcome.merged.content.texts["body"], "Local edit on rev2")
    }

    func testInitialRev1LostResponseRecognizedWithoutAcceptedBaseline() {
        var local = ItemRecord(kind: "note", id: "n-first")
        local.setText("body", "First offline draft")

        let prepared = ItemSyncMerge.prepareUpload(baseline: nil, local: local, writer: "mac-a")!
        XCTAssertEqual(prepared.outgoing.version, ItemSyncVersion(revision: 1, writer: "mac-a"))

        // Server accepted rev 1, but response was lost; Mac A records pendingUpload with accepted == nil
        // and then rewrites the local note completely before fetching rev 1.
        let pendingBaseline = ItemSyncBaseline(accepted: nil, pendingUpload: prepared.pending)
        var rewrittenLocal = local
        rewrittenLocal.setText("body", "Completely rewritten draft")

        let outcome = ItemSyncMerge.merge(
            baseline: pendingBaseline,
            local: rewrittenLocal,
            server: prepared.outgoing
        )
        XCTAssertTrue(outcome.recognizedPendingUpload)
        XCTAssertTrue(outcome.needsUpload)
        XCTAssertEqual(outcome.merged.content.texts["body"], "Completely rewritten draft")
        XCTAssertEqual(outcome.baseline?.accepted?.version, ItemSyncVersion(revision: 1, writer: "mac-a"))
    }

    // MARK: - Child Rows (U2, U5, U8)

    func testChildRowsByIDConcurrentEditBeatsDeleteAndVoiceLabelBeatsItemDelete() {
        var base = ItemRecord(kind: "person", id: "person-1", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        base.setField("name", value: .string("Owen Park"), at: 100, writer: "mac-a")
        base.upsertChild(
            "emails",
            strategy: .byID,
            row: ItemChildRow(
                id: "e-1",
                fields: ["address": ItemField(value: .string("owen@northwind.example"), stamp: .edited(updatedAt: 100, writer: "mac-a"))]
            )
        )

        // Child-level edit beats child-level delete in both orders.
        var deletedChild = base
        deletedChild.removeChild("emails", id: "e-1")

        var editedChild = base
        editedChild.upsertChild(
            "emails",
            strategy: .byID,
            row: ItemChildRow(
                id: "e-1",
                fields: ["address": ItemField(value: .string("owen.park@northwind.example"), stamp: .edited(updatedAt: 200, writer: "mac-b"))]
            )
        )
        editedChild.version = ItemSyncVersion(revision: 2, writer: "mac-b")

        let localDeletedVsServerEdited = ItemSyncMerge.merge(
            baseline: ItemSyncBaseline(accepted: base),
            local: deletedChild,
            server: editedChild
        )
        XCTAssertEqual(
            localDeletedVsServerEdited.merged.content.children["emails"]?.rows["e-1"]?.fields["address"]?.value,
            .string("owen.park@northwind.example")
        )

        var serverDeleted = deletedChild
        serverDeleted.version = ItemSyncVersion(revision: 2, writer: "mac-a")
        let localEditedVsServerDeleted = ItemSyncMerge.merge(
            baseline: ItemSyncBaseline(accepted: base),
            local: editedChild,
            server: serverDeleted
        )
        XCTAssertEqual(
            localEditedVsServerDeleted.merged.content.children["emails"]?.rows["e-1"]?.fields["address"]?.value,
            .string("owen.park@northwind.example")
        )

        // U8: Adding a voice label child row to a person counts as an edit and beats person deletion.
        var personWithVoice = base
        personWithVoice.upsertChild(
            "voiceLabels",
            strategy: .byID,
            row: ItemChildRow(
                id: "vl-1",
                fields: ["voiceID": ItemField(value: .string("v-42"), stamp: .edited(updatedAt: 250, writer: "mac-b"))]
            )
        )
        var personDeleted = base
        personDeleted.markDeleted(at: 260, writer: "mac-a")
        personDeleted.version = ItemSyncVersion(revision: 2, writer: "mac-a")

        let voiceVsDelete = ItemSyncMerge.merge(
            baseline: ItemSyncBaseline(accepted: base),
            local: personWithVoice,
            server: personDeleted
        )
        XCTAssertFalse(voiceVsDelete.merged.isDeleted, "Voice label assignment is an edit and must beat person deletion (U8)")
        XCTAssertNotNil(voiceVsDelete.merged.content.children["voiceLabels"]?.rows["vl-1"])
    }

    func testChildLinksDeduplicateByURLKeyAcrossTwoAndThreeMacsInAnyOrder() {
        func makeLink(_ id: String, urlKey: String, title: String, at ts: Int64, writer: String) -> ItemChildCollection {
            ItemChildCollection(
                strategy: .byIDAndSecondaryKey("urlKey"),
                rows: [
                    id: ItemChildRow(
                        id: id,
                        fields: [
                            "urlKey": ItemField(value: .string(urlKey), stamp: .edited(updatedAt: ts, writer: writer)),
                            "title": ItemField(value: .string(title), stamp: .edited(updatedAt: ts, writer: writer))
                        ]
                    )
                ]
            )
        }

        let a = makeLink("link-c", urlKey: "https://northwind.example/spec", title: "Spec A", at: 100, writer: "mac-a")
        let b = makeLink("link-a", urlKey: "https://northwind.example/spec", title: "Spec B", at: 300, writer: "mac-b")
        let c = makeLink("link-b", urlKey: "https://northwind.example/spec", title: "Spec C", at: 200, writer: "mac-c")

        let collections = [a, b, c]
        let perms = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        for perm in perms {
            let first = ItemSyncMerge.mergeChildren(accepted: nil, local: collections[perm[0]], server: collections[perm[1]])
            let final = ItemSyncMerge.mergeChildren(accepted: nil, local: first, server: collections[perm[2]])
            XCTAssertEqual(final?.rows.count, 1, "Duplicate urlKey rows must collapse into one row")
            XCTAssertEqual(final?.rows["link-a"]?.fields["title"]?.value, .string("Spec B"))
            XCTAssertEqual(final?.rows["link-a"]?.fields["urlKey"]?.value, .string("https://northwind.example/spec"))
        }
    }

    func testAppendOnlyPromiseEventsUnionNeverDropsRows() {
        let e1 = ItemChildRow(id: "ev-1", fields: ["kind": ItemField(value: .string("created"), stamp: .edited(updatedAt: 100, writer: "mac-a"))])
        let e2 = ItemChildRow(id: "ev-2", fields: ["kind": ItemField(value: .string("mentioned"), stamp: .edited(updatedAt: 200, writer: "mac-a"))])
        let e3 = ItemChildRow(id: "ev-3", fields: ["kind": ItemField(value: .string("completed"), stamp: .edited(updatedAt: 300, writer: "mac-b"))])

        let accepted = ItemChildCollection(strategy: .appendOnly, rows: ["ev-1": e1])
        let local = ItemChildCollection(strategy: .appendOnly, rows: ["ev-2": e2]) // even if ev-1 was omitted locally
        let server = ItemChildCollection(strategy: .appendOnly, rows: ["ev-1": e1, "ev-3": e3])

        let merged = ItemSyncMerge.mergeChildren(accepted: accepted, local: local, server: server)
        XCTAssertEqual(Set(merged.map { Array($0.rows.keys) } ?? []), ["ev-1", "ev-2", "ev-3"])
    }

    func testPrepareUploadAndDuplicateFetchPreserveAcceptedAppendOnlyRows() {
        let e1 = ItemChildRow(id: "ev-1", fields: ["kind": ItemField(value: .string("created"), stamp: .edited(updatedAt: 100, writer: "mac-a"))])
        let e2 = ItemChildRow(id: "ev-2", fields: ["kind": ItemField(value: .string("mentioned"), stamp: .edited(updatedAt: 200, writer: "mac-a"))])

        var accepted = ItemRecord(kind: "promise", id: "pr-ev", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        accepted.upsertChild("events", strategy: .appendOnly, row: e1)

        // Local copy accidentally omits ev-1 and adds ev-2.
        var local = ItemRecord(kind: "promise", id: "pr-ev", version: accepted.version)
        local.upsertChild("events", strategy: .appendOnly, row: e2)
        let baseline = ItemSyncBaseline(accepted: accepted)

        // Direct prepareUpload must still preserve ev-1 alongside ev-2.
        let prepared = ItemSyncMerge.prepareUpload(baseline: baseline, local: local, writer: "mac-a")!
        XCTAssertEqual(Set(prepared.outgoing.content.children["events"].map { Array($0.rows.keys) } ?? []), ["ev-1", "ev-2"])

        // Exact-duplicate server fetch must also restore ev-1 without dropping it.
        let dupOutcome = ItemSyncMerge.merge(baseline: baseline, local: local, server: accepted)
        XCTAssertEqual(Set(dupOutcome.merged.content.children["events"].map { Array($0.rows.keys) } ?? []), ["ev-1", "ev-2"])
        XCTAssertTrue(dupOutcome.needsUpload)
    }

    func testChildRowConcurrentResurrectionPreservesAncestorAcrossClockSkew() {
        var rev1 = ItemRecord(kind: "note", id: "n-child-skew", version: ItemSyncVersion(revision: 1, writer: "mac-seed"))
        rev1.upsertChild(
            "links",
            strategy: .byIDAndSecondaryKey("urlKey"),
            row: ItemChildRow(
                id: "lnk-1",
                fields: [
                    "urlKey": ItemField(value: .string("https://old.example"), stamp: .edited(updatedAt: 100, writer: "mac-seed")),
                    "title": ItemField(value: .string("Old"), stamp: .edited(updatedAt: 100, writer: "mac-seed"))
                ]
            )
        )

        let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b", "mac-c"], initialRecord: rev1)

        // A deletes the link and uploads rev 2.
        sim.nodes["mac-a"]!.local.removeChild("links", id: "lnk-1")
        XCTAssertTrue(sim.upload("mac-a", loseResponse: false))

        // B (slow clock: timestamp 90 < 100) edits only title -> "New".
        var rowB = sim.nodes["mac-b"]!.local.content.children["links"]!.rows["lnk-1"]!
        rowB.fields["title"] = ItemField(value: .string("New"), stamp: .edited(updatedAt: 90, writer: "mac-b"))
        sim.nodes["mac-b"]!.local.upsertChild("links", strategy: .byIDAndSecondaryKey("urlKey"), row: rowB)

        // C edits only urlKey -> "https://new.example" (leaving title untouched at "Old"@100).
        var rowC = sim.nodes["mac-c"]!.local.content.children["links"]!.rows["lnk-1"]!
        rowC.fields["urlKey"] = ItemField(value: .string("https://new.example"), stamp: .edited(updatedAt: 110, writer: "mac-c"))
        sim.nodes["mac-c"]!.local.upsertChild("links", strategy: .byIDAndSecondaryKey("urlKey"), row: rowC)

        // Both B and C receive rev 2 (link deleted on server) before uploading.
        sim.fetch("mac-b")
        sim.fetch("mac-c")

        // B uploads resurrected link (rev 3); C fetches rev 3 -> ancestor preserved so B's "New"@90 wins!
        XCTAssertTrue(sim.upload("mac-b", loseResponse: false))
        sim.fetch("mac-c")
        sim.drainUntilQuiescent()

        for writer in ["mac-a", "mac-b", "mac-c"] {
            let link = sim.nodes[writer]!.local.content.children["links"]?.rows["lnk-1"]
            XCTAssertEqual(link?.fields["title"]?.value, .string("New"), "B's single-sided edit must not be lost under clock skew (\(writer))")
            XCTAssertEqual(link?.fields["urlKey"]?.value, .string("https://new.example"), writer)
        }
    }

    // MARK: - Deletion & Resurrection Edge Cases (R4, AE2, U8)

    func testDeletionYieldsToMismatchedServerVersionEvenWhenContentMatches() {
        var rev1 = ItemRecord(kind: "promise", id: "pr-2", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        rev1.setField("title", value: .string("Follow up"), at: 100, writer: "mac-a")

        var localDeleted = rev1
        localDeleted.markDeleted(at: 200, writer: "mac-a")

        // Server moved to revision 3 (e.g. edited and edited back) with different version than accepted rev1.
        var serverRev3 = rev1
        serverRev3.version = ItemSyncVersion(revision: 3, writer: "mac-b")

        let outcome = ItemSyncMerge.merge(
            baseline: ItemSyncBaseline(accepted: rev1),
            local: localDeleted,
            server: serverRev3
        )
        XCTAssertFalse(outcome.merged.isDeleted, "Deletion must yield to any mismatched server version (U8)")
        XCTAssertFalse(outcome.needsUpload)
    }

    func testThreeMacConcurrentResurrectionOverTombstonePreservesBaselineAndAvoidsTextDuplication() {
        var rev1 = ItemRecord(kind: "note", id: "n-resurrect", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        rev1.setField("title", value: .string("Kickoff"), at: 100, writer: "mac-a")
        rev1.setText("body", "Original notes")

        let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b", "mac-c"], initialRecord: rev1)

        // Mac A deletes and uploads rev 2 (tombstone).
        sim.nodes["mac-a"]!.local.markDeleted(at: 200, writer: "mac-a")
        XCTAssertTrue(sim.upload("mac-a", loseResponse: false))

        // Mac B edits only title (body untouched), fetches rev 2 (keeps alive), does not upload yet.
        sim.nodes["mac-b"]!.local.setField("title", value: .string("Kickoff Q3"), at: 210, writer: "mac-b")
        sim.fetch("mac-b")
        XCTAssertFalse(sim.nodes["mac-b"]!.local.isDeleted)

        // Mac C rewrites body completely, fetches rev 2 (keeps alive), does not upload yet.
        sim.nodes["mac-c"]!.local.setText("body", "Rewritten notes from C")
        sim.fetch("mac-c")
        XCTAssertFalse(sim.nodes["mac-c"]!.local.isDeleted)

        // Now Mac B uploads rev 3 (title="Kickoff Q3", body="Original notes"), then Mac C fetches rev 3!
        XCTAssertTrue(sim.upload("mac-b", loseResponse: false))
        sim.fetch("mac-c")

        // Because Mac C preserved lastLiveContent across the tombstone, Mac C knows rev 3's body
        // ("Original notes") is unchanged from rev 1 and does NOT duplicate it!
        XCTAssertEqual(sim.nodes["mac-c"]!.local.content.fields["title"]?.value, .string("Kickoff Q3"))
        XCTAssertEqual(sim.nodes["mac-c"]!.local.content.texts["body"], "Rewritten notes from C")

        sim.drainUntilQuiescent()
        for writer in ["mac-a", "mac-b", "mac-c"] {
            XCTAssertFalse(sim.nodes[writer]!.local.isDeleted)
            XCTAssertEqual(sim.nodes[writer]!.local.content.fields["title"]?.value, .string("Kickoff Q3"))
            XCTAssertEqual(sim.nodes[writer]!.local.content.texts["body"], "Rewritten notes from C")
        }
    }

    func testDeleteThenResurrectThenDeleteAgainConverges() {
        var rev1 = ItemRecord(kind: "promise", id: "pr-3", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        rev1.setField("title", value: .string("Initial"), at: 100, writer: "mac-a")

        let sim = TwoOrThreeMacSimulator(writers: ["mac-a", "mac-b"], initialRecord: rev1)
        sim.nodes["mac-a"]!.local.markDeleted(at: 200, writer: "mac-a")
        sim.nodes["mac-b"]!.local.setField("title", value: .string("Edited"), at: 210, writer: "mac-b")
        sim.drainUntilQuiescent()

        XCTAssertFalse(sim.nodes["mac-a"]!.local.isDeleted)
        XCTAssertEqual(sim.nodes["mac-a"]!.local.content.fields["title"]?.value, .string("Edited"))

        // After seeing the resurrected edit, Mac A deletes explicitly again -> deletes on both Macs!
        sim.nodes["mac-a"]!.local.markDeleted(at: 400, writer: "mac-a")
        sim.drainUntilQuiescent()

        XCTAssertTrue(sim.nodes["mac-a"]!.local.isDeleted)
        XCTAssertTrue(sim.nodes["mac-b"]!.local.isDeleted)
        XCTAssertEqual(sim.nodes["mac-a"]!.local.tombstone, sim.nodes["mac-b"]!.local.tombstone)
    }

    func testNeverSyncedLocalDeletionDoesNotUploadTombstone() {
        var neverSynced = ItemRecord(kind: "note", id: "local-only")
        neverSynced.markDeleted(at: 100, writer: "mac-a")

        XCTAssertNil(ItemSyncMerge.prepareUpload(baseline: nil, local: neverSynced, writer: "mac-a"))
        let outcome = ItemSyncMerge.merge(baseline: nil, local: neverSynced, server: nil)
        XCTAssertFalse(outcome.needsUpload)
    }

    // MARK: - AC3: Idempotence & Determinism

    func testRepeatedMergeIdempotenceAndDeterminism() throws {
        var accepted = ItemRecord(kind: "note", id: "n-idem", version: ItemSyncVersion(revision: 1, writer: "mac-a"))
        accepted.setField("title", value: .string("Base"), at: 100, writer: "mac-a")
        accepted.setText("body", "Start")

        var local = accepted
        local.setField("title", value: .string("Local"), at: 200, writer: "mac-a")
        local.setText("body", "Local paragraph")

        var server = accepted
        server.version = ItemSyncVersion(revision: 2, writer: "mac-b")
        server.setField("title", value: .string("Server"), at: 200, writer: "mac-b")
        server.setText("body", "Server paragraph")

        let first = ItemSyncMerge.merge(baseline: ItemSyncBaseline(accepted: accepted), local: local, server: server)
        let second = ItemSyncMerge.merge(baseline: ItemSyncBaseline(accepted: accepted), local: local, server: server)
        XCTAssertEqual(first, second, "Identical inputs must produce identical outputs")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(first.merged), try encoder.encode(second.merged))

        // Re-merging the already-merged local copy with the same server copy does not multiply text versions.
        let remergedSameServer = ItemSyncMerge.merge(baseline: first.baseline, local: first.merged, server: server)
        XCTAssertEqual(remergedSameServer.merged.content.texts["body"], "Server paragraph\n\nLocal paragraph")

        // After uploading and confirming, repeated merges do nothing and need no upload.
        let uploaded = ItemSyncMerge.prepareUpload(baseline: first.baseline, local: first.merged, writer: "mac-a")!.outgoing
        let confirmedBaseline = ItemSyncMerge.confirmUpload(baseline: first.baseline, uploaded: uploaded)
        let afterConfirm = ItemSyncMerge.merge(baseline: confirmedBaseline, local: uploaded, server: uploaded)
        XCTAssertFalse(afterConfirm.needsUpload)
        XCTAssertEqual(afterConfirm.merged, uploaded)
    }

    // MARK: - AC2: Randomized 2-Mac and 3-Mac Convergence with Retries, Stale Deliveries & Lost Responses

    func testRandomizedTwoAndThreeMacConvergenceWithRetriesAndLostResponses() {
        for seed in UInt64(1)...UInt64(40) {
            runRandomizedScenario(writers: ["mac-a", "mac-b"], seed: seed, steps: 35)
        }
        for seed in UInt64(101)...UInt64(180) {
            runRandomizedScenario(writers: ["mac-a", "mac-b", "mac-c"], seed: seed, steps: 45)
        }
    }

    private func runRandomizedScenario(writers: [String], seed: UInt64, steps: Int) {
        var rng = SplitMix64(seed: seed)
        var logicalClock: Int64 = 1_000
        let nextTime: () -> Int64 = {
            // Occasionally keep the exact same timestamp (~20%) to exercise writer tie-breaks.
            if rng.nextInt(5) != 0 {
                logicalClock += Int64(rng.nextInt(10) + 1)
            }
            return logicalClock
        }

        let initialVersion = ItemSyncVersion(revision: 1, writer: writers[0])
        var initial = ItemRecord(kind: "note", id: "rand-\(seed)", version: initialVersion)
        initial.setField("title", value: .string("Seed \(seed)"), at: 500, writer: writers[0])
        initial.setField("owner", value: .string("Nora Lin"), at: 500, writer: writers[0])
        initial.setField("priority", value: .int(1), at: 500, writer: writers[0])
        initial.setText("body", "Start-\(seed)")
        initial.upsertChild(
            "events",
            strategy: .appendOnly,
            row: ItemChildRow(
                id: "ev-0",
                fields: ["type": ItemField(value: .string("init"), stamp: .edited(updatedAt: 500, writer: writers[0]))]
            )
        )

        let sim = TwoOrThreeMacSimulator(writers: writers, initialRecord: initial)
        var serverHistory: [ItemRecord] = [initial]
        // Track every prepared (revision, writer) -> outgoing snapshot to assert one pair
        // never stands for two different contents across retries after lost answers.
        var seenAttemptContents: [ItemSyncVersion: ItemRecord] = [:]
        var editCounter = 0

        for _ in 0..<steps {
            let writer = writers[rng.nextInt(writers.count)]
            let op = rng.nextInt(100)

            if op < 16 {
                // Edit a scalar field.
                let fieldKeys = ["title", "owner", "priority", "tag"]
                let key = fieldKeys[rng.nextInt(fieldKeys.count)]
                editCounter += 1
                let value: ItemSyncValue = key == "priority"
                    ? .int(Int64(rng.nextInt(5)))
                    : .string("\(writer)-v\(editCounter)")
                sim.nodes[writer]!.local.setField(key, value: value, at: nextTime(), writer: writer)
            } else if op < 30 {
                // Edit long text (mix of appending and independent edits).
                editCounter += 1
                let token = "T\(editCounter)-\(writer)"
                let current = sim.nodes[writer]!.local.content.texts["body"] ?? ""
                if rng.nextInt(2) == 0 && !current.isEmpty {
                    sim.nodes[writer]!.local.setText("body", current + " " + token)
                } else {
                    sim.nodes[writer]!.local.setText("body", token)
                }
            } else if op < 40 {
                // Add or edit a keyed child row.
                let rowID = "child-\(rng.nextInt(3))"
                editCounter += 1
                sim.nodes[writer]!.local.upsertChild(
                    "tags",
                    strategy: .byID,
                    row: ItemChildRow(
                        id: rowID,
                        fields: ["label": ItemField(value: .string("L\(editCounter)"), stamp: .edited(updatedAt: nextTime(), writer: writer))]
                    )
                )
            } else if op < 45 {
                // Remove a keyed child row.
                let rowID = "child-\(rng.nextInt(3))"
                if !sim.nodes[writer]!.local.isDeleted {
                    sim.nodes[writer]!.local.removeChild("tags", id: rowID)
                }
            } else if op < 53 {
                // Add a link with overlapping urlKey to test secondary-key deduplication.
                editCounter += 1
                let urlKey = "https://northwind.example/doc-\(rng.nextInt(2))"
                sim.nodes[writer]!.local.upsertChild(
                    "links",
                    strategy: .byIDAndSecondaryKey("urlKey"),
                    row: ItemChildRow(
                        id: "lnk-\(writer)-\(editCounter)",
                        fields: [
                            "urlKey": ItemField(value: .string(urlKey), stamp: .edited(updatedAt: nextTime(), writer: writer)),
                            "title": ItemField(value: .string("Doc \(editCounter)"), stamp: .edited(updatedAt: nextTime(), writer: writer))
                        ]
                    )
                )
            } else if op < 60 {
                // Append an append-only event.
                editCounter += 1
                sim.nodes[writer]!.local.upsertChild(
                    "events",
                    strategy: .appendOnly,
                    row: ItemChildRow(
                        id: "ev-\(writer)-\(editCounter)",
                        fields: ["seq": ItemField(value: .int(Int64(editCounter)), stamp: .edited(updatedAt: nextTime(), writer: writer))]
                    )
                )
            } else if op < 65 {
                // Explicit deletion (low probability so items alternate between deleted and edited).
                sim.nodes[writer]!.local.markDeleted(at: nextTime(), writer: writer)
            } else if op < 78 {
                // Fetch latest server state.
                sim.fetch(writer)
            } else if op < 84 {
                // Deliver a stale/historical server snapshot out of order.
                let stale = serverHistory[rng.nextInt(serverHistory.count)]
                sim.deliver(stale, to: writer)
            } else if op < 92 {
                // Attempt upload, sometimes with lost response (45% chance).
                let loseResponse = rng.nextInt(100) < 45
                let prepared = ItemSyncMerge.prepareUpload(
                    baseline: sim.nodes[writer]!.baseline,
                    local: sim.nodes[writer]!.local,
                    writer: writer
                )
                let accepted = sim.upload(writer, loseResponse: loseResponse)
                if (accepted || loseResponse), let outgoing = prepared?.outgoing, let version = outgoing.version {
                    if let prior = seenAttemptContents[version] {
                        XCTAssertEqual(prior, outgoing, "Reused accepted/unconfirmed (rev, writer) with different content (seed=\(seed))")
                    } else {
                        seenAttemptContents[version] = outgoing
                    }
                }
                if accepted, let server = sim.server {
                    serverHistory.append(server)
                }
            } else {
                // Second upload attempt after a lost answer, with a fresh local edit in between.
                let targetWriter = writers.first { sim.nodes[$0]?.baseline?.pendingUpload != nil } ?? writer
                if let pendingBefore = sim.nodes[targetWriter]?.baseline?.pendingUpload {
                    editCounter += 1
                    sim.nodes[targetWriter]!.local.setField(
                        "tag",
                        value: .string("after-lost-\(editCounter)"),
                        at: nextTime(),
                        writer: targetWriter
                    )
                    let retryPrepared = ItemSyncMerge.prepareUpload(
                        baseline: sim.nodes[targetWriter]!.baseline,
                        local: sim.nodes[targetWriter]!.local,
                        writer: targetWriter
                    )
                    XCTAssertEqual(retryPrepared?.pending, pendingBefore, "Retry after lost answer must keep first pending attempt (seed=\(seed))")
                    if sim.upload(targetWriter, loseResponse: true), let server = sim.server {
                        serverHistory.append(server)
                    }
                } else {
                    if sim.upload(targetWriter, loseResponse: true), let server = sim.server {
                        serverHistory.append(server)
                    }
                }
            }
        }

        // Before quiescence, snapshot every Mac that currently holds a live unviewed local edit
        // (differs from its effective baseline) so we can verify no unviewed edit is silently dropped.
        var writersWithUnviewedLiveEdits: [(writer: String, unviewedText: String?, eventIDs: Set<String>)] = []
        for writer in writers {
            let node = sim.nodes[writer]!
            let effectiveAccepted: ItemRecord?
            if let pending = node.baseline?.pendingUpload,
               let currentServer = sim.server,
               currentServer.recognizes(pending.version) {
                effectiveAccepted = pending.snapshot
            } else {
                effectiveAccepted = node.baseline?.accepted
            }
            let hasUnsentLiveEdit = !node.local.isDeleted && (
                effectiveAccepted == nil
                    || effectiveAccepted!.isDeleted
                    || node.local.content != effectiveAccepted!.content
            )
            if hasUnsentLiveEdit {
                let localBody = node.local.content.texts["body"]
                let acceptedBody = effectiveAccepted.flatMap { $0.isDeleted ? node.baseline?.lastLiveContent?.texts["body"] : $0.content.texts["body"] }
                let unviewedText = (localBody != acceptedBody && !(localBody ?? "").isEmpty) ? localBody : nil
                let events = Set(node.local.content.children["events"].map { Array($0.rows.keys) } ?? [])
                writersWithUnviewedLiveEdits.append((writer, unviewedText, events))
            }
        }

        sim.drainUntilQuiescent()

        let server = sim.server!
        for writer in writers {
            let local = sim.nodes[writer]!.local
            XCTAssertEqual(local.isDeleted, server.isDeleted, "seed=\(seed) writer=\(writer)")
            XCTAssertEqual(local.tombstone, server.tombstone, "seed=\(seed) writer=\(writer)")
            XCTAssertEqual(local.content, server.content, "seed=\(seed) writer=\(writer)")
        }

        // Unviewed live edits present before quiescence must keep the item alive and survive!
        if !writersWithUnviewedLiveEdits.isEmpty {
            XCTAssertFalse(server.isDeleted, "Unviewed live edit must never be erased by deletion (seed=\(seed))")
            let finalBody = server.content.texts["body"] ?? ""
            let finalEvents = Set(server.content.children["events"].map { Array($0.rows.keys) } ?? [])
            for entry in writersWithUnviewedLiveEdits {
                if let unviewedText = entry.unviewedText {
                    for block in unviewedText.components(separatedBy: "\n\n") where !block.isEmpty {
                        XCTAssertTrue(
                            finalBody.contains(block),
                            "Unviewed text block '\(block)' must survive in converged body (seed=\(seed) writer=\(entry.writer))"
                        )
                    }
                }
                XCTAssertTrue(
                    entry.eventIDs.isSubset(of: finalEvents),
                    "Append-only events from unviewed edit must survive (seed=\(seed) writer=\(entry.writer))"
                )
            }
        }

        // Secondary key uniqueness invariant on links.
        if let links = server.content.children["links"] {
            let urlKeys = links.rows.values.compactMap { row -> String? in
                if case .string(let key) = row.fields["urlKey"]?.value, !key.isEmpty { return key }
                return nil
            }
            XCTAssertEqual(urlKeys.count, Set(urlKeys).count, "Duplicate urlKey survived merge (seed=\(seed))")
        }

        // AC3: Repeated sync rounds after quiescence must not write or alter anything.
        let snapshotBefore = server
        XCTAssertEqual(sim.syncRoundWithoutEdits(), 0, "seed=\(seed)")
        XCTAssertEqual(sim.syncRoundWithoutEdits(), 0, "seed=\(seed)")
        XCTAssertEqual(sim.server, snapshotBefore, "seed=\(seed)")
    }

    func testRandomizedInitialPreSyncThreeMacConvergence() {
        let writers = ["mac-a", "mac-b", "mac-c"]
        for seed in UInt64(1)...UInt64(24) {
            var rng = SplitMix64(seed: seed + 9_000)

            var recA = ItemRecord(kind: "person", id: "shared-person")
            recA.setPreSyncField("name", value: .string("Nora Lin"), source: .owner, updatedAt: 200)
            recA.setPreSyncField("bio", value: .string(""), source: .owner, updatedAt: 500)
            recA.setPreSyncField("role", value: .string("Default"), source: .automaticOrFactory, updatedAt: 900)
            recA.setText("notes", "Mac A notes")
            recA.upsertChild(
                "links",
                strategy: .byIDAndSecondaryKey("urlKey"),
                row: ItemChildRow(
                    id: "lnk-c",
                    fields: [
                        "urlKey": ItemField(value: .string("https://northwind.example"), stamp: .preSync(source: .owner, updatedAt: 100)),
                        "title": ItemField(value: .string(""), stamp: .preSync(source: .owner, updatedAt: 100))
                    ]
                )
            )

            var recB = ItemRecord(kind: "person", id: "shared-person")
            recB.setPreSyncField("name", value: .string("Nora"), source: .owner, updatedAt: 100)
            recB.setPreSyncField("bio", value: .string("Product Lead"), source: .owner, updatedAt: nil)
            recB.setPreSyncField("role", value: .string("Lead"), source: .owner, updatedAt: 150)
            recB.setText("notes", "Mac B notes")
            recB.upsertChild(
                "links",
                strategy: .byIDAndSecondaryKey("urlKey"),
                row: ItemChildRow(
                    id: "lnk-a",
                    fields: [
                        "urlKey": ItemField(value: .string("https://northwind.example"), stamp: .preSync(source: .owner, updatedAt: 200)),
                        "title": ItemField(value: .string("Northwind"), stamp: .preSync(source: .owner, updatedAt: 200))
                    ]
                )
            )

            var recC = ItemRecord(kind: "person", id: "shared-person")
            recC.setPreSyncField("name", value: .string("Nora Lin"), source: .automaticOrFactory, updatedAt: 999)
            recC.setPreSyncField("bio", value: .null, source: .automaticOrFactory, updatedAt: nil)
            recC.setPreSyncField("role", value: .string("Lead"), source: .owner, updatedAt: nil)
            recC.setText("notes", "Mac C notes")
            recC.upsertChild(
                "events",
                strategy: .appendOnly,
                row: ItemChildRow(
                    id: "ev-c",
                    fields: ["kind": ItemField(value: .string("imported"), stamp: .preSync(source: .owner, updatedAt: 120))]
                )
            )

            let sim = TwoOrThreeMacSimulator(unsyncedRecords: ["mac-a": recA, "mac-b": recB, "mac-c": recC])
            for _ in 0..<25 {
                let w = writers[rng.nextInt(writers.count)]
                if rng.nextInt(2) == 0 {
                    sim.fetch(w)
                } else {
                    _ = sim.upload(w, loseResponse: rng.nextInt(3) == 0)
                }
            }
            sim.drainUntilQuiescent()

            let server = sim.server!
            for w in writers {
                XCTAssertEqual(sim.nodes[w]!.local.content, server.content, "seed=\(seed) writer=\(w)")
            }
            XCTAssertEqual(server.content.fields["name"]?.value, .string("Nora Lin"))
            XCTAssertEqual(server.content.fields["bio"]?.value, .string("Product Lead"))
            XCTAssertEqual(server.content.fields["role"]?.value, .string("Lead"))
            let notes = server.content.texts["notes"] ?? ""
            XCTAssertTrue(notes.contains("Mac A notes"), "seed=\(seed)")
            XCTAssertTrue(notes.contains("Mac B notes"), "seed=\(seed)")
            XCTAssertTrue(notes.contains("Mac C notes"), "seed=\(seed)")
            XCTAssertEqual(server.content.children["links"]?.rows.count, 1)
            XCTAssertEqual(server.content.children["links"]?.rows["lnk-a"]?.fields["title"]?.value, .string("Northwind"))
            XCTAssertNotNil(server.content.children["events"]?.rows["ev-c"])
            XCTAssertEqual(sim.syncRoundWithoutEdits(), 0, "seed=\(seed)")
        }
    }
}

// MARK: - Deterministic Test Helpers

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(_ upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }
}

private final class TwoOrThreeMacSimulator {
    struct Node {
        var local: ItemRecord
        var baseline: ItemSyncBaseline?
    }

    let writers: [String]
    var server: ItemRecord?
    var nodes: [String: Node] = [:]

    init(writers: [String], initialRecord: ItemRecord) {
        self.writers = writers
        self.server = initialRecord
        for writer in writers {
            nodes[writer] = Node(
                local: initialRecord,
                baseline: ItemSyncBaseline(accepted: initialRecord)
            )
        }
    }

    init(unsyncedRecords: [String: ItemRecord]) {
        self.writers = unsyncedRecords.keys.sorted()
        self.server = nil
        for (writer, record) in unsyncedRecords {
            nodes[writer] = Node(local: record, baseline: nil)
        }
    }

    func fetch(_ writer: String) {
        guard let server else { return }
        deliver(server, to: writer)
    }

    func deliver(_ snapshot: ItemRecord, to writer: String) {
        guard var node = nodes[writer] else { return }
        let outcome = ItemSyncMerge.merge(
            baseline: node.baseline,
            local: node.local,
            server: snapshot
        )
        node.local = outcome.merged
        node.baseline = outcome.baseline
        nodes[writer] = node
    }

    /// Attempts to upload `writer`'s local changes with optimistic concurrency (`outgoing.rev == server.rev + 1`).
    /// Returns `true` if the server accepted the upload.
    @discardableResult
    func upload(_ writer: String, loseResponse: Bool) -> Bool {
        guard var node = nodes[writer] else { return false }
        guard let prepared = ItemSyncMerge.prepareUpload(
            baseline: node.baseline,
            local: node.local,
            writer: writer
        ) else {
            return false
        }

        let currentServerRev = server?.version?.revision ?? 0
        let accepted = prepared.outgoing.version?.revision == currentServerRev + 1
        if accepted {
            server = prepared.outgoing
        }
        if loseResponse {
            // Client does not know whether the server accepted or rejected; remembers pendingUpload.
            if var baseline = node.baseline {
                baseline.pendingUpload = prepared.pending
                node.baseline = baseline
            } else {
                node.baseline = ItemSyncBaseline(accepted: nil, pendingUpload: prepared.pending)
            }
        } else if accepted {
            node.baseline = ItemSyncMerge.confirmUpload(baseline: node.baseline, uploaded: prepared.outgoing)
            if node.local.tombstone == prepared.outgoing.tombstone
                && (node.local.isDeleted || node.local.content == prepared.outgoing.content) {
                node.local = prepared.outgoing
            }
        }
        nodes[writer] = node
        return accepted
    }

    /// Runs fetch + upload across all writers until every node is synced and idle.
    func drainUntilQuiescent(maxRounds: Int = 20) {
        for _ in 0..<maxRounds {
            var anyUpload = false
            for writer in writers {
                fetch(writer)
                if upload(writer, loseResponse: false) {
                    anyUpload = true
                }
            }
            if !anyUpload {
                // One final fetch pass so every writer holds the latest server snapshot.
                for writer in writers {
                    fetch(writer)
                }
                return
            }
        }
        XCTFail("Simulator did not reach quiescence within \(maxRounds) rounds")
    }

    /// Performs one full fetch + upload cycle across all writers and returns the number of uploads written.
    func syncRoundWithoutEdits() -> Int {
        var uploads = 0
        for writer in writers {
            fetch(writer)
            if upload(writer, loseResponse: false) {
                uploads += 1
            }
        }
        return uploads
    }
}
