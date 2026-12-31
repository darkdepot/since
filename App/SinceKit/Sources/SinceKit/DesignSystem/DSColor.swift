// Color tokens (Linear-inspired palette).
import SwiftUI
import AppKit

enum MeetColor: String, CaseIterable {
    case accentDefault = "accent/default"
    case accentTint = "accent/tint"
    case avatarSandFg = "avatar/sand-fg"
    case avatarSelfBg = "avatar/self-bg"
    case avatarSelfFg = "avatar/self-fg"
    case avatarSlateBg = "avatar/slate-bg"
    case bgActive = "bg/active"
    case bgHover = "bg/hover"
    case bgMain = "bg/main"
    case bgNavActive = "bg/nav-active"
    case bgSidebar = "bg/sidebar"
    case bgSurface = "bg/surface"
    case borderStrong = "border/strong"
    case chipBg = "chip/bg"
    case chipHover = "chip/hover"
    case codeBg = "code/bg"
    case borderSubtle = "border/subtle"
    case borderTertiary = "border/tertiary"
    case buttonPrimaryBg = "button/primary-bg"
    case buttonPrimaryFg = "button/primary-fg"
    case calendarCyan = "calendar/cyan"
    case calendarGreen = "calendar/green"
    case calendarPurple = "calendar/purple"
    case focusRing = "focus/ring"
    case glassBorder = "glass/border"
    case glassSheet = "glass/sheet"
    case overlayScrim = "overlay/scrim"
    case searchHighlight = "search/highlight"
    case shadowPopover = "shadow/popover"
    case statusError = "status/error"
    case statusInfo = "status/info"
    case statusSuccess = "status/success"
    case statusWarning = "status/warning"
    case tagGreenBg = "tag/green-bg"
    case textBody = "text/body"
    case textFaint = "text/faint"
    case textPrimary = "text/primary"
    case textSecondary = "text/secondary"
    case textTertiary = "text/tertiary"
    case toggleOff = "toggle/off"
    case toggleOn = "toggle/on"
    case avatarUnknownBg = "avatar/unknown-bg"
    case bgNeutral = "bg/neutral"
    case bgWindow = "bg/window"
    case borderCard = "border/card"
    case calendarBlue = "calendar/blue"
    case shadowPopoverKey = "shadow/popover-key"
    case textDisabled = "text/disabled"
    case toggleKnob = "toggle/knob"
    case borderPanel = "border/panel"
    case buttonPrimaryHover = "button/primary-hover"
    case buttonRecordBg = "button/record-bg"
    case buttonRecordFg = "button/record-fg"
    case buttonRecordHover = "button/record-hover"
    case shadowPanel = "shadow/panel"
    case textError = "text/error"
    case textAccent = "text/accent"
    case buttonDestructiveBg = "button/destructive-bg"

