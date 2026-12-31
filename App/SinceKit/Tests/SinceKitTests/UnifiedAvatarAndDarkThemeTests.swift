import AppKit
import SwiftUI
import WhisprCore
@testable import WhisprMeetings
import XCTest
@testable import MeetKit

@MainActor final class UnifiedAvatarAndDarkThemeTests: XCTestCase {
    private let nolan = PeoplePreview.people[0]

    func testAvatarColorsMatchAcrossScreensForCardAndNameOnlyInBothThemes() throws {
        let link = MeetParticipantLink(participants: { _ in [] }, directory: PeoplePreview.store()) { _ in }
        let spaces = SpacesPreview.model(), guest = "Bank support"
        func inbox(_ name: String) -> PromiseListItem {
            .init(promise: .init(id: UUID(), title: "T", description: "", status: .new, direction: .owe, personID: nil, personName: name,
                dueDate: "", dueText: "", cardID: nil, quote: "", quoteAt: nil, quoteSpeaker: "", closedAt: nil,
                createdAt: "2026-10-28T14:00:00.000Z", updatedAt: "2026-10-28T14:00:00.000Z"), meetingTitle: nil, meetingDate: nil, person: nil)
        }
        let cardViews: [(String, AnyView)] = [
            ("People", AnyView(MeetPersonAvatar(person: nolan, size: 28))),
            ("Properties", AnyView(MeetPromiseCounterpartAvatar(counterpart: .init(person: nolan, name: nolan.displayName)))),
            ("Quote", AnyView(MeetPromiseQuoteBody(quote: .init(meeting: nil, speaker: nolan.displayName, time: "01:00", text: "Hi"), ownerName: "Owner"))),
            ("Plaud", AnyView(MeetTranscriptUtterance(speaker: nolan.displayName, initials: nolan.initials, timecode: "01:00", text: "Hi"))),
            ("Participants", AnyView(MeetParticipantRow(name: nolan.displayName))),
            ("Stack", AnyView(MeetAvatarStack(names: [nolan.displayName]))),
            ("Inbox", AnyView(InboxPromisePane(spaces: spaces, item: inbox(nolan.displayName), openPromise: { _ in }, openMeeting: { _ in }, scrolls: false))),
        ]
        let guestViews: [(String, AnyView)] = [
            ("PromisesList", AnyView(MeetPromiseRow(promise: Promise(title: "Confirm", direction: .owed, personName: guest, createdAt: PeoplePreview.now), counterpart: .init(person: nil, name: guest)))),
            ("Quote", AnyView(MeetPromiseQuoteBody(quote: .init(meeting: nil, speaker: guest, time: "02:00", text: "Ok"), ownerName: "Owner"))),
            ("Inbox", AnyView(InboxPromisePane(spaces: spaces, item: inbox(guest), openPromise: { _ in }, openMeeting: { _ in }, scrolls: false))),
            ("Participants", AnyView(MeetParticipantRow(name: guest))),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (expected, views) in [(MeetAvatarPalette.color(for: nolan.colorKey), cardViews), (MeetAvatarPalette.color(for: guest), guestViews)] {
                let target = try swatch(expected, scheme: scheme)
                for (label, view) in views {
                    XCTAssertGreaterThan(pixelHits(try render(view.environment(\.meetParticipantLink, link), scheme: scheme, width: 420).bmp, target).count, 20, "\(label) \(scheme)")
                }
            }
        }
    }

