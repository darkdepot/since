// swift-tools-version: 6.1
import PackageDescription

var dependencies: [Package.Dependency] = []
var targets: [Target] = [
    .target(name: "SinceCore"),
    .testTarget(name: "SinceCoreTests", dependencies: ["SinceCore"])
]
var products: [Product] = [.library(name: "SinceCore", targets: ["SinceCore"])]
#if os(macOS)
dependencies.append(.package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.0"))
#if compiler(>=6.2)
dependencies.append(.package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5", traits: ["Diarizer"]))
#else
dependencies.append(.package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5"))
#endif
for name in ["SinceCapture", "SinceMeetings", "SinceAnalysis", "SinceModels"] {
    products.append(.library(name: name, targets: [name]))
}
targets += [
    .target(name: "SinceModels", dependencies: ["SinceCore"]),
    .testTarget(name: "SinceModelsTests", dependencies: ["SinceModels", "SinceCore", "SinceAnalysis"]),
    .target(name: "SinceMeetings", dependencies: ["SinceCore", .product(name: "GRDB", package: "GRDB.swift")]),
    .target(name: "SinceCaptureHAL"),
    .target(name: "SinceCapture", dependencies: ["SinceCore", "SinceMeetings", "SinceCaptureHAL"]),
    .target(name: "SinceAnalysis", dependencies: ["SinceCore", "SinceMeetings", .product(name: "FluidAudio", package: "FluidAudio")]),
    .testTarget(name: "SinceEngineTests", dependencies: [
        "SinceCore", "SinceCaptureHAL", "SinceCapture", "SinceMeetings", "SinceAnalysis", .product(name: "GRDB", package: "GRDB.swift")
    ])
]
#endif

let package = Package(
    name: "SinceEngine",
    platforms: [.macOS("27.0")],
    products: products,
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
