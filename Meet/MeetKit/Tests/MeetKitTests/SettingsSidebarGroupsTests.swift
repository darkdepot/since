import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import MeetKit

@MainActor final class SettingsSidebarGroupsTests: XCTestCase {
    // AC1: three groups App, Meetings, Organize in the specified order; no "Settings" heading.
    func testSettingsSidebarShowsThreeGroupsWithoutSettingsHeader() throws {
        XCTAssertEqual(MeetSettingsGroup.allCases.map(\.rawValue), ["App", "Meetings", "Organize"])
        XCTAssertEqual(MeetSettingsGroup.app.sections(showsRecording: true).map(\.rawValue),
                       ["Profile", "General", "Storage"])
        XCTAssertEqual(MeetSettingsGroup.meetings.sections(showsRecording: true).map(\.rawValue),
                       ["Calendars", "Integrations", "Recording", "Summary"])
        XCTAssertEqual(MeetSettingsGroup.organize.sections(showsRecording: true).map(\.rawValue),
                       ["Spaces", "Labels", "Promise statuses"])

        let sidebar = MeetAppSidebar(settings: .constant(true), section: .constant(.general), showsRecording: true)
            .frame(width: MeetLayout.sidebar, height: MeetLayout.minimumHeight)
        let text = try MeetUITestHelpers.renderedText(sidebar)
        XCTAssertFalse(text.contains("Settings"), "Old 'Settings' heading must be removed: \(text)")
        let expected = [
            "Back to app",
            "App", "Profile", "General", "Storage",
            "Meetings", "Calendars", "Integrations", "Recording", "Summary",
            "Organize", "Spaces", "Labels", "Promise statuses",
        ]
        var cursor = text.startIndex
        for label in expected {
            let range = try XCTUnwrap(text.range(of: label, range: cursor..<text.endIndex),
                                      "Expected '\(label)' in order inside: \(text)")
            cursor = range.upperBound
        }
    }

    // AC2: every section appears exactly once; hiding Recording leaves no empty space.
    func testEverySectionBelongsToOneGroupOnceAndHiddenRecordingLeavesNoGap() throws {
        let grouped = MeetSettingsGroup.allCases.flatMap { $0.sections(showsRecording: true) }
        XCTAssertEqual(grouped, MeetSettingsSection.allCases)
        XCTAssertEqual(Set(grouped).count, MeetSettingsSection.allCases.count)
        XCTAssertEqual(MeetSettingsGroup.meetings.sections(showsRecording: false).map(\.rawValue),
                       ["Calendars", "Integrations", "Summary"])

        let withRecording = try measuredFrames(showsRecording: true, height: MeetLayout.minimumHeight, scheme: .light)
        let withoutRecording = try measuredFrames(showsRecording: false, height: MeetLayout.minimumHeight, scheme: .light)
        XCTAssertNil(withRecording["heading"])
        XCTAssertNil(withoutRecording["heading"])
        XCTAssertNil(withoutRecording["Recording"])

        let integrations = try XCTUnwrap(withoutRecording["Integrations"])
        let summaryWithout = try XCTUnwrap(withoutRecording["Summary"])
        XCTAssertEqual(summaryWithout.minY, integrations.maxY + MeetLayout.sidebarItemGap, accuracy: 0.01,
                       "Summary must sit directly below Integrations when Recording is hidden")

        let organizeWith = try XCTUnwrap(withRecording["heading-organize"])
        let organizeWithout = try XCTUnwrap(withoutRecording["heading-organize"])
        let rowStride = MeetSize.controlSm + MeetLayout.sidebarItemGap
        XCTAssertEqual(organizeWith.minY - organizeWithout.minY, rowStride, accuracy: 0.01,
                       "Organize group must shift up by one row with no blank gap")

        let textWithout = try MeetUITestHelpers.renderedText(
            MeetAppSidebar(settings: .constant(true), section: .constant(.general), showsRecording: false)
                .frame(width: MeetLayout.sidebar, height: MeetLayout.minimumHeight)
        )
        XCTAssertFalse(textWithout.contains("Recording"), "Hidden Recording must not render: \(textWithout)")
        for section in MeetSettingsSection.allCases where section != .recording {
            let count = textWithout.components(separatedBy: section.rawValue).count - 1
            XCTAssertEqual(count, 1, "\(section.rawValue) must appear once: \(textWithout)")
        }
    }