    func testLookupRuleAndPromiseQuoteCounterpartException() async throws {
        let mia1 = Person(id: UUID(), email: "mia1@acme.test", name: "Mia Chen"), mia2 = Person(id: UUID(), email: "mia2@acme.test", name: "  mia chen ")
        let db = try MeetDatabase(url: nil)
        for p in [nolan, mia1, mia2] { _ = try db.savePerson(email: p.email, PersonChanges(name: p.name)) }
        let dbStore = DatabasePeopleStore(database: db, context: .init(timeZone: .gmt))
        for _ in 0..<100 where dbStore.allPeople().count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        for store in [InMemoryPeopleStore(people: [nolan, mia1, mia2]) as any PeopleStore, dbStore as any PeopleStore] {
            XCTAssertEqual(store.person(matching: "  nOLAN vANCE ")?.email, nolan.email)
            XCTAssertEqual(store.person(matching: "  NOLAN@QUARRY-LANE.TEST ")?.email, nolan.email)
            XCTAssertEqual(store.person(matching: "mia1@acme.test")?.email, mia1.email)
            for miss in ["Nolan", "Mia Chen", "", "   \n"] { XCTAssertNil(store.person(matching: miss), miss) }
        }
        let renamed = Person(id: nolan.id, email: nolan.email, name: "Nolan Renamed")
        let p = Promise(title: "Send", direction: .owe, personID: renamed.id, personName: "Old Nolan", quote: "Q", quoteAt: 60, quoteSpeaker: "Old Nolan", createdAt: PeoplePreview.now)
        let third = Promise(title: "Other", direction: .owe, personID: renamed.id, personName: "Old Nolan", quote: "Q", quoteAt: 60, quoteSpeaker: "Alex Third", createdAt: PeoplePreview.now)
        let pStore = InMemoryPromisesStore(promises: [p, third], events: [
            .init(id: 1, promiseID: p.id, kind: .mention, agent: "Dot", quote: "M", quoteAt: 90, quoteSpeaker: "Old Nolan", createdAt: PeoplePreview.now),
            .init(id: 2, promiseID: p.id, kind: .status, agent: "Dot", oldValue: "todo", newValue: "done", createdAt: PeoplePreview.now),
            .init(id: 3, promiseID: p.id, kind: .proof, agent: "Dot", quote: "P", quoteAt: 120, quoteSpeaker: "Old Nolan", createdAt: PeoplePreview.now),
        ], now: { PeoplePreview.now })
        let promises = PromisesModel(store: pStore, people: PeopleModel(store: InMemoryPeopleStore(people: [renamed]), timeZone: .gmt, now: { PeoplePreview.now }), ownerName: "Owner", timeZone: .gmt, now: { PeoplePreview.now })
        let pageQuote = try XCTUnwrap(promises.quote(p)), thirdQuote = try XCTUnwrap(promises.quote(third))
        var closed = p; closed.status = .done
        XCTAssertEqual([pageQuote.person?.id, promises.activity(p).compactMap(\.quote).first?.person?.id, promises.closure(closed)?.proof?.person?.id], [renamed.id, renamed.id, renamed.id])
        XCTAssertNil(thirdQuote.person)
        XCTAssertGreaterThan(pixelHits(try render(MeetPromiseQuoteBody(quote: pageQuote, ownerName: "Owner"), scheme: .light, width: 320).bmp, try swatch(MeetAvatarPalette.color(for: renamed.colorKey), scheme: .light)).count, 20)
        XCTAssertGreaterThan(pixelHits(try render(MeetPromiseQuoteBody(quote: thirdQuote, ownerName: "Owner"), scheme: .light, width: 320).bmp, try swatch(MeetAvatarPalette.color(for: "Alex Third"), scheme: .light)).count, 20)
    }

    func testLocalRecordingVoicesPauseDividerAndDarkThemeGlyphs() async throws {
        let link = MeetParticipantLink(participants: { _ in [] }, directory: PeoplePreview.store()) { _ in }
        let controller = MeetingRecording(database: try MeetDatabase(url: nil), settings: RecordingSettings(
            root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            preferences: .init(defaults: UserDefaults(suiteName: UUID().uuidString)!), models: SpeechModels(inspect: { [] }, prepare: { _ in })))
        let gap = RecordingContinuation(id: UUID(), original: UUID(), offsetUS: 0, gapUS: 180_000_000)
        let unlinked = try await recordingTranscript(linked: nil, gaps: [gap]), linked = try await recordingTranscript(linked: nolan)
        for scheme in [ColorScheme.light, .dark] {
            let neutral = try swatch(MeetColor.avatarUnknownBg.color, scheme: scheme), cardColor = try swatch(MeetAvatarPalette.color(for: nolan.colorKey), scheme: scheme)
            let tShot = try render(RecordingTranscriptView(transcript: unlinked, cardID: UUID(), controller: controller, marks: [:], openPromise: { _ in }).environment(\.meetParticipantLink, link), scheme: scheme, width: 388)
            let pShot = try render(MeetNoteSidebar(date: "Oct 28", recordedHere: true, talks: unlinked.talks).environment(\.meetParticipantLink, link), scheme: scheme, width: 388)
            let card = try XCTUnwrap(pShot.frames["sidebar-participants"])
            XCTAssertGreaterThan(pixelHits(tShot.bmp, neutral, rect: CGRect(x: 0, y: 0, width: 44, height: 100)).count, 400, "Transcript unlinked \(scheme)")
            XCTAssertGreaterThan(pixelHits(pShot.bmp, neutral, rect: CGRect(x: (card.minX + 12) * 2, y: (card.minY + 41) * 2, width: 44, height: 44)).count, 400, "Participants unlinked \(scheme)")
            for view in [AnyView(RecordingTranscriptView(transcript: linked, cardID: UUID(), controller: controller, marks: [:], openPromise: { _ in })),
                         AnyView(MeetNoteSidebar(date: "Oct 28", recordedHere: true, talks: linked.talks))] {
                XCTAssertGreaterThan(pixelHits(try render(view.environment(\.meetParticipantLink, link), scheme: scheme, width: 388).bmp, cardColor).count, 200)
            }
            let lineColor = try swatch(MeetColor.borderTertiary.color, scheme: scheme)
            for scale in [CGFloat(1), CGFloat(2)] {
                let bmp = try render(RecordingTranscriptView(transcript: unlinked, cardID: UUID(), controller: controller, marks: [:], openPromise: { _ in }), scheme: scheme, scale: scale, width: 320).bmp
                XCTAssertGreaterThan(pixelHits(bmp, lineColor, rect: CGRect(x: 4 * scale, y: 0, width: 40 * scale, height: 24 * scale)).count, 20, "Pause \(scheme) \(Int(scale))x")
            }
            let white = try swatch(MeetColor.buttonPrimaryFg.color, scheme: scheme)
            let tg = try render(MeetNoteSidebar(date: "Oct 28", callApp: "Telegram"), scheme: scheme, width: 388).bmp
            let blueRect = try XCTUnwrap(pixelHits(tg, try swatch(MeetColor.calendarBlue.color, scheme: scheme), tolerance: 6.0 / 255).bounds)
            XCTAssertGreaterThan(pixelHits(tg, white, rect: blueRect, tolerance: 24.0 / 255).count, 4, "Telegram \(scheme)")
            let logo = try render(MeetCompanyLogo(company: CompaniesPreview.companies[0], size: 28), scheme: scheme, width: 28).bmp
            XCTAssertGreaterThan(pixelHits(logo, white, rect: CGRect(x: 12, y: 12, width: 32, height: 32), tolerance: 24.0 / 255).count, 8, "Company logo \(scheme)")
        }
    }

