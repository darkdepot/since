import XCTest
import SwiftUI
import AppKit
import WhisprCore
@testable import MeetKit

/// Shared picker, copy rule, single open popover, delete confirmation, and layout rule.
@MainActor final class PickerConsistencyTests: XCTestCase {
    func testPickerPromptFollowsOneRule() {
        XCTAssertEqual(MeetPickerCopy.prompt("Space", hasValue: false), "Choose space…")
        XCTAssertEqual(MeetPickerCopy.prompt("space", hasValue: true), "Change space…")
        XCTAssertEqual(MeetPickerCopy.prompt("status", hasValue: true), "Change status…")
        XCTAssertEqual(MeetPickerCopy.prompt("person", hasValue: false), "Choose person…")
    }

    func testRowFillUsesAccentTintForCurrentAndNeverBgHoverOnGlass() {
        XCTAssertEqual(MeetPickerRowFill.fill(selected: true, hover: false), .accentTint)
        XCTAssertEqual(MeetPickerRowFill.fill(selected: true, hover: true), .accentTint)
        XCTAssertEqual(MeetPickerRowFill.fill(selected: false, hover: true), .bgActive)
        XCTAssertEqual(MeetPickerRowFill.fill(selected: false, hover: false), .glassSheet)
    }

    func testEmailOnlyPeopleAreCaptioned() {
        XCTAssertEqual(PromisePersonPickerRows.detail(Person(email: "a@example.com")), "Email only")
        XCTAssertNil(PromisePersonPickerRows.detail(Person(email: "a@example.com", name: "Alex Doe")))
    }

    func testOpeningAPopoverClosesTheOtherOne() throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        let container = NSView(frame: parent.contentLayoutRect)
        parent.contentView = container
        let first = NSView(frame: NSRect(x: 40, y: 300, width: 24, height: 24))
        let second = NSView(frame: NSRect(x: 300, y: 300, width: 24, height: 24))
        container.addSubview(first); container.addSubview(second)
        var labelOpen = true, spaceOpen = true
        let label = MeetPopoverPresenter(), space = MeetPopoverPresenter()
        defer { label.close(); space.close(); parent.close() }
        label.update(anchor: first, isPresented: Binding(get: { labelOpen }, set: { labelOpen = $0 }), content: AnyView(Text("Label")))
        XCTAssertNotNil(label.panel)
        space.update(anchor: second, isPresented: Binding(get: { spaceOpen }, set: { spaceOpen = $0 }), content: AnyView(Text("Space")))
        XCTAssertNil(label.panel, "Opening the Space picker closes the Label picker")
        XCTAssertNotNil(space.panel)
        XCTAssertEqual(MeetOpenPopovers.open.count, 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(labelOpen, "The closed picker's owner learns it is closed")
        XCTAssertTrue(spaceOpen)
    }

    func testAPopoverOpenedFromInsideAnotherKeepsIt() throws {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        let container = NSView(frame: parent.contentLayoutRect)
        parent.contentView = container
        let anchor = NSView(frame: NSRect(x: 40, y: 300, width: 24, height: 24))
        container.addSubview(anchor)
        var outerOpen = true, innerOpen = true
        let outer = MeetPopoverPresenter(), inner = MeetPopoverPresenter()
        defer { inner.close(); outer.close(); parent.close() }
        outer.update(anchor: anchor, isPresented: Binding(get: { outerOpen }, set: { outerOpen = $0 }), content: AnyView(Text("Menu")))
        let panel = try XCTUnwrap(outer.panel)
        let nested = NSView(frame: NSRect(x: 4, y: 4, width: 20, height: 20))
        panel.contentView?.addSubview(nested)
        inner.update(anchor: nested, isPresented: Binding(get: { innerOpen }, set: { innerOpen = $0 }), content: AnyView(Text("Submenu")))
        XCTAssertNotNil(outer.panel)
        XCTAssertNotNil(inner.panel)
    }

    func testPropertiesGoBelowTheColumnWhenTheyWouldOverlap() {
        // 960 pt window minus the 240 pt app sidebar: no room beside the column.
        XCTAssertEqual(MeetNoteSidebarPlacement.placement(paneWidth: 720), .underTitle)
        XCTAssertEqual(MeetNoteSidebarPlacement.placement(paneWidth: 960), .underTitle)
        XCTAssertEqual(MeetNoteSidebarPlacement.placement(paneWidth: 1024), .beside)
        XCTAssertEqual(MeetNoteSidebarPlacement.placement(paneWidth: 1440), .beside)
        // Beside: the column never runs under the panel.
        for pane in stride(from: CGFloat(1024), through: 1600, by: 16) {
            let column = MeetNoteColumn.frame(paneWidth: pane, reserved: MeetNoteSidebarMetrics.width)
            XCTAssertLessThanOrEqual(column.x + column.width, pane - MeetNoteSidebarMetrics.width, "\(pane)")
        }
    }