    // AC3: group headers match the Spaces header style in light & dark themes; all items visible at minimum window height.
    func testGroupHeadersMatchSpacesStyleAndAllItemsFitInMinimumAndDefaultWindowsInBothThemes() throws {
        MeetTextRendering.configure()
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(scheme) {
                let sectionHeader = try renderBitmap(
                    MeetSectionHeader(title: "Spaces")
                        .frame(width: 200).background(MeetColor.bgSidebar.color)
                        .environment(\.meetSurface, .bgSidebar),
                    scheme: scheme
                )
                let spacesReference = try renderBitmap(
                    HStack {
                        Text("Spaces").meetText(.captionStrong).foregroundStyle(MeetColor.textSecondary.color)
                        Spacer(minLength: 0)
                    }.padding(.horizontal, MeetSpace.s125)
                        .frame(width: 200).background(MeetColor.bgSidebar.color)
                        .environment(\.meetSurface, .bgSidebar),
                    scheme: scheme
                )
                XCTAssertEqual(sectionHeader.tiffRepresentation, spacesReference.tiffRepresentation,
                               "Group header must match Spaces header style in \(scheme)")
            }

            for height in [MeetLayout.minimumHeight, MeetLayout.windowHeight] {
                let frames = try measuredFrames(showsRecording: true, height: height, scheme: scheme)
                let orderedKeys = [
                    "back",
                    "heading-app", "Profile", "General", "Storage",
                    "heading-meetings", "Calendars", "Integrations", "Recording", "Summary",
                    "heading-organize", "Spaces", "Labels", "Promise statuses",
                ]
                var previousMaxY: CGFloat = 0
                for key in orderedKeys {
                    let rect = try XCTUnwrap(frames[key], "Missing \(key) at height \(height) in \(scheme)")
                    XCTAssertGreaterThan(rect.height, 0, "\(key) must have positive height")
                    XCTAssertGreaterThanOrEqual(rect.minY, previousMaxY, "\(key) overlaps previous row at height \(height)")
                    XCTAssertLessThanOrEqual(rect.maxY, height - MeetSize.rowGap,
                                             "\(key) clipped past bottom at height \(height) in \(scheme)")
                    previousMaxY = rect.maxY
                }
            }
        }
    }

    // AC4: selection, hover, focus, and external jumps into settings sections work as before.
    func testSelectionHoverFocusAndExternalJumpsWorkAcrossGroups() async throws {
        // 1. Live selection via accessibility button press in an NSWindow across all three groups.
        let state = SettingsSidebarProbeState()
        let (window, host) = MeetUITestHelpers.makeWindow(
            rootView: SettingsSidebarProbeView(state: state)
                .frame(width: MeetLayout.sidebar, height: MeetLayout.minimumHeight),
            width: MeetLayout.sidebar,
            height: MeetLayout.minimumHeight
        )
        let prevAX = NSApp.value(forKey: "accessibilityEnhancedUserInterface")
        defer {
            NSApp.setValue(prevAX, forKey: "accessibilityEnhancedUserInterface")
            MeetUITestHelpers.tearDownWindow(window)
        }
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        window.displayIfNeeded()
        host.displayIfNeeded()
        await MeetUITestHelpers.settle(host) {
            MeetUITestHelpers.accessibleElement(host) {
                $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == "Back to app"
            } != nil
        }

        // Group headers must not be focusable buttons; every section + Back to app must be.
        for header in ["App", "Meetings", "Organize"] {
            XCTAssertNil(
                MeetUITestHelpers.accessibleElement(host) { $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == header },
                "Group header '\(header)' must not be a button"
            )
        }
        for target: MeetSettingsSection in [.storage, .recording, .summary, .promiseStatuses, .profile] {
            let button = try XCTUnwrap(
                MeetUITestHelpers.accessibleElement(host) { $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == target.rawValue },
                "Missing interactive button for \(target.rawValue)"
            )
            XCTAssertEqual(button.accessibilityPerformPress?(), true, "Failed to press \(target.rawValue)")
            await MeetUITestHelpers.settle(host) { state.section == target }
            XCTAssertEqual(state.section, target, "Pressing \(target.rawValue) must select it")
        }
        let back = try XCTUnwrap(
            MeetUITestHelpers.accessibleElement(host) { $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == "Back to app" }
        )
        XCTAssertEqual(back.accessibilityPerformPress?(), true, "Failed to press Back to app")
        await MeetUITestHelpers.settle(host) { !state.settings }
        XCTAssertFalse(state.settings, "Pressing Back to app must exit settings")

        // 2. Hover, active, and keyboard focus visuals stay distinct in both themes.
        for scheme in [ColorScheme.light, .dark] {
            try withAppearance(scheme) {
                let normal = try renderBitmap(
                    MeetSettingsNavItem(title: "Storage", icon: MeetSettingsSection.storage.icon)
                        .environment(\.meetPreviewState, .normal)
                        .frame(width: 200).padding(4).background(MeetColor.bgSidebar.color),
                    scheme: scheme
                ).tiffRepresentation
                let hover = try renderBitmap(
                    MeetSettingsNavItem(title: "Storage", icon: MeetSettingsSection.storage.icon)
                        .environment(\.meetPreviewState, .hover)
                        .frame(width: 200).padding(4).background(MeetColor.bgSidebar.color),
                    scheme: scheme
                ).tiffRepresentation
                let active = try renderBitmap(
                    MeetSettingsNavItem(title: "Storage", icon: MeetSettingsSection.storage.icon, active: true)
                        .frame(width: 200).padding(4).background(MeetColor.bgSidebar.color),
                    scheme: scheme
                ).tiffRepresentation
                let focus = try renderBitmap(
                    MeetSettingsNavItem(title: "Storage", icon: MeetSettingsSection.storage.icon)
                        .environment(\.meetPreviewState, .focus)
                        .frame(width: 200).padding(4).background(MeetColor.bgSidebar.color),
                    scheme: scheme
                ).tiffRepresentation
                XCTAssertNotEqual(hover, normal, "Hover state must differ from normal in \(scheme)")
                XCTAssertNotEqual(active, normal, "Active state must differ from normal in \(scheme)")
                XCTAssertNotEqual(focus, normal, "Keyboard focus ring must differ from normal in \(scheme)")
            }
        }

        // 3. External jumps into settings sections (initialSettings) open the target page in the content area.
        let model = try await MeetUITestHelpers.signedInModel()
        for (target, expectedHeading): (MeetSettingsSection, String) in [
            (.storage, "Storage"),
            (.summary, "Summary"),
            (.promiseStatuses, "Promise statuses"),
        ] {
            let contentHeadings = try await settingsContentStaticTexts(
                model: model,
                initialSettings: target,
                expectedHeading: expectedHeading
            )
            XCTAssertEqual(contentHeadings, [expectedHeading],
                           "Jump to \(target.rawValue) expected page heading '\(expectedHeading)' in content area, got: \(contentHeadings)")
        }
    }

    // Visual screenshot check (writes PNGs to $TMPDIR/s441-settings-renders when MEET_CAPTURE_SCREENSHOTS=1).
    func testSettingsWindowCapturesInLightAndDarkAtMinimumAndDefaultSizes() throws {
        for (label, width, height) in [
            ("minimum", MeetLayout.minimumWidth, MeetLayout.minimumHeight),
            ("default", MeetLayout.windowWidth, MeetLayout.windowHeight),
        ] {
            let sidebar = MeetAppSidebar(settings: .constant(true), section: .constant(.general), showsRecording: true)
            let page = MeetPage(kind: .settings) { GeneralScreen(model: GeneralSettingsModel.preview()) }
            let composed = HStack(spacing: 0) {
                sidebar
                MeetMainPanel { page }
            }
            try MeetUITestHelpers.capture(
                composed,
                name: "settings-groups-\(label)",
                width: width,
                height: height,
                renderDirEnv: "S441_RENDER_DIR",
                defaultDirName: "s441-settings-renders"
            )
        }
    }

    private func measuredFrames(showsRecording: Bool, height: CGFloat, scheme: ColorScheme) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let measured = MeetAppSidebar(settings: .constant(true), section: .constant(.general), showsRecording: showsRecording)
            .environment(\.meetNativeControls, false)
            .environment(\.meetMeasureToolbarGlyphs, true)
            .frame(width: MeetLayout.sidebar, height: height)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        try withAppearance(scheme) {
            _ = try renderBitmap(measured, scheme: scheme)
        }
        return frames
    }

    private func withAppearance(_ scheme: ColorScheme, work: () throws -> Void) throws {
        var result: Result<Void, Error>!
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            result = Result { try work() }
        }
        try result.get()
    }

    private func renderBitmap<V: View>(_ view: V, scheme: ColorScheme) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
        renderer.scale = 1
        return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage, "SwiftUI rendering unavailable"))
    }

    private func settingsContentStaticTexts(
        model: MeetModel,
        initialSettings: MeetSettingsSection,
        expectedHeading: String
    ) async throws -> [String] {
        var frames: [String: CGRect] = [:]
        let view = MeetView(model: model, initialSettings: initialSettings)
            .frame(width: MeetLayout.minimumWidth, height: MeetLayout.minimumHeight)
            .environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        let (window, host) = MeetUITestHelpers.makeWindow(
            rootView: view,
            width: MeetLayout.minimumWidth,
            height: MeetLayout.minimumHeight
        )
        defer { MeetUITestHelpers.tearDownWindow(window) }
        window.displayIfNeeded()
        host.displayIfNeeded()

        func collectHeadings() -> [String] {
            guard let mainPanel = frames["main-panel"],
                  let titleRect = frames["settings-page-title"] else {
                return []
            }
            // NSHostingView is flipped (origin at top-left, matching SwiftUI GeometryProxy),
            // so host.convert(_:to:nil) maps directly into window coordinates.
            let contentScreenRect = window.convertToScreen(host.convert(mainPanel, to: nil))
            let titleScreenRect = window.convertToScreen(host.convert(titleRect, to: nil)).insetBy(dx: -4, dy: -4)

            var headings: [String] = []
            _ = MeetUITestHelpers.accessibleElement(host) { item in
                guard item.accessibilityRole?() == .staticText,
                      let frame = item.accessibilityFrame?(),
                      !frame.isEmpty,
                      contentScreenRect.intersects(frame),
                      titleScreenRect.intersects(frame) else {
                    return false
                }
                let rawValue = (item as? NSObject)?.value(forKey: "accessibilityValue") as? String
                if let text = rawValue ?? item.accessibilityLabel?(), !text.isEmpty {
                    headings.append(text)
                }
                return false
            }
            return headings
        }

        await MeetUITestHelpers.settle(host) {
            collectHeadings().contains(expectedHeading)
        }

        let mainPanel = try XCTUnwrap(frames["main-panel"], "Missing main-panel frame")
        let titleRect = try XCTUnwrap(frames["settings-page-title"], "Missing settings-page-title frame")
        XCTAssertGreaterThanOrEqual(mainPanel.minX, MeetLayout.sidebar, "main-panel must sit outside the sidebar")
        XCTAssertTrue(mainPanel.contains(titleRect), "settings-page-title must sit inside main-panel")
        return collectHeadings()
    }
}

@MainActor @Observable private final class SettingsSidebarProbeState {
    var settings = true
    var section: MeetSettingsSection = .general
}

private struct SettingsSidebarProbeView: View {
    @Bindable var state: SettingsSidebarProbeState
    var body: some View {
        MeetAppSidebar(settings: $state.settings, section: $state.section, showsRecording: true)
    }
}
