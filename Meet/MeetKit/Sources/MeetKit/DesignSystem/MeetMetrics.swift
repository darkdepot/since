import SwiftUI

// Wonder token values. Off-scale geometry is named here once, from components.md / screens.md.
enum MeetSpace {
    static let s025: CGFloat = 2, s050: CGFloat = 4, s075: CGFloat = 6, s100: CGFloat = 8
    static let s125: CGFloat = 10, s150: CGFloat = 12, s200: CGFloat = 16, s250: CGFloat = 20
    static let s300: CGFloat = 24, s400: CGFloat = 32, s600: CGFloat = 48
}
enum MeetSize {
    // size/control (Linear x1.2): sm chips, tabs, sidebar rows; md buttons, menu items, triggers; lg fields.
    static let controlXs: CGFloat = 24, controlSm: CGFloat = 32, controlMd: CGFloat = 36, controlLg: CGFloat = 40
    static let tile: CGFloat = 28, calendarTile: CGFloat = 36
    static let iconXs: CGFloat = 12, iconSm: CGFloat = 14, iconMd: CGFloat = 16, iconLg: CGFloat = 20
    static let toggleWidth: CGFloat = 34, toggleHeight: CGFloat = 20, toggleKnob: CGFloat = 16
    static let toggleSmallWidth: CGFloat = 28, toggleSmallHeight: CGFloat = 16, toggleSmallKnob: CGFloat = 12
    static let avatar: CGFloat = 22, badge: CGFloat = 18, statusDot: CGFloat = 6
    // Body-size tabular "11:59 PM" renders at 74 pt; keep room for both hour formats.
    static let noteRow: CGFloat = 44, noteTime: CGFloat = 80, rowGap: CGFloat = 14
    static let progress: CGFloat = 4
    static let topBar: CGFloat = 42, topBarLeading: CGFloat = 11, trafficWidth: CGFloat = 52
    static let month: CGFloat = 224, presets: CGFloat = 168, day: CGFloat = 32
    static let weekday: CGFloat = 24, popover: CGFloat = 400
}
enum MeetRadius {
    static let xs: CGFloat = 4, sm: CGFloat = 6, card: CGFloat = 7, item: CGFloat = 9
    static let code: CGFloat = 3, panel: CGFloat = 8, window: CGFloat = 16, popover: CGFloat = 14, sheet: CGFloat = 34, full: CGFloat = 9999
}
enum MeetBorder {
    static let hairline: CGFloat = 0.5, thin: CGFloat = 1, focus: CGFloat = 1.5, thick: CGFloat = 2
}
enum MeetMotion {
    static let fast = 0.12, base = 0.2, slow = 0.32
    /// A faster turn reads as faster loading (Emil Kowalski); 0.8 s per turn.
    static let spin = 0.8
    /// Linear project details panel: ~0.25 s, most travel in the first 60 ms.
    static let panel = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.25)
    /// The app sidebar and everything beside it (`MeetSidebarMotion`): slow, fast, slow
    /// over the same 0.25 s, so the first frame moves a few points, not a third of the way.
    static let sidebarCurve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.42, y: 0), endControlPoint: UnitPoint(x: 0.58, y: 1))
    static let sidebarDuration = 0.25
    static let disabledOpacity = 0.4
    /// Copy confirmation: the copy → check swap settles without overshoot. A click applies no
    /// force, so no bounce (Apple Fluid Interfaces); bounce is kept for drag releases only.
    static let confirm = Animation.spring(duration: 0.3, bounce: 0)
    static let confirmGlyphScale = 0.6
    /// Blur that bridges the two glyphs of a swap so it reads as one morph.
    static let confirmGlyphBlur: CGFloat = 2
    /// Hover: on instantly, off with a short fade (Linear). Pointer sweeps never lag behind.
    static let hoverOut = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.15)
    /// Press: buttons shrink a touch on mouse-down and spring back on release.
    static let pressScale = 0.97
    static let pressIn = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.1)
    static let pressOut = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)
    /// Toggle knob and counters: short, critically damped.
    static let toggle = Animation.snappy(duration: 0.2)
    static let count = Animation.snappy(duration: 0.25)
    /// Errors and banners arrive: fade in and settle 4 pt down into place, 200 ms strong ease-out.
    /// They leave at once (the user has moved on). Reduce Motion: the fade only.
    static let arrive = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.2)
    static let arriveOffset: CGFloat = -4
    /// Popovers and menus grow from their trigger's edge: 0.97 → 1 with a fade, 150 ms strong
    /// ease-out; they close with a 100 ms fade (exit faster than entry). Reduce Motion: fade only.
    static let popIn = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.15)
    static let popScale = 0.97
    static let popOut = 0.1
    /// Undo toast: in on a critically damped spring (0.35 s), out in 0.2 s through the same edge.
    static let toastIn = Animation.spring(duration: 0.35, bounce: 0)
    static let toastOut = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.2)
    /// List changes the owner caused (a triaged Inbox row leaves, a promise moves group):
    /// rows slide to their new places while a leaving row fades, 200 ms snappy.
    static let listChange = Animation.snappy(duration: 0.2)
    /// Inbox zero arrival: the icon and line fade in while rising 6 pt, 300 ms, once.
    static let caughtUp = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.3)
    static let caughtUpRise: CGFloat = 6
}
enum MeetLayout {
    static let windowWidth: CGFloat = 1280, windowHeight: CGFloat = 820
    static let minimumWidth: CGFloat = 960, minimumHeight: CGFloat = 640
    static let content: CGFloat = 805, sidebar: CGFloat = 216
    static let emptyTop: CGFloat = 64, bodyWidth: CGFloat = 400
    static let sectionHeadingGap: CGFloat = 14
    static let pageGutter: CGFloat = 48, feedGap: CGFloat = 36, utteranceGap: CGFloat = 24
    static let sidebarTopGap: CGFloat = 18, sectionTop: CGFloat = 22
    static let noteDetailsLabel: CGFloat = 88, transcriptEmptyTop: CGFloat = 96, sidebarItemGap: CGFloat = 1
    static let noteTop: CGFloat = 32, pageTop: CGFloat = 64, pageBottom: CGFloat = 72
    static let shadowRadius: CGFloat = 40, shadowY: CGFloat = 16
}

