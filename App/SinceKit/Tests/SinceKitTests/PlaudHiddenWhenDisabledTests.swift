import XCTest
import SwiftUI
import AppKit
import PDFKit
import WhisprCapture
import WhisprCore
@testable import WhisprMeetings
@testable import WhisprAnalysis
@testable import MeetKit

@MainActor final class PlaudHiddenWhenDisabledTests: XCTestCase {
    private let now = calendarDate("2026-12-29T12:00:00Z")
    private var didConfigureAccessibilityBridge = false

    private struct MountedView {
        let window: NSWindow
        let host: NSHostingView<AnyView>

        @MainActor func tearDown() {
            MeetUITestHelpers.tearDownWindow(window)
        }
    }

    private enum AccessibilityPlaudPolicy {
        case forbidden
        case allowedExactMatches(Set<String>, minimumMatches: Int)
    }

    private func suite() -> UserDefaults {
        let name = "test-plaud-hidden-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func makeModel(
        db: MeetDatabase? = nil,
        plaudEnabled: Bool = false,
        source: any PlaudSource = ImportSource([[]]),
        recordings: MeetingRecording? = nil
    ) throws -> MeetModel {
        let database = try db ?? MeetDatabase(url: nil)
        let prefs = MemoryFeedPreferences(now.addingTimeInterval(-86_400))
        prefs.plaudEnabled = plaudEnabled
        return MeetModel(
            source: source,
            databaseResult: .success(database),
            preferences: prefs,
            timeZone: .gmt,
            now: { self.now },
            recordings: recordings
        )
    }

    private func renderPDF<V: View>(_ view: V, scheme: ColorScheme = .light) throws -> PDFDocument {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        appearance.performAsCurrentDrawingAppearance {
            ImageRenderer(content: view
                .environment(\.meetNativeControls, false)
                .environment(\.meetPreviewState, .normal)
                .environment(\.colorScheme, scheme)
            ).render { size, draw in
                var bounds = CGRect(origin: .zero, size: size)
                guard let context = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { return }
                context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
            }
        }
        return try XCTUnwrap(PDFDocument(data: data as Data))
    }

