import SwiftUI
import AppKit
import CoreText

enum DSTypography {
    static let fontName = "InterVariable"
    static let bundle = Bundle.module
    static let weightAxis: UInt32 = 0x77676874 // OpenType wght
    static let registered: Bool = {
        guard let url = bundle.url(forResource: "InterVariable", withExtension: "ttf") else { return false }
        var error: Unmanaged<CFError>?
        let success = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        if let error { _ = error.takeRetainedValue() }
        return success || NSFont(name: fontName, size: 14) != nil
    }()
    static func font(size: CGFloat, weight: CGFloat, italic: Bool = false) -> CTFont {
        _ = registered
        let attributes: [CFString: Any] = [kCTFontNameAttribute: fontName,
            kCTFontVariationAttribute: [NSNumber(value: weightAxis): NSNumber(value: Double(weight))]]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        if italic {
            var matrix = CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0)
            return CTFontCreateWithFontDescriptor(descriptor, size, &matrix)
        }
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }
    static let monoFontName = "GeistMono-Regular"
    static let monoRegistered: Bool = {
        guard let url = bundle.url(forResource: "GeistMonoVariable", withExtension: "ttf") else { return false }
        var error: Unmanaged<CFError>?
        let success = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        if let error { _ = error.takeRetainedValue() }
        return success || NSFont(name: monoFontName, size: DSType.docCode.size) != nil
    }()
    static func monoFont(size: CGFloat) -> NSFont {
        _ = monoRegistered
        return NSFont(name: monoFontName, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }
    static func naturalLineHeight(size: CGFloat, weight: CGFloat = 400) -> CGFloat {
        let value = font(size: size, weight: weight)
        return CTFontGetAscent(value) + CTFontGetDescent(value) + CTFontGetLeading(value)
    }
}

// Type and weight tokens (Linear x1.2 scale).
enum DSWeight {
    static let light: CGFloat = 300, regular: CGFloat = 450, medium: CGFloat = 500, semibold: CGFloat = 600
}
// Reading content is 16-18; footnote = type/label (UI labels 14), caption = type/meta (times, dates 13).
enum DSType: String, CaseIterable {
    case title1 = "Title 1 · H1", title2 = "Title 2 · H2", title3 = "Title 3 · H3"
    case bodyLarge = "Body Large", body = "Body", bodyStrong = "Body Strong"
    case footnote = "Footnote", footnoteStrong = "Footnote Strong · Label"
    case caption = "Caption", captionStrong = "Caption Strong", captionTabular = "Caption Tabular"
    case micro = "Micro", numeral = "Numeral", initials = "Initials", initialsSm = "Initials Sm"
    var size: CGFloat {
        switch self {
        case .title1, .numeral: 28
        case .title2: 22
        case .title3, .bodyLarge: 18
        case .body, .bodyStrong: 16
        case .footnote, .footnoteStrong: 14
        case .caption, .captionStrong, .captionTabular: 13
        case .micro: 11
        case .initials: 9
        case .initialsSm: 8
        }
    }
    var lineHeight: CGFloat {
        switch self {
        case .title1, .numeral: 36
        case .title2: 28
        case .title3, .bodyLarge: 28
        case .body, .bodyStrong: 24
        case .footnote, .footnoteStrong: 20
        case .caption, .captionStrong, .captionTabular: 18
        case .micro: 14
        case .initials: 12
        case .initialsSm: 10
        }
    }
    var weight: CGFloat {
        switch self {
        case .title1, .title2, .title3, .initials, .initialsSm: DSWeight.semibold
        case .bodyStrong, .footnoteStrong, .captionStrong, .micro: DSWeight.medium
        case .numeral: DSWeight.light
        default: DSWeight.regular
        }
    }
    var tabularDigits: Bool { self == .captionTabular }
    var tracking: CGFloat {
        switch self {
        case .title1, .numeral: -0.588
        case .title2: -0.396
        case .title3, .bodyLarge: -0.252
        case .body, .bodyStrong: -0.176
        case .footnote, .footnoteStrong: -0.08
        case .caption, .captionStrong, .captionTabular: -0.04
        default: 0
        }
    }
}
/// Fonts and line metrics resolved once per style. Building CTFonts and an
/// NSLayoutManager inside every Text body cost ~80 µs per Text (measured 2026-11-09).
struct DSResolvedText {
    let font: Font
    let extraLeading: CGFloat
    private static func resolve(_ style: DSType, weight: CGFloat) -> DSResolvedText {
        let ctFont = DSTypography.font(size: style.size, weight: weight)
        // SwiftUI uses AppKit's rounded line box, not the fractional CoreText sum.
        let natural = NSLayoutManager().defaultLineHeight(for: ctFont as NSFont)
        let font = Font(ctFont)
        return DSResolvedText(font: style.tabularDigits ? font.monospacedDigit() : font,
                                extraLeading: max(0, style.lineHeight - natural))
    }
    private static let table = Dictionary(uniqueKeysWithValues: DSType.allCases.map { ($0, resolve($0, weight: $0.weight)) })
    static let bodySemibold = resolve(.body, weight: DSWeight.semibold)
    static func of(_ style: DSType) -> DSResolvedText { table[style]! }
}
private struct DSTextStyle: ViewModifier {
    let style: DSType
    var semiboldBody = false
    func body(content: Content) -> some View {
        let resolved = semiboldBody ? DSResolvedText.bodySemibold : DSResolvedText.of(style)
        content.font(resolved.font)
            .tracking(style.tracking).lineSpacing(resolved.extraLeading).padding(.vertical, resolved.extraLeading / 2)
    }
}
extension View {
    func dsText(_ style: DSType) -> some View { modifier(DSTextStyle(style: style)) }
    func dsBodySemibold() -> some View { modifier(DSTextStyle(style: .body, semiboldBody: true)) }
}