// Coming up geometry from Wonder; date block is distinct from control sizing.
enum MeetCalendarMetrics {
    static let barWidth: CGFloat = 3
    static let dayWidth: CGFloat = 160, dayNumberWidth: CGFloat = 36
    static let dayVerticalInset: CGFloat = 18
    static let meetingMinimumHeight: CGFloat = 42, meetingGap: CGFloat = 14
}

// Floating recording controls and plates, Wonder 01–04 and 06–07.
enum MeetRecordingMetrics {
    static let reminderWidth: CGFloat = 360, reminderHeight: CGFloat = 64
    static let switchWidth: CGFloat = 400, switchHeight: CGFloat = 84
    static let reminderLeading: CGFloat = 15, reminderTrailing: CGFloat = 13
    static let recordingStripe: CGFloat = 58
    static let questionHeight: CGFloat = 82, questionStripe: CGFloat = 56
    static let keepWidth: CGFloat = 58, stopWidth: CGFloat = 72
    static let recordWidth: CGFloat = 85, stopAndRecordWidth: CGFloat = 143
    static let capsuleWidth: CGFloat = 42, endInset: CGFloat = 9
    static let barGap: CGFloat = 3, pauseBarWidth: CGFloat = 3
    static let pageWidth: CGFloat = 12.5, pageHeight: CGFloat = 14.5
    static let lineInset: CGFloat = 3, firstLine: CGFloat = 7, lastLine: CGFloat = 5
}

enum MeetHomeMetrics {
    static let icon: CGFloat = 18, iconSlot: CGFloat = 20
    static let rowGap: CGFloat = 10
    static let avatar: CGFloat = 20, avatarLimit = 3
    static let avatarRing: CGFloat = 1.5
}

