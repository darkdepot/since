import Foundation
import Testing

@Test func onlyModelPreparationLibraryUsesNetworkAPIs() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
    // Include macOS-only targets in this check even when it runs in Linux CI.
    let declarations = try NSRegularExpression(pattern: #"\.target\(\s*name:\s*"([^"]+)""#)
    let targets = declarations.matches(in: manifest, range: NSRange(manifest.startIndex..., in: manifest)).map {
        (manifest as NSString).substring(with: $0.range(at: 1))
    }
    let tokens = try NSRegularExpression(pattern: #"\b(URLSession\w*|URLRequest|NSURLSession\w*|NSURLConnection|NWConnection\w*|NWBrowser|NWListener|CFHTTP\w*|CFStreamCreatePairWithSocket\w*|getaddrinfo|socket)\b|\bimport\s+(Network|FoundationNetworking)\b|Data\(contentsOf:\s*URL\(string:"#)
    #expect(targets.contains("WhisprModels") && targets.contains("WhisprAnalysis"))
    for target in targets where target != "WhisprModels" {
        let folder = root.appendingPathComponent("Sources").appendingPathComponent(target)
        let entries = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        for case let file as URL in entries where ["swift", "c", "h", "m", "mm"].contains(file.pathExtension) {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(tokens.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) == nil, "\(target)/\(file.lastPathComponent)")
        }
    }
}
