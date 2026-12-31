import SwiftUI

struct MeetComponentSample: Identifiable {
    let id: String
    let family: String
    let width: CGFloat
    let height: CGFloat
    let view: AnyView
    init<V: View>(_ family: String, _ name: String, width: CGFloat, height: CGFloat, state: MeetControlState? = nil, @ViewBuilder content: () -> V) {
        self.id = family + "/" + name; self.family = family; self.width = width; self.height = height
        view = AnyView(content().environment(\.meetPreviewState, state).frame(width: width).fixedSize(horizontal: false, vertical: true))
    }
}
enum MeetComponentSamples {
    static var linkSamples: [NoteLink] {
        let card = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        return [("https://linear.app/acme/issue/I-250", "I-250: Note links"),
                ("https://figma.com/design/export", "Export settings"), ("https://github.com/org/repo", ""),
                ("https://notion.so/quarry", "План выезда команды"), ("https://localhost:5173", "")]
            .enumerated().map { index, item in
                NoteLink(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!, cardID: card,
                         url: item.0, urlKey: item.0, title: item.1, createdAt: "2026-11-14T00:00:00.000Z")
            }
    }
    /// Sample documents: «Prep» on two meetings with a green icon, «Reflection» on one.
    static var documentSamples: [MeetComponentSample] {
        let first = UUID(uuidString: "00000000-0000-0000-0000-0000000000a1")!, second = UUID(uuidString: "00000000-0000-0000-0000-0000000000a2")!
        func document(_ index: Int, _ title: String, icon: String? = nil, color: String? = nil, meetings: [UUID]) -> MeetDocument {
            MeetDocument(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 100))!, title: title, body: "",
                         icon: icon, iconColor: color, revision: 1, createdAt: "2026-11-19T00:00:00.000Z",
                         updatedAt: "2026-11-19T00:00:00.000Z", meetings: meetings)
        }
        let prep = document(1, "Prep: Встреча Quarry", icon: "lucide:file-text", color: "green", meetings: [first, second])
        let reflection = document(2, "Reflection", meetings: [first])
        var samples: [MeetComponentSample] = []
        for state in [MeetControlState.normal, .hover] {
            samples.append(.init("Documents", "row-\(state.rawValue)", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetSize.controlSm * 2 + MeetNoteLinkMetrics.rowGap, state: state) {
                MeetNoteLinksRow(links: linkSamples, documents: [prep, reflection]).environment(\.meetNativeControls, false)
            })
        }
        samples.append(.init("Documents", "add-resource-empty", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetSize.controlSm) {
            MeetAddResourceButton(empty: true).environment(\.meetNativeControls, false)
        })
        samples.append(.init("Documents", "add-resource-menu", width: MeetDocumentMetrics.addMenuWidth, height: MeetSize.controlMd * 2 + MeetSpace.s075 * 2) {
            MeetGlassMenu(width: MeetDocumentMetrics.addMenuWidth, items: MeetAddResourceButton.menuItems(newDocument: {}, addLink: {}), dismiss: {})
        })
        for (name, item, height) in [("chip-menu", reflection, 2), ("chip-menu-shared", prep, 3)] {
            samples.append(.init("Documents", name, width: MeetDocumentMetrics.chipMenuWidth, height: MeetSize.controlMd * CGFloat(height) + MeetSpace.s075 * 2) {
                MeetGlassMenu(width: MeetDocumentMetrics.chipMenuWidth, items: MeetDocumentMenu(document: item, open: {}, remove: {}, delete: {}).items, dismiss: {})
            })
        }
        samples.append(.init("Documents", "delete-dialog", width: MeetDocumentMetrics.dialogWidth, height: MeetGalleryMetrics.documentDialogCanvasHeight) {
            MeetDocumentDeleteDialog(title: prep.title, meetings: ["Встреча Quarry", "Меню и напитки с Анной"])
        })
        samples.append(.init("Documents", "breadcrumb", width: MeetGalleryMetrics.groupCanvasWidth, height: MeetDocumentMetrics.crumbHeight) {
            MeetDocumentBreadcrumb(meetingTitle: "Встреча Quarry", tileColor: .purple, documentTitle: reflection.displayTitle)
        })
        for (name, item) in [("tile-default", reflection), ("tile-green", prep)] {
            samples.append(.init("Documents", name, width: MeetSize.controlMd, height: MeetSize.controlMd) { MeetDocumentTile(icon: MeetDocumentIcon(item)) })
        }
        return samples
    }
    static let chipFamilies: Set<String> = ["Avatar Stack"]
    static var chipSamples: [MeetComponentSample] { all.filter { chipFamilies.contains($0.family) } }
    static var all: [MeetComponentSample] {
        var samples: [MeetComponentSample] = []
        for variant in MeetButtonVariant.allCases {
            for size in MeetButtonSize.allCases {
                for state in [MeetControlState.normal, .hover, .pressed, .focus, .disabled] {
                    samples.append(.init("Button", "\(variant.rawValue)-\(size.rawValue)-\(state.rawValue)", width: MeetGalleryMetrics.compactControlCanvasWidth, height: size.height, state: state) {
                        MeetButton(title: "Button", variant: variant, size: size) {}
                    })
                }
            }
        }
        for state in [MeetControlState.normal, .hover, .pressed, .focus, .disabled] {
            samples.append(.init("Button", "leading-\(state.rawValue)", width: MeetGalleryMetrics.wideControlCanvasWidth, height: MeetButtonSize.md.height, state: state) { MeetButton(title: "View details", size: .md, icon: .objectFolder) {} })
            samples.append(.init("Button", "icon-\(state.rawValue)", width: MeetButtonSize.md.height, height: MeetButtonSize.md.height, state: state) { MeetButton(variant: .ghost, size: .md, icon: .actionMore) {}.accessibilityLabel("More actions") })
            samples.append(.init("Button", "pair-\(state.rawValue)", width: MeetGalleryMetrics.pairedControlCanvasWidth, height: MeetButtonSize.md.height, state: state) { MeetButton(variant: .secondary, size: .md, icon: .navBack, secondIcon: .navHome, iconColor: .textBody) {}.accessibilityLabel("Back to Home") })
        }
        for state in [MeetControlState.normal, .hover, .pressed, .focus, .disabled, .focusHover] {
            samples.append(.init("Menu Button", state.rawValue, width: MeetButtonSize.md.height, height: MeetButtonSize.md.height, state: state) { MeetMenuButton(action: {}).accessibilityLabel("Meeting actions") })
        }
        samples.append(.init("Popover", "note-actions", width: MeetGlassMenuMetrics.noteWidth, height: MeetSize.controlMd * 2 + MeetSpace.s075 * 2) {
            MeetGlassMenu(width: MeetGlassMenuMetrics.noteWidth, items: [
                MeetGlassMenuItem(id: "rename", title: "Rename", icon: .pencil, shortcut: "⌘R", action: {}),
                MeetGlassMenuItem(id: "copy", title: "Copy transcript", icon: .copy, shortcut: "⇧⌘C", action: {})
            ], dismiss: {})
        })
        for state in [MeetControlState.normal, .hover, .focus, .disabled] {
            samples.append(.init("Toolbar Controls", "home-\(state.rawValue)", width: MeetGalleryMetrics.toolbarControlsCanvasWidth, height: MeetButtonSize.xs.height, state: state) { MeetToolbarControls(toggleSidebar: {}) })
        }
        for query in ["", "отпуск летом"] {
            samples.append(.init("Search Input", query.isEmpty ? "empty" : "query", width: MeetSearchMetrics.width, height: MeetSearchMetrics.input) {
                MeetSearchInput(query: .constant(query), clear: {}).environment(\.meetNativeControls, false)
            })
        }
        samples.append(.init("Search Footer", "default", width: MeetSearchMetrics.width, height: MeetSearchMetrics.footer) { MeetSearchFooter() })
        samples.append(.init("Keycap", "escape", width: MeetGalleryMetrics.keycapTextCanvasWidth, height: MeetSearchMetrics.keycap) { MeetKeycap(text: "esc") })
        samples.append(.init("Keycap", "navigate", width: MeetGalleryMetrics.keycapNavigationCanvasWidth, height: MeetSearchMetrics.keycap) { MeetKeycap(icons: [.arrowUp, .arrowDown]) })
        samples.append(.init("Keycap", "enter", width: MeetGalleryMetrics.keycapEnterCanvasWidth, height: MeetSearchMetrics.keycap) { MeetKeycap(icons: [.actionEnter]) })
        for count in [1, 5] {
            samples.append(.init("Search Count", String(count), width: MeetSearchMetrics.width, height: MeetType.captionStrong.lineHeight + MeetSpace.s075 + MeetSpace.s025) { MeetSearchCount(count: count) })
        }
        for highlighted in [false, true] {
            samples.append(.init("Search Result", highlighted ? "selected" : "default", width: MeetSearchMetrics.width - MeetSpace.s100 * 2, height: MeetSearchMetrics.resultHeight) {
                MeetSearchResult(result: .init(id: UUID(), title: SearchText(marked: "[Отпуск] [летом]", start: "[", end: "]"),
                    snippet: SearchText(marked: "Берём [отпуск] [летом] на две недели", start: "[", end: "]"), start: "2026-10-28T11:00:00Z"),
                    day: "Today", time: "11:00", highlighted: highlighted)
            })
        }
        for on in [false, true] { for state in [MeetControlState.normal, .focus, .disabled] {
            samples.append(.init("Toggle", "\(on)-\(state.rawValue)", width: MeetSize.toggleWidth, height: MeetSize.toggleHeight, state: state) { MeetToggle(label: "Example toggle", isOn: .constant(on)) })
        } }
        for state in [MeetControlState.normal, .selected, .hover, .disabled, .focus] {
            samples.append(.init("Tab", state.rawValue, width: MeetGalleryMetrics.compactControlCanvasWidth, height: MeetSize.controlSm, state: state) { MeetTab(title: "Transcript") })
        }
        samples.append(.init("Tabs", "group", width: MeetGalleryMetrics.groupCanvasWidth, height: MeetSize.controlSm) { MeetTabsSample() })
        for state in [MeetControlState.normal, .hover] {
            samples.append(.init("Links", state.rawValue, width: MeetGalleryMetrics.contentCanvasWidth, height: MeetSize.controlSm * 2 + MeetNoteLinkMetrics.rowGap, state: state) {
                MeetNoteLinksRow(links: linkSamples).environment(\.meetNativeControls, false)
            })
        }
        samples.append(.init("Links", "empty", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetSize.controlSm) {
            MeetNoteLinksRow().environment(\.meetNativeControls, false)
        })
        samples += documentSamples
        for tone in MeetAvatarTone.allCases {
            samples.append(.init("Avatar", tone.rawValue, width: MeetSize.avatar, height: MeetSize.avatar) { MeetAvatar(initials: tone == .unknown ? "S1" : "SR", tone: tone) })
        }
        for highlight in [false, true] {
            samples.append(.init("Tile", highlight ? "highlight" : "default", width: MeetSize.tile, height: MeetSize.tile) { MeetTile(onHighlight: highlight) })
        }
        for state in [MeetControlState.normal, .hover, .active, .focus, .disabled] {
            samples.append(.init("Sidebar Item", state.rawValue, width: MeetGalleryMetrics.navigationCanvasWidth, height: MeetSize.controlSm, state: state) { MeetSidebarItem(title: state == .disabled ? "My notes" : "Home", icon: state == .disabled ? .objectLock : .navHome) })
        }
        samples.append(.init("Section Header", "default", width: MeetGalleryMetrics.navigationCanvasWidth, height: MeetGalleryMetrics.sectionHeaderCanvasHeight) { MeetSectionHeader(title: "Spaces") })
        for state in [MeetControlState.normal, .hover, .active, .focus] {
            samples.append(.init("Settings Nav Item", state.rawValue, width: MeetGalleryMetrics.navigationCanvasWidth, height: MeetSize.controlSm, state: state) { MeetSettingsNavItem(title: "Integrations", icon: .objectWaveform) })
        }
        samples.append(.init("Settings Nav Item", "back", width: MeetGalleryMetrics.navigationCanvasWidth, height: MeetSize.controlSm) { MeetSettingsNavItem(title: "Back to app", icon: .navBack, back: true) })
        for state in [MeetControlState.normal, .hover, .focus] {
            samples.append(.init("Note Row", state.rawValue, width: MeetGalleryMetrics.contentCanvasWidth, height: MeetSize.noteRow, state: state) {
                MeetNoteRow(title: "Консультация партнёра", time: "16:29")
            })
        }
        samples.append(.init("Group Label", "default", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetType.footnoteStrong.lineHeight + MeetSpace.s075) { MeetGroupLabel(title: "Today") })
        for status in MeetConnectionStatus.allCases {
            samples.append(.init("Status Indicator", status.rawValue, width: MeetGalleryMetrics.statusIndicatorCanvasWidth, height: MeetGalleryMetrics.statusIndicatorCanvasHeight) { MeetStatusIndicator(status: status) })
        }
        for completed in [0, 23, 58] {
            samples.append(.init("Progress Bar", String(completed), width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.progressCanvasHeight) { MeetProgressBar(completed: completed, total: 58, period: "Sep 1 – Oct 19") })
        }
        for size in [MeetSize.iconXs, MeetSize.iconSm, MeetSize.iconMd, MeetSize.iconLg] {
            samples.append(.init("Spinner", String(Int(size)), width: size, height: size) { MeetSpinner(size: size) })
        }
        samples.append(.init("Empty State", "no-notes", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.emptyCanvasHeight) { MeetEmptyState() })
        samples.append(.init("Empty State", "processing", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.emptyIconCanvasHeight) { MeetEmptyState.processing })
        samples.append(.init("Empty State", "with-button", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.emptyActionCanvasHeight) {
            MeetEmptyState(title: "No recording for this meeting", detail: "A recording will appear here after the next sync.", icon: .objectMic, button: "Attach recording")
        })
        samples.append(.init("Settings Card", "toggle-row", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.settingsRowCanvasHeight) {
            MeetSettingsCard { MeetSettingsRow(title: "Sync new recordings automatically", detail: "New recordings appear on their own.") { MeetToggle(label: "Sync new recordings automatically", isOn: .constant(true)) } }
        })
        samples.append(.init("Settings Card", "status-row", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.settingsRowCanvasHeight) {
            MeetSettingsCard { MeetSettingsRow(title: "Connected", detail: "Last synced 3h ago", status: .connected) { MeetButton(title: "Sync now", variant: .secondary) {} } }
        })
        samples.append(.init("Settings Card", "button-row", width: MeetGalleryMetrics.narrowCardCanvasWidth, height: MeetGalleryMetrics.settingsButtonRowCanvasHeight) {
            MeetSettingsCard { MeetSettingsRow(title: "Local notes", icon: .objectFolder) { MeetButton(title: "View details", variant: .secondary) {} } }
        })
        samples.append(.init("Toolbar Controls", "home", width: MeetGalleryMetrics.toolbarControlsCanvasWidth, height: MeetButtonSize.xs.height) { MeetToolbarControls(toggleSidebar: {}) })
        samples.append(.init("Traffic Lights", "default", width: MeetSize.trafficWidth, height: MeetSize.iconXs) { MeetTrafficLights(native: false) })
        samples.append(.init("Window Top Bar", "note", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetSize.topBar) { MeetWindowTopBar(back: {}).overlay(alignment: .topLeading) {
            MeetTrafficLights(native: false).padding(.leading, MeetSpace.s200).padding(.top, MeetSpace.s250)
        } })
        samples.append(.init("Note Sidebar", "default", width: MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing, height: MeetNoteSidebarMetrics.gallerySampleHeight) {
            MeetNoteSidebar(date: "Oct 28 · 14:00 – 15:00", recordingLength: "36 min", participants: ["Ellen Parker", "Alex Morgan"])
        })
        samples.append(.init("Note Header", "default", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.noteHeaderCanvasHeight) { MeetNoteHeader(title: "Встреча Quarry", date: "Oct 28 · 14:00 – 15:00") })
        samples.append(.init("Note Header", "renaming", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.noteHeaderCanvasHeight) {
            MeetNoteHeader(title: "Встреча Quarry", date: "Oct 28 · 14:00 – 15:00", renaming: true, titleDraft: .constant("Встреча Quarry"))
                .environment(\.meetNativeControls, false)
        })
        samples.append(.init("Transcript Utterance", "default", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.transcriptUtteranceCanvasHeight) { MeetTranscriptUtterance(speaker: "Speaker 1", initials: "S1", timecode: "00:42", text: "Let’s start with the export.") })
        samples.append(.init("Transcript Utterance", "hover", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.transcriptUtteranceCanvasHeight, state: .hover) { MeetTranscriptUtterance(speaker: "Speaker 1", initials: "S1", timecode: "00:42", text: "Let’s start with the export.") })
        samples.append(.init("Popover", "default", width: MeetGalleryMetrics.popoverCanvasWidth, height: MeetGalleryMetrics.popoverCanvasHeight) { MeetPopover { MeetRowDescription(text: "Choose a date range.") } })
        for state in [MeetControlState.normal, .hover, .open, .focus, .disabled] {
            samples.append(.init("Date Field", state.rawValue, width: MeetGalleryMetrics.dateFieldCanvasWidth, height: MeetSize.controlMd, state: state) { MeetDateField(value: "Sep 1 – Oct 19, 2026") })
        }
        let calendar = MeetRangeCalendar.make(timeZone: .gmt)
        let start = calendar.date(from: .init(year: 2026, month: 9, day: 1))!
        let end = calendar.date(from: .init(year: 2026, month: 10, day: 19))!
        samples.append(.init("Date Range Picker", "custom", width: MeetGalleryMetrics.datePickerCanvasWidth, height: MeetGalleryMetrics.datePickerCanvasHeight) {
            MeetDateRangePicker(value: .init(from: start, through: end, calendar: calendar), now: end, calendar: calendar, onApply: { _ in }, onCancel: {})
        })
        samples.append(.init("Error Banner", "database", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.errorBannerCanvasHeight) {
            MeetErrorBanner(title: "Cannot open meetings", detail: "SQLite error 5: database is locked", retry: {})
        })
        samples += calendarSamples
        samples += meetingSamples
        return samples
    }
}

