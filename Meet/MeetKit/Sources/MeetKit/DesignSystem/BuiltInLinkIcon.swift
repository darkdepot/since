import Foundation

/// Bundled link brands. Matching is pure and must precede any favicon lookup.
struct BuiltInLinkIcon: Equatable, Sendable {
    let name: String
    let domains: [String]
    var pathSegment: String? = nil
    var exactHost = false
    var hex: String? = nil // nil means an original-color PNG
    var darkBacking = false
    var lightBacking = false

    var assetName: String { "brand-" + name }
    func hasBacking(dark: Bool) -> Bool { dark ? darkBacking : lightBacking }

    static let all: [Self] = [
        .init(name: "linear", domains: ["linear.app"], hex: "#5E6AD2"),
        .init(name: "figma", domains: ["figma.com"], hex: "#F24E1E"),
        .init(name: "github", domains: ["github.com"], hex: "#181717", darkBacking: true),
        .init(name: "notion", domains: ["notion.so", "notion.com"], hex: "#000000", darkBacking: true),
        .init(name: "googledocs", domains: ["docs.google.com"], pathSegment: "document", hex: "#4285F4"),
        .init(name: "googlesheets", domains: ["docs.google.com"], pathSegment: "spreadsheets", hex: "#34A853", lightBacking: true),
        .init(name: "googleslides", domains: ["docs.google.com"], pathSegment: "presentation", hex: "#FBBC04", lightBacking: true),
        .init(name: "googledrive", domains: ["drive.google.com"], hex: "#4285F4"),
        .init(name: "googlemeet", domains: ["meet.google.com"], hex: "#00897B"),
        .init(name: "zoom", domains: ["zoom.us", "zoom.com"], hex: "#0B5CFF", darkBacking: true),
        .init(name: "vercel", domains: ["vercel.com"], hex: "#000000", darkBacking: true),
        .init(name: "supabase", domains: ["supabase.com"], hex: "#3FCF8E", lightBacking: true),
        .init(name: "railway", domains: ["railway.com", "railway.app"], exactHost: true, hex: "#0B0D0E", darkBacking: true),
        .init(name: "claude", domains: ["claude.ai", "claude.com"], hex: "#D97757", lightBacking: true)
    ]

    static func normalizedHost(_ host: String) -> String {
        let lower = host.lowercased()
        return lower.hasSuffix(".") ? String(lower.dropLast()) : lower
    }

    static func match(_ url: URL) -> Self? {
        guard let rawHost = url.host else { return nil }
        let host = normalizedHost(rawHost)
        let first = url.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().first.map(String.init)
        return all.first { icon in
            icon.domains.contains { domain in
                host == domain || (!icon.exactHost && host.hasSuffix("." + domain))
            } && (icon.pathSegment == nil || icon.pathSegment == first)
        }
    }
}
