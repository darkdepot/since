// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MeetKit",
    platforms: [.macOS("27.0")],
    products: [.library(name: "MeetKit", targets: ["MeetKit"])],
    dependencies: [
        .package(name: "Whispr", path: "../.."),
        .package(url: "https://github.com/pointfreeco/sqlite-data", exact: "1.12.1"),
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.0"),
        .package(path: "Vendor/swift-markdown-engine")
    ],
    targets: [
        .target(name: "MeetKit", dependencies: [
            .product(name: "SQLiteData", package: "sqlite-data"),
            .product(name: "GRDB", package: "GRDB.swift"),
            .product(name: "MarkdownEngine", package: "swift-markdown-engine"),
            .product(name: "WhisprCore", package: "Whispr"),
            .product(name: "WhisprCapture", package: "Whispr"),
            .product(name: "WhisprMeetings", package: "Whispr"),
            .product(name: "WhisprAnalysis", package: "Whispr"),
            .product(name: "WhisprModels", package: "Whispr")
        ], resources: [.process("Resources")]),
        .testTarget(name: "MeetKitTests", dependencies: ["MeetKit", .product(name: "GRDB", package: "GRDB.swift")], resources: [.copy("Fixtures")])
    ]
)
