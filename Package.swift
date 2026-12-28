// swift-tools-version: 6.1
import PackageDescription

var dependencies: [Package.Dependency] = []
var targets: [Target] = [
    .target(name: "WhisprCore"),
    .testTarget(name: "WhisprTests", dependencies: ["WhisprCore"])
]
var products: [Product] = [.library(name: "WhisprCore", targets: ["WhisprCore"])]
#if os(macOS)
dependencies.append(.package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.0"))
#if compiler(>=6.2)
dependencies.append(.package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5", traits: ["Diarizer"]))
#else
dependencies.append(.package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5"))
#endif
for name in ["WhisprCapture", "WhisprMeetings", "WhisprAnalysis", "WhisprModels"] {
    products.append(.library(name: name, targets: [name]))
}
targets += [
    .target(name: "WhisprModels", dependencies: ["WhisprCore"]),
    .testTarget(name: "WhisprModelsTests", dependencies: ["WhisprModels", "WhisprCore", "WhisprAnalysis"]),
    .target(name: "WhisprMeetings", dependencies: ["WhisprCore", .product(name: "GRDB", package: "GRDB.swift")]),
    .target(name: "WhisprCaptureHAL"),
    .target(name: "WhisprCapture", dependencies: ["WhisprCore", "WhisprMeetings", "WhisprCaptureHAL"]),
    .target(name: "WhisprAnalysis", dependencies: ["WhisprCore", "WhisprMeetings", .product(name: "FluidAudio", package: "FluidAudio")]),
    .testTarget(name: "WhisprEngineTests", dependencies: [
        "WhisprCore", "WhisprCaptureHAL", "WhisprCapture", "WhisprMeetings", "WhisprAnalysis", .product(name: "GRDB", package: "GRDB.swift")
    ])
]
#endif

let package = Package(
    name: "Whispr",
    platforms: [.macOS("27.0")],
    products: products,
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