/// Debug-only window content: all Meet components and states, side by side in both themes.
public struct ComponentGallery: View {
    public init() {}
    public var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: MeetSpace.s400) {
                theme(.light)
                theme(.dark)
            }.padding(MeetSpace.s400)
        }
    }
    private func sampleRow(_ sample: MeetComponentSample) -> some View {
        VStack(alignment: .leading, spacing: MeetSpace.s100) {
            Text(sample.id).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
            sample.view.padding(MeetSpace.s100).allowsHitTesting(["Date Range Picker", "Menu Button", "Popover"].contains(sample.family))
        }
    }
    private func theme(_ scheme: ColorScheme) -> some View {
        LazyVStack(alignment: .leading, spacing: MeetSpace.s300) {
            Text(scheme == .light ? "Light" : "Dark").meetText(.title1)
            VStack(alignment: .leading, spacing: MeetSpace.s200) {
                Text("Chips").meetText(.title2)
                ForEach(MeetComponentSamples.chipSamples) { sample in sampleRow(sample) }
            }
            ForEach(MeetComponentSamples.all.filter { !MeetComponentSamples.chipFamilies.contains($0.family) }) { sample in
                sampleRow(sample)
            }
        }.padding(MeetSpace.s300).frame(width: MeetGalleryMetrics.themeColumnCanvasWidth, alignment: .leading)
            .background(MeetColor.bgMain.color).foregroundStyle(MeetColor.textPrimary.color)
            .environment(\.colorScheme, scheme)
    }
}
#Preview { ComponentGallery() }