// Preview-only canvas expectations. Fixed controls use their own component metrics.
// Unsized/intrinsic samples have explicit canvases, never equal-valued roles from another UI.
enum MeetGalleryMetrics {
    static let compactControlCanvasWidth: CGFloat = 120, wideControlCanvasWidth: CGFloat = 180
    static let pairedControlCanvasWidth: CGFloat = 64, groupCanvasWidth: CGFloat = 300
    static let dateFieldCanvasWidth: CGFloat = 240, segmentedCanvasWidth: CGFloat = 280, themeColumnCanvasWidth: CGFloat = 760
    static let contentCanvasWidth: CGFloat = 700, narrowCardCanvasWidth: CGFloat = 640, navigationCanvasWidth: CGFloat = 200
    static let keycapTextCanvasWidth: CGFloat = 32, keycapNavigationCanvasWidth: CGFloat = 36, keycapEnterCanvasWidth: CGFloat = 24
    static let statusIndicatorCanvasWidth: CGFloat = 180, statusIndicatorCanvasHeight: CGFloat = 24
    static let progressCanvasHeight: CGFloat = 32, sectionHeaderCanvasHeight: CGFloat = 18
    static let emptyCanvasHeight: CGFloat = 82, emptyIconCanvasHeight: CGFloat = 82, emptyActionCanvasHeight: CGFloat = 110
    static let settingsRowCanvasHeight: CGFloat = 78, alertRowCanvasHeight: CGFloat = 98, settingsButtonRowCanvasHeight: CGFloat = 68
    static let noteHeaderCanvasHeight: CGFloat = 212
    static let transcriptUtteranceCanvasHeight: CGFloat = 52, popoverCanvasWidth: CGFloat = 400, popoverCanvasHeight: CGFloat = 32
    static let datePickerCanvasWidth: CGFloat = 656, datePickerCanvasHeight: CGFloat = 320, errorBannerCanvasHeight: CGFloat = 72
    static let calendarBarCanvasWidth: CGFloat = 12
    static let calendarBarCanvasHeight = MeetCalendarMetrics.meetingMinimumHeight + MeetSpace.s050 * 2
    static let calendarSettingsRowCanvasHeight: CGFloat = 56, segmentedCanvasHeight: CGFloat = 40
    static let calendarConnectionCanvasHeight: CGFloat = 78, calendarRecoveryCanvasHeight: CGFloat = 98
    static let toolbarControlsCanvasWidth: CGFloat = 54
    static let avatarStackCanvasWidth: CGFloat = 160
    static let meetingOptionCanvasWidth: CGFloat = 380
    static let meetingPickerCanvasWidth: CGFloat = 400, meetingPickerLoadingCanvasHeight: CGFloat = 98
    static let meetingPickerMessageCanvasHeight: CGFloat = 102, meetingPickerOptionsCanvasHeight: CGFloat = 216
    static let noRecordingCanvasHeight: CGFloat = 134
    /// Delete confirmation dialog: padding, title, gap, a three-line message, gap and the buttons.
    static let documentDialogCanvasHeight = MeetSpace.s250 * 2 + MeetType.bodyStrong.lineHeight + MeetSpace.s075
        + MeetType.footnote.lineHeight * 3 + MeetSpace.s200 + MeetSize.controlMd
    static let comingUpHeadingCanvasHeight = MeetType.title2.lineHeight + MeetLayout.sectionHeadingGap
    static let comingUpDayCanvasHeight = MeetCalendarMetrics.meetingMinimumHeight + MeetCalendarMetrics.dayVerticalInset * 2
}

extension MeetSpace {
    static let docH1Top: CGFloat = 24, docH2Top: CGFloat = 20, docH3Top: CGFloat = 16
    static let docHeadingBottom: CGFloat = 8, docParagraph: CGFloat = 12, docListIndent: CGFloat = 24
    static let docContentTop: CGFloat = 20, docFooterTop: CGFloat = 32, docFooterGap: CGFloat = 12
}

// Document marker and inline-chip roles from the Notes reference.
extension MeetSpace {
    static let docListItem: CGFloat = 8, docBulletColumn: CGFloat = 20, docOrderedColumn: CGFloat = 14
    static let docMarkerGap: CGFloat = 6, docBulletLeading: CGFloat = 5, docTaskColumn: CGFloat = 24
    // Linear inline code: 0.5 / 3.5 inset; link chip: 1.5 / 3 leading / 4.5 trailing (measured 19.11.2026).
    static let docChipHorizontal: CGFloat = 3.5, docChipVertical: CGFloat = 0.5
    static let docLinkLeading: CGFloat = 3, docLinkTrailing: CGFloat = 4.5, docLinkIconGap: CGFloat = 4
}
extension MeetSize {
    static let docBullet: CGFloat = 4, docCheckbox: CGFloat = 14, docLinkChip: CGFloat = 23
}

extension MeetSpace {
    static let docQuoteIndent: CGFloat = 16, docQuoteInset: CGFloat = 0, docMarkerLeading: CGFloat = 0
    static let docCodeHorizontal: CGFloat = 16, docCodeLabelTop: CGFloat = 8, docCodeLabelGap: CGFloat = 4
    static let docCodePlainTop: CGFloat = 12, docCodeBottom: CGFloat = 12, docCodeAfter: CGFloat = 12
    static let docTableHorizontal: CGFloat = 12, docTableVertical: CGFloat = 8
    static let docTableBefore: CGFloat = 0, docTableAfter: CGFloat = 12, docRuleGap: CGFloat = 24
}
extension MeetSize {
    static let docCodeLine: CGFloat = 21, docCheckmark: CGFloat = 10
}
extension MeetBorder {
    static let docChecked: CGFloat = 0, docCheckmark: CGFloat = 1.25
}

// Summary display-only footnotes and unloaded image placeholders (Wonder).
extension MeetSpace {
    static let docFootnoteBaseline: CGFloat = 8, docFootnoteTop: CGFloat = 16, docFootnoteRuleGap: CGFloat = 12
    static let docFootnoteColumn: CGFloat = 20, docFootnoteGap: CGFloat = 4
    static let docImageCaption: CGFloat = 8, docImageAfter: CGFloat = 12
}
extension MeetSize {
    static let iconXl: CGFloat = 24, docImageHeight: CGFloat = 240
}
