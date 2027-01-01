import Foundation
import Testing
@testable import SinceAnalysis
import SinceMeetings

func resolvedInstalledDirectory(environment: [String: String]) -> EngineDirectory? {
    guard let raw = environment["SINCE_RECORDINGS_ROOT"], !raw.isEmpty else { return nil }
    return try? EngineDirectory(root: raw)
}

let installedDirectory = resolvedInstalledDirectory(environment: ProcessInfo.processInfo.environment)
let installedModelsReady = Task {
    guard let installedDirectory else { return false }
    return try await ModelKit(root: installedDirectory.root).readiness().allSatisfy(\.isReady)
}

@Test func installedRecognitionDirectoryRequiresExplicitEnvironmentVariable() {
    #expect(resolvedInstalledDirectory(environment: [:]) == nil)
    #expect(resolvedInstalledDirectory(environment: ["SINCE_RECORDINGS_ROOT": ""]) == nil)
    #expect(resolvedInstalledDirectory(environment: ["SINCE_RECORDINGS_ROOT": "relative/path"]) == nil)
    #expect(resolvedInstalledDirectory(environment: ["SINCE_RECORDINGS_ROOT": "/tmp/custom-recordings"])?.root.path == "/tmp/custom-recordings")
}

// Developer integration checks run on the model-equipped Mac. Portable tests need no downloads.
@Suite(.enabled("Requires verified local models") { try await installedModelsReady.value })
struct InstalledRecognitionTests {
    private var installedRoot: URL { get throws { try #require(installedDirectory).root } }

    @Test func installedModelsMatchEveryCatalogPin() async throws {
        let states = try await ModelKit(root: installedRoot).readiness()
        for state in states {
            for issue in state.issues {
                let file = issue.directory.appending(path: issue.name)
                let relative = try file.pathComponents.dropFirst(installedRoot.pathComponents.count).joined(separator: "/")
                Issue.record("\(state.role) — \(relative) — \(issue.reason)")
            }
        }
    }

    @Test
    func anOfflineKitWorksWithoutEitherTrialBundle() async throws {
        let fm = FileManager.default
        let kit = try ModelKit(root: installedRoot)
        #expect(try await kit.voiceIssues(mode: .fast128Filtered).isEmpty)
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let nemotron = "Models/Nemotron3"
        let offline = "monolithic/v2/Nemotron3Diarizer_offline.mlmodelc"
        try fm.createDirectory(at: root.appending(path: nemotron + "/monolithic/v2"), withIntermediateDirectories: true)
        for path in [nemotron + "/config.json", nemotron + "/learnable_sil_emb.bin", nemotron + "/" + offline] {
            try fm.createSymbolicLink(at: root.appending(path: path), withDestinationURL: installedRoot.appending(path: path))
        }
        let old = ModelKit(root: root)
        #expect(try await old.voiceIssues(mode: .offline).isEmpty)
        #expect(throws: EchoModelUnavailable.self) { try old.echoModelDirectory() }
        let issues = try await old.voiceIssues(mode: .fast128)
        #expect(issues.count == 4)
        #expect(issues.allSatisfy { $0.reason == .missing && $0.directory.path.contains("fast128.mlmodelc") })
    }

    @Test func echoCleanerLoadsWithOnlyItsOwnModel() async throws {
        let installedRoot = try self.installedRoot
        try await TestCatalog.runBlocking {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? fm.removeItem(at: root) }
            try fm.createDirectory(at: root.appending(path: "Models"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: root.appending(path: "Models/LocalVQE"),
                                      withDestinationURL: installedRoot.appending(path: "Models/LocalVQE"))
            _ = try EchoCleaner(kit: ModelKit(root: root))
        }
    }

    @Test func aMissingFileInAnOtherwiseCompleteKitNamesExactlyThatFile() async throws {
        let manager = FileManager.default
        for relative in ["Models/GigaAMCoreML/tokens.json", "Models/GigaAMCoreML/Encoder.mlmodelc/weights/weight.bin"] {
            // Construct a temporary model view. Never edit the installation.
            let view = manager.temporaryDirectory.appending(path: UUID().uuidString)
            try manager.createDirectory(at: view, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: view) }
            try linkProbeModels(from: installedRoot, to: view, omitting: relative)
            let target = view.appending(path: relative)
            do {
                _ = try await RecognitionClient(kit: ModelKit(root: view))
                    .recognize(wav: view.appending(path: "never-opened.wav"), track: .mic)
                Issue.record("Recognized with an incomplete model")
            } catch RecognitionFailure.unavailable(let files) {
                #expect(files.count == 1)
                #expect(files.first?.name == target.lastPathComponent)
                #expect(files.first?.directory.path == target.deletingLastPathComponent().path)
            }
        }
    }

    @Test func hostClientRecognizesFinalizedSyntheticSpeech() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appending(path: "fixture.wav")
        let status = try await TestCatalog.runBlocking {
            let speech = Process()
            speech.executableURL = URL(filePath: "/usr/bin/say")
            speech.arguments = ["-v", "Milena", "-o", wav.path, "--file-format=WAVE",
                                "--data-format=LEI16@24000", "Сегодня начинается проверка записи"]
            speech.standardError = FileHandle.nullDevice
            try speech.run()
            speech.waitUntilExit()
            return speech.terminationStatus
        }
        try #require(status == 0)
        let before = try Data(contentsOf: wav)
        // Recognition requires only the translated model.
        let fm = FileManager.default
        try fm.createDirectory(at: directory.appending(path: "Models"), withIntermediateDirectories: true)
        let path = "Models/GigaAMCoreML"
        try fm.createSymbolicLink(at: directory.appending(path: path), withDestinationURL: installedRoot.appending(path: path))
        let kit = ModelKit(root: directory)
        #if DEBUG
        let original = try await ModelKit(root: installedRoot).verifiedRecognitionIdentity()
        let isolated = try await kit.verifiedRecognitionIdentity()
        #expect(isolated.fingerprint == original.fingerprint)
        #endif
        let client = RecognitionClient(kit: kit)
        let result = try await client.recognize(wav: wav, track: .remote)
        #expect(!result.words.isEmpty)
        #expect(result.words.contains { $0.text.lowercased() == "проверка" })
        #expect(result.words.allSatisfy { $0.span.endUS <= result.durationUS })
        #expect(result.peakRSS > 0)
        #expect(try Data(contentsOf: wav) == before)
    }

}

/// Link siblings along the excluded path. The source kit is read-only even for failure cases.
private func linkProbeModels(from source: URL, to root: URL, omitting relative: String?) throws {
    let fm = FileManager.default
    guard let relative else {
        try fm.createSymbolicLink(at: root.appending(path: "Models"), withDestinationURL: source.appending(path: "Models"))
        return
    }
    var parent = source
    var view = root
    let parts = relative.split(separator: "/").map(String.init)
    for (index, part) in parts.enumerated() {
        let siblings = index == 0 ? ["Models"] : try fm.contentsOfDirectory(atPath: parent.path)
        for sibling in siblings where sibling != part {
            try fm.createSymbolicLink(at: view.appending(path: sibling), withDestinationURL: parent.appending(path: sibling))
        }
        view.append(path: part)
        parent.append(path: part)
        if index + 1 < parts.count { try fm.createDirectory(at: view, withIntermediateDirectories: false) }
    }
}
