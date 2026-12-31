import Foundation
import Testing
@testable import SinceAnalysis
import SinceCore

private func scratchDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

@Test func unavailableKitIdentifiesEachFileAndPreventsLaunch() async throws {
    let root = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let damaged = root.appending(path: "Models/GigaAMCoreML/tokens.json")
    try FileManager.default.createDirectory(at: damaged.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0]).write(to: damaged)
    let client = RecognitionClient(kit: ModelKit(root: root))
    do {
        _ = try await client.recognize(wav: root.appending(path: "unused.wav"), track: .mic)
        Issue.record("Incomplete installation started recognition")
    } catch RecognitionFailure.unavailable(let issues) {
        let paths = issues.map { $0.directory.appending(path: $0.name).path }
        #expect(paths.contains(root.appending(path: "Models/GigaAMCoreML/Encoder.mlmodelc/weights/weight.bin").path))
        #expect(paths.allSatisfy { $0.hasPrefix(root.appending(path: "Models/GigaAMCoreML").path + "/") })
        #expect(issues.contains { $0.name == "tokens.json" && $0.reason == .damaged })
    }
}

// Poll only for an observable event. A poll limit reports a missing event
// without burning budget while a busy runner stalls between polls.
func waitForTestEvent(_ event: String, maxPolls: Int = 3_000, isolation: isolated (any Actor)? = #isolation,
                      until condition: () async throws -> Bool) async throws {
    for _ in 0..<maxPolls {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(try await condition(), "Timed out waiting for \(event)")
}

@Test func waitForTestEventCountsPollsInsteadOfWallClockAndReportsMissingEvents() async throws {
    var attempts = 0
    try await waitForTestEvent("delayed event", maxPolls: 2) {
        attempts += 1
        if attempts == 1 { try await Task.sleep(for: .milliseconds(50)) }
        return attempts >= 2
    }
    #expect(attempts == 2)

    var missedPolls = 0
    await withKnownIssue("Missing event must fail once the poll limit is reached") {
        await #expect(throws: (any Error).self) {
            try await waitForTestEvent("never-arriving event", maxPolls: 2) {
                missedPolls += 1
                return false
            }
        }
    } matching: { issue in
        issue.comments.contains { $0.rawValue.contains("Timed out waiting for never-arriving event") }
    }
    #expect(missedPolls == 3)
}

// An unstructured wait lets the test release its fixture after a failed watchdog.
func withTestWatchdog<T: Sendable>(_ event: String,
                                   operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let completion = AsyncThrowingStream<T, Error>.makeStream()
    let work = Task {
        do {
            completion.continuation.yield(try await operation())
            completion.continuation.finish()
        } catch { completion.continuation.finish(throwing: error) }
    }
    let timeout = DispatchWorkItem { completion.continuation.finish() }
    // A hang never ends; a busy Mac running the full check can take longer than 30 s.
    DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: timeout)
    defer { timeout.cancel(); work.cancel() }
    var iterator = completion.stream.makeAsyncIterator()
    return try #require(try await iterator.next(), "Timed out waiting for \(event)")
}

@Test func queueRefusesOverflowAndCancellationFreesTheWaitingSlot() async throws {
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (finish, release) = AsyncStream<Void>.makeStream()
    let client = RecognitionClient { _, _ in
        signal.yield(())
        for await _ in finish { break }
        return RecognitionResult(words: [], durationUS: 0, peakRSS: 1)
    }
    let source = URL(filePath: "/synthetic.wav")
    let first = Task { try await client.recognize(wav: source, track: .mic) }
    for await _ in started { break }
    // Either of the next two requests can win the single waiting slot.
    let (outcomes, completed) = AsyncStream<Int>.makeStream()
    func request(_ id: Int) -> Task<Void, Never> {
        Task {
            do { _ = try await client.recognize(wav: source, track: .remote) }
            catch RecognitionFailure.busy { completed.yield(id) }
            catch is CancellationError { completed.yield(-id) }
            catch { Issue.record("Unexpected queue result") }
        }
    }
    let a = request(1), b = request(2)
    var results = outcomes.makeAsyncIterator()
    let overflow = await results.next()
    #expect(overflow == 1 || overflow == 2)
    a.cancel()
    b.cancel()
    let cancelled = await results.next()
    #expect(cancelled == (overflow == 1 ? -2 : -1))
    let c = request(3), d = request(4)
    let secondOverflow = await results.next()
    #expect(secondOverflow == 3 || secondOverflow == 4)
    release.finish()
    _ = try await first.value
    await c.value
    await d.value
    completed.finish()
    #expect(await results.next() == nil) // Exactly one replacement waited and then succeeded.
    _ = try await client.recognize(wav: source, track: .mic)
}

@Test func cancelledChunkReleasesClientBeforeTheNextTrack() async throws {
    let client = RecognitionClient { _, track in
        var calls = 0
        defer { #expect(calls == (track == .mic ? 1 : 2)) }
        let words = try GigaAMRecognizer.words(sampleCount: 640, chunks: [0..<320, 320..<640]) { _ in
            calls += 1
            if track == .mic { withUnsafeCurrentTask { $0?.cancel() } }
            return []
        }
        return RecognitionResult(words: words, durationUS: 40000, peakRSS: 1)
    }
    let wav = URL(filePath: "/synthetic.wav")
    let first = Task { try await client.recognize(wav: wav, track: .mic) }
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(try await client.recognize(wav: wav, track: .remote).durationUS == 40000)
}

@Test func startupRemovesOnlyAbandonedRecognitionWorkspaces() throws {
    let root = try scratchDirectory()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let abandoned = root.appending(path: RecognitionWorkspace.prefix + UUID().uuidString)
    let live = try RecognitionWorkspace(in: root)
    let foreign = root.appending(path: "meeting")
    let lookalike = root.appending(path: RecognitionWorkspace.prefix + "notes")
    for dir in [abandoned, foreign, lookalike] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data([1, 2]).write(to: dir.appending(path: "synthetic.wav"))
    }
    let link = root.appending(path: RecognitionWorkspace.prefix + UUID().uuidString)
    try fm.createSymbolicLink(at: link, withDestinationURL: foreign)
    try RecognitionWorkspace.removeAbandoned(in: root)
    #expect(!fm.fileExists(atPath: abandoned.path))
    #expect(fm.fileExists(atPath: live.directory.path))
    #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == foreign.path)
    for dir in [foreign, lookalike] {
        #expect(try Data(contentsOf: dir.appending(path: "synthetic.wav")) == Data([1, 2]))
    }
}
