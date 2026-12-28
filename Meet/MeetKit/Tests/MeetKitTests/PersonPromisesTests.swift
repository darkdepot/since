import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

/// Person page Promises tab and editing a promise in place (Linear style).
@MainActor final class PersonPromisesTests: XCTestCase {
    private let now = calendarDate("2026-11-20T08:00:00Z")

    private func waitUntil(_ condition: @autoclosure () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    // MARK: Person tab data

    func testDatabaseStoreFindsAPersonsPromisesByIdAndByNameOnly() async throws {
        let db = try MeetDatabase(url: nil)
        let nolan = try db.savePerson(email: "nolan@quarry-lane.test", PersonChanges(name: "Nolan Vance")).person
        let anna = try db.savePerson(email: "anna@silverline.test", PersonChanges(name: "Anna Brooks")).person
        let unnamed = try db.savePerson(email: "vs@trellis.example").person
        let store = DatabasePromisesStore(database: db, now: { self.now })
        let promises = PromisesModel(store: store, ownerName: "Robin", timeZone: .gmt, now: { self.now })
        let card = try db.createPromise(PromiseDraft(title: "Send the mapping", direction: .owe, personID: nolan.id)).promise
        let nameOnly = try db.createPromise(PromiseDraft(title: "Grant test access", direction: .owed, personName: "nolan  VANCE")).promise
        _ = try db.createPromise(PromiseDraft(title: "Not Nolan", direction: .owe, personID: anna.id, personName: "Nolan Vance"))
        _ = try db.createPromise(PromiseDraft(title: "Someone else", direction: .owed, personName: "Nolan"))
        let closedOld = try db.createPromise(PromiseDraft(title: "Old and done", direction: .owe, personID: nolan.id)).promise
        _ = try db.setPromiseStatus(closedOld.id, .done, at: now.addingTimeInterval(-8 * 86_400))
        let closedRecent = try db.createPromise(PromiseDraft(title: "Done this week", direction: .owed, personID: nolan.id)).promise
        _ = try db.setPromiseStatus(closedRecent.id, .canceled, at: now.addingTimeInterval(-86_400))
        await waitUntil(store.allPromises().count == 6)

        let person = Person(record: nolan)
        let party = PromisePartyMatch(personID: nolan.id, name: nolan.name)
        XCTAssertEqual(Set(store.promises(for: party).map(\.title)), ["Send the mapping", "Grant test access", "Old and done", "Done this week"])
        // The same answer as the default (a pass over every promise) and as list_promises(person).
        XCTAssertEqual(Set(store.promises(for: party).map(\.id)),
                       Set(store.allPromises().filter { party.matches(personID: $0.personID, personName: $0.personName) }.map(\.id)))
        let groups = promises.personGroups(person)
        XCTAssertEqual(groups.map(\.direction), [.owe, .owed])
        XCTAssertEqual(groups[0].promises.map(\.id), [card.id], "Closed more than a week ago stays out")
        XCTAssertEqual(groups[1].promises.map(\.title), ["Grant test access", "Done this week"], "Open first, closed this week after")
        XCTAssertEqual(promises.personOpenCount(person), 2, "N counts open promises only")
        _ = nameOnly

        // A person without a name matches by id only; with nothing the tab is empty.
        XCTAssertEqual(promises.personGroups(Person(record: unnamed)), [])
        XCTAssertEqual(PromisesModel.owesTitle(Person(record: unnamed)), "vs@trellis.example owes")
        XCTAssertEqual(PromisesModel.owesTitle(person), "Nolan owes")

        // An agent write reaches the count without a reload.
        _ = try db.createPromise(PromiseDraft(title: "Agent heard it", direction: .owe, personID: nolan.id), by: .agent("Dot"))
        await waitUntil(promises.personOpenCount(person) == 3)
    }

    func testPlusOpensNewPromiseWithThePersonAndDirection() {
        let promises = PromisesPreview.personModel()
        let nolan = Person(id: PeoplePreview.nolan, email: "nolan@quarry-lane.test", name: "Nolan Vance")
        promises.startNew(direction: .owed, person: nolan)
        XCTAssertEqual(promises.draft?.direction, .owed)
        XCTAssertEqual(promises.draft?.personID, PeoplePreview.nolan)
        XCTAssertEqual(promises.draft?.personName, "Nolan Vance")
        XCTAssertNil(promises.draft?.cardID)
        promises.draft?.title = "Прислать акт сверки"
        let created = promises.createDraft()
        XCTAssertEqual(created?.personID, PeoplePreview.nolan)
        XCTAssertEqual(promises.personOpenCount(nolan), 5)
    }

    func testPersonTabResetsToMeetingsForEveryPerson() {
        let people = PeoplePreview.model()
        people.open(PeoplePreview.nolan)
        people.personTab = .promises
        people.open(PeoplePreview.trellis)
        XCTAssertEqual(people.personTab, .meetings)
        people.personTab = .promises
        people.open(PeoplePreview.nolan)
        XCTAssertEqual(people.personTab, .meetings)
    }

    // MARK: Editing every field

    func testEveryPromiseFieldIsEditableAndWritesYouToActivity() async throws {
        let db = try MeetDatabase(url: nil)
        let (first, second) = try PromisesTests.recordings(db)
        let nolan = try db.savePerson(email: "nolan@quarry-lane.test", PersonChanges(name: "Nolan Vance")).person
        let store = DatabasePromisesStore(database: db, now: { self.now })
        let promises = PromisesModel(store: store, ownerName: "Robin", timeZone: .gmt, now: { self.now })
        let id = try db.createPromise(PromiseDraft(title: "Send the mapping", direction: .owe, personName: "Эмма", cardID: first),
                                      by: .agent("Dot")).promise.id
        await waitUntil(store.promise(id: id) != nil)
        func current() throws -> Promise { try XCTUnwrap(store.promise(id: id)) }
        var expected = 1

        func step(_ edit: () throws -> Void, _ check: @escaping (Promise) -> Bool, _ text: String) async throws {
            try edit()
            XCTAssertNil(promises.editError, text)
            expected += 1
            await waitUntil(store.events(promiseID: id).count >= expected && (try? check(current())) == true)
            let last = try XCTUnwrap(promises.activity(try current()).last)
            XCTAssertEqual(last.actor, "You", text); XCTAssertFalse(last.isAgent, text)
            XCTAssertEqual(last.text, text)
        }
        try await step({ promises.setTitle("Send the category mapping", for: id) }, { $0.title == "Send the category mapping" }, "renamed the promise")
        try await step({ promises.setDescription("Line one\nLine two", for: id) }, { $0.description == "Line one\nLine two" }, "updated the description")
        try await step({ promises.setStatus(.inProgress, for: id) }, { $0.status == .inProgress }, "changed status from New to In Progress")
        try await step({ promises.setDirection(.owed, for: id) }, { $0.direction == .owed }, "marked it as owed to me")
        try await step({ promises.setPerson(Person(record: nolan), for: id) }, { $0.personID == nolan.id }, "changed the person to Nolan Vance")
        try await step({ promises.setPersonName("Уилл", for: id) }, { $0.personID == nil && $0.personName == "Уилл" }, "changed the person to Уилл")
        try await step({ promises.setDue(PromisesModel.dayStart("2026-11-27"), for: id) }, { $0.dueDate == "2026-11-27" }, "set the due date to Fri, Nov 27")
        try await step({ promises.setDue(nil, for: id) }, { $0.dueDate == nil }, "removed the due date")
        try await step({ promises.setMeeting(second, for: id) }, { $0.cardID == second }, "moved it to Ремонт кухни: продолжение")
        try await step({ promises.setMeeting(nil, for: id) }, { $0.cardID == nil }, "removed the meeting")
        try await step({ try promises.addLink(url: "linear.app/acme/issue/I-301/mapping", title: "", to: id) },
                       { _ in store.links(promiseID: id).count == 1 }, "linked I-301 from Linear")
        try await step({ promises.removeLink(try XCTUnwrap(store.links(promiseID: id).first)) },
                       { _ in store.links(promiseID: id).isEmpty }, "removed I-301")
        try await step({ promises.setDescription("", for: id) }, { $0.description == nil }, "removed the description")
    }

    /// Regression: opening Due on an undated promise saved today and closed the picker.
    func testOpeningTheDuePickerChoosesNothing() throws {
        var chosen: [Date?] = []
        for current in [nil, PromisesModel.dayStart("2026-11-27")] as [Date?] {
            let picker = MeetPromiseDuePicker(current: current, presets: [("Tomorrow", PromisesModel.dayStart("2026-11-22"))],
                                              detail: { _ in "" }) { chosen.append($0) }
            let host = NSHostingView(rootView: picker.environment(\.meetNativeControls, true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            window.contentView = nil
        }
        XCTAssertEqual(chosen.count, 0, "\(chosen)")
    }

    // MARK: The in-place editor

    func testInPlaceEditorKeysSaveCancelAndNewLines() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        var text = "Send the mapping"
        var commits = 0, cancels = 0
        func editor(multiline: Bool) -> (MeetInPlaceTextView.TextView, MeetInPlaceTextView.Coordinator) {
            let representable = MeetInPlaceTextView(text: Binding(get: { text }, set: { text = $0 }), style: MeetType.docTitle,
                                                    color: .textPrimary, multiline: multiline, limit: 20, accessibilityName: "Promise title",
                                                    commit: { commits += 1 }, cancel: { cancels += 1 })
            let coordinator = representable.makeCoordinator()
            let view = MeetInPlaceTextView.TextView(usingTextLayoutManager: false)
            view.frame = NSRect(x: 0, y: 0, width: 500, height: 32)
            view.delegate = coordinator; view.coordinator = coordinator
            view.string = text
            window.contentView?.addSubview(view)
            window.makeFirstResponder(view)
            return (view, coordinator)
        }
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

        // Title: typing reaches the binding, a pasted line break becomes a space, the limit cuts.
        var (title, coordinator) = editor(multiline: false)
        title.setSelectedRange(NSRange(location: (title.string as NSString).length, length: 0))
        title.insertText(" now\nplease", replacementRange: title.selectedRange())
        XCTAssertEqual(text, "Send the mapping now")
        XCTAssertEqual(text.count, 20)
        // Return saves.
        XCTAssertTrue(coordinator.textView(title, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        drain()
        XCTAssertEqual(commits, 1); XCTAssertEqual(cancels, 0)
        XCTAssertNotIdentical(window.firstResponder, title)

        // Esc cancels, and losing focus afterwards does not save again.
        text = "Send the mapping"
        (title, coordinator) = editor(multiline: false)
        title.insertText("!", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(coordinator.textView(title, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        drain()
        XCTAssertEqual(cancels, 1); XCTAssertEqual(commits, 1)

        // Losing focus saves.
        (title, coordinator) = editor(multiline: false)
        window.makeFirstResponder(nil)
        drain()
        XCTAssertEqual(commits, 2)

        // Description: Return is a new line; ⌘Return (the key monitor's path) saves.
        text = "Line one"
        let (description, descriptionCoordinator) = editor(multiline: true)
        description.setSelectedRange(NSRange(location: (description.string as NSString).length, length: 0))
        XCTAssertFalse(descriptionCoordinator.textView(description, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        description.insertNewline(nil)
        description.insertText("two", replacementRange: description.selectedRange())
        XCTAssertEqual(text, "Line one\ntwo")
        XCTAssertEqual(commits, 2)
        descriptionCoordinator.end(.commit, description)
        drain()
        XCTAssertEqual(commits, 3)
        XCTAssertEqual(MeetInPlaceTextView.Coordinator.clean("a\nb", multiline: true, limit: 10), "a\nb")
        XCTAssertEqual(MeetInPlaceTextView.Coordinator.clean("a\nb", multiline: false, limit: 10), "a b")
    }

    /// Opening the editor moves nothing: the field is exactly as tall as the resting text, in
    /// the same font, for a one-line title, a wrapping title and a multi-line description.
    func testInPlaceEditorKeepsTheRestingTextGeometry() throws {
        MeetTextRendering.configure()
        let long = "Отправить Нолану список площадок и смету по питанию до пятницы"
        let cases: [(String, MeetDocumentType, Bool)] = [
            ("Отправить Нолану список", MeetType.docTitle, false), (long, MeetType.docTitle, false),
            ("Первая строка\nВторая строка, довольно длинная, чтобы перенестись на следующую строку колонки", MeetType.docBody, true),
            ("", MeetType.docBody, true),
        ]
        for (text, style, multiline) in cases {
            let resting = Text(text.isEmpty ? "Add description…" : text).meetDocumentText(style)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            let editing = MeetInPlaceTextEditor(text: .constant(text), style: style, placeholder: "Add description…", multiline: multiline,
                                                limit: PromiseLimit.description, commit: {}, cancel: {})
            XCTAssertEqual(height(resting, width: 420), height(editing, width: 420), accuracy: 0.5, text)
            // The NSTextView lays the text out on the same lines as the resting text.
            let view = MeetInPlaceTextView.TextView(usingTextLayoutManager: false)
            view.frame = NSRect(x: 0, y: 0, width: 420, height: 400)
            view.textContainer?.lineFragmentPadding = 0
            view.apply(style: style, color: .labelColor)
            view.string = text.isEmpty ? "Add description…" : text
            view.applyAttributes()
            let layout = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container).height
            let lines = (used / style.lineHeight).rounded()
            XCTAssertEqual(lines * style.lineHeight + view.textContainerInset.height, height(resting, width: 420),
                           accuracy: style.lineHeight / 2 + 1, text)
            let font = try XCTUnwrap(view.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(font.pointSize, style.size)
        }
    }

    // MARK: Renders (light and dark)

    func testPersonPromisesTabRendersInBothThemes() async throws {
        let model = try await signedInModel()
        let people = PeoplePreview.model()
        let companies = CompaniesModel(store: CompaniesPreview.store(), people: people, timeZone: .gmt, now: { PeoplePreview.now })
        let promises = PromisesPreview.personModel()
        promises.people = people
        people.open(PeoplePreview.nolan)
        people.personTab = .promises
        try capture(MeetView(model: model, people: people, promises: promises, companies: companies), name: "people-07-person-promises-p3", height: 900)
        let nolan = try XCTUnwrap(people.selectedPerson)
        let column = try renderedText(PersonColumn(people: people, companies: companies, person: nolan, openMeeting: { _ in })
            .environment(\.meetPromises, promises).frame(width: 700))
        for text in ["Nolan Vance", "Meetings", "Promises", "4", "You owe", "Nolan owes", "Отправить Нолану список площадок",
                     "Прислать Нолану смету по питанию", "Прислать ещё 4 варианта площадок",
                     "Дать доступ к общей таблице бюджета", "Oct 30", "Nov 4", "Встреча Quarry", "Бюджет выезда"] {
            XCTAssertTrue(column.contains(text), "Missing \(text): \(column)")
        }
        XCTAssertFalse(column.contains("I owe"), "Groups name the sides: \(column)")
        XCTAssertFalse(column.contains("Owed to me"), "Groups name the sides: \(column)")
        XCTAssertFalse(column.contains("Wed, Oct 21"), "The Meetings feed is not on the Promises tab")
        // No avatar on the rows: Nolan's initials appear once, on the header photo.
        XCTAssertEqual(column.components(separatedBy: "NV").count - 1, 1, column)

        // Meetings is the default tab; its feed stays as before.
        people.open(PeoplePreview.nolan)
        let meetings = try renderedText(PersonColumn(people: people, companies: companies, person: nolan, openMeeting: { _ in })
            .environment(\.meetPromises, promises).frame(width: 700))
        XCTAssertTrue(meetings.contains("Wed, Oct 21"), meetings)
        XCTAssertFalse(meetings.contains("You owe"), meetings)

        // A person without promises: the tab's empty state.
        let empty = PromisesModel(store: InMemoryPromisesStore(), people: people, ownerName: "Robin", timeZone: .gmt, now: { PeoplePreview.now })
        people.open(PeoplePreview.trellis)
        people.personTab = .promises
        try capture(MeetView(model: model, people: people, promises: empty, companies: companies), name: "people-08-person-promises-empty",
                    height: 900, checkContent: false)
        let trellis = try XCTUnwrap(people.selectedPerson)
        let emptyText = try renderedText(PersonColumn(people: people, companies: companies, person: trellis, openMeeting: { _ in })
            .environment(\.meetPromises, empty).frame(width: 700))
        for text in ["No promises yet", "Promises with vs@trellis.example will appear here.", "New promise"] {
            XCTAssertTrue(emptyText.contains(text), "Missing \(text): \(emptyText)")
        }
    }

    /// The promise window over the person page, with the title and the description being edited.
    func testPromiseWindowEditingRendersInBothThemes() async throws {
        let model = try await signedInModel()
        let people = PeoplePreview.model()
        let promises = PromisesPreview.personModel()
        promises.people = people
        people.open(PeoplePreview.nolan)
        people.personTab = .promises
        promises.present(UUID(uuidString: "00000000-0000-0000-0000-00000000c301")!)
        try capture(MeetView(model: model, people: people, promises: promises), name: "people-09-promise-window-over-person", height: 900)
    }

    // MARK: Helpers

    private func height<V: View>(_ view: V, width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: width).environment(\.meetNativeControls, false))
        return host.fittingSize.height
    }

    private func signedInModel() async throws -> MeetModel {
        let source = ImportSource([[]])
        let model = MeetModel(source: source, database: try MeetDatabase(url: nil),
            preferences: MemoryFeedPreferences(PeoplePreview.now.addingTimeInterval(-86400 * 30)), timeZone: .gmt, now: { PeoplePreview.now })
        await source.setAuth(.notSignedIn); await model.start()
        await model.connect()
        return model
    }

    private func capture<V: View>(_ view: V, name: String, width: CGFloat = 1440, height: CGFloat, checkContent: Bool = true) throws {
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            let root = view.environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                .frame(width: width, height: height).background(MeetColor.bgSidebar.color)
            let host = NSHostingView(rootView: root)
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), name)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, Int(width)); XCTAssertEqual(bitmap.pixelsHigh, Int(height))
            if checkContent {
                let background = MeetColor.nsColor(hex: scheme == .dark ? "#121213" : "#f9f9fa")
                var content = 0
                for y in stride(from: 60, to: bitmap.pixelsHigh - 40, by: 3) {
                    for x in stride(from: 400, to: bitmap.pixelsWide - 40, by: 3) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
                            + abs(color.blueComponent - background.blueComponent) > 0.1 { content += 1 }
                    }
                }
                XCTAssertGreaterThan(content, 200, "Blank main content: \(name) \(scheme)")
            }
            if ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" {
                let directory = ProcessInfo.processInfo.environment["MEET_PROMISES_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
                    ?? FileManager.default.temporaryDirectory.appendingPathComponent("promises-renders")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent(name + (scheme == .dark ? "-dark.png" : "-light.png")))
            }
        }
    }

    private func renderedText<V: View>(_ view: V) throws -> String {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view.environment(\.meetNativeControls, false)).render { size, render in
            var bounds = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
            context.beginPDFPage(nil); render(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
    }
}
