import XCTest
@testable import MeetKit

/// Comments, transcript, People, Promises and Settings polish checks.
@MainActor final class PolishScreens317Tests: XCTestCase {
    // One initials rule for people, speakers, the owner and avatar stacks.
    func testOneInitialsRuleEverywhere() {
        XCTAssertEqual(MeetInitials.of("Nora Quill"), "NQ")
        XCTAssertEqual(MeetInitials.of("Nora van der Quill"), "NQ", "first and last word")
        XCTAssertEqual(MeetInitials.of("Speaker 2"), "S2")
        XCTAssertEqual(MeetInitials.of("j.smith@legalfirm.test"), "J", "an email gives one letter")
        XCTAssertEqual(MeetInitials.of("Nora"), "N")
        XCTAssertEqual(MeetInitials.of("  "), "")
        let person = Person(email: "nora@example.com", name: "Nora Quill")
        XCTAssertEqual(MeetAvatarStack.initials("Nora Quill"), String(person.initials.prefix(1)), "participant surfaces show the first letter")
        XCTAssertEqual(TranscriptUtterance(id: 0, speaker: "Nora Quill", timecode: "00:01", content: "Hi").initials, person.initials)
        XCTAssertEqual(Person(email: "nora@example.com").initials, "N")
        XCTAssertEqual(MeetInitials.fit("NQ", size: 16), "N", "up to 20 pt holds one letter")
        XCTAssertEqual(MeetInitials.fit("NQ", size: 20), "N")
        XCTAssertEqual(MeetInitials.fit("NQ", size: 22), "NQ")
        XCTAssertEqual(MeetInitials.fit("NQ", size: 48), "NQ", "the profile avatar shows both, as the person page")
    }

    // Consecutive turns of one speaker form a group.
    func testTranscriptMarksContinuedTurns() throws {
        let text = "**Nora** · 00:01\nOne\n\n**Nora** · 00:05\nTwo\n\n**Sam** · 00:09\nThree\n\n**Nora** · 00:12\nFour\n\n**Nora** · 00:15\nFive"
        let lines = try XCTUnwrap(TranscriptUtterance.parse(text))
        XCTAssertEqual(lines.map(\.continuation), [false, true, false, false, true])
        XCTAssertEqual(lines.map(\.speaker), ["Nora", "Nora", "Sam", "Nora", "Nora"], "the speaker stays on every line for copy and VoiceOver")
    }

    // Comments and history lines share one relative time; the exact time is the tooltip.
    func testActivityAndCommentsShareOneRelativeTime() throws {
        let promises = PromisesPreview.pageModel()
        let now = PromisesPreview.now
        XCTAssertEqual(promises.relativeTime(now.addingTimeInterval(-30)), "just now")
        XCTAssertEqual(promises.relativeTime(now.addingTimeInterval(-300)), "5m ago")
        XCTAssertEqual(promises.relativeTime(now.addingTimeInterval(-3 * 86_400)), "3d ago")
        XCTAssertEqual(promises.relativeTime(now.addingTimeInterval(-30 * 86_400)), "Oct 19")
        let promise = try XCTUnwrap(promises.selectedPromise)
        for line in promises.activity(promise) {
            XCTAssertEqual(line.date, promises.relativeTime(line.at))
            XCTAssertEqual(line.exactDate, promises.exactTime(line.at))
        }
        let comment = PromiseComment(promiseID: promise.id, author: .owner, body: "x",
                                     createdAt: MeetDatabase.timestamp(now.addingTimeInterval(-7200)))
        XCTAssertEqual(promises.commentTime(comment), promises.relativeTime(comment.created))
        XCTAssertEqual(promises.commentExactTime(comment), promises.exactTime(comment.created))
    }