    func testEditsRefreshOpenTranscriptAndFeedAndThousandLinesUseIndex() async throws {
        let card = UUID(), person = Person(id: UUID(), email: "mia@acme.test", name: "Old Name")
        let people = PeopleModel(store: InMemoryPeopleStore(people: [person], meetings: [
            PersonMeeting(id: card, title: "Sync", start: PeoplePreview.now, end: PeoplePreview.now.addingTimeInterval(1800), attendees: [person.email])
        ]), timeZone: .gmt, now: { PeoplePreview.now })
        func link() -> MeetParticipantLink { MeetParticipantLink(participants: people.participants(forCard:), directory: people.store, revision: people.revision) { _ in } }
        let utterance = MeetTranscriptUtterance(speaker: "Mia Chen", initials: "MC", timecode: "00:05", text: "Hi")
        let cardColor = try swatch(MeetAvatarPalette.color(for: person.colorKey), scheme: .light)
        XCTAssertEqual(pixelHits(try render(utterance.environment(\.meetParticipantLink, link()), scheme: .light, width: 320).bmp, cardColor).count, 0)
        XCTAssertTrue(people.setName("Mia Chen", for: person.id))
        XCTAssertGreaterThan(pixelHits(try render(utterance.environment(\.meetParticipantLink, link()), scheme: .light, width: 320).bmp, cardColor).count, 20)
        let img = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in NSColor.systemRed.setFill(); r.fill(); return true }
        people.setPhoto(try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(img.tiffRepresentation))?.representation(using: .png, properties: [:])), for: person.id)
        let updated = try XCTUnwrap(people.store.person(id: person.id))
        for pt in [MeetSize.avatar, MeetHomeMetrics.avatar] { _ = await PersonPhotoImages.load(try XCTUnwrap(PersonPhotoImages.request(for: updated, points: pt, scale: 2))) }
        let red = try swatch(Color(nsColor: .systemRed), scheme: .light)
        XCTAssertGreaterThan(pixelHits(try render(utterance.environment(\.meetParticipantLink, link()), scheme: .light, width: 320).bmp, red, tolerance: 20.0 / 255).count, 20)
        XCTAssertGreaterThan(pixelHits(try render(MeetNoteRow(title: "Sync", time: "14:00", attendees: ["Mia Chen"], cardID: card).environment(\.meetParticipantLink, link()), scheme: .light, width: 520).bmp, red, tolerance: 20.0 / 255).count, 20)

        let spy = CountingPeopleStore(wrapping: PeoplePreview.store()), targetName = nolan.displayName
        MeetOwner.setName("Owner Name"); defer { MeetOwner.setName("") }
        _ = try render(ZStack {
            ForEach(0..<1000, id: \.self) { i in
                MeetTranscriptUtterance(speaker: i == 0 ? "Owner Name" : i % 2 == 0 ? targetName : "Speaker \(i)", initials: "S1", timecode: "00:00", text: "Hi")
            }
        }.environment(\.meetParticipantLink, MeetParticipantLink(participants: { _ in [] }, directory: spy) { _ in }), scheme: .light, scale: 1, width: 320)
        XCTAssertEqual(spy.allPeopleCalls, 0); XCTAssertEqual(spy.matchingCalls, 999)
    }

    private func recordingTranscript(linked: Person?, gaps: [RecordingContinuation] = []) async throws -> RecordingTranscript {
        var turns = [Turn(id: "t1", span: try XCTUnwrap(Span(0, 2_000_000)), speaker: .remote(1), text: "Hi", channel: .remote)]
        var groups: [Int: Participant] = [:], names: [UUID: String] = [:], people: [Participant] = []
        if let linked {
            let p = Participant(id: "p1", name: linked.displayName, externalID: linked.id.uuidString)
            people = [p]; groups[2] = p; names[linked.id] = linked.displayName
            turns.append(Turn(id: "t2", span: try XCTUnwrap(Span(2_000_000, 4_000_000)), speaker: .remote(2), text: "Ok", channel: .remote))
        }
        return try await RecordingTranscript(review: .init(meeting: try XCTUnwrap(Meeting(key: .init(meetingID: UUID(), runID: UUID()), title: "Call", people: people, turns: turns)), groupNames: groups, authors: [:], finished: true, canUndo: false), names: names, gaps: gaps)
    }
    private func render<V: View>(_ view: V, scheme: ColorScheme, scale: CGFloat = 2, width: CGFloat) throws -> (bmp: NSBitmapImageRep, frames: [String: CGRect]) {
        MeetTextRendering.configure(); var frames: [String: CGRect] = [:], image: CGImage?
        let content = view.environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true).environment(\.colorScheme, scheme)
            .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true).background(MeetColor.bgMain.color)
            .overlayPreferenceValue(MeetShellBounds.self) { a in GeometryReader { p in let _ = { frames = a.mapValues { p[$0] } }(); Color.clear } }
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance { let r = ImageRenderer(content: content); r.scale = scale; image = r.cgImage }
        return (NSBitmapImageRep(cgImage: try XCTUnwrap(image)), frames)
    }
    private func swatch(_ color: Color, scheme: ColorScheme) throws -> NSColor {
        try XCTUnwrap(try render(Rectangle().fill(color).frame(width: 4, height: 4), scheme: scheme, scale: 1, width: 4).bmp.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
    }
    private func pixelHits(_ bmp: NSBitmapImageRep, _ expected: NSColor, rect: CGRect? = nil, tolerance: CGFloat = 4.0 / 255) -> (count: Int, bounds: CGRect?) {
        let xA = max(0, Int(rect?.minX.rounded(.down) ?? 0)), xB = min(bmp.pixelsWide, Int(rect?.maxX.rounded(.up) ?? CGFloat(bmp.pixelsWide)))
        let yA = max(0, Int(rect?.minY.rounded(.down) ?? 0)), yB = min(bmp.pixelsHigh, Int(rect?.maxY.rounded(.up) ?? CGFloat(bmp.pixelsHigh)))
        var count = 0, x0 = bmp.pixelsWide, x1 = -1, y0 = bmp.pixelsHigh, y1 = -1
        for y in yA..<yB { for x in xA..<xB {
            guard let c = bmp.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), abs(c.redComponent - expected.redComponent) <= tolerance,
                  abs(c.greenComponent - expected.greenComponent) <= tolerance, abs(c.blueComponent - expected.blueComponent) <= tolerance else { continue }
            count += 1; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        } }
        return (count, x1 >= x0 ? CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1) : nil)
    }
}

@MainActor private final class CountingPeopleStore: PeopleStore {
    let base: InMemoryPeopleStore; var allPeopleCalls = 0, matchingCalls = 0; var onChange: (() -> Void)?
    init(wrapping base: InMemoryPeopleStore) { self.base = base }
    func allPeople() -> [Person] { allPeopleCalls += 1; return base.allPeople() }
    func person(id: UUID) -> Person? { base.person(id: id) }; func person(email: String) -> Person? { base.person(email: email) }
    func person(matching nameOrEmail: String) -> Person? { matchingCalls += 1; return base.person(matching: nameOrEmail) }
    func meetings(personID: UUID) -> [PersonMeeting] { base.meetings(personID: personID) }; func participants(forCard id: UUID) -> [Person] { base.participants(forCard: id) }
    func apply(_ edit: PersonEdit, to personID: UUID) throws { try base.apply(edit, to: personID) }
}