    func testDeleteConfirmationsAreDestructiveAndReturnDoesNotDelete() {
        XCTAssertEqual(MeetConfirmDialog<EmptyView>.confirmVariant, .destructive)
        XCTAssertFalse(MeetConfirmDialog<EmptyView>.returnConfirms)
    }

    /// A comment is cheap to put back, so Delete acts at once and the toast offers
    /// Undo (`UndoTests`); the confirmation stays for deletes without Undo.
    func testDeletingACommentTakesItsRepliesWithoutAConfirmation() throws {
        let clock = PromisesPreview.now
        let id = UUID()
        let store = InMemoryPromisesStore(promises: [Promise(id: id, title: "T", direction: .owe, personName: "Alex", createdAt: clock)])
        let promises = PromisesModel(store: store, timeZone: .gmt, now: { clock })
        let promise = try XCTUnwrap(store.promise(id: id))
        XCTAssertTrue(promises.addComment("First", to: id))
        let first = try XCTUnwrap(promises.threads(promise).first?.comment)
        XCTAssertTrue(promises.addComment("Reply", to: id, replyTo: first.id))
        promises.deleteComment(first)
        XCTAssertTrue(promises.threads(promise).isEmpty)
    }

    func testPeopleMatchingListsRecentlyMetFirst() throws {
        let early = Person(email: "a@example.com", name: "Alpha")
        let recent = Person(email: "z@example.com", name: "Zed")
        let never = Person(email: "only@example.com")
        let now = Date()
        let old = now.addingTimeInterval(-86_400 * 30), new = now.addingTimeInterval(-3_600)
        let store = InMemoryPeopleStore(people: [early, recent, never], meetings: [
            PersonMeeting(id: UUID(), title: "Old", start: old, end: old.addingTimeInterval(1_800), attendees: [early.email]),
            PersonMeeting(id: UUID(), title: "New", start: new, end: new.addingTimeInterval(1_800), attendees: [recent.email])
        ])
        let promises = PromisesModel(store: InMemoryPromisesStore(), timeZone: .gmt, now: { now })
        promises.people = PeopleModel(store: store, timeZone: .gmt, now: { now })
        XCTAssertEqual(promises.peopleMatching("").map(\.name), ["Zed", "Alpha", nil])
        XCTAssertEqual(promises.peopleMatching("only").map(\.email), ["only@example.com"])
    }

    // MARK: - Keyboard navigation across pickers

    private func openInPopover<V: View>(_ view: V, in existingParent: NSWindow? = nil) async throws -> (NSWindow, MeetPopoverPresenter, MeetPopoverPanel, () -> Bool) {
        _ = NSApplication.shared
        let parent = existingParent ?? {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                               styleMask: .borderless, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.contentView = NSView(frame: win.contentLayoutRect)
            return win
        }()
        let anchor = NSView(frame: NSRect(x: 40, y: 420, width: 40, height: 24))
        parent.contentView?.addSubview(anchor)
        var open = true
        let presenter = MeetPopoverPresenter()
        presenter.update(anchor: anchor, isPresented: Binding(get: { open }, set: { open = $0 }),
                         content: AnyView(view.environment(\.meetNativeControls, true)), constrainToWindow: true)
        let panel = try XCTUnwrap(presenter.panel)
        await MeetUITestHelpers.settle(try XCTUnwrap(panel.contentView))
        return (parent, presenter, panel, { open })
    }

