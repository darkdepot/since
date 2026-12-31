// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SinceKit",
    platforms: [.macOS("27.0")],
    products: [.library(name: "SinceKit", targets: ["SinceKit"])],
    dependencies: [
        .package(name: "SinceEngine", path: "../.."),
        .package(url: "https://github.com/pointfreeco/sqlite-data", exact: "1.12.1"),
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.0"),
        .package(path: "Vendor/swift-markdown-engine")
    ],
    targets: [
        .target(name: "SinceKit", dependencies: [
            .product(name: "SQLiteData", package: "sqlite-data"),
            .product(name: "GRDB", package: "GRDB.swift"),
            .product(name: "MarkdownEngine", package: "swift-markdown-engine"),
            .product(name: "SinceCore", package: "SinceEngine"),
            .product(name: "SinceCapture", package: "SinceEngine"),
            .product(name: "SinceMeetings", package: "SinceEngine"),
            .product(name: "SinceAnalysis", package: "SinceEngine"),
            .product(name: "SinceModels", package: "SinceEngine")
        ], resources: [.process("Resources")]),
        .testTarget(name: "SinceKitTests", dependencies: ["SinceKit", .product(name: "GRDB", package: "GRDB.swift")], resources: [.copy("Fixtures")])
    ]
)