extension MeetComponentSamples {
    static var calendarSamples: [MeetComponentSample] {
        let start = Date(timeIntervalSince1970: 1_794_218_400)
        let event = CalendarEvent(calendarItemExternalID: "gallery", calendarID: "work", title: "Marketing planning",
            start: start, end: start.addingTimeInterval(3600))
        var samples: [MeetComponentSample] = []
        for tone in CalendarTone.allCases {
            samples.append(.init("Calendar Bar", tone.rawValue, width: MeetGalleryMetrics.calendarBarCanvasWidth, height: MeetGalleryMetrics.calendarBarCanvasHeight) {
                MeetCalendarBar(color: tone).frame(height: MeetCalendarMetrics.meetingMinimumHeight).padding(MeetSpace.s050).background(MeetColor.bgMain.color)
            })
        }
        let day = UpcomingDay(date: start, events: [event])
        let days = (0..<2).map { offset in
            let date = start.addingTimeInterval(Double(offset) * 86400)
            let event = CalendarEvent(calendarItemExternalID: "gallery-\(offset)", calendarID: "work", title: "Marketing planning",
                start: date, end: date.addingTimeInterval(3600))
            return UpcomingDay(date: date, events: [event])
        }
        for count in [1, 2] {
            samples.append(.init("Coming Up", count == 1 ? "one-day" : "today-and-tomorrow", width: MeetGalleryMetrics.contentCanvasWidth,
                height: MeetGalleryMetrics.comingUpHeadingCanvasHeight + CGFloat(count) * MeetGalleryMetrics.comingUpDayCanvasHeight + CGFloat(count - 1) * MeetBorder.hairline) {
                MeetUpcomingSection { MeetUpcomingDays(days: count == 1 ? [day] : days, now: start, timeZone: .gmt) }
            })
        }
        samples.append(.init("Coming Up", "empty", width: MeetGalleryMetrics.contentCanvasWidth,
            height: MeetGalleryMetrics.comingUpHeadingCanvasHeight + MeetType.body.lineHeight + MeetSpace.s250 * 2) {
            MeetUpcomingSection { MeetUpcomingEmptyRow() }
        })
        samples.append(.init("Coming Up", "connect", width: MeetGalleryMetrics.contentCanvasWidth,
            height: MeetGalleryMetrics.comingUpHeadingCanvasHeight + MeetGalleryMetrics.calendarConnectionCanvasHeight) {
            MeetUpcomingSection { MeetCalendarSetupRow(access: .notDetermined, allow: {}, openSettings: {}) }
        })
        samples.append(.init("Coming Up", "denied", width: MeetGalleryMetrics.contentCanvasWidth,
            height: MeetGalleryMetrics.comingUpHeadingCanvasHeight + MeetGalleryMetrics.calendarRecoveryCanvasHeight) {
            MeetUpcomingSection { MeetCalendarRecoveryRow(action: {}) }
        })
        samples.append(.init("Coming Up", "failed", width: MeetGalleryMetrics.contentCanvasWidth,
            height: MeetGalleryMetrics.comingUpHeadingCanvasHeight + MeetGalleryMetrics.calendarConnectionCanvasHeight) {
            MeetUpcomingSection { MeetCalendarRecoveryRow(title: "Cannot read calendars", detail: "Calendar service is unavailable.", button: "Try again", action: {}) }
        })
        for state in [MeetControlState.normal, .hover, .pressed, .focus, .disabled] {
            for on in [false, true] {
                samples.append(.init("Calendar Settings Row", "\(on)-\(state.rawValue)", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetSettingsMetrics.calendarRowHeight, state: state) {
                    MeetCalendarSettingsRow(calendar: .init(id: "work", title: "Work", account: "Google"), enabled: .constant(on))
                })
            }
            for selection in MeetAppearance.allCases {
                samples.append(.init("Segmented Control", "\(selection.rawValue)-\(state.rawValue)", width: MeetGalleryMetrics.segmentedCanvasWidth, height: MeetSize.controlMd, state: state) {
                    MeetAppearanceControl(selection: .constant(selection))
                })
            }
            samples.append(.init("Alert Card", state.rawValue, width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.alertRowCanvasHeight, state: state) { MeetAlertCard(action: {}) })
        }
        samples.append(.init("Select Value", "time-zone", width: MeetGalleryMetrics.wideControlCanvasWidth, height: MeetSize.controlMd) {
            MeetSelectValue(selection: .constant(""), options: MeetTimeZoneOption.options(at: Date()), label: "Time zone", menuWidth: MeetSelectMetrics.timeZoneWidth)
        })
        samples.append(.init("Select Value", "time-format", width: MeetGalleryMetrics.compactControlCanvasWidth, height: MeetSize.controlMd) {
            MeetSelectValue(selection: .constant(MeetTimeFormat.twentyFourHour.rawValue),
                            options: MeetTimeFormat.allCases.map { .init(id: $0.rawValue, title: $0.rawValue) }, label: "Time format")
        })
        for access in CalendarAccess.allCases {
            samples.append(.init("Calendar Setup Row", "\(access)", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.calendarConnectionCanvasHeight) {
                MeetCalendarSetupRow(access: access, allow: {}, openSettings: {})
            })
        }
        for title in ["General", "Calendars"] {
            for state in [MeetControlState.normal, .hover, .active, .focus] {
                samples.append(.init("Settings Nav Item", "\(title)-\(state.rawValue)", width: MeetGalleryMetrics.navigationCanvasWidth, height: MeetSize.controlSm, state: state) {
                    MeetSettingsNavItem(title: title, icon: title == "General" ? .objectSliders : .objectCalendar)
                })
            }
        }
        return samples
    }
}

