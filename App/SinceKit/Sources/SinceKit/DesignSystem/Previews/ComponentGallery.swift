import SwiftUI

struct DSComponentSample: Identifiable {
    let id: String
    let family: String
    let width: CGFloat
    let height: CGFloat
    let view: AnyView
    init<V: View>(_ family: String, _ name: String, width: CGFloat, height: CGFloat, state: DSControlState? = nil, @ViewBuilder content: () -> V) {
        self.id = family + "/" + name; self.family = family; self.width = width; self.height = height
        view = AnyView(content().environment(\.dsPreviewState, state).frame(width: width).fixedSize(horizontal: false, vertical: true))
    }
}
enum DSComponentSamples {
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
    static var documentSamples: [DSComponentSample] {
        let first = UUID(uuidString: "00000000-0000-0000-0000-0000000000a1")!, second = UUID(uuidString: "00000000-0000-0000-0000-0000000000a2")!
        func document(_ index: Int, _ title: String, icon: String? = nil, color: String? = nil, meetings: [UUID]) -> MeetingDocument {
            MeetingDocument(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 100))!, title: title, body: "",
                         icon: icon, iconColor: color, revision: 1, createdAt: "2026-11-19T00:00:00.000Z",
                         updatedAt: "2026-11-19T00:00:00.000Z", meetings: meetings)
        }
        let prep = document(1, "Prep: Встреча Quarry", icon: "lucide:file-text", color: "green", meetings: [first, second])
        let reflection = document(2, "Reflection", meetings: [first])
        var samples: [DSComponentSample] = []
        for state in [DSControlState.normal, .hover] {
            samples.append(.init("Documents", "row-\(state.rawValue)", width: DSGalleryMetrics.contentCanvasWidth, height: DSSize.controlSm * 2 + DSNoteLinkMetrics.rowGap, state: state) {
                DSNoteLinksRow(links: linkSamples, documents: [prep, reflection]).environment(\.dsNativeControls, false)
            })
        }
        samples.append(.init("Documents", "add-resource-empty", width: DSGalleryMetrics.contentCanvasWidth, height: DSSize.controlSm) {
            DSAddResourceButton(empty: true).environment(\.dsNativeControls, false)
        })
        samples.append(.init("Documents", "add-resource-menu", width: DSDocumentMetrics.addMenuWidth, height: DSSize.controlMd * 2 + DSSpace.s075 * 2) {
            DSGlassMenu(width: DSDocumentMetrics.addMenuWidth, items: DSAddResourceButton.menuItems(newDocument: {}, addLink: {}), dismiss: {})
        })
        for (name, item, height) in [("chip-menu", reflection, 2), ("chip-menu-shared", prep, 3)] {
            samples.append(.init("Documents", name, width: DSDocumentMetrics.chipMenuWidth, height: DSSize.controlMd * CGFloat(height) + DSSpace.s075 * 2) {
                DSGlassMenu(width: DSDocumentMetrics.chipMenuWidth, items: DSDocumentMenu(document: item, open: {}, remove: {}, delete: {}).items, dismiss: {})
            })
        }
        samples.append(.init("Documents", "delete-dialog", width: DSDocumentMetrics.dialogWidth, height: DSGalleryMetrics.documentDialogCanvasHeight) {
            DSDocumentDeleteDialog(title: prep.title, meetings: ["Встреча Quarry", "Меню и напитки с Анной"])
        })
        samples.append(.init("Documents", "breadcrumb", width: DSGalleryMetrics.groupCanvasWidth, height: DSDocumentMetrics.crumbHeight) {
            DSDocumentBreadcrumb(meetingTitle: "Встреча Quarry", tileColor: .purple, documentTitle: reflection.displayTitle)
        })
        for (name, item) in [("tile-default", reflection), ("tile-green", prep)] {
            samples.append(.init("Documents", name, width: DSSize.controlMd, height: DSSize.controlMd) { DSDocumentTile(icon: DSDocumentIcon(item)) })
        }
        return samples
    }
    static let chipFamilies: Set<String> = ["Avatar Stack"]
    static var chipSamples: [DSComponentSample] { all.filter { chipFamilies.contains($0.family) } }
    static var all: [DSComponentSample] {
        var samples: [DSComponentSample] = []
        for variant in DSButtonVariant.allCases {
            for size in DSButtonSize.allCases {
                for state in [DSControlState.normal, .hover, .pressed, .focus, .disabled] {
                    samples.append(.init("Button", "\(variant.rawValue)-\(size.rawValue)-\(state.rawValue)", width: DSGalleryMetrics.compactControlCanvasWidth, height: size.height, state: state) {
                        DSButton(title: "Button", variant: variant, size: size) {}
                    })
                }
            }
        }
        for state in [DSControlState.normal, .hover, .pressed, .focus, .disabled] {
            samples.append(.init("Button", "leading-\(state.rawValue)", width: DSGalleryMetrics.wideControlCanvasWidth, height: DSButtonSize.md.height, state: state) { DSButton(title: "View details", size: .md, icon: .objectFolder) {} })
            samples.append(.init("Button", "icon-\(state.rawValue)", width: DSButtonSize.md.height, height: DSButtonSize.md.height, state: state) { DSButton(variant: .ghost, size: .md, icon: .actionMore) {}.accessibilityLabel("More actions") })
            samples.append(.init("Button", "pair-\(state.rawValue)", width: DSGalleryMetrics.pairedControlCanvasWidth, height: DSButtonSize.md.height, state: state) { DSButton(variant: .secondary, size: .md, icon: .navBack, secondIcon: .navHome, iconColor: .textBody) {}.accessibilityLabel("Back to Home") })
        }
        for state in [DSControlState.normal, .hover, .pressed, .focus, .disabled, .focusHover] {
            samples.append(.init("Menu Button", state.rawValue, width: DSButtonSize.md.height, height: DSButtonSize.md.height, state: state) { DSMenuButton(action: {}).accessibilityLabel("Meeting actions") })
        }
        samples.append(.init("Popover", "note-actions", width: DSGlassMenuMetrics.noteWidth, height: DSSize.controlMd * 2 + DSSpace.s075 * 2) {
            DSGlassMenu(width: DSGlassMenuMetrics.noteWidth, items: [
                DSGlassMenuItem(id: "rename", title: "Rename", icon: .pencil, shortcut: "⌘R", action: {}),
                DSGlassMenuItem(id: "copy", title: "Copy transcript", icon: .copy, shortcut: "⇧⌘C", action: {})
            ], dismiss: {})
        })
        for state in [DSControlState.normal, .hover, .focus, .disabled] {
            samples.append(.init("Toolbar Controls", "home-\(state.rawValue)", width: DSGalleryMetrics.toolbarControlsCanvasWidth, height: DSButtonSize.xs.height, state: state) { DSToolbarControls(toggleSidebar: {}) })
        }
        for query in ["", "отпуск летом"] {
            samples.append(.init("Search Input", query.isEmpty ? "empty" : "query", width: DSSearchMetrics.width, height: DSSearchMetrics.input) {
                DSSearchInput(query: .constant(query), clear: {}).environment(\.dsNativeControls, false)
            })
        }
        samples.append(.init("Search Footer", "default", width: DSSearchMetrics.width, height: DSSearchMetrics.footer) { DSSearchFooter() })
        samples.append(.init("Keycap", "escape", width: DSGalleryMetrics.keycapTextCanvasWidth, height: DSSearchMetrics.keycap) { DSKeycap(text: "esc") })
        samples.append(.init("Keycap", "navigate", width: DSGalleryMetrics.keycapNavigationCanvasWidth, height: DSSearchMetrics.keycap) { DSKeycap(icons: [.arrowUp, .arrowDown]) })
        samples.append(.init("Keycap", "enter", width: DSGalleryMetrics.keycapEnterCanvasWidth, height: DSSearchMetrics.keycap) { DSKeycap(icons: [.actionEnter]) })
        for count in [1, 5] {
            samples.append(.init("Search Count", String(count), width: DSSearchMetrics.width, height: DSType.captionStrong.lineHeight + DSSpace.s075 + DSSpace.s025) { DSSearchCount(count: count) })
        }
        for highlighted in [false, true] {
            samples.append(.init("Search Result", highlighted ? "selected" : "default", width: DSSearchMetrics.width - DSSpace.s100 * 2, height: DSSearchMetrics.resultHeight) {
                DSSearchResult(result: .init(id: UUID(), title: SearchText(marked: "[Отпуск] [летом]", start: "[", end: "]"),
                    snippet: SearchText(marked: "Берём [отпуск] [летом] на две недели", start: "[", end: "]"), start: "2026-10-28T11:00:00Z"),
                    day: "Today", time: "11:00", highlighted: highlighted)
            })
        }
        for on in [false, true] { for state in [DSControlState.normal, .focus, .disabled] {
            samples.append(.init("Toggle", "\(on)-\(state.rawValue)", width: DSSize.toggleWidth, height: DSSize.toggleHeight, state: state) { DSToggle(label: "Example toggle", isOn: .constant(on)) })
        } }
        for state in [DSControlState.normal, .selected, .hover, .disabled, .focus] {
            samples.append(.init("Tab", state.rawValue, width: DSGalleryMetrics.compactControlCanvasWidth, height: DSSize.controlSm, state: state) { DSTab(title: "Transcript") })
        }
        samples.append(.init("Tabs", "group", width: DSGalleryMetrics.groupCanvasWidth, height: DSSize.controlSm) { DSTabsSample() })
        for state in [DSControlState.normal, .hover] {
            samples.append(.init("Links", state.rawValue, width: DSGalleryMetrics.contentCanvasWidth, height: DSSize.controlSm * 2 + DSNoteLinkMetrics.rowGap, state: state) {
                DSNoteLinksRow(links: linkSamples).environment(\.dsNativeControls, false)
            })
        }
        samples.append(.init("Links", "empty", width: DSGalleryMetrics.contentCanvasWidth, height: DSSize.controlSm) {
            DSNoteLinksRow().environment(\.dsNativeControls, false)
        })
        samples += documentSamples
        for tone in DSAvatarTone.allCases {
            samples.append(.init("Avatar", tone.rawValue, width: DSSize.avatar, height: DSSize.avatar) { DSAvatar(initials: tone == .unknown ? "S1" : "SR", tone: tone) })
        }
        for highlight in [false, true] {
            samples.append(.init("Tile", highlight ? "highlight" : "default", width: DSSize.tile, height: DSSize.tile) { DSTile(onHighlight: highlight) })
        }
        for state in [DSControlState.normal, .hover, .active, .focus, .disabled] {
            samples.append(.init("Sidebar Item", state.rawValue, width: DSGalleryMetrics.navigationCanvasWidth, height: DSSize.controlSm, state: state) { DSSidebarItem(title: state == .disabled ? "My notes" : "Home", icon: state == .disabled ? .objectLock : .navHome) })
        }
        samples.append(.init("Section Header", "default", width: DSGalleryMetrics.navigationCanvasWidth, height: DSGalleryMetrics.sectionHeaderCanvasHeight) { DSSectionHeader(title: "Spaces") })
        for state in [DSControlState.normal, .hover, .active, .focus] {
            samples.append(.init("Settings Nav Item", state.rawValue, width: DSGalleryMetrics.navigationCanvasWidth, height: DSSize.controlSm, state: state) { DSSettingsNavItem(title: "Integrations", icon: .objectWaveform) })
        }
        samples.append(.init("Settings Nav Item", "back", width: DSGalleryMetrics.navigationCanvasWidth, height: DSSize.controlSm) { DSSettingsNavItem(title: "Back to app", icon: .navBack, back: true) })
        for state in [DSControlState.normal, .hover, .focus] {
            samples.append(.init("Note Row", state.rawValue, width: DSGalleryMetrics.contentCanvasWidth, height: DSSize.noteRow, state: state) {
                DSNoteRow(title: "Консультация партнёра", time: "16:29")
            })
        }
        samples.append(.init("Group Label", "default", width: DSGalleryMetrics.contentCanvasWidth, height: DSType.footnoteStrong.lineHeight + DSSpace.s075) { DSGroupLabel(title: "Today") })
        for status in DSConnectionStatus.allCases {
            samples.append(.init("Status Indicator", status.rawValue, width: DSGalleryMetrics.statusIndicatorCanvasWidth, height: DSGalleryMetrics.statusIndicatorCanvasHeight) { DSStatusIndicator(status: status) })
        }
        for completed in [0, 23, 58] {
            samples.append(.init("Progress Bar", String(completed), width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.progressCanvasHeight) { DSProgressBar(completed: completed, total: 58, period: "Sep 1 – Oct 19") })
        }
        for size in [DSSize.iconXs, DSSize.iconSm, DSSize.iconMd, DSSize.iconLg] {
            samples.append(.init("Spinner", String(Int(size)), width: size, height: size) { DSSpinner(size: size) })
        }
        samples.append(.init("Empty State", "no-notes", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.emptyCanvasHeight) { DSEmptyState() })
        samples.append(.init("Empty State", "processing", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.emptyIconCanvasHeight) { DSEmptyState.processing })
        samples.append(.init("Empty State", "with-button", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.emptyActionCanvasHeight) {
            DSEmptyState(title: "No recording for this meeting", detail: "A recording will appear here after the next sync.", icon: .objectMic, button: "Attach recording")
        })
        samples.append(.init("Settings Card", "toggle-row", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.settingsRowCanvasHeight) {
            DSSettingsCard { DSSettingsRow(title: "Sync new recordings automatically", detail: "New recordings appear on their own.") { DSToggle(label: "Sync new recordings automatically", isOn: .constant(true)) } }
        })
        samples.append(.init("Settings Card", "status-row", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.settingsRowCanvasHeight) {
            DSSettingsCard { DSSettingsRow(title: "Connected", detail: "Last synced 3h ago", status: .connected) { DSButton(title: "Sync now", variant: .secondary) {} } }
        })
        samples.append(.init("Settings Card", "button-row", width: DSGalleryMetrics.narrowCardCanvasWidth, height: DSGalleryMetrics.settingsButtonRowCanvasHeight) {
            DSSettingsCard { DSSettingsRow(title: "Local notes", icon: .objectFolder) { DSButton(title: "View details", variant: .secondary) {} } }
        })
        samples.append(.init("Toolbar Controls", "home", width: DSGalleryMetrics.toolbarControlsCanvasWidth, height: DSButtonSize.xs.height) { DSToolbarControls(toggleSidebar: {}) })
        samples.append(.init("Traffic Lights", "default", width: DSSize.trafficWidth, height: DSSize.iconXs) { DSTrafficLights(native: false) })
        samples.append(.init("Window Top Bar", "note", width: DSGalleryMetrics.contentCanvasWidth, height: DSSize.topBar) { DSWindowTopBar(back: {}).overlay(alignment: .topLeading) {
            DSTrafficLights(native: false).padding(.leading, DSSpace.s200).padding(.top, DSSpace.s250)
        } })
        samples.append(.init("Note Sidebar", "default", width: DSNoteSidebarMetrics.width - DSNoteSidebarMetrics.trailing, height: DSNoteSidebarMetrics.gallerySampleHeight) {
            DSNoteSidebar(date: "Oct 28 · 14:00 – 15:00", recordingLength: "36 min", participants: ["Ellen Parker", "Alex Morgan"])
        })
        samples.append(.init("Note Header", "default", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.noteHeaderCanvasHeight) { DSNoteHeader(title: "Встреча Quarry", date: "Oct 28 · 14:00 – 15:00") })
        samples.append(.init("Note Header", "renaming", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.noteHeaderCanvasHeight) {
            DSNoteHeader(title: "Встреча Quarry", date: "Oct 28 · 14:00 – 15:00", renaming: true, titleDraft: .constant("Встреча Quarry"))
                .environment(\.dsNativeControls, false)
        })
        samples.append(.init("Transcript Utterance", "default", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.transcriptUtteranceCanvasHeight) { DSTranscriptUtterance(speaker: "Speaker 1", initials: "S1", timecode: "00:42", text: "Let’s start with the export.") })
        samples.append(.init("Transcript Utterance", "hover", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.transcriptUtteranceCanvasHeight, state: .hover) { DSTranscriptUtterance(speaker: "Speaker 1", initials: "S1", timecode: "00:42", text: "Let’s start with the export.") })
        samples.append(.init("Popover", "default", width: DSGalleryMetrics.popoverCanvasWidth, height: DSGalleryMetrics.popoverCanvasHeight) { DSPopover { DSRowDescription(text: "Choose a date range.") } })
        for state in [DSControlState.normal, .hover, .open, .focus, .disabled] {
            samples.append(.init("Date Field", state.rawValue, width: DSGalleryMetrics.dateFieldCanvasWidth, height: DSSize.controlMd, state: state) { DSDateField(value: "Sep 1 – Oct 19, 2026") })
        }
        let calendar = DSRangeCalendar.make(timeZone: .gmt)
        let start = calendar.date(from: .init(year: 2026, month: 9, day: 1))!
        let end = calendar.date(from: .init(year: 2026, month: 10, day: 19))!
        samples.append(.init("Date Range Picker", "custom", width: DSGalleryMetrics.datePickerCanvasWidth, height: DSGalleryMetrics.datePickerCanvasHeight) {
            DSDateRangePicker(value: .init(from: start, through: end, calendar: calendar), now: end, calendar: calendar, onApply: { _ in }, onCancel: {})
        })
        samples.append(.init("Error Banner", "database", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.errorBannerCanvasHeight) {
            DSErrorBanner(title: "Cannot open meetings", detail: "SQLite error 5: database is locked", retry: {})
        })
        samples += calendarSamples
        samples += meetingSamples
        return samples
    }
}