    // The list sorts by a column header.
    func testPeopleListSortsByColumn() {
        let people = PeoplePreview.model()
        XCTAssertEqual(people.sort, .lastMet)
        let byLastMet = people.rows
        let dates = byLastMet.compactMap(\.lastMet)
        XCTAssertEqual(dates, dates.sorted(by: >), "the most recently met first")
        if let never = byLastMet.firstIndex(where: { $0.lastMet == nil }) {
            XCTAssertTrue(byLastMet[never...].allSatisfy { $0.lastMet == nil }, "people never met go last")
        }
        people.sort = .name
        let names = people.rows.map(\.person.displayName)
        XCTAssertEqual(names, names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
        people.sort = .meetings
        let counts = people.rows.map(\.meetingCount)
        XCTAssertEqual(counts, counts.sorted(by: >))
        XCTAssertEqual(people.rows.first?.person.name, "Anna Brooks")
    }

    // A space without an icon shows the New space default, never a letter.
    func testSpaceWithoutIconUsesTheDefaultGlyph() {
        XCTAssertEqual(MeetSpaceGlyph.defaultIcon, "box")
    }

    // The default label no longer shares the seeded space's name.
    func testDefaultLabelIsFriendNotPersonal() throws {
        let db = try MeetDatabase(url: nil)
        let labels = try db.labels().map(\.name)
        XCTAssertEqual(labels, ["Team", "Client", "Partner", "Friend"])
        XCTAssertFalse(labels.contains("Personal"))
    }

    // Rename from a menu opens the space with its title in edit.
    func testStartRenameOpensTheSpaceAndAsksForTheTitle() throws {
        let spaces = SpacesPreview.model()
        let id = try XCTUnwrap(spaces.spaces.first?.id)
        spaces.startRename(id)
        XCTAssertEqual(spaces.selectedSpaceID, id)
        XCTAssertEqual(spaces.renameRequest, id)
    }

    // Settings in one consistent order.
    func testSettingsOrder() {
        XCTAssertEqual(MeetSettingsSection.allCases.map(\.rawValue),
                       ["Profile", "General", "Calendars", "Integrations", "Recording", "Spaces", "Labels", "Promise statuses", "Summary", "Storage"])
    }

    // Storage reads the database file, its sidecars and its location.
    func testStorageMeasuresTheDatabaseWithItsSidecars() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("i317-storage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("meet.sqlite")
        XCTAssertEqual(StorageUsage.bytes(at: url), 0, "no file yet")
        do {
            let db = try MeetDatabase(url: url)
            XCTAssertEqual(db.fileURL?.standardizedFileURL, url.standardizedFileURL)
            let total = StorageUsage.bytes(at: url)
            let main = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            XCTAssertGreaterThan(main, 0)
            XCTAssertGreaterThanOrEqual(total, main, "WAL and shm count too")
        }
        XCTAssertNil(try MeetDatabase(url: nil).fileURL, "in memory has no location")
        XCTAssertEqual(StorageUsage.text(0), "0 KB")
        XCTAssertNotEqual(StorageUsage.text(0), "Zero KB")
        for bytes: Int64 in [1, 579, 1_024, 2_048_000] {
            XCTAssertEqual(StorageUsage.text(bytes), ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        XCTAssertFalse(StorageUsage.text(2_048_000).isEmpty)
        XCTAssertTrue(StorageUsage.displayPath(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("x.sqlite")).hasPrefix("~/"))
    }

    // The Mac login name is not a profile name; a stored one is taken back.
    func testAccountNameThatRepeatsTheLoginIsNotAName() throws {
        XCTAssertEqual(OwnerNameDefault.accountName(full: "Office", short: "office"), "")
        XCTAssertEqual(OwnerNameDefault.accountName(full: " Nora Quill ", short: "nora"), "Nora Quill")
        let db = try MeetDatabase(url: nil)
        XCTAssertTrue(try db.offerOwnerName("Office", source: .account))
        XCTAssertEqual(try db.ownerProfile().name, "Office", "an older launch stored the login name")
        XCTAssertTrue(try db.offerOwnerName("", source: .account))
        XCTAssertEqual(try db.ownerProfile().name, "", "Profile asks for the name instead")
        try db.setOwnerName("Nora")
        XCTAssertFalse(try db.offerOwnerName("", source: .account))
        XCTAssertEqual(try db.ownerProfile().name, "Nora", "the owner's own name is never cleared")
        let profile = OwnerProfileModel(contactsName: { nil }, accountName: { OwnerNameDefault.accountName(full: "Office", short: "office") })
        profile.attachDatabase(try MeetDatabase(url: nil))
        XCTAssertEqual(profile.profile.name, "")
        XCTAssertEqual(profile.displayName, "You")
        MeetOwner.setName("")
    }

    // All-day-only calendars are marked; regular ones are not.
    func testAllDayOnlyCalendarFlag() {
        XCTAssertFalse(MeetCalendar(id: "a", title: "Work", account: "Google").allDayOnly)
        XCTAssertTrue(MeetCalendar(id: "b", title: "Birthdays", account: "Other", allDayOnly: true).allDayOnly)
    }

    // Previews use neutral domains and no real workspace.
    func testPreviewsHaveNoRealMailboxesOrWorkspace() {
        let emails = PeoplePreview.people.map(\.email)
        XCTAssertFalse(emails.contains { $0.hasSuffix("@gmail.com") })
        XCTAssertFalse(MeetComponentSamples.linkSamples.contains { $0.url.contains("darkdepot") })
    }

    // The history line reads as one sentence, no comma before the separator.
    func testActivityLineReadsWithoutAStrayComma() throws {
        let promises = PromisesPreview.pageModel()
        let promise = try XCTUnwrap(promises.selectedPromise)
        let line = try XCTUnwrap(promises.activity(promise).first { $0.text.hasPrefix("changed status") })
        XCTAssertEqual(line.accessibilityLabel, "You changed status from New to Todo · 1d ago")
        XCTAssertFalse(line.accessibilityLabel.contains(", ·"))
    }
}