extension MeetComponentSamples {
    static var meetingSamples: [MeetComponentSample] {
        var samples: [MeetComponentSample] = []
        for names in [["Ellen Parker"], ["Ellen Parker", "Alex Morgan"], ["Ellen Parker", "Alex Morgan", "Maria Kim", "Alex Green", "Kate Lee"]] {
            samples.append(.init("Avatar Stack", String(names.count), width: MeetGalleryMetrics.avatarStackCanvasWidth, height: MeetSize.avatar) { MeetAvatarStack(names: names) })
        }
        for state in [MeetControlState.normal, .selected, .hover, .focus, .disabled] {
            samples.append(.init("Option", state.rawValue, width: MeetGalleryMetrics.meetingOptionCanvasWidth, height: MeetSize.controlMd, state: state) {
                MeetOption(title: "Утренняя планёрка", detail: "09:00", color: .cyan, selected: state == .selected).disabled(state == .disabled)
            })
        }
        for state in ["events", "search", "empty", "loading", "error"] {
            samples.append(.init("Meeting Picker", state, width: MeetGalleryMetrics.meetingPickerCanvasWidth, height: state == "loading" ? MeetGalleryMetrics.meetingPickerLoadingCanvasHeight : state == "empty" || state == "error" ? MeetGalleryMetrics.meetingPickerMessageCanvasHeight : MeetGalleryMetrics.meetingPickerOptionsCanvasHeight) {
                MeetMeetingPicker(query: .constant(state == "search" ? "Marketing" : ""), loading: state == "loading",
                    message: state == "empty" ? "No meetings found" : state == "error" ? "Cannot read calendars" : nil) {
                    ForEach(0..<3) { index in
                        MeetMeetingOption(event: CalendarEvent(calendarItemExternalID: "gallery-meeting-\(index)", calendarID: "work",
                            calendarTitle: "Work", title: ["Утренняя планёрка", "Встреча Quarry", "Кейт и Алекс"][index],
                            start: .distantPast, end: .distantPast.addingTimeInterval(3600), attendees: []),
                            detail: ["09:00 – 10:00 · Work", "14:00 – 15:00 · Work", "16:00 – 17:00 · Work"][index], selected: index == 0)
                    }
                }.environment(\.meetNativeControls, false)
            })
        }
        samples.append(.init("Empty State", "meeting-no-recording", width: MeetGalleryMetrics.contentCanvasWidth, height: MeetGalleryMetrics.noRecordingCanvasHeight) { MeetNoRecordingState(time: "14:00") })
        return samples
    }
}

private struct MeetTabsSample: View {
    @State private var selection: NoteTab = .transcript
    var body: some View { MeetTabs(selection: $selection) }
}