    @discardableResult
    private func sendKey(_ code: UInt16, _ chars: String = "", modifiers: NSEvent.ModifierFlags = [],
                         to presenter: MeetPopoverPresenter, panel: MeetPopoverPanel) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
            characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
        guard let forwarded = presenter.handle(event) else { return true }
        panel.sendEvent(forwarded)
        return false
    }

    private func drive<V: View>(_ view: V, keys: [UInt16], after: ((MeetPopoverPresenter, MeetPopoverPanel) async throws -> Void)? = nil) async throws -> Bool {
        let (parent, presenter, panel, isOpen) = try await openInPopover(view)
        defer { presenter.close(); parent.close() }
        for code in keys { try sendKey(code, to: presenter, panel: panel) }
        try await after?(presenter, panel)
        return isOpen()
    }

    private func typeIntoFilter(_ text: String, in panel: MeetPopoverPanel) async throws {
        let field = try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSTextField.self, in: panel.contentView))
        panel.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        await MeetUITestHelpers.settle(try XCTUnwrap(panel.contentView))
    }

    func testKeyboardArrowsAndReturnAcrossAllTablePickersAndEdges() async throws {
        let statuses = PromiseStatus.defaults
        var chosenStatus: PromiseStatus?
        _ = try await drive(MeetPromiseStatusMenu(current: statuses[0], statuses: statuses) { chosenStatus = $0 },
                            keys: [126, 125, 125, 36]) { pr, pan in
            XCTAssertEqual(chosenStatus?.id, statuses[2].id)
            for _ in 0..<(statuses.count + 2) { try self.sendKey(125, to: pr, panel: pan) }
            try self.sendKey(76, to: pr, panel: pan)
            XCTAssertEqual(chosenStatus?.id, statuses.last?.id)
        }

        let people = (0..<4).map { Person(email: "p\($0)@isle.test", name: "Person \($0)") }
        var chosenPerson: Person?
        _ = try await drive(MeetPromisePersonPicker(current: nil, people: { _ in people },
            choosePerson: { chosenPerson = $0 }, chooseName: { _ in }), keys: [125, 125, 36])
        XCTAssertEqual(chosenPerson?.id, people[2].id)

        let meetings = (0..<4).map { PromiseMeeting(id: UUID(), title: "Meeting \($0)", date: Date()) }
        var chosenMeeting: UUID?
        _ = try await drive(MeetPromiseMeetingPicker(current: nil, meetings: meetings, date: { _ in "Today" }) { chosenMeeting = $0 },
                            keys: [125, 125, 36])
        XCTAssertEqual(chosenMeeting, meetings[2].id)

        let spaces = SpacesPreview.model().spaces
        var chosenSpace: UUID?, addedPerson: UUID?
        _ = try await drive(MeetSpaceMenu(spaces: spaces, selected: nil) { chosenSpace = $0 }, keys: [125, 125, 36])
        XCTAssertEqual(chosenSpace, spaces[2].id)
        _ = try await drive(MeetSpacePersonMenu(people: people) { addedPerson = $0 }, keys: [125, 125, 36])
        XCTAssertEqual(addedPerson, people[2].id)

        let companies = CompaniesPreview.model().pickerCompanies
        var chosenCompany: PersonCompanyChange?
        _ = try await drive(MeetCompanyMenu(companies: companies, selected: companies[0].id) { chosenCompany = $0 }, keys: [125, 125, 36])
        if case .id(let id) = chosenCompany { XCTAssertEqual(id, companies[2].id) } else { XCTFail("Expected company[2]") }

        let labels = CompaniesPreview.labels
        var chosenLabel: UUID?
        _ = try await drive(MeetLabelMenu(labels: labels, selected: labels[0].id) { chosenLabel = $0 }, keys: [125, 125, 36])
        XCTAssertEqual(chosenLabel, labels[2].id)

        // No value: the clear row is tinted as current, so it starts highlighted and Return keeps it.
        chosenLabel = labels[0].id
        _ = try await drive(MeetLabelMenu(labels: labels, selected: nil) { chosenLabel = $0 }, keys: [36])
        XCTAssertNil(chosenLabel, "«No label» starts highlighted")
        chosenCompany = nil
        _ = try await drive(MeetCompanyMenu(companies: companies, selected: nil) { chosenCompany = $0 }, keys: [36])
        if case .none? = chosenCompany {} else { XCTFail("«No company» starts highlighted") }
        chosenSpace = spaces[0].id
        _ = try await drive(MeetSpaceMenu(spaces: spaces, selected: nil, clearTitle: "No space") { chosenSpace = $0 }, keys: [36])
        XCTAssertNil(chosenSpace, "«No space» starts highlighted (Settings › Calendars)")
        _ = try await drive(MeetSpaceMenu(spaces: spaces, selected: nil, clearTitle: "Keep in Inbox") { chosenSpace = $0 }, keys: [36])
        XCTAssertEqual(chosenSpace, spaces[0].id, "«Keep in Inbox» is not a current value")

        let zones = (0..<5).map { MeetTimeZoneOption(id: "tz-\($0)", title: "Zone \($0)") }
        var selectedZone = zones[1].id
        _ = try await drive(MeetSettingsSelectMenu(selection: Binding(get: { selectedZone }, set: { selectedZone = $0 }),
                                                   options: zones, width: 320, dismiss: {}), keys: [125, 125, 36])
        XCTAssertEqual(selectedZone, zones[3].id)
    }

    func testKeyboardArrowsReachRowsBelowDivider() async throws {
        let labels = CompaniesPreview.labels
        var chosenLabel: UUID? = labels[0].id, picked = false
        _ = try await drive(MeetLabelMenu(labels: labels, selected: labels[0].id) { chosenLabel = $0; picked = true },
                            keys: Array(repeating: 125, count: labels.count + 2) + [36])
        XCTAssertTrue(picked); XCTAssertNil(chosenLabel)

        let companies = CompaniesPreview.model().pickerCompanies
        var chosenCompany: PersonCompanyChange?
        _ = try await drive(MeetCompanyMenu(companies: companies, selected: companies[0].id) { chosenCompany = $0 },
                            keys: Array(repeating: 125, count: companies.count + 2) + [36])
        if case .none? = chosenCompany {} else { XCTFail("Expected .none") }

        let meetings = (0..<3).map { PromiseMeeting(id: UUID(), title: "M\($0)", date: Date()) }
        var chosenMeeting: UUID? = meetings[0].id; picked = false
        _ = try await drive(MeetPromiseMeetingPicker(current: meetings[0].id, meetings: meetings, date: { _ in "Today" }) {
            chosenMeeting = $0; picked = true
        }, keys: Array(repeating: 125, count: meetings.count + 2) + [36])
        XCTAssertTrue(picked); XCTAssertNil(chosenMeeting)

        let spaces = SpacesPreview.model().spaces
        var chosenSpace: UUID? = spaces[0].id; picked = false
        _ = try await drive(MeetSpaceMenu(spaces: spaces, selected: nil, suggested: spaces[0].id, clearTitle: "Keep in Inbox") {
            chosenSpace = $0; picked = true
        }, keys: Array(repeating: 125, count: spaces.count + 2) + [36])
        XCTAssertTrue(picked); XCTAssertNil(chosenSpace)
    }

    func testInitialHighlightFilterResetCreateCompanyAndLiveUpdate() async throws {
        let statuses = PromiseStatus.defaults
        var chosenStatus: PromiseStatus?
        _ = try await drive(MeetPromiseStatusMenu(current: statuses[3], statuses: statuses) { chosenStatus = $0 }, keys: [36])
        XCTAssertEqual(chosenStatus?.id, statuses[3].id)
        chosenStatus = nil
        _ = try await drive(MeetPromiseStatusMenu(current: nil, statuses: statuses) { chosenStatus = $0 }, keys: [36])
        XCTAssertEqual(chosenStatus?.id, statuses[0].id)

        var companyChoice: PersonCompanyChange?
        _ = try await drive(MeetCompanyMenu(companies: CompaniesPreview.model().pickerCompanies, selected: nil) { companyChoice = $0 }, keys: []) { pr, pan in
            try await self.typeIntoFilter("Cobalt Labs", in: pan)
            try self.sendKey(36, to: pr, panel: pan)
        }
        if case .create(let name) = companyChoice { XCTAssertEqual(name, "Cobalt Labs") } else { XCTFail("Expected .create") }

        var chosenName: String?
        _ = try await drive(MeetPromisePersonPicker(current: nil, people: { _ in [] }, choosePerson: { _ in }, chooseName: { chosenName = $0 }), keys: []) { pr, pan in
            try await self.typeIntoFilter("Casey Park", in: pan)
            try self.sendKey(36, to: pr, panel: pan)
        }
        XCTAssertEqual(chosenName, "Casey Park")

        let controller = MeetPickerController()
        controller.configure(entries: [.init("a") {}, .init("b") {}, .init("c") {}], initial: "b", filter: "", keyPress: nil)
        controller.sync(ids: ["a", "b", "c"], initial: "b", filter: "", initialOpen: true)
        XCTAssertEqual(controller.highlighted, "b")
        controller.sync(ids: ["x", "a", "b", "c"], initial: "b", filter: "")
        XCTAssertEqual(controller.highlighted, "b")
        controller.sync(ids: ["x", "a", "c"], initial: "b", filter: "")
        XCTAssertEqual(controller.highlighted, "x")
    }

    func testTwentyPeopleScrollsIntoViewAndStationaryMouseDoesNotStealHighlight() async throws {
        let people = (0..<20).map { Person(email: "u\($0)@isle.test", name: String(format: "User %02d", $0)) }
        var chosen: UUID?
        let (parent, presenter, panel, _) = try await openInPopover(MeetSpacePersonMenu(people: people) { chosen = $0 })
        defer { presenter.close(); parent.close() }
        let controller = try XCTUnwrap(panel.keyHandler as? MeetPickerController)
        var cursor = NSPoint(x: 120, y: 120)
        controller.mouseLocation = { cursor }
        for _ in 0..<15 { try sendKey(125, to: presenter, panel: panel) }
        await MeetUITestHelpers.settle(try XCTUnwrap(panel.contentView))
        XCTAssertEqual(controller.highlighted, AnyHashable(people[15].id))
        let scroll = try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSScrollView.self, in: panel.contentView))
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
        controller.hover(people[1].id)
        XCTAssertEqual(controller.highlighted, AnyHashable(people[15].id), "Stationary mouse must not steal highlight")
        cursor = NSPoint(x: 126, y: 120)
        controller.hover(people[2].id)
        XCTAssertEqual(controller.highlighted, AnyHashable(people[2].id))
        try sendKey(36, to: presenter, panel: panel)
        XCTAssertEqual(chosen, people[2].id)
    }

    func testSettingsTimeZoneArrowsScrollOnlyAsFarAsTheHighlightedRowNeeds() async throws {
        let zones = MeetTimeZoneOption.options(at: Date(timeIntervalSince1970: 1_800_000_000))
        var selected = zones[0].id // «Same as this Mac», the first row
        let (parent, presenter, panel, _) = try await openInPopover(MeetSettingsSelectMenu(
            selection: Binding(get: { selected }, set: { selected = $0 }), options: zones, width: 320, dismiss: {}))
        defer { presenter.close(); parent.close() }
        let host = try XCTUnwrap(panel.contentView)
        let scroll = try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSScrollView.self, in: host))
        let controller = try XCTUnwrap(panel.keyHandler as? MeetPickerController)
        let pitch = MeetSize.controlMd + MeetSpace.s025
        var offset = scroll.contentView.bounds.origin.y
        XCTAssertEqual(offset, 0, accuracy: 0.5)
        // Down then Up from the first row, then deep enough to scroll and back to the top.
        for (step, code) in ([125, 126] + Array(repeating: 125, count: 12) + Array(repeating: 126, count: 12) as [UInt16]).enumerated() {
            try sendKey(code, to: presenter, panel: panel)
            await MeetUITestHelpers.settle(host); MeetUITestHelpers.drain(0.03)
            let index = try XCTUnwrap(zones.firstIndex { AnyHashable($0.id) == controller.highlighted })
            let now = scroll.contentView.bounds.origin.y, top = CGFloat(index) * pitch
            XCTAssertGreaterThanOrEqual(top, now - 0.5, "step \(step): row \(index) is cut off above")
            XCTAssertLessThanOrEqual(top + MeetSize.controlMd, now + scroll.contentView.bounds.height + 0.5, "step \(step): row \(index) is cut off below")
            if code == 126 { XCTAssertLessThanOrEqual(now, offset + 0.5, "step \(step): Up never scrolls the list down") }
            else { XCTAssertGreaterThanOrEqual(now, offset - 0.5, "step \(step): Down never scrolls the list up") }
            offset = now
        }
        XCTAssertEqual(controller.highlighted, AnyHashable(zones[0].id))
        XCTAssertEqual(offset, 0, accuracy: 0.5)
    }

    func testDuePickerKeepsTheWordingOnTheCurrentDateAndTintsOnePreset() async throws {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let promises = PromisesModel(store: InMemoryPromisesStore(), timeZone: .gmt, now: { now })
        let promise = try promises.store.create(PromiseDraft(title: "Send the deck", status: .todo, direction: .owe,
                                                             personName: "Robin", dueDate: "2026-11-24", dueText: "before lunch"))
        let current = try XCTUnwrap(promises.day("2026-11-24"))
        let presets: [(title: String, date: Date)] = [("Today", current.addingTimeInterval(-86_400)), ("Tomorrow", current), ("End of this week", current)]
        var wrote = false
        let stayedOpen = try await drive(MeetPromiseDuePicker(current: current, presets: presets, detail: { _ in "Tue" }) { date in
            wrote = true; promises.setDue(date, for: promise.id)
        }, keys: [36])
        XCTAssertFalse(stayedOpen, "Return on the current date closes the picker")
        XCTAssertFalse(wrote, "and writes nothing")
        XCTAssertEqual(promises.store.promise(id: promise.id)?.dueText, "before lunch")
        XCTAssertEqual(promises.store.promise(id: promise.id)?.dueDate, "2026-11-24")
        XCTAssertEqual(MeetPromiseDuePicker.currentPreset(in: presets, current: current), "Tomorrow",
                       "one preset is current when two share the date")
    }

    func testFilterlessPickersSupportArrowNavigationAndReturn() async throws {
        let formats = MeetTimeFormat.allCases.map { MeetTimeZoneOption(id: $0.rawValue, title: $0.rawValue) }
        var selected = formats[0].id, dismissed = false
        _ = try await drive(MeetSettingsSelectMenu(selection: Binding(get: { selected }, set: { selected = $0 }),
                                                   options: formats, width: 160, dismiss: { dismissed = true }), keys: [125, 36])
        XCTAssertEqual(selected, formats[1].id); XCTAssertTrue(dismissed)

        var chosenDir: PromiseDirection?
        _ = try await drive(PromiseDirectionPicker(current: .owe) { chosenDir = $0 }, keys: [125, 36])
        XCTAssertEqual(chosenDir, .owed)

        let presets: [(String, Date)] = [("Today", Date(timeIntervalSince1970: 1_000)), ("Tomorrow", Date(timeIntervalSince1970: 87_400))]
        var dueChosen: Date? = presets[0].1, duePicked = false
        _ = try await drive(MeetPromiseDuePicker(current: presets[0].1, presets: presets, detail: { _ in "Mon" }) {
            dueChosen = $0; duePicked = true
        }, keys: [125, 125, 36])
        XCTAssertTrue(duePicked); XCTAssertNil(dueChosen)

        let speakers = (0..<3).map { Person(email: "s\($0)@isle.test", name: "Speaker \($0)") }
        let turn = Turn(id: "t1", span: try XCTUnwrap(Span(0, 1_000_000)), speaker: .remote(1), text: "Hello")
        let line = RecordingTranscript.Line(turn: turn, speaker: .voice(1), name: "Speaker 1", index: 0)
        var lastEdit: MeetingRecording.NameEdit?
        _ = try await drive(SpeakerMenu(line: line, participants: speakers, people: speakers, canUndo: false) { lastEdit = $0 }, keys: [125, 36])
        if case .assign(let id, to: .group(1)) = lastEdit { XCTAssertEqual(id, speakers[1].id) } else { XCTFail("Expected assign") }

        lastEdit = nil
        let stayedOpen = try await drive(SpeakerMenu(line: line, participants: speakers, people: speakers, canUndo: false) { lastEdit = $0 },
                                         keys: [125, 125, 125, 36]) { pr, pan in
            await MeetUITestHelpers.settle(try XCTUnwrap(pan.contentView))
            try self.sendKey(36, to: pr, panel: pan) // empty name -> no-op
            XCTAssertNil(lastEdit)
            try await self.typeIntoFilter("Robin", in: pan)
            try self.sendKey(36, to: pr, panel: pan)
        }
        XCTAssertTrue(stayedOpen)
        if case .create(let name, for: .group(1)) = lastEdit { XCTAssertEqual(name, "Robin") } else { XCTFail("Expected create") }
    }

    func testSpeakerMenuNotAnnaVisibilityAndNewPersonAcceptsImmediateTyping() async throws {
        let anna = Person(email: "anna@isle.test", name: "Anna")
        let boris = Person(email: "boris@isle.test", name: "Boris")
        let turn = Turn(id: "t1", span: try XCTUnwrap(Span(0, 1_000_000)), speaker: .remote(1), text: "Hello")

        // 1) "Not Anna" appears ONLY for a voice-named line and activates via keyboard.
        let voiceNamedLine = RecordingTranscript.Line(turn: turn, speaker: .person(anna.id), name: "Anna",
                                                      index: 0, voiceNamedPerson: anna.id)
        let voiceMenu = SpeakerMenu(line: voiceNamedLine, participants: [anna], people: [anna, boris], canUndo: false) { _ in }
        XCTAssertTrue(try MeetUITestHelpers.renderedText(voiceMenu).contains("Not Anna"))
        var edit: MeetingRecording.NameEdit?
        _ = try await drive(SpeakerMenu(line: voiceNamedLine, participants: [anna], people: [anna, boris], canUndo: false) { edit = $0 },
                            keys: [125, 125, 36])
        if case .rejectVoice(1, anna.id) = edit {} else { XCTFail("Expected rejectVoice(1, anna.id), got \(String(describing: edit))") }

        // Owner-signed line (voiceNamedPerson == nil) does NOT show "Not Anna".
        let ownerSignedLine = RecordingTranscript.Line(turn: turn, speaker: .person(anna.id), name: "Anna",
                                                       index: 0, voiceNamedPerson: nil)
        let ownerMenu = SpeakerMenu(line: ownerSignedLine, participants: [anna], people: [anna, boris], canUndo: false) { _ in }
        XCTAssertFalse(try MeetUITestHelpers.renderedText(ownerMenu).contains("Not Anna"))

        // 2) After "New person…", the "Name" field immediately takes keyboard input without clicking it
        // (tested both without an initial search field <=7 people and with an initial search field >7 people).
        for count in [3, 9] {
            let people = (0..<count).map { Person(email: "p\($0)@isle.test", name: "Person \($0)") }
            let unnamedLine = RecordingTranscript.Line(turn: turn, speaker: .voice(1), name: "Speaker 1", index: 0)
            var created: MeetingRecording.NameEdit?
            let keysToNewPerson = Array(repeating: UInt16(125), count: count) + [36]
            let (parent, presenter, panel, _) = try await openInPopover(
                SpeakerMenu(line: unnamedLine, participants: [], people: people, canUndo: false) { created = $0 }
            )
            defer { presenter.close(); parent.close() }
            for code in keysToNewPerson { try sendKey(code, to: presenter, panel: panel) }
            await MeetUITestHelpers.settle(try XCTUnwrap(panel.contentView))
            let field = try XCTUnwrap(MeetUITestHelpers.findSubview(of: NSTextField.self, in: panel.contentView))
            XCTAssertTrue(panel.firstResponder === field.currentEditor(),
                          "Name field must already be first responder without clicking (people=\(count))")
            for ch in "Robin" {
                try sendKey(0, String(ch), to: presenter, panel: panel)
            }
            await MeetUITestHelpers.settle(try XCTUnwrap(panel.contentView))
            try sendKey(36, to: presenter, panel: panel)
            if case .create(let name, for: .group(1)) = created {
                XCTAssertEqual(name, "Robin")
            } else {
                XCTFail("Expected immediate typing to create Robin (people=\(count)), got \(String(describing: created))")
            }
        }
    }

    func testSpeakerMenuEmptySearchOpensNewPersonInsteadOfNotAnna() async throws {
        let anna = Person(email: "anna@isle.test", name: "Anna")
        let others = (1...7).map { Person(email: "p\($0)@isle.test", name: "Person \($0)") }
        let people = [anna] + others
        let turn = Turn(id: "t1", span: try XCTUnwrap(Span(0, 1_000_000)), speaker: .remote(1), text: "Hello")
        let voiceNamedLine = RecordingTranscript.Line(turn: turn, speaker: .person(anna.id), name: "Anna",
                                                      index: 0, voiceNamedPerson: anna.id)

        // 1) Empty search + Enter opens person creation and never records a voice rejection.
        do {
            var edit: MeetingRecording.NameEdit?
            let (parent, presenter, panel, isOpen) = try await openInPopover(
                SpeakerMenu(line: voiceNamedLine, participants: [anna], people: people, canUndo: false) { edit = $0 }
            )
            defer { presenter.close(); parent.close() }
            try await typeIntoFilter("Qwert", in: panel)
            try sendKey(36, to: presenter, panel: panel)
            await MeetUITestHelpers.settle(try XCTUnwrap(panel.contentView))
            XCTAssertNil(edit, "Empty search + Enter must not record a rejection")
            XCTAssertTrue(isOpen(), "Empty search + Enter must keep the menu open in creation mode")
            try sendKey(36, to: presenter, panel: panel)
            if case .create(let name, for: .group(1)) = edit {
                XCTAssertEqual(name, "Qwert")
            } else {
                XCTFail("Expected second Enter to create Qwert, got \(String(describing: edit))")
            }
        }

        // 2) From empty search, moving to "Not Anna" with Up arrow + Enter records the rejection.
        do {
            var edit: MeetingRecording.NameEdit?
            let (parent, presenter, panel, _) = try await openInPopover(
                SpeakerMenu(line: voiceNamedLine, participants: [anna], people: people, canUndo: false) { edit = $0 }
            )
            defer { presenter.close(); parent.close() }
            try await typeIntoFilter("Qwert", in: panel)
            try sendKey(126, to: presenter, panel: panel)
            try sendKey(36, to: presenter, panel: panel)
            if case .rejectVoice(1, anna.id) = edit {} else {
                XCTFail("Expected Up + Enter to record rejectVoice(1, anna.id), got \(String(describing: edit))")
            }
        }
    }

    func testTypingSpaceDigitsModifiedArrowsEscapeIMEAndUnderlyingWindows() async throws {
        let statuses = PromiseStatus.defaults
        var chosen: PromiseStatus?
        let (parent, presenter, panel, isOpen) = try await openInPopover(
            MeetPromiseStatusMenu(current: statuses[0], statuses: statuses) { chosen = $0 }
        )
        defer { presenter.close(); parent.close() }
        let controller = try XCTUnwrap(panel.keyHandler as? MeetPickerController)
        for mod: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            XCTAssertFalse(try sendKey(125, modifiers: mod, to: presenter, panel: panel))
            XCTAssertEqual(controller.highlighted, AnyHashable(statuses[0].id))
        }
        XCTAssertTrue(try sendKey(19, "2", to: presenter, panel: panel))
        XCTAssertEqual(chosen?.id, statuses[1].id)
        chosen = nil
        XCTAssertFalse(try sendKey(49, " ", to: presenter, panel: panel))
        await MeetUITestHelpers.settle(try XCTUnwrap(panel.contentView))
        try await typeIntoFilter("to", in: panel)
        XCTAssertFalse(try sendKey(19, "2", to: presenter, panel: panel))
        XCTAssertNil(chosen)
        XCTAssertTrue(try sendKey(53, "\u{1b}", to: presenter, panel: panel))
        XCTAssertFalse(isOpen()); XCTAssertNil(chosen)

        // IME marked text keeps Down, Esc, and Return in the field; Esc after unmark closes popover.
        let spy = PickerIMESpyTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let (p2, pr2, pan2, open2) = try await openInPopover(VStack(spacing: 0) {
            MeetPromiseStatusMenu(current: statuses[0], statuses: statuses) { chosen = $0 }
            PickerIMESpyField(view: spy).frame(width: 120, height: 24)
        })
        defer { pr2.close(); p2.close() }
        XCTAssertTrue(pan2.makeFirstResponder(spy))
        spy.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try sendKey(125, "\u{f701}", to: pr2, panel: pan2)
        try sendKey(53, "\u{1b}", to: pr2, panel: pan2)
        try sendKey(36, "\r", to: pr2, panel: pan2)
        XCTAssertEqual(spy.codes, [125, 53, 36]); XCTAssertNil(chosen); XCTAssertTrue(open2())
        spy.unmarkText(); try sendKey(53, "\u{1b}", to: pr2, panel: pan2)
        XCTAssertFalse(open2()); XCTAssertNil(chosen)

        // Esc in popover over Promise modal and Settings keeps both underlying windows open.
        let promises = PromisesPreview.model()
        let first = try XCTUnwrap(promises.store.allPromises().first)
        promises.present(first.id)
        let (modalWin, modalHost) = MeetUITestHelpers.makeWindow(
            rootView: PromiseModalScreen(promises: promises, promise: first).frame(width: 1120, height: 760), width: 1120, height: 760)
        defer { MeetUITestHelpers.tearDownWindow(modalWin) }
        await MeetUITestHelpers.settle(modalHost)
        let (_, popPr, popPan, popOpen) = try await openInPopover(MeetPromiseStatusMenu(current: statuses[0], statuses: statuses) { _ in }, in: modalWin)
        defer { popPr.close() }
        try sendKey(53, "\u{1b}", to: popPr, panel: popPan)
        XCTAssertFalse(popOpen()); XCTAssertEqual(promises.modalPromiseID, first.id)

        let model = try await MeetUITestHelpers.signedInModel()
        model.setSettingsPresented(true)
        let (setWin, setHost) = MeetUITestHelpers.makeWindow(rootView: MeetView(model: model).frame(width: 1120, height: 760), width: 1120, height: 760)
        defer { MeetUITestHelpers.tearDownWindow(setWin) }
        await MeetUITestHelpers.settle(setHost)
        let (_, setPr, setPan, setOpen) = try await openInPopover(
            MeetSettingsSelectMenu(selection: .constant("24-hour"), options: [.init(id: "24-hour", title: "24-hour")], width: 160, dismiss: {}), in: setWin)
        defer { setPr.close() }
        try sendKey(53, "\u{1b}", to: setPr, panel: setPan)
        XCTAssertFalse(setOpen()); XCTAssertTrue(model.settingsPresented)
    }

    func testInboxDoesNotChangeSelectionWhileSpacePickerIsOpen() async throws {
        let spaces = SpacesPreview.model()
        let items = spaces.inboxItems
        XCTAssertGreaterThanOrEqual(items.count, 2)
        spaces.inboxSelection = items[0].id
        var opened = false, chosenSpace: UUID?
        let (window, host) = MeetUITestHelpers.makeWindow(
            rootView: InboxScreen(spaces: spaces, openMeeting: { _ in opened = true }, openPromise: { _ in opened = true })
                .frame(width: 1100, height: 700), width: 1100, height: 700)
        defer { MeetUITestHelpers.tearDownWindow(window) }
        await MeetUITestHelpers.settle(host)
        let (_, pr, pan, _) = try await openInPopover(
            MeetSpaceMenu(spaces: spaces.spaces, selected: nil, clearTitle: "Keep in Inbox") { chosenSpace = $0 }, in: window)
        defer { pr.close() }
        try sendKey(125, to: pr, panel: pan); try sendKey(36, to: pr, panel: pan)
        XCTAssertEqual(chosenSpace, spaces.spaces[1].id)
        XCTAssertEqual(spaces.inboxSelection, items[0].id)
        XCTAssertFalse(opened)
    }
}

@MainActor private final class PickerIMESpyTextView: NSTextView {
    var codes: [UInt16] = []
    override func keyDown(with event: NSEvent) { codes.append(event.keyCode); super.keyDown(with: event) }
}
private struct PickerIMESpyField: NSViewRepresentable {
    let view: PickerIMESpyTextView
    func makeNSView(context: Context) -> PickerIMESpyTextView { view }
    func updateNSView(_ nsView: PickerIMESpyTextView, context: Context) {}
}