// type/doc/* tokens. Document typography is independent of UI labels.
struct DSDocumentType: Hashable {
    let size: CGFloat
    let lineHeight: CGFloat
    let weight: CGFloat
    let tracking: CGFloat
}
extension DSType {
    var documentType: DSDocumentType {
        DSDocumentType(size: size, lineHeight: lineHeight, weight: weight, tracking: tracking)
    }
    static let docTitle = DSDocumentType(size: 24, lineHeight: 32, weight: 600, tracking: -0.456)
    static let docCodeLabel = DSDocumentType(size: 13, lineHeight: 18, weight: 400, tracking: 0)
    static let docLabel = DSDocumentType(size: 14, lineHeight: 20, weight: 400, tracking: -0.13)
    static let docBody = DSDocumentType(size: 16, lineHeight: 24, weight: 400, tracking: -0.176)
    static let docH1 = DSDocumentType(size: 20, lineHeight: 28, weight: 600, tracking: -0.34)
    static let docH2 = DSDocumentType(size: 18, lineHeight: 24, weight: 600, tracking: -0.252)
    static let docH3 = DSDocumentType(size: 16, lineHeight: 24, weight: 600, tracking: -0.176)
    static let docCode = DSDocumentType(size: 14, lineHeight: 20, weight: 400, tracking: 0)
}

/// Document styles resolved once, like `MeetResolvedText`: a CTFont and an
/// NSLayoutManager per Text body cost ~80 µs (avatar initials, person titles).
@MainActor enum DSDocumentResolvedText {
    private struct Key: Hashable { let style: DSDocumentType; let italic: Bool }
    private static var table: [Key: DSResolvedText] = [:]
    static func of(_ style: DSDocumentType, italic: Bool = false) -> DSResolvedText {
        let key = Key(style: style, italic: italic)
        if let hit = table[key] { return hit }
        let font = DSTypography.font(size: style.size, weight: style.weight, italic: italic)
        let resolved = DSResolvedText(font: Font(font),
            extraLeading: max(0, style.lineHeight - NSLayoutManager().defaultLineHeight(for: font as NSFont)))
        table[key] = resolved
        return resolved
    }
}
private struct DSDocumentTextStyle: ViewModifier {
    let style: DSDocumentType
    var italic = false
    func body(content: Content) -> some View {
        let resolved = DSDocumentResolvedText.of(style, italic: italic)
        content.font(resolved.font).tracking(style.tracking).lineSpacing(resolved.extraLeading).padding(.vertical, resolved.extraLeading / 2)
    }
}
extension View {
    func dsDocumentText(_ style: DSDocumentType, italic: Bool = false) -> some View {
        modifier(DSDocumentTextStyle(style: style, italic: italic))
    }
}