/// Debug-only window content: all Since components and states, side by side in both themes.
public struct ComponentGallery: View {
    public init() {}
    public var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: DSSpace.s400) {
                theme(.light)
                theme(.dark)
            }.padding(DSSpace.s400)
        }
    }
    private func sampleRow(_ sample: DSComponentSample) -> some View {
        VStack(alignment: .leading, spacing: DSSpace.s100) {
            Text(sample.id).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
            sample.view.padding(DSSpace.s100).allowsHitTesting(["Date Range Picker", "Menu Button", "Popover"].contains(sample.family))
        }
    }
    private func theme(_ scheme: ColorScheme) -> some View {
        LazyVStack(alignment: .leading, spacing: DSSpace.s300) {
            Text(scheme == .light ? "Light" : "Dark").dsText(.title1)
            VStack(alignment: .leading, spacing: DSSpace.s200) {
                Text("Chips").dsText(.title2)
                ForEach(DSComponentSamples.chipSamples) { sample in sampleRow(sample) }
            }
            ForEach(DSComponentSamples.all.filter { !DSComponentSamples.chipFamilies.contains($0.family) }) { sample in
                sampleRow(sample)
            }
        }.padding(DSSpace.s300).frame(width: DSGalleryMetrics.themeColumnCanvasWidth, alignment: .leading)
            .background(DSColor.bgMain.color).foregroundStyle(DSColor.textPrimary.color)
            .environment(\.colorScheme, scheme)
    }
}
#Preview { ComponentGallery() }