    var pair: (light: String?, dark: String?) {
        switch self {
        case .accentDefault: ("#6d78d5", "#5e6ad2")
        case .accentTint: ("#6d78d540", "#5e6ad240")
        case .avatarSandFg: ("#ffffff", "#ffffff")
        case .avatarSelfBg: ("#1b1b1b", "#ffffff")
        case .avatarSelfFg: ("#ffffff", "#121213")
        case .avatarSlateBg: ("#95a2b3", "#95a2b3")
        case .bgActive: ("#ececed", "#2c2d2f")
        case .bgHover: ("#f3f3f3", "#232325")
        case .bgMain: ("#f9f9fa", "#121213")
        case .bgNavActive: ("#e1e1e2", "#232325")
        case .bgSidebar: ("#efeff0", "#09090a")
        case .bgSurface: ("#ffffff", "#1a1a1b")
        case .borderStrong: ("#e2e2e2", "#2c2d2f")
        case .chipBg: ("#e9e9ea", "#161617")
        case .chipHover: ("#e5e5e6", "#17181a")
        case .codeBg: ("#092c780d", "#ffffff13")
        case .borderSubtle: ("#f1f1f1", "#ffffff15")
        case .borderTertiary: ("#d3d3d3", "#3c3d40")
        case .buttonPrimaryBg: ("#656fc5", "#5e6ad2")
        case .buttonPrimaryFg: ("#fffeff", "#fffeff")
        case .calendarCyan: ("#26b5ce", "#26b5ce")
        case .calendarGreen: ("#4cb782", "#4cb782")
        case .calendarPurple: ("#bb87fc", "#bb87fc")
        case .focusRing: ("#6d78d5", "#5e69d1")
        case .glassBorder: ("#e8e8e8", "#3c3d40")
        case .glassSheet: ("#ffffff", "#212122")
        case .overlayScrim: ("#00000033", "#00000066")
        case .searchHighlight: ("#6d78d566", "#5e69d166")
        case .shadowPopover: ("#0000001a", "#00000020")
        case .statusError: ("#eb5757", "#eb5757")
        case .statusInfo: ("#4ea7fc", "#4ea7fc")
        case .statusSuccess: ("#26a644", "#41ba56")
        case .statusWarning: ("#d8a900", "#ffd300")
        case .tagGreenBg: ("#4cb78240", "#4cb78240")
        case .textBody: ("#2f2f31", "#e3e4e6")
        case .textFaint: ("#c7c7cc", "#3e3e44")
        case .textPrimary: ("#1b1b1b", "#ffffff")
        case .textSecondary: ("#5c5c5e", "#959597")
        case .textTertiary: ("#737374", "#818283")
        case .toggleOff: ("#909091", "#707172") // Darker than #cdcdcd (which had 1.59 contrast on white).
        case .toggleOn: ("#6d78d5", "#5e6ad2")
        case .avatarUnknownBg: ("#e5e5e6", nil)
        case .bgNeutral: ("#f0f0f0", nil)
        case .bgWindow: ("#ffffff", nil)
        case .borderCard: ("#00000016", nil)
        case .calendarBlue: ("#4ea7fc", nil)
        case .shadowPopoverKey: ("#0000000a", nil)
        case .textDisabled: ("#a0a0a2", "#565759")
        case .toggleKnob: ("#fffeff", nil)
        case .borderPanel: ("#e2e2e2", "#212224")
        case .buttonPrimaryHover: ("#5560b3", "#5560bf")
        case .buttonRecordBg: ("#212122", "#ffffff")
        case .buttonRecordFg: ("#ffffff", "#121213")
        case .buttonRecordHover: ("#2f2f31", "#e3e4e6")
        case .shadowPanel: ("#0000000a", "#0000004d")
        // Readable AA text on page, card and menu; the error and accent glyphs keep status/error and accent/default.
        case .textError: ("#c54949", "#eb5757")
        case .textAccent: ("#626cc0", "#6f7ad7")
        case .buttonDestructiveBg: ("#ca4b4b", "#ca4b4b")
        }
    }

    func hex(dark: Bool) -> String? {
        if self == .calendarBlue && dark { return pair.light }
        if self == .toggleKnob && dark { return MeetColor.textPrimary.pair.dark }
        if self == .avatarUnknownBg && dark { return MeetColor.bgHover.pair.dark }
        return dark ? pair.dark : pair.light
    }

    /// One dynamic Color per role, built once. A new NSColor (and a hex parse per resolve)
    /// on every access made every Color unequal, so SwiftUI re-rendered leaves needlessly.
    var color: Color { Self.colors[self]! }
    private static let colors: [MeetColor: Color] = Dictionary(uniqueKeysWithValues: allCases.map { role in
        // Unpaired legacy roles have no invented opposite-theme color.
        let light = role.hex(dark: false).map(nsColor(hex:)) ?? .clear
        let dark = role.hex(dark: true).map(nsColor(hex:)) ?? .clear
        return (role, Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }))
    })

    // Derived layer roles outside the base palette tokens.
    static var noteScrollEdge: Color { bgMain.color }
    static let sidebarHover: Color = dynamicColor(light: "#e1e1e2", dark: "#232325")
    static let sidebarSelected: Color = dynamicColor(light: "#d3d3d3", dark: "#2c2d2f")

    private static func dynamicColor(light: String, dark: String) -> Color {
        let lightColor = nsColor(hex: light)
        let darkColor = nsColor(hex: dark)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkColor : lightColor
        })
    }

    static func nsColor(hex: String) -> NSColor {
        let digits = String(hex.dropFirst())
        let value = UInt64(digits, radix: 16)!
        let rgba = digits.count == 8 ? value : (value << 8) | 255
        return NSColor(srgbRed: CGFloat((rgba >> 24) & 255) / 255,
            green: CGFloat((rgba >> 16) & 255) / 255, blue: CGFloat((rgba >> 8) & 255) / 255,
            alpha: CGFloat(rgba & 255) / 255)
    }
}

// Theme-independent system colors from tokens.json/systemColor.
enum MeetSystemColor: String, CaseIterable {
    case trafficClose = "#ff5f57", trafficMinimize = "#febc2e", trafficZoom = "#28c840"
    var color: Color { Color(nsColor: MeetColor.nsColor(hex: rawValue)) }
}
