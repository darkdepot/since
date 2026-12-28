// swift-tools-version: 5.9
import PackageDescription

// Vendored copy of nodes-app/swift-markdown-engine 0.15.0
// (revision f762ab7ec17472e6d3f3b652b97c747e507c66ec), core MarkdownEngine target only.
// Local changes are listed in VENDORED.md.
let package = Package(
    name: "MarkdownEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MarkdownEngine", targets: ["MarkdownEngine"]),
    ],
    targets: [
        .target(
            name: "MarkdownEngine",
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),
    ]
)