extension DSComponentSamples {
    static var calendarSamples: [DSComponentSample] {
        let start = Date(timeIntervalSince1970: 1_794_218_400)
        let event = CalendarEvent(calendarItemExternalID: "gallery", calendarID: "work", title: "Marketing planning",
            start: start, end: start.addingTimeInterval(3600))
        var samples: [DSComponentSample] = []
        for tone in CalendarTone.allCases {
            samples.append(.init("Calendar Bar", tone.rawValue, width: DSGalleryMetrics.calendarBarCanvasWidth, height: DSGalleryMetrics.calendarBarCanvasHeight) {
                DSCalendarBar(color: tone).frame(height: DSCalendarMetrics.meetingMinimumHeight).padding(DSSpace.s050).background(DSColor.bgMain.color)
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
            samples.append(.init("Coming Up", count == 1 ? "one-day" : "today-and-tomorrow", width: DSGalleryMetrics.contentCanvasWidth,
                height: DSGalleryMetrics.comingUpHeadingCanvasHeight + CGFloat(count) * DSGalleryMetrics.comingUpDayCanvasHeight + CGFloat(count - 1) * DSBorder.hairline) {
                DSUpcomingSection { DSUpcomingDays(days: count == 1 ? [day] : days, now: start, timeZone: .gmt) }
            })
        }
        samples.append(.init("Coming Up", "empty", width: DSGalleryMetrics.contentCanvasWidth,
            height: DSGalleryMetrics.comingUpHeadingCanvasHeight + DSType.body.lineHeight + DSSpace.s250 * 2) {
            DSUpcomingSection { DSUpcomingEmptyRow() }
        })
        samples.append(.init("Coming Up", "connect", width: DSGalleryMetrics.contentCanvasWidth,
            height: DSGalleryMetrics.comingUpHeadingCanvasHeight + DSGalleryMetrics.calendarConnectionCanvasHeight) {
            DSUpcomingSection { DSCalendarSetupRow(access: .notDetermined, allow: {}, openSettings: {}) }
        })
        samples.append(.init("Coming Up", "denied", width: DSGalleryMetrics.contentCanvasWidth,
            height: DSGalleryMetrics.comingUpHeadingCanvasHeight + DSGalleryMetrics.calendarRecoveryCanvasHeight) {
            DSUpcomingSection { DSCalendarRecoveryRow(action: {}) }
        })
        samples.append(.init("Coming Up", "failed", width: DSGalleryMetrics.contentCanvasWidth,
            height: DSGalleryMetrics.comingUpHeadingCanvasHeight + DSGalleryMetrics.calendarConnectionCanvasHeight) {
            DSUpcomingSection { DSCalendarRecoveryRow(title: "Cannot read calendars", detail: "Calendar service is unavailable.", button: "Try again", action: {}) }
        })
        for state in [DSControlState.normal, .hover, .pressed, .focus, .disabled] {
            for on in [false, true] {
                samples.append(.init("Calendar Settings Row", "\(on)-\(state.rawValue)", width: DSGalleryMetrics.contentCanvasWidth, height: DSSettingsMetrics.calendarRowHeight, state: state) {
                    DSCalendarSettingsRow(calendar: .init(id: "work", title: "Work", account: "Google"), enabled: .constant(on))
                })
            }
            for selection in AppAppearance.allCases {
                samples.append(.init("Segmented Control", "\(selection.rawValue)-\(state.rawValue)", width: DSGalleryMetrics.segmentedCanvasWidth, height: DSSize.controlMd, state: state) {
                    DSAppearanceControl(selection: .constant(selection))
                })
            }
            samples.append(.init("Alert Card", state.rawValue, width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.alertRowCanvasHeight, state: state) { DSAlertCard(action: {}) })
        }
        samples.append(.init("Select Value", "time-zone", width: DSGalleryMetrics.wideControlCanvasWidth, height: DSSize.controlMd) {
            DSSelectValue(selection: .constant(""), options: TimeZoneOption.options(at: Date()), label: "Time zone", menuWidth: DSSelectMetrics.timeZoneWidth)
        })
        samples.append(.init("Select Value", "time-format", width: DSGalleryMetrics.compactControlCanvasWidth, height: DSSize.controlMd) {
            DSSelectValue(selection: .constant(TimeFormat.twentyFourHour.rawValue),
                            options: TimeFormat.allCases.map { .init(id: $0.rawValue, title: $0.rawValue) }, label: "Time format")
        })
        for access in CalendarAccess.allCases {
            samples.append(.init("Calendar Setup Row", "\(access)", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.calendarConnectionCanvasHeight) {
                DSCalendarSetupRow(access: access, allow: {}, openSettings: {})
            })
        }
        for title in ["General", "Calendars"] {
            for state in [DSControlState.normal, .hover, .active, .focus] {
                samples.append(.init("Settings Nav Item", "\(title)-\(state.rawValue)", width: DSGalleryMetrics.navigationCanvasWidth, height: DSSize.controlSm, state: state) {
                    DSSettingsNavItem(title: title, icon: title == "General" ? .objectSliders : .objectCalendar)
                })
            }
        }
        return samples
    }
}

extension DSComponentSamples {
    static var meetingSamples: [DSComponentSample] {
        var samples: [DSComponentSample] = []
        for names in [["Ellen Parker"], ["Ellen Parker", "Alex Morgan"], ["Ellen Parker", "Alex Morgan", "Maria Kim", "Alex Green", "Kate Lee"]] {
            samples.append(.init("Avatar Stack", String(names.count), width: DSGalleryMetrics.avatarStackCanvasWidth, height: DSSize.avatar) { DSAvatarStack(names: names) })
        }
        for state in [DSControlState.normal, .selected, .hover, .focus, .disabled] {
            samples.append(.init("Option", state.rawValue, width: DSGalleryMetrics.meetingOptionCanvasWidth, height: DSSize.controlMd, state: state) {
                DSOption(title: "Утренняя планёрка", detail: "09:00", color: .cyan, selected: state == .selected).disabled(state == .disabled)
            })
        }
        for state in ["events", "search", "empty", "loading", "error"] {
            samples.append(.init("Meeting Picker", state, width: DSGalleryMetrics.meetingPickerCanvasWidth, height: state == "loading" ? DSGalleryMetrics.meetingPickerLoadingCanvasHeight : state == "empty" || state == "error" ? DSGalleryMetrics.meetingPickerMessageCanvasHeight : DSGalleryMetrics.meetingPickerOptionsCanvasHeight) {
                DSMeetingPicker(query: .constant(state == "search" ? "Marketing" : ""), loading: state == "loading",
                    message: state == "empty" ? "No meetings found" : state == "error" ? "Cannot read calendars" : nil) {
                    ForEach(0..<3) { index in
                        DSMeetingOption(event: CalendarEvent(calendarItemExternalID: "gallery-meeting-\(index)", calendarID: "work",
                            calendarTitle: "Work", title: ["Утренняя планёрка", "Встреча Quarry", "Кейт и Алекс"][index],
                            start: .distantPast, end: .distantPast.addingTimeInterval(3600), attendees: []),
                            detail: ["09:00 – 10:00 · Work", "14:00 – 15:00 · Work", "16:00 – 17:00 · Work"][index], selected: index == 0)
                    }
                }.environment(\.dsNativeControls, false)
            })
        }
        samples.append(.init("Empty State", "meeting-no-recording", width: DSGalleryMetrics.contentCanvasWidth, height: DSGalleryMetrics.noRecordingCanvasHeight) { DSNoRecordingState(time: "14:00") })
        return samples
    }
}

private struct DSTabsSample: View {
    @State private var selection: NoteTab = .transcript
    var body: some View { DSTabs(selection: $selection) }
}
