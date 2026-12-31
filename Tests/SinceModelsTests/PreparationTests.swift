import CryptoKit
import Foundation
import Testing
import os
@testable import WhisprAnalysis
@testable import WhisprCore
@testable import WhisprModels

private struct Fixture {
    let root: URL
    init(temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        root = temporaryDirectory.appending(path: UUID().uuidString)
    }
    var source: URL { root.appending(path: "source") }
    var kit: URL { root.appending(path: "kit") }
    let bytes = Data((0..<196608).map { UInt8($0 % 251) })
    func model(_ role: ModelRole = .echo, name: String = "weight.bin") -> ModelDescriptor {
        let file = ModelFile(path: "Models/LocalVQE/\(name)", size: Int64(bytes.count),
                             sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        return ModelDescriptor(role: role, sourceRevision: "fixture", files: [file])
    }
    func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
}

private struct Reply {
    var status: Int
    var headers: [String: String] = [:]
    var data = Data()
    var holdOpen = false
}

// All session requests terminate in memory, including redirected requests.
private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var requests: [URLRequest] = []
        var handler: (@Sendable (URLRequest) -> Reply)?
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.state.withLock { state in
            state.requests.append(request)
            return state.handler?(request) ?? Reply(status: 503)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        if !reply.holdOpen { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct PreparationTests {
    private func loader(_ fixture: Fixture, models: [ModelDescriptor],
                        handler: @escaping @Sendable (URLRequest) -> Reply) -> ModelPreparation {
        FixtureProtocol.state.withLock { $0 = .init(handler: handler) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        return ModelPreparation(root: fixture.kit, models: models, configuration: config)
    }

    @Test func localFolderVerifiesContentAndReportsProgress() async throws {
        let f = Fixture()
        defer { f.clean() }
        let model = f.model()
        let path = model.files[0].path
        let source = f.source.appending(path: path)
        let destination = f.kit.appending(path: path)
        var damaged = f.bytes
        damaged[0] ^= 1
        try f.write(damaged, to: source)
        try f.write(Data(f.bytes.prefix(64)), to: destination.appendingPathExtension("part"))
        let prepare = loader(f, models: [model]) { _ in Reply(status: 500) }
        await #expect(throws: ModelPreparationError.integrity(path)) { try await prepare.prepare(from: .folder(f.source)) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        try f.write(f.bytes, to: source)
        let (progress, continuation) = AsyncStream<ModelPreparationProgress>.makeStream()
        try await prepare.prepare(from: .folder(f.source), progress: continuation)
        let events = await progress.reduce(into: [Int64]()) { $0.append($1.completedBytes) }
        #expect(events.first == 0 && events.last == Int64(f.bytes.count))
        #expect(try Data(contentsOf: destination) == f.bytes)
        #expect(FixtureProtocol.state.withLock { $0.requests.isEmpty })
    }
}

extension PreparationTests {
    @Test func cancellationAndDamageRecoverAllRolesWithoutChangingMeeting() async throws {
        let f = Fixture()
        defer { f.clean() }
        let models = [f.model(.echo, name: "echo"), f.model(.voices, name: "voices"), f.model(.recognition, name: "speech")]
        let echo = f.kit.appending(path: models[0].files[0].path)
        let voices = f.kit.appending(path: models[1].files[0].path)
        let database = f.kit.appending(path: "localcalls.sqlite")
        let recording = f.kit.appending(path: "Meetings/fictional/mic.pcm")
        try f.write(Data("fictional database".utf8), to: database)
        try f.write(Data([2, 3, 5]), to: recording)
        let first = loader(f, models: models) { _ in Reply(status: 200, data: f.bytes.prefix(131072), holdOpen: true) }
        let (stream, continuation) = AsyncStream<ModelPreparationProgress>.makeStream()
        let task = Task { try await first.prepare(from: .huggingFace, progress: continuation) }
        for await event in stream where event.completedBytes >= 65536 {
            task.cancel()
            break
        }
        do { try await task.value; Issue.record("Cancelled preparation completed") } catch {
            #expect(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
        let part = echo.appendingPathExtension("part")
        let prefix = try Data(contentsOf: part)
        #expect(!prefix.isEmpty && prefix.count < f.bytes.count)
        #expect(prefix == f.bytes.prefix(prefix.count))
        #expect(!FileManager.default.fileExists(atPath: echo.path))
        try f.write(Data(repeating: 1, count: f.bytes.count), to: voices)
        let kit = ModelKit(root: f.kit, models: models)
        #expect(try await kit.readiness().allSatisfy { !$0.isReady })
        let second = loader(f, models: models) { req in
            if req.url?.lastPathComponent != "echo" { return Reply(status: 200, data: f.bytes) }
            switch req.url?.host {
            case "huggingface.co" where req.url?.path.hasPrefix("/api/") != true:
                return Reply(status: 307, headers: ["Location": "/api/resolve-cache/echo"])
            case "huggingface.co":
                return Reply(status: 302, headers: ["Location": "https://us.aws.cdn.hf.co/xet-bridge-us/echo"])
            default:
                return Reply(status: 206, headers: ["Content-Range": "bytes \(prefix.count)-\(f.bytes.count - 1)/\(f.bytes.count)"],
                             data: f.bytes.dropFirst(prefix.count))
            }
        }
        try await second.prepare(from: .huggingFace)
        let echoRequests = FixtureProtocol.state.withLock { $0.requests.filter { $0.url?.lastPathComponent == "echo" } }
        #expect(echoRequests.map { $0.url?.host } == ["huggingface.co","huggingface.co","us.aws.cdn.hf.co"])
        #expect(echoRequests.allSatisfy { $0.value(forHTTPHeaderField: "Range") == "bytes=\(prefix.count)-" })
        #expect(try await kit.readiness().allSatisfy(\.isReady))
        #expect(!FileManager.default.fileExists(atPath: part.path))
        #expect(try Data(contentsOf: database) == Data("fictional database".utf8))
        #expect(try Data(contentsOf: recording) == Data([2, 3, 5]))
        let offline = loader(f, models: models) { _ in Reply(status: 503) }
        try await offline.prepare(from: .huggingFace)
        #expect(FixtureProtocol.state.withLock { $0.requests.isEmpty })
    }

    @Test func rejectsUnapprovedRedirectsAndNamesMissingFile() async throws {
        let f = Fixture()
        defer { f.clean() }
        let model = f.model()
        let path = model.files[0].path
        for (status, location) in [(302,"https://hf.co.example.org/x"), (302,"http://us.aws.cdn.hf.co/x"),
                                   (307,"//us.aws.cdn.hf.co/x"), (307,"https://huggingface.co/x"),
                                   (301,"https://us.aws.cdn.hf.co/x"), (302,"https://id@us.aws.cdn.hf.co/x")] {
            let prepare = loader(f, models: [model]) { _ in Reply(status: status, headers: ["Location": location]) }
            await #expect(throws: ModelPreparationError.redirect(path)) { try await prepare.prepare(from: .huggingFace) }
            #expect(FixtureProtocol.state.withLock { $0.requests.count == 1 })
        }
        let missing = loader(f, models: [model]) { _ in Reply(status: 404, headers: ["x-error-code": "EntryNotFound"]) }
        await #expect(throws: ModelPreparationError.missing(path)) { try await missing.prepare(from: .huggingFace) }
        #expect(ModelPreparationError.missing(path).localizedDescription.contains(path))
    }

    @Test func mismatchedHashNeverInstallsAndMalformedRangeDoesNotAppend() async throws {
        let f = Fixture()
        defer { f.clean() }
        let model = f.model()
        let path = model.files[0].path
        let destination = f.kit.appending(path: path)
        let part = destination.appendingPathExtension("part")
        let bad = loader(f, models: [model]) { _ in Reply(status: 200, headers: ["ETag": model.files[0].sha256],
                                                          data: Data(repeating: 0, count: f.bytes.count)) }
        await #expect(throws: ModelPreparationError.integrity(path)) { try await bad.prepare(from: .huggingFace) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        let prefix = Data(f.bytes.prefix(256))
        try f.write(prefix, to: part)
        let wrongRange = loader(f, models: [model]) { _ in Reply(status: 206, headers: ["Content-Range":"bytes 0-9/10"], data: f.bytes) }
        await #expect(throws: ModelPreparationError.range(path)) { try await wrongRange.prepare(from: .huggingFace) }
        #expect(try Data(contentsOf: part) == prefix)
        let full = loader(f, models: [model]) { _ in Reply(status: 200, data: f.bytes) }
        try await full.prepare(from: .huggingFace)
        #expect(try Data(contentsOf: destination) == f.bytes)
    }
}

extension PreparationTests {
    @Test func damagedPrefixRetriesFromZeroAndSkipsUnpublishedNetworkSources() async throws {
        let f = Fixture()
        defer { f.clean() }
        let model = f.model()
        let path = model.files[0].path
        let final = f.kit.appending(path: path)
        try f.write(Data(repeating: 0, count: 32), to: final.appendingPathExtension("part"))
        let prepare = loader(f, models: [model]) { request in
            if request.value(forHTTPHeaderField: "Range") != nil {
                return Reply(status: 206, headers: ["Content-Range": "bytes 32-\(f.bytes.count - 1)/\(f.bytes.count)"], data: f.bytes.dropFirst(32))
            }
            return Reply(status: 200, data: f.bytes)
        }
        try await prepare.prepare(from: .huggingFace)
        #expect(try Data(contentsOf: final) == f.bytes)
        #expect(FixtureProtocol.state.withLock { $0.requests.map { $0.value(forHTTPHeaderField: "Range") } } == ["bytes=32-", nil])
        let recognition = ModelDescriptor(role: .recognition, sourceRevision: "fixture", files: ModelCatalog.recognition.files)
        let unpublished = loader(f, models: [recognition]) { _ in Reply(status: 503) }
        await #expect(throws: ModelPreparationError.unpublished(recognition.files[0].path)) { try await unpublished.prepare(from: .huggingFace) }
        #expect(FixtureProtocol.state.withLock { $0.requests.isEmpty })
    }

    @Test func linkedStageOrModelDirectoryCannotChangeMeetingBytes() async throws {
        // The sandbox may allow hard links only in TMPDIR, which Foundation can ignore.
        let directory = ProcessInfo.processInfo.environment["TMPDIR"].flatMap {
            $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory)
        } ?? FileManager.default.temporaryDirectory
        let f = Fixture(temporaryDirectory: directory)
        defer { f.clean() }
        let model = f.model()
        let path = model.files[0].path
        try f.write(f.bytes, to: f.source.appending(path: path))
        let recording = f.kit.appending(path: "Meetings/fictional/clip")
        let audio = Data([2, 7, 9])
        try f.write(audio, to: recording)
        let manager = FileManager.default
        let folder = f.kit.appending(path: "Models/LocalVQE")
        let part = f.kit.appending(path: path).appendingPathExtension("part")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let prepare = ModelPreparation(root: f.kit, models: [model])
        try manager.linkItem(at: recording, to: part)
        await #expect(throws: (any Error).self) { try await prepare.prepare(from: .folder(f.source)) }
        try manager.removeItem(at: folder)
        try manager.createSymbolicLink(at: folder, withDestinationURL: recording.deletingLastPathComponent())
        await #expect(throws: (any Error).self) { try await prepare.prepare(from: .folder(f.source)) }
        #expect(try Data(contentsOf: recording) == audio)
        #expect(try manager.contentsOfDirectory(atPath: recording.deletingLastPathComponent().path) == ["clip"])
    }
}

@Test func ownerMirrorResolvesEveryCatalogPathAtOneCommit() throws {
    let revision = "0123456789abcdef0123456789abcdef01234567"
    for model in ModelCatalog.models {
        #expect(model.ownerRevision == ModelCatalog.ownerRevision)
        let published = ModelDescriptor(role: model.role, sourceRevision: model.sourceRevision,
                                        ownerRevision: revision, files: model.files)
        for file in model.files {
            let url = try ModelPreparation.sourceURL(file, model: published)
            #expect(url.absoluteString == "https://huggingface.co/darkdepot/whispr-models/resolve/\(revision)/\(file.path)")
        }
    }
}

@Test func voiceEmbeddingResolvesDirectlyFromFluidInferenceOutsideCoreCatalog() throws {
    let voice = ModelCatalog.voiceEmbedding
    #expect(voice.role == .voices)
    #expect(voice.ownerRevision == nil)
    #expect(voice.sourceRevision == "7eab74f3463c736418d0eb10296261ae581146c9")
    #expect(voice.files.count == 5)
    #expect(!ModelCatalog.models.contains { $0.files == voice.files })
    for file in voice.files {
        #expect(file.path.hasPrefix("Models/SpeakerDiarization/wespeaker_v2.mlmodelc/"))
        let relative = String(file.path.dropFirst("Models/SpeakerDiarization/".count))
        let url = try ModelPreparation.sourceURL(file, model: voice)
        #expect(url.absoluteString == "https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/\(voice.sourceRevision)/\(relative)")
    }
}
