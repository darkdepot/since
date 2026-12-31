import Foundation
import Testing

@Test func librarySourcesDoNotResolveTheHarnessDirectoryOverride() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources")
    for target in ["WhisprCore", "WhisprAnalysis", "WhisprCapture", "WhisprCaptureHAL", "WhisprMeetings", "WhisprModels"] {
        let folder = sources.appendingPathComponent(target)
        let entries = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        let files = entries.compactMap { $0 as? URL }.filter { ["swift", "c", "h"].contains($0.pathExtension) }
        #expect(!files.isEmpty)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains("WHISPR_LOCAL_CALLS_ROOT") && !source.contains("environmentKey"), "\(target)/\(file.lastPathComponent)")
        }
    }
}