    private func renderText<V: View>(_ view: V, scheme: ColorScheme = .light) throws -> String {
        let pdf = try renderPDF(view, scheme: scheme)
        return (pdf.string ?? "").replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private func renderPNG<V: View>(_ view: V, scheme: ColorScheme = .light) throws -> Data {
        var image: CGImage?
        let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view
                .environment(\.meetNativeControls, false)
                .environment(\.meetPreviewState, .normal)
                .environment(\.colorScheme, scheme))
            renderer.scale = 2
            image = renderer.cgImage
        }
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(image))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func measuredFrames<V: View>(_ view: V, width: CGFloat, scheme: ColorScheme = .light) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let measured = view
            .frame(width: width)
            .environment(\.meetNativeControls, false)
            .environment(\.meetPreviewState, .normal)
            .environment(\.colorScheme, scheme)
            .environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        _ = try XCTUnwrap(ImageRenderer(content: measured).cgImage)
        return frames
    }

    private func enableAccessibilityBridge() {
        guard !didConfigureAccessibilityBridge else { return }
        didConfigureAccessibilityBridge = true
        let app = NSApplication.shared
        let previous = app.value(forKey: "accessibilityEnhancedUserInterface")
        // Enable SwiftUI's AppKit accessibility bridge in headless XCTest runs so
        // NSHostingView materializes real SwiftUI.AccessibilityNode elements.
        app.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        addTeardownBlock {
            MainActor.assumeIsolated {
                if let previous {
                    NSApplication.shared.setValue(previous, forKey: "accessibilityEnhancedUserInterface")
                }
            }
        }
    }

    private func mountLive<V: View>(
        _ view: V,
        size: CGSize = CGSize(width: 900, height: 700),
        scheme: ColorScheme = .light,
        nativeControls: Bool = false
    ) async throws -> MountedView {
        enableAccessibilityBridge()
        let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        let root = AnyView(
            view
                .frame(width: size.width, height: size.height)
                .environment(\.meetNativeControls, nativeControls)
                .environment(\.meetPreviewState, .normal)
                .environment(\.colorScheme, scheme)
        )
        let host = NSHostingView(rootView: root)
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -7600, y: -7600, width: size.width, height: size.height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        window.orderFront(nil)
        await settle(host)
        return MountedView(window: window, host: host)
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            MeetUITestHelpers.drain(0.01)
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func axObject(_ node: NSObject, _ selector: Selector) -> Any? {
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }

    private func axString(_ node: NSObject, _ selector: Selector) -> String? {
        axObject(node, selector) as? String
    }

    private func axChildren(_ node: NSObject) -> [Any] {
        var children: [Any] = []
        if let direct = axObject(node, #selector(NSAccessibilityProtocol.accessibilityChildren)) as? [Any] {
            children.append(contentsOf: direct)
        }
        if let nav = axObject(node, #selector(NSAccessibilityProtocol.accessibilityChildrenInNavigationOrder)) as? [Any] {
            children.append(contentsOf: nav)
        }
        return children
    }

    private func axPerformPress(_ node: NSObject) -> Bool {
        if let protocolNode = node as? any NSAccessibilityProtocol {
            return protocolNode.accessibilityPerformPress()
        }
        let selector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard node.responds(to: selector), let imp = node.method(for: selector) else { return false }
        typealias PressIMP = @convention(c) (NSObject, Selector) -> ObjCBool
        return unsafeBitCast(imp, to: PressIMP.self)(node, selector).boolValue
    }

    /// Collects all VoiceOver strings (label, title, help, value, placeholder) from a mounted host view.
    /// SwiftUI's AccessibilityNode implements AppKit's Objective-C NSAccessibility selectors without
    /// conforming to Swift's NSAccessibilityProtocol, so query selectors on NSObject directly.
    private func collectAccessibilityStrings(from root: Any) -> [String] {
        var collected: [String] = []
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: Any) {
            guard let obj = node as? NSObject else { return }
            let id = ObjectIdentifier(obj)
            guard visited.insert(id).inserted else { return }

            for selector in [
                #selector(NSAccessibilityProtocol.accessibilityLabel),
                #selector(NSAccessibilityProtocol.accessibilityTitle),
                #selector(NSAccessibilityProtocol.accessibilityHelp),
                #selector(NSAccessibilityProtocol.accessibilityValue),
                #selector(NSAccessibilityProtocol.accessibilityValueDescription),
                #selector(NSAccessibilityProtocol.accessibilityPlaceholderValue)
            ] {
                if let text = axString(obj, selector), !text.isEmpty {
                    collected.append(text)
                }
            }
            if let field = obj as? NSTextField {
                if let placeholder = field.placeholderString, !placeholder.isEmpty {
                    collected.append(placeholder)
                }
                if let attributed = field.placeholderAttributedString?.string, !attributed.isEmpty {
                    collected.append(attributed)
                }
            }
            for child in axChildren(obj) { walk(child) }
            if let nsView = obj as? NSView {
                for sub in nsView.subviews { walk(sub) }
            }
        }

        walk(root)
        return collected
    }

    private func findView<T: NSView>(in root: NSView, as type: T.Type) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findView(in: subview, as: type) { return match }
        }
        return nil
    }

    /// Mounts a view in an offscreen window so AppKit/SwiftUI builds its accessibility tree, then collects VoiceOver strings.
    private func collectAccessibilityStrings<V: View>(
        _ view: V,
        size: CGSize = CGSize(width: 900, height: 700),
        scheme: ColorScheme = .light
    ) async throws -> [String] {
        let mounted = try await mountLive(view, size: size, scheme: scheme)
        defer { mounted.tearDown() }
        return collectAccessibilityStrings(from: mounted.host)
    }

    private func accessibilityViolations(
        in strings: [String],
        screen: String,
        expected expectedTokens: [String],
        plaudPolicy: AccessibilityPlaudPolicy = .forbidden
    ) -> [String] {
        var failures: [String] = []
        if strings.isEmpty {
            failures.append("\(screen): accessibility tree is empty")
            return failures
        }
        for token in expectedTokens {
            if !strings.contains(where: { $0.localizedCaseInsensitiveContains(token) }) {
                failures.append("\(screen): missing expected accessibility element containing \"\(token)\" in \(strings)")
            }
        }
        let plaudStrings = strings.filter { $0.localizedCaseInsensitiveContains("plaud") }
        switch plaudPolicy {
        case .forbidden:
            if !plaudStrings.isEmpty {
                failures.append("\(screen): unexpected Plaud accessibility string(s): \(plaudStrings)")
            }
        case .allowedExactMatches(let allowed, let minimumMatches):
            if plaudStrings.count < minimumMatches {
                failures.append("\(screen): expected at least \(minimumMatches) Plaud accessibility string(s), found \(plaudStrings) in \(strings)")
            }
            let unexpected = plaudStrings.filter { !allowed.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if !unexpected.isEmpty {
                failures.append("\(screen): unexpected Plaud accessibility string(s) outside allowed set \(allowed): \(unexpected)")
            }
        }
        return failures
    }

    private func assertAccessibility(
        _ strings: [String],
        screen: String,
        expected: [String],
        plaudPolicy: AccessibilityPlaudPolicy = .forbidden,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for failure in accessibilityViolations(in: strings, screen: screen, expected: expected, plaudPolicy: plaudPolicy) {
            XCTFail(failure, file: file, line: line)
        }
    }

    private func findAccessible(
        in root: Any,
        matching predicate: (NSObject) -> Bool
    ) -> NSObject? {
        var visited = Set<ObjectIdentifier>()

        func walk(_ node: Any) -> NSObject? {
            guard let obj = node as? NSObject else { return nil }
            let id = ObjectIdentifier(obj)
            guard visited.insert(id).inserted else { return nil }

            if predicate(obj) { return obj }
            for child in axChildren(obj) {
                if let found = walk(child) { return found }
            }
            if let nsView = obj as? NSView {
                for sub in nsView.subviews {
                    if let found = walk(sub) { return found }
                }
            }
            return nil
        }

        return walk(root)
    }

    private func countCaseInsensitive(_ needle: String, in haystack: String) -> Int {
        let lowHaystack = haystack.lowercased()
        let lowNeedle = needle.lowercased()
        guard !lowNeedle.isEmpty else { return 0 }
        return lowHaystack.components(separatedBy: lowNeedle).count - 1
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }

    private func makeRecordingController(db: MeetDatabase) async throws -> (MeetingRecording, MeetingStore, Task<Void, Never>, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store = try await MeetingStore.open(in: LocalCallsDirectory(root: root))
        let settings = RecordingSettings(root: root, preferences: .init(defaults: suite()),
                                         models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        let devices = RecordingDevices(microphones: [.init(id: 7, uid: "mic", name: "Fixture Mic")], outputs: [],
                                       microphoneAccess: .allowed, macAccess: 0)
        let controller = MeetingRecording(database: db, settings: settings, request: { devices }) { _, store, id in
            let recorder = try await store.createRecording(id: id)
            return NoOpCapture(writer: recorder)
        }
        let queue = ProcessingQueue(store: store, transcribe: { _, _ in ([], 0) }, diarize: { _, _, _ in [] })
        let work = Task { await controller.run(store: store, queue: queue) }
        await waitUntil { controller.canRequestRecording }
        return (controller, store, work, root)
    }

    // MARK: VoiceOver assertion self-check (AC1)

    func testAccessibilityAssertionFailsOnEmptyTreeMissingExpectedElementsAndPlaudLabel() async throws {
        // 1. Empty accessibility tree must always fail.
        let emptyViolations = accessibilityViolations(in: [], screen: "EmptyScreen", expected: ["Meetings"])
        XCTAssertFalse(emptyViolations.isEmpty, "Empty accessibility tree must report a violation")
        XCTAssertTrue(emptyViolations.first?.contains("empty") == true, "\(emptyViolations)")

        // 2. Non-empty tree missing expected screen elements must fail.
        let missingViolations = accessibilityViolations(in: ["Unrelated"], screen: "General", expected: ["General", "Calendar"])
        XCTAssertEqual(missingViolations.count, 2, "\(missingViolations)")

        // 3. Mounted EmptyView has no expected elements and fails.
        let emptyViewAX = try await collectAccessibilityStrings(EmptyView(), size: CGSize(width: 200, height: 100))
        let emptyViewViolations = accessibilityViolations(in: emptyViewAX, screen: "EmptyView", expected: ["Meetings"])
        XCTAssertFalse(emptyViewViolations.isEmpty, "Mounted EmptyView must fail expected-element validation")

        // 4. Mounted SwiftUI view with a VoiceOver-only Plaud accessibility label must be detected and fail.
        let leakyLabelView = VStack {
            Text("Meetings")
            Button("Refresh") {}
                .accessibilityLabel("Sync Plaud recordings")
        }
        let leakyLabelAX = try await collectAccessibilityStrings(leakyLabelView, size: CGSize(width: 300, height: 150))
        let leakyLabelViolations = accessibilityViolations(in: leakyLabelAX, screen: "LeakyLabelScreen", expected: ["Meetings"])
        XCTAssertFalse(leakyLabelViolations.isEmpty, "A screen with a Plaud VoiceOver label must fail; got AX: \(leakyLabelAX)")
        XCTAssertTrue(leakyLabelViolations.contains { $0.localizedCaseInsensitiveContains("plaud") }, "\(leakyLabelViolations)")

        // 5. Mounted SwiftUI view with a Plaud tooltip (.help) must also be detected and fail.
        let leakyHelpView = VStack {
            Text("Storage")
            Button("Show") {}
                .help("Reveal Plaud archive")
        }
        let leakyHelpAX = try await collectAccessibilityStrings(leakyHelpView, size: CGSize(width: 300, height: 150))
        let leakyHelpViolations = accessibilityViolations(in: leakyHelpAX, screen: "LeakyHelpScreen", expected: ["Storage"])
        XCTAssertFalse(leakyHelpViolations.isEmpty, "A screen with a Plaud help label must fail; got AX: \(leakyHelpAX)")
        XCTAssertTrue(leakyHelpViolations.contains { $0.localizedCaseInsensitiveContains("plaud") }, "\(leakyHelpViolations)")

        // 6. Native MeetSearchField with a Plaud placeholder/accessibility label must be detected and fail.
        let leakySearchMounted = try await mountLive(
            MeetSearchInput(query: .constant(""), clear: {}, placeholder: "Search Plaud meetings"),
            size: CGSize(width: 500, height: 80),
            nativeControls: true
        )
        defer { leakySearchMounted.tearDown() }
        XCTAssertNotNil(
            findView(in: leakySearchMounted.host, as: MeetSearchField.FocusField.self),
            "Native controls must mount MeetSearchField.FocusField"
        )
        let leakySearchAX = collectAccessibilityStrings(from: leakySearchMounted.host)
        let leakySearchViolations = accessibilityViolations(in: leakySearchAX, screen: "LeakyNativeSearchField", expected: ["Search"])
        XCTAssertFalse(leakySearchViolations.isEmpty, "Native MeetSearchField with a Plaud label must fail; got AX: \(leakySearchAX)")
        XCTAssertTrue(leakySearchViolations.contains { $0.localizedCaseInsensitiveContains("plaud") }, "\(leakySearchViolations)")
    }

    // MARK: AC1, AC2, AC8 — No "Plaud" on any screen or VoiceOver label except the Integrations toggle

    func testNoPlaudInVisibleTextOrVoiceOverAcrossAllScreensWhenDisabledInLightAndDark() async throws {
        let db = try MeetDatabase(url: nil)
        let emptyEvent = meetingEvent("Quarterly Roadmap", now.addingTimeInterval(-10_800))
        let linkedEvent = meetingEvent("Design Review", now.addingTimeInterval(-7_200))
        let calSource = MeetingTestSource([emptyEvent, linkedEvent])
        let calDefaults = suite()
        let calendars = CalendarModel(source: calSource, preferences: CalendarPreferences(defaults: calDefaults), clock: FakeCalendarClock(now))

        let model = try makeModel(db: db, plaudEnabled: false)
        model.configureMeetings(calendars)
        await model.reconcileMeetings()

        let general = GeneralSettingsModel.preview()
        let people = PeoplePreview.model(timeZone: .gmt, now: now)
        let promises = PromisesPreview.model(now: now)
        let companies = CompaniesPreview.model(people: people)
        let spaces = SpacesPreview.model(people: people)
        let profile = OwnerProfileModel()
        let syncSources = MeetSyncSources(model: model, calendars: calendars)
        let recSettings = RecordingSettings(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                            preferences: .init(defaults: suite()),
                                            models: SpeechModels(inspect: { [] }, prepare: { _ in }))

        // 1. Empty Meetings screen + Toolbar (light & dark)
        let emptySource = ImportSource([[]])
        await emptySource.setAuth(.notSignedIn)
        let emptyModel = try makeModel(plaudEnabled: false, source: emptySource)
        await waitUntil { emptyModel.feedLoaded }
        for scheme in [ColorScheme.light, .dark] {
            let emptyMeetings = VStack(spacing: .zero) {
                MeetMeetingsToolbar(model: emptyModel)
                HomeScreen(model: emptyModel, calendars: calendars)
            }.frame(width: 900, height: 600)
            let text = try renderText(emptyMeetings, scheme: scheme)
            XCTAssertTrue(text.contains("No meetings yet"), "Missing title in \(scheme): \(text)")
            XCTAssertTrue(text.contains("Start a recording — meetings will appear here."), "Missing disabled empty copy in \(scheme): \(text)")
            XCTAssertEqual(countCaseInsensitive("plaud", in: text), 0, "Empty Meetings leaked Plaud in \(scheme): \(text)")
            let ax = try await collectAccessibilityStrings(emptyMeetings, size: CGSize(width: 900, height: 600), scheme: scheme)
            assertAccessibility(
                ax,
                screen: "Empty Meetings (\(scheme))",
                expected: ["Meetings", "No meetings yet", "Start a recording — meetings will appear here."]
            )
            XCTAssertGreaterThan(try renderPNG(emptyMeetings, scheme: scheme).count, 100)
        }

        // 2. Populated Meetings, Meeting page (ready, processing, unavailable, empty meeting, dual recordings)
        let importedReady = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "imp-ready", name: "Design Sync", start: linkedEvent.start.addingTimeInterval(60), duration: 2880),
            transcript: "**Alice** · 00:00\nLet us review the navigation updates.\n"
        ))
        try await db.link(noteID: importedReady.id, to: linkedEvent, kind: .auto)
        let importedProcessing = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "imp-proc", name: "Customer Call", start: now.addingTimeInterval(-3_600), duration: 1500),
            transcript: nil,
            empty: .pending
        ))
        let importedUnavailable = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "imp-none", name: "Silent Session", start: now.addingTimeInterval(-1_800), duration: 900),
            transcript: nil,
            empty: .notTranscribed
        ))
        let localID = UUID()
        try await db.beginRecording(localID, for: MeetMeeting(event: linkedEvent), at: linkedEvent.start)
        try await db.attachRecording(localID)
        try await db.updateRecording(localID, status: .ready, seconds: 2160, text: "**Owner** · 00:00\nLocal recording transcript.\n")

        await model.reconcileMeetings()
        await waitUntil { model.feedItems.count >= 4 }
        let noteStorage = suite()

        for scheme in [ColorScheme.light, .dark] {
            // Populated Meetings + Sidebar
            let homeView = HStack(spacing: .zero) {
                MeetAppSidebar(settings: .constant(false), section: .constant(.general), showsRecording: true, spaces: spaces, syncIssue: syncSources.issue)
                VStack(spacing: .zero) {
                    MeetMeetingsToolbar(model: model)
                    HomeScreen(model: model, calendars: calendars)
                }
            }.frame(width: 1100, height: 700)
            let homeText = try renderText(homeView, scheme: scheme)
            XCTAssertEqual(countCaseInsensitive("plaud", in: homeText), 0, "Populated Meetings leaked Plaud in \(scheme): \(homeText)")
            let homeAX = try await collectAccessibilityStrings(homeView, size: CGSize(width: 1100, height: 700), scheme: scheme)
            assertAccessibility(
                homeAX,
                screen: "Populated Meetings (\(scheme))",
                expected: ["Meetings", "Settings", "Customer Call"]
            )

            // Inbox
            spaces.showInbox()
            let inboxView = SpacesSection(spaces: spaces, openMeeting: { _ in }, openPerson: { _ in }, openPromise: { _ in })
                .frame(width: 900, height: 600)
            let inboxText = try renderText(inboxView, scheme: scheme)
            XCTAssertEqual(countCaseInsensitive("plaud", in: inboxText), 0, "Inbox leaked Plaud in \(scheme): \(inboxText)")
            let inboxAX = try await collectAccessibilityStrings(inboxView, size: CGSize(width: 900, height: 600), scheme: scheme)
            assertAccessibility(inboxAX, screen: "Inbox (\(scheme))", expected: ["Inbox"])

            // Meeting pages: ready imported, processing imported, unavailable imported, empty calendar meeting, dual recording (local + imported)
            let emptyMeetingID = MeetMeeting(event: emptyEvent).id
            let noteCases: [(UUID, [String])] = [
                (importedReady.id, ["Properties", "Design Review", "48 min"]),
                (importedProcessing.id, ["Properties", "Customer Call", "No transcript"]),
                (importedUnavailable.id, ["Properties", "Silent Session", "No transcript"]),
                (emptyMeetingID, ["Properties", "Quarterly Roadmap", "No recording for this meeting"]),
                (RecordingNote.id(localID), ["Properties", "Design Review", "This Mac · 36 min"])
            ]
            for (targetID, expectedAX) in noteCases {
                model.selectedID = targetID
                model.selectedTab = .transcript
                await waitUntil { !model.transcriptLoading }
                let item = try XCTUnwrap(model.selectedNote)
                let noteVisual = HStack(alignment: .top, spacing: MeetSpace.s200) {
                    NoteScreen(model: model, note: item).frame(width: 600)
                    NotePageScreen(model: model, note: item).sidebar
                }.frame(width: 1020, height: 600)
                let noteText = try renderText(noteVisual, scheme: scheme)
                XCTAssertEqual(countCaseInsensitive("plaud", in: noteText), 0, "Meeting page \(targetID) leaked Plaud in \(scheme): \(noteText)")
                let notePage = NotePageScreen(model: model, note: item)
                    .defaultAppStorage(noteStorage)
                    .frame(width: 1150, height: 650)
                let ax = try await collectAccessibilityStrings(notePage, size: CGSize(width: 1150, height: 650), scheme: scheme)
                assertAccessibility(ax, screen: "Meeting page \(targetID) (\(scheme))", expected: expectedAX)
            }

            // Search overlay (empty query, matching query & no results) with real native MeetSearchField
            model.selectedID = nil
            model.openSearch()
            for (query, expectedSearchAX) in [
                ("", ["Search meetings and transcripts"]),
                ("navigation", ["Search meetings and transcripts", "Design Review"]),
                ("zzznomatch", ["Search meetings and transcripts", "No meetings match"])
            ] {
                model.searchQuery = query
                await waitUntil { !model.searchPending }
                let searchView = SearchScreen(model: model).frame(width: 700, height: 500)
                let searchText = try renderText(searchView, scheme: scheme)
                XCTAssertEqual(countCaseInsensitive("plaud", in: searchText), 0, "Search (\(query)) leaked Plaud in \(scheme): \(searchText)")
                let searchMounted = try await mountLive(searchView, size: CGSize(width: 700, height: 500), scheme: scheme, nativeControls: true)
                defer { searchMounted.tearDown() }
                XCTAssertNotNil(
                    findView(in: searchMounted.host, as: MeetSearchField.FocusField.self),
                    "Search (\(query), \(scheme)) must mount the native MeetSearchField"
                )
                let searchAX = collectAccessibilityStrings(from: searchMounted.host)
                assertAccessibility(searchAX, screen: "Search (\(query), \(scheme))", expected: expectedSearchAX)
            }
            model.closeSearch()

            // Direct MeetSearchField default placeholder check with native controls enabled
            do {
                let defaultFieldMounted = try await mountLive(
                    MeetSearchField(query: .constant(""), move: { _ in }, open: {}, close: {}),
                    size: CGSize(width: 500, height: 60),
                    scheme: scheme,
                    nativeControls: true
                )
                defer { defaultFieldMounted.tearDown() }
                XCTAssertNotNil(
                    findView(in: defaultFieldMounted.host, as: MeetSearchField.FocusField.self),
                    "MeetSearchField (\(scheme)) must mount FocusField"
                )
                let fieldAX = collectAccessibilityStrings(from: defaultFieldMounted.host)
                assertAccessibility(fieldAX, screen: "MeetSearchField default (\(scheme))", expected: ["Search meetings and transcripts"])
            }

            // Settings sidebar + EVERY Settings section except Integrations
            let settingsSidebar = MeetAppSidebar(settings: .constant(true), section: .constant(.general), showsRecording: true)
                .frame(width: 240, height: 700)
            let sidebarText = try renderText(settingsSidebar, scheme: scheme)
            XCTAssertEqual(countCaseInsensitive("plaud", in: sidebarText), 0, "Settings sidebar leaked Plaud in \(scheme): \(sidebarText)")
            let sidebarAX = try await collectAccessibilityStrings(settingsSidebar, size: CGSize(width: 240, height: 700), scheme: scheme)
            assertAccessibility(sidebarAX, screen: "Settings sidebar (\(scheme))", expected: ["General", "Integrations", "Calendars"])

            let nonIntegrationViews: [(MeetSettingsSection, AnyView, [String])] = [
                (.profile, AnyView(ProfileScreen(profile: profile)), ["Profile"]),
                (.general, AnyView(GeneralScreen(model: general, sync: syncSources)), ["General", "Calendar"]),
                (.calendars, AnyView(CalendarsScreen(model: calendars, spaces: spaces)), ["Calendars"]),
                (.recording, AnyView(RecordingPane(model: recSettings)), ["Recording"]),
                (.spaces, AnyView(SpacesSettingsScreen(spaces: spaces)), ["Spaces"]),
                (.labels, AnyView(LabelsSettingsScreen(companies: companies)), ["Labels"]),
                (.promiseStatuses, AnyView(PromiseStatusesSettingsScreen(promises: promises)), ["Promise statuses"]),
                (.summary, AnyView(SummarySettingsScreen(model: general)), ["Summary"]),
                (.storage, AnyView(StorageScreen(model: model)), ["Storage"])
            ]
            for (section, view, expectedAX) in nonIntegrationViews {
                let framed = view.frame(width: 700, height: 700)
                let text = try renderText(framed, scheme: scheme)
                XCTAssertEqual(countCaseInsensitive("plaud", in: text), 0, "Settings › \(section.rawValue) leaked Plaud in \(scheme): \(text)")
                let ax = try await collectAccessibilityStrings(framed, size: CGSize(width: 700, height: 700), scheme: scheme)
                assertAccessibility(ax, screen: "Settings › \(section.rawValue) (\(scheme))", expected: expectedAX)
            }

            // AC2: Settings › Integrations has "Plaud" ONLY at the toggle row
            let integrations = PlaudScreen(model: model).frame(width: 700, height: 500)
            let integrationsText = try renderText(integrations, scheme: scheme)
            XCTAssertTrue(integrationsText.contains("Integrations"), integrationsText)
            XCTAssertTrue(integrationsText.contains("Granola") && integrationsText.contains("Soon"), integrationsText)
            XCTAssertEqual(countCaseInsensitive("plaud", in: integrationsText), 1,
                           "Integrations with Plaud off must mention Plaud only once (at the toggle) in \(scheme): \(integrationsText)")
            let integrationsAX = try await collectAccessibilityStrings(integrations, size: CGSize(width: 700, height: 500), scheme: scheme)
            assertAccessibility(
                integrationsAX,
                screen: "Settings › Integrations (\(scheme))",
                expected: ["Integrations", "Granola", "Plaud"],
                plaudPolicy: .allowedExactMatches(["Plaud"], minimumMatches: 1)
            )
        }
    }

    // MARK: AC3 — Meetings toolbar hides refresh button cleanly and keeps remaining controls aligned

    func testMeetingsToolbarHidesSyncButtonWhenPlaudDisabledAndKeepsAlignmentInBothThemes() async throws {
        let db = try MeetDatabase(url: nil)
        let (controller, store, work, root) = try await makeRecordingController(db: db)
        defer {
            work.cancel()
            Task { try? await store.close() }
            try? FileManager.default.removeItem(at: root)
        }

        let modelWithRec = try makeModel(db: db, plaudEnabled: false, recordings: controller)
        let modelNoRec = try makeModel(db: db, plaudEnabled: false, recordings: nil)

        for scheme in [ColorScheme.light, .dark] {
            // With RecordButton, Plaud off: no sync button, New recording flush to trailing gutter, centered.
            let framesWithRec = try measuredFrames(MeetMeetingsToolbar(model: modelWithRec), width: 640, scheme: scheme)
            let toolbar = try XCTUnwrap(framesWithRec["meetings-toolbar"])
            let title = try XCTUnwrap(framesWithRec["meetings-title"])
            let record = try XCTUnwrap(framesWithRec["meeting-record"])
            XCTAssertNil(framesWithRec["meetings-sync"], "Refresh button must be hidden when Plaud is off (\(scheme))")
            XCTAssertEqual(title.minX - toolbar.minX, MeetSpace.s200, accuracy: 0.5)
            XCTAssertEqual(toolbar.maxX - record.maxX, MeetSpace.s150, accuracy: 0.5)
            XCTAssertEqual(record.midY, toolbar.midY, accuracy: 0.5)
            XCTAssertTrue(toolbar.contains(record))

            // Without RecordButton, Plaud off: no sync button, title aligned cleanly.
            let framesNoRec = try measuredFrames(MeetMeetingsToolbar(model: modelNoRec), width: 640, scheme: scheme)
            let toolbar2 = try XCTUnwrap(framesNoRec["meetings-toolbar"])
            let title2 = try XCTUnwrap(framesNoRec["meetings-title"])
            XCTAssertNil(framesNoRec["meetings-sync"])
            XCTAssertNil(framesNoRec["meeting-record"])
            XCTAssertEqual(title2.minX - toolbar2.minX, MeetSpace.s200, accuracy: 0.5)
            XCTAssertEqual(title2.midY, toolbar2.midY, accuracy: 0.5)
        }

        // AC6: When Plaud is enabled, refresh button reappears with exact original trailing gutter.
        modelWithRec.plaudEnabled = true
        for scheme in [ColorScheme.light, .dark] {
            let framesOn = try measuredFrames(MeetMeetingsToolbar(model: modelWithRec), width: 640, scheme: scheme)
            let toolbar = try XCTUnwrap(framesOn["meetings-toolbar"])
            let sync = try XCTUnwrap(framesOn["meetings-sync"], "Refresh button must appear when Plaud is on (\(scheme))")
            let record = try XCTUnwrap(framesOn["meeting-record"])
            XCTAssertEqual(toolbar.maxX - sync.maxX, MeetSpace.s150, accuracy: 0.5)
            XCTAssertEqual(sync.midY, toolbar.midY, accuracy: 0.5)
            XCTAssertLessThan(record.maxX, sync.minX)
        }
    }

    // MARK: AC4 — Imported recording without transcript (processing & unavailable) shows plain "No transcript" without spinner

    func testImportedRecordingWithoutTranscriptShowsPlainNoTranscriptWithoutSpinnerWhenPlaudOff() async throws {
        let db = try MeetDatabase(url: nil)
        let processing = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "proc-1", name: "Pending Call", start: now.addingTimeInterval(-3600), duration: 1200),
            transcript: nil,
            empty: .pending
        ))
        let unavailable = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "unavail-1", name: "Blank Call", start: now.addingTimeInterval(-7200), duration: 1200),
            transcript: nil,
            empty: .notTranscribed
        ))
        let localSilent = UUID()
        try await db.beginRecording(localSilent, for: nil, at: now.addingTimeInterval(-10_800))
        try await db.attachRecording(localSilent)
        try await db.updateRecording(localSilent, status: .none, seconds: 300, text: "")

        // Verify the MeetEmptyState configuration itself has no spinner and empty detail.
        XCTAssertEqual(MeetEmptyState.noTranscriptWithoutPlaud.title, "No transcript")
        XCTAssertEqual(MeetEmptyState.noTranscriptWithoutPlaud.detail, "")
        XCTAssertFalse(MeetEmptyState.noTranscriptWithoutPlaud.spinning)
        XCTAssertEqual(MeetEmptyState.noTranscriptWithoutPlaud.icon, .objectWaveform)

        let model = try makeModel(db: db, plaudEnabled: false)
        await waitUntil { model.feedItems.count == 3 }

        for scheme in [ColorScheme.light, .dark] {
            var stateHeights: [CGFloat] = []
            for noteID in [processing.id, unavailable.id] {
                model.plaudEnabled = false
                model.selectedID = noteID
                model.selectedTab = .transcript
                await waitUntil { !model.transcriptLoading }
                let item = try XCTUnwrap(model.selectedNote)
                let view = NoteScreen(model: model, note: item).frame(width: 700, height: 500)
                let text = try renderText(view, scheme: scheme)
                XCTAssertTrue(text.contains("No transcript"), "Expected plain No transcript for \(noteID) in \(scheme): \(text)")
                XCTAssertFalse(text.contains("Transcript is processing"), "Must not show processing when Plaud is off: \(text)")
                XCTAssertEqual(countCaseInsensitive("plaud", in: text), 0, "Must not mention Plaud: \(text)")
                XCTAssertFalse(text.contains("transcribe it"), "Must not show Plaud detail: \(text)")
                let stateFrame = try XCTUnwrap(try measuredFrames(view, width: 700, scheme: scheme)["transcript-state"])
                stateHeights.append(stateFrame.height)
            }
            // Both processing and unavailable imported notes render the same compact single-line empty state.
            XCTAssertEqual(stateHeights[0], stateHeights[1], accuracy: 0.5)

            // Enabling Plaud on the processing note restores the taller processing state with detail text.
            model.plaudEnabled = true
            model.selectedID = processing.id
            await waitUntil { !model.transcriptLoading }
            let procItem = try XCTUnwrap(model.selectedNote)
            let procOnFrame = try XCTUnwrap(
                try measuredFrames(NoteScreen(model: model, note: procItem).frame(width: 700, height: 500), width: 700, scheme: scheme)["transcript-state"]
            )
            XCTAssertLessThan(stateHeights[0], procOnFrame.height, "Plain No transcript state must omit detail text")
            model.plaudEnabled = false

            // Local recording with no speech keeps "No speech" when Plaud is off.
            model.selectedID = RecordingNote.id(localSilent)
            model.selectedTab = .transcript
            await waitUntil { !model.transcriptLoading }
            let localItem = try XCTUnwrap(model.selectedNote)
            let localText = try renderText(NoteScreen(model: model, note: localItem).frame(width: 700, height: 500), scheme: scheme)
            XCTAssertTrue(localText.contains("No speech"), "Local silent recording must still say No speech: \(localText)")
            XCTAssertTrue(localText.contains("Nobody spoke in this recording."), localText)
        }
    }

    // MARK: AC5 — Sidebar Recording property shows only length for imported recordings and keeps dual switching

    func testSidebarRecordingShowsLengthOnlyWhenPlaudOffAndKeepsDualSwitching() async throws {
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("Weekly Sync", now.addingTimeInterval(-7200))
        let calendars = CalendarModel(source: MeetingTestSource([event]),
                                      preferences: CalendarPreferences(defaults: suite()),
                                      clock: FakeCalendarClock(now))
        let importedSingle = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "imp-single", name: "Solo Imported", start: now.addingTimeInterval(-3600), duration: 2880),
            transcript: "Imported single transcript."
        ))
        let importedDual = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "imp-dual", name: "Weekly Sync", start: event.start.addingTimeInterval(30), duration: 2880),
            transcript: "Secondary recording transcript."
        ))
        try await db.link(noteID: importedDual.id, to: event, kind: .auto)
        let localID = UUID()
        try await db.beginRecording(localID, for: MeetMeeting(event: event), at: event.start)
        try await db.attachRecording(localID)
        try await db.updateRecording(localID, status: .ready, seconds: 2160, text: "Own recording transcript.")

        let model = try makeModel(db: db, plaudEnabled: false)
        model.configureMeetings(calendars)
        await model.reconcileMeetings()
        await waitUntil { model.feedItems.count >= 2 }
        let noteStorage = suite()

        // Fallback label when length is nil never shows "Plaud" when disabled.
        XCTAssertEqual(MeetSidebarRecording(id: UUID(), recordedHere: false, length: nil, isCurrent: true, showPlaudName: false).label, "Recording")
        XCTAssertEqual(MeetSidebarRecording(id: UUID(), recordedHere: false, length: "48 min", isCurrent: true, showPlaudName: false).label, "48 min")
        XCTAssertEqual(MeetSidebarRecording(id: UUID(), recordedHere: false, length: "48 min", isCurrent: true, showPlaudName: true).label, "Plaud · 48 min")

        // Single imported recording: shows only length ("48 min").
        model.selectedID = importedSingle.id
        let singleNote = try XCTUnwrap(model.selectedNote)
        for scheme in [ColorScheme.light, .dark] {
            let text = try renderText(NotePageScreen(model: model, note: singleNote).sidebar, scheme: scheme)
            XCTAssertTrue(text.contains("Recording"), text)
            XCTAssertTrue(text.contains("48 min"), text)
            XCTAssertEqual(countCaseInsensitive("plaud", in: text), 0, "Single imported sidebar leaked Plaud in \(scheme): \(text)")
        }

        // Dual recording (own + imported): own first ("This Mac · 36 min"), imported shows length only ("48 min").
        let ownCardID = RecordingNote.id(localID)
        model.selectedID = ownCardID
        let ownNote = try XCTUnwrap(model.selectedNote)
        let siblings = model.meetingRecordings(for: ownNote)
        XCTAssertEqual(siblings.map(\.id), [ownCardID, importedDual.id])
        for scheme in [ColorScheme.light, .dark] {
            let text = try renderText(NotePageScreen(model: model, note: ownNote).sidebar, scheme: scheme)
            let ownRange = try XCTUnwrap(text.range(of: "This Mac · 36 min"), text)
            let impRange = try XCTUnwrap(text.range(of: "48 min"), text)
            XCTAssertLessThan(ownRange.lowerBound, impRange.lowerBound)
            XCTAssertEqual(countCaseInsensitive("plaud", in: text), 0, "Dual sidebar leaked Plaud in \(scheme): \(text)")
        }

        // Switch from own -> imported and back imported -> own via real sidebar button presses on one live screen.
        struct LiveSelectedNotePage: View {
            @Bindable var model: MeetModel
            var body: some View {
                if let note = model.selectedNote {
                    NotePageScreen(model: model, note: note)
                }
            }
        }
        let mounted = try await mountLive(
            LiveSelectedNotePage(model: model).defaultAppStorage(noteStorage),
            size: CGSize(width: 1150, height: 650)
        )
        defer { mounted.tearDown() }

        let switchToImported = try XCTUnwrap(
            findAccessible(in: mounted.host) {
                axString($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Recording"
                    && axString($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "48 min"
            },
            "Expected clickable Recording button for imported recording (48 min) in live sidebar"
        )
        XCTAssertTrue(axPerformPress(switchToImported))
        await settle(mounted.host)
        XCTAssertEqual(model.selectedID, importedDual.id)
        await waitUntil { !model.transcriptLoading }
        await settle(mounted.host)

        let importedAX = collectAccessibilityStrings(from: mounted.host)
        assertAccessibility(
            importedAX,
            screen: "Dual recording switched to imported",
            expected: ["This Mac · 36 min", "48 min", "Secondary recording transcript."]
        )

        let switchToOwn = try XCTUnwrap(
            findAccessible(in: mounted.host) {
                axString($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Recording"
                    && axString($0, #selector(NSAccessibilityProtocol.accessibilityValue)) == "This Mac · 36 min"
            },
            "Expected clickable Recording button for local recording (This Mac · 36 min) in live sidebar"
        )
        XCTAssertTrue(axPerformPress(switchToOwn))
        await settle(mounted.host)
        XCTAssertEqual(model.selectedID, ownCardID)
    }

    // MARK: AC6 & AC7 — Toggling Plaud updates ONE open list, meeting, and settings screen immediately; user content untouched

    func testTogglingPlaudUpdatesOpenScreensImmediatelyWithoutRewritingUserContent() async throws {
        let db = try MeetDatabase(url: nil)
        let emptyEvent = meetingEvent("Plaud Vendor Evaluation", now.addingTimeInterval(-10_800))
        let calendars = CalendarModel(source: MeetingTestSource([emptyEvent]),
                                      preferences: CalendarPreferences(defaults: suite()),
                                      clock: FakeCalendarClock(now))
        let general = GeneralSettingsModel.preview()
        let noteStorage = suite()

        let emptySource = ImportSource([[]])
        await emptySource.setAuth(.notSignedIn)
        let emptyModel = try makeModel(plaudEnabled: false, source: emptySource)
        await waitUntil { emptyModel.feedLoaded }

        // 1. Open empty Meetings screen + toolbar: ONE mounted screen updates OFF -> ON -> OFF without recreating views.
        do {
            let mounted = try await mountLive(
                VStack(spacing: .zero) {
                    MeetMeetingsToolbar(model: emptyModel)
                    HomeScreen(model: emptyModel)
                },
                size: CGSize(width: 800, height: 500)
            )
            defer { mounted.tearDown() }

            let offAX = collectAccessibilityStrings(from: mounted.host)
            assertAccessibility(
                offAX,
                screen: "Live Empty Meetings (OFF)",
                expected: ["Meetings", "No meetings yet", "Start a recording — meetings will appear here."]
            )
            XCTAssertNil(findAccessible(in: mounted.host) { axString($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Sync now" })

            emptyModel.plaudEnabled = true
            await settle(mounted.host)
            let onAX = collectAccessibilityStrings(from: mounted.host)
            XCTAssertTrue(
                onAX.contains { $0.contains("Start a recording or connect Plaud — meetings will appear here.") },
                "Open HomeScreen did not update to Plaud copy on toggle ON: \(onAX)"
            )
            XCTAssertNotNil(
                findAccessible(in: mounted.host) { axString($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Sync now" },
                "Open MeetMeetingsToolbar did not show Sync now button on toggle ON: \(onAX)"
            )

            emptyModel.plaudEnabled = false
            await settle(mounted.host)
            let offAgainAX = collectAccessibilityStrings(from: mounted.host)
            assertAccessibility(
                offAgainAX,
                screen: "Live Empty Meetings (OFF again)",
                expected: ["Meetings", "No meetings yet", "Start a recording — meetings will appear here."]
            )
            XCTAssertNil(findAccessible(in: mounted.host) { axString($0, #selector(NSAccessibilityProtocol.accessibilityLabel)) == "Sync now" })
        }

        // 2. Open Settings › General › Sync: ONE mounted GeneralScreen updates OFF -> ON -> OFF.
        do {
            let sources = MeetSyncSources(model: emptyModel, calendars: calendars)
            let mounted = try await mountLive(
                GeneralScreen(model: general, sync: sources),
                size: CGSize(width: 700, height: 700)
            )
            defer { mounted.tearDown() }

            let offAX = collectAccessibilityStrings(from: mounted.host)
            assertAccessibility(offAX, screen: "Live General › Sync (OFF)", expected: ["General", "Sync", "Calendar"])

            emptyModel.plaudEnabled = true
            await settle(mounted.host)
            let onAX = collectAccessibilityStrings(from: mounted.host)
            XCTAssertTrue(onAX.contains { $0.localizedCaseInsensitiveContains("Calendar") }, "Calendar row disappeared: \(onAX)")
            XCTAssertTrue(onAX.contains { $0.localizedCaseInsensitiveContains("Plaud") }, "Open GeneralScreen did not show Plaud row on toggle ON: \(onAX)")

            emptyModel.plaudEnabled = false
            await settle(mounted.host)
            let offAgainAX = collectAccessibilityStrings(from: mounted.host)
            assertAccessibility(offAgainAX, screen: "Live General › Sync (OFF again)", expected: ["General", "Sync", "Calendar"])
        }

        // 3. Open Meeting screens: ONE mounted NotePageScreen per meeting updates OFF -> ON -> OFF immediately.
        let procNote = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "live-proc", name: "Roadmap Review", start: now.addingTimeInterval(-3600), duration: 2400),
            transcript: nil,
            empty: .pending
        ))
        let unavailNote = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "live-unavail", name: "Short Standup", start: now.addingTimeInterval(-86_400 * 3), duration: 1200),
            transcript: nil,
            empty: .notTranscribed
        ))
        let userContentNote = try XCTUnwrap(db.save(
            recording: PlaudRecording(id: "user-plaud", name: "Plaud integration discussion", start: now.addingTimeInterval(-1800), duration: 1800),
            transcript: "**Alice** · 00:00\nWe discussed Plaud hardware pricing.\n"
        ))
        let meetingSource = ImportSource([[]])
        await meetingSource.setAuth(.notSignedIn)
        let model = try makeModel(db: db, plaudEnabled: false, source: meetingSource)
        model.configureMeetings(calendars)
        await model.reconcileMeetings()
        await waitUntil { model.feedItems.count == 4 }

        // Processing note: ONE mounted NotePageScreen (body + sidebar), OFF -> ON -> OFF
        do {
            model.selectedID = procNote.id
            model.selectedTab = .transcript
            await waitUntil { !model.transcriptLoading }
            let procItem = try XCTUnwrap(model.selectedNote)
            let mounted = try await mountLive(
                NotePageScreen(model: model, note: procItem).defaultAppStorage(noteStorage),
                size: CGSize(width: 1150, height: 650)
            )
            defer { mounted.tearDown() }

            let offAX = collectAccessibilityStrings(from: mounted.host)
            assertAccessibility(offAX, screen: "Live Processing Note (OFF)", expected: ["No transcript", "40 min"])
            XCTAssertFalse(offAX.contains { $0.contains("Transcript is processing") }, "\(offAX)")

            model.plaudEnabled = true
            await settle(mounted.host)
            let onAX = collectAccessibilityStrings(from: mounted.host)
            XCTAssertTrue(onAX.contains { $0.contains("Transcript is processing") }, "Open processing note did not switch to processing: \(onAX)")
            XCTAssertTrue(onAX.contains { $0.contains("Plaud is still transcribing this recording.") }, "\(onAX)")
            XCTAssertTrue(onAX.contains { $0.contains("Plaud · 40 min") }, "Open sidebar did not restore Plaud label: \(onAX)")

            model.plaudEnabled = false
            await settle(mounted.host)
            let offAgainAX = collectAccessibilityStrings(from: mounted.host)
            assertAccessibility(offAgainAX, screen: "Live Processing Note (OFF again)", expected: ["No transcript", "40 min"])
            XCTAssertFalse(offAgainAX.contains { $0.contains("Transcript is processing") }, "\(offAgainAX)")
        }

        // Unavailable note: ONE mounted NotePageScreen, OFF -> ON -> OFF
        do {
            model.plaudEnabled = false
            model.selectedID = unavailNote.id
            model.selectedTab = .transcript
            await waitUntil { !model.transcriptLoading }
            let unavailItem = try XCTUnwrap(model.selectedNote)
            let mounted = try await mountLive(
                NotePageScreen(model: model, note: unavailItem).defaultAppStorage(noteStorage),
                size: CGSize(width: 1150, height: 650)
            )
            defer { mounted.tearDown() }

            let offAX = collectAccessibilityStrings(from: mounted.host)
            assertAccessibility(offAX, screen: "Live Unavailable Note (OFF)", expected: ["No transcript", "20 min"])

            model.plaudEnabled = true
            await settle(mounted.host)
            let onAX = collectAccessibilityStrings(from: mounted.host)
            XCTAssertTrue(
                onAX.contains { $0.contains("Plaud has no transcript for this recording.") },
                "Open unavailable note did not restore Plaud copy on toggle ON: \(onAX)"
            )
            XCTAssertTrue(onAX.contains { $0.contains("Plaud · 20 min") }, "\(onAX)")

            model.plaudEnabled = false
            await settle(mounted.host)
            let offAgainAX = collectAccessibilityStrings(from: mounted.host)
            assertAccessibility(offAgainAX, screen: "Live Unavailable Note (OFF again)", expected: ["No transcript", "20 min"])
        }

        // Empty calendar meeting: ONE mounted NotePageScreen; user title ("Plaud Vendor Evaluation") is untouched.
        do {
            model.plaudEnabled = false
            model.selectedID = MeetMeeting(event: emptyEvent).id
            model.selectedTab = .transcript
            await waitUntil { !model.transcriptLoading }
            let emptyItem = try XCTUnwrap(model.selectedNote)
            let mounted = try await mountLive(
                NotePageScreen(model: model, note: emptyItem).defaultAppStorage(noteStorage),
                size: CGSize(width: 1150, height: 650)
            )
            defer { mounted.tearDown() }

            let offAX = collectAccessibilityStrings(from: mounted.host)
            XCTAssertTrue(offAX.contains { $0.contains("No recording for this meeting") }, "\(offAX)")
            XCTAssertTrue(offAX.contains { $0.contains("Attach recording") }, "\(offAX)")
            XCTAssertFalse(offAX.contains { $0.contains("after the next sync") }, "\(offAX)")
            XCTAssertTrue(offAX.contains { $0.contains("Plaud Vendor Evaluation") }, "User meeting title must not be rewritten: \(offAX)")

            model.plaudEnabled = true
            await settle(mounted.host)
            let onAX = collectAccessibilityStrings(from: mounted.host)
            XCTAssertTrue(
                onAX.contains { $0.contains("A Plaud recording that starts around") && $0.contains("will appear here after the next sync.") },
                "Open empty meeting did not restore Plaud hint on toggle ON: \(onAX)"
            )

            model.plaudEnabled = false
            await settle(mounted.host)
            let offAgainAX = collectAccessibilityStrings(from: mounted.host)
            XCTAssertFalse(offAgainAX.contains { $0.contains("after the next sync") }, "\(offAgainAX)")
            XCTAssertTrue(offAgainAX.contains { $0.contains("Plaud Vendor Evaluation") }, "\(offAgainAX)")
        }

        // Contract: user's recording title and transcript containing "Plaud" are preserved verbatim on the live screen.
        do {
            model.plaudEnabled = false
            model.selectedID = userContentNote.id
            model.selectedTab = .transcript
            await waitUntil { !model.transcriptLoading }
            let userItem = try XCTUnwrap(model.selectedNote)
            let mounted = try await mountLive(
                NotePageScreen(model: model, note: userItem).defaultAppStorage(noteStorage),
                size: CGSize(width: 1150, height: 650)
            )
            defer { mounted.tearDown() }

            let offAX = collectAccessibilityStrings(from: mounted.host)
            XCTAssertTrue(offAX.contains { $0.contains("Plaud integration discussion") }, "\(offAX)")
            XCTAssertTrue(offAX.contains { $0.contains("We discussed Plaud hardware pricing.") }, "\(offAX)")
        }
    }

    func testCalendarAndAgentErrorsAndEmptyStateSpacingWithoutDetail() async throws {
        // Verify MeetNoRecordingState omits detail line completely when Plaud is off (tighter layout height).
        let offShot = try XCTUnwrap(ImageRenderer(content: MeetNoRecordingState(time: "09:00", plaudEnabled: false).frame(width: 500)).cgImage)
        let onShot = try XCTUnwrap(ImageRenderer(content: MeetNoRecordingState(time: "09:00", plaudEnabled: true).frame(width: 500)).cgImage)
        XCTAssertLessThan(offShot.height, onShot.height, "Omitting detail text must not leave a blank phantom line")

        // Verify Calendar and Agent rows and errors in Settings › General › Sync and Sidebar are untouched when Plaud is off.
        let defaults = suite()
        let prefs = DefaultsFeedPreferences(defaults: defaults, now: now.addingTimeInterval(-86_400))
        prefs.plaudEnabled = false
        prefs.plaudFailure = SyncFailure(message: PlaudError.network.localizedDescription, date: now)
        let db = try MeetDatabase(url: nil)
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: prefs, timeZone: .gmt, now: { self.now })
        XCTAssertFalse(model.plaudEnabled)

        let calDefaults = suite()
        let calPrefs = CalendarPreferences(defaults: calDefaults)
        calPrefs.reconcileFailure = SyncFailure(message: "Calendar access timed out", date: now)
        let calendars = CalendarModel(source: MeetingTestSource([]), preferences: calPrefs, clock: FakeCalendarClock(now))
        let agentDir = FileManager.default.temporaryDirectory.appending(path: "ag-off-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: agentDir) }
        let lease = try AgentInstanceLock(directory: agentDir)
        try FileManager.default.createDirectory(at: agentDir.appendingPathComponent("agent.sock"), withIntermediateDirectories: false)
        let agent = AgentConnection(lease: lease)
        defer { agent.stop() }
        XCTAssertNotNil(agent.failure)

        let sources = MeetSyncSources(model: model, calendars: calendars, agent: agent)
        XCTAssertEqual(sources.issue, .agent, "Agent error must still surface in sidebar when Plaud is off")
        let calendarOnlySources = MeetSyncSources(model: model, calendars: calendars, agent: nil)
        XCTAssertEqual(calendarOnlySources.issue, .calendar, "Calendar error must still surface in sidebar when Plaud is off")

        for scheme in [ColorScheme.light, .dark] {
            let generalText = try renderText(
                GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources).frame(width: 700, height: 700),
                scheme: scheme
            )
            XCTAssertTrue(generalText.contains("Calendar"), generalText)
            XCTAssertTrue(generalText.contains("Calendar access timed out"), generalText)
            XCTAssertTrue(generalText.contains("Agent connection"), generalText)
            XCTAssertTrue(generalText.contains("Agents can't reach Since:"), generalText)
            XCTAssertEqual(countCaseInsensitive("plaud", in: generalText), 0, "General › Sync must hide Plaud even with stored failure: \(generalText)")

            let frames = try measuredFrames(GeneralScreen(model: GeneralSettingsModel.preview(), sync: sources), width: 700, scheme: scheme)
            XCTAssertNotNil(frames["sync-Calendar"])
            XCTAssertNotNil(frames["sync-Agent connection"])
            XCTAssertNil(frames["sync-Plaud"])
        }
    }
}

private actor NoOpCapture: MeetingCapture {
    private let writer: MeetingRecorder
    init(writer: MeetingRecorder) { self.writer = writer }
    func pause() {}
    func resume() {}
    func meter() -> RecordingMeter { .init(elapsedUS: 0, paused: false, level: 0, warning: nil) }
    func stop() async throws -> StoredRecording { try await writer.close(endUS: 0) }
}
