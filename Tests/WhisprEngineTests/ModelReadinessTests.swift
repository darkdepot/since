import Foundation
import Testing
@testable import WhisprAnalysis
@testable import WhisprCore

@Test func eachModelReportsItsOwnMissingAndDamagedFilesWithoutChangingMeetings() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    let meeting = root.appending(path: "Meetings/fictional/audio.pcm")
    try manager.createDirectory(at: meeting.deletingLastPathComponent(), withIntermediateDirectories: true)
    let recording = Data([1, 2, 3])
    try recording.write(to: meeting)
    let database = root.appending(path: "localcalls.sqlite")
    try Data("fictional catalog".utf8).write(to: database)
    let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let models = [(ModelRole.recognition, "recognizer"), (.voices, "speakers"), (.echo, "cleaner")].map { role, name in
        ModelDescriptor(role: role, sourceRevision: "fixture", files: [ModelFile(path: name, size: 3, sha256: digest)])
    }
    let kit = ModelKit(root: root, models: models)
    for name in ["recognizer", "cleaner"] { try Data("abc".utf8).write(to: root.appending(path: name)) }
    let missing = try await kit.readiness()
    #expect(missing.filter(\.isReady).map(\.role) == [.recognition, .echo])
    let issue = try #require(missing.first { $0.role == .voices }?.issues.first)
    #expect(issue.name == "speakers" && issue.reason == .missing)
    _ = try kit.echoModelDirectory()
    try Data("abc".utf8).write(to: root.appending(path: "speakers"))
    for bad in ["xyz", "abcd"] {
        try Data(bad.utf8).write(to: root.appending(path: "cleaner"))
        let damaged = try await kit.readiness()
        #expect(damaged.filter(\.isReady).map(\.role) == [.recognition, .voices])
        let issue = try #require(damaged.first { $0.role == .echo }?.issues.first)
        #expect(issue.name == "cleaner" && issue.reason == .damaged)
        #expect(throws: EchoModelUnavailable.self) { try kit.echoModelDirectory() }
    }
    try Data("abc".utf8).write(to: root.appending(path: "cleaner"))
    #expect(try await kit.readiness().allSatisfy(\.isReady))
    #expect(try Data(contentsOf: meeting) == recording)
    #expect(try String(contentsOf: database, encoding: .utf8) == "fictional catalog")
}

#if DEBUG
@Test func agentCallModelIdentityTracksOnlyRecognitionInputs() {
    let files = ModelCatalog.recognition.files
    let base = ModelKit.recognitionFingerprint(files: files, runtime: "v1")
    #expect(ModelKit.recognitionFingerprint(files: files.reversed(), runtime: "v1") == base)
    for index in files.indices {
        var changed = files
        changed[index] = ModelFile(path: files[index].path, size: files[index].size, sha256: "changed")
        #expect(ModelKit.recognitionFingerprint(files: changed, runtime: "v1") != base)
    }
    #expect(ModelKit.recognitionFingerprint(files: files, runtime: "v2") != base)
}
#endif
