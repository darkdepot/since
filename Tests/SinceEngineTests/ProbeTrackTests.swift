import Foundation
import Testing
@testable import WhisprCapture
import WhisprCore

@Test func pauseInsideOneBufferRemovesSameSamplesFromBothWAVs() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    var clock = try CaptureClock(startUS: 1_000_000)
    // Both boundaries fall between input samples; deliver the packet after Stop.
    try clock.pause(at: 1_000_230)
    try clock.resume(at: 1_000_480)
    let active = try clock.stop(at: 1_001_000)
    #expect(active == 750)
    for sign: Float in [-1, 1] {
        let url = folder.appending(path: sign > 0 ? "mic.wav" : "remote.wav")
        let writer = try ProbeTrack(url: url)
        let input = (0..<24).map { Float($0 + 1) * sign / 32 }
        try input.withUnsafeBufferPointer {
            try writer.accept($0, channels: 1, start: 1_000_000, end: 1_001_000, clock: clock)
        }
        try writer.close(at: active)
        let wav = try Data(contentsOf: url)
        #expect(wav.count == 44 + 18 * 2)
        #expect(wav.prefix(4) == Data("RIFF".utf8))
        let expected = (Array(input[0..<6]) + Array(input[12..<24])).map { Int16(($0 * 32767).rounded()) }
        let payload = wav.dropFirst(44).withUnsafeBytes { bytes in
            (0..<18).map { bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self) }
        }
        #expect(payload == expected)
        #expect(writer.splitPackets == 1)
        #expect(writer.missing == 0)
    }
}

@Test func delayedFirstInputAndLostBuffersRemainGapsOnTheCommonGrid() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try ProbeTrack(url: url)
    let clock = try CaptureClock(startUS: 0)
    let stereo = [Float](repeating: 0.4, count: 96)
    try stereo.withUnsafeBufferPointer {
        try writer.accept($0, channels: 2, start: 1_000, end: 2_000, clock: clock)
        try writer.accept($0, channels: 2, start: 3_000, end: 4_000, clock: clock)
    }
    try writer.close(at: 5_000)
    let pcm = try Data(contentsOf: url).dropFirst(44).withUnsafeBytes { bytes in
        (0..<120).map { bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self) }
    }
    #expect(writer.frames == 120)
    #expect(writer.missing == 72)
    #expect(pcm.enumerated().allSatisfy { i, sample in
        let audible = (24..<48).contains(i) || (72..<96).contains(i)
        return (sample != 0) == audible
    })
}

@Test func closingSessionPipeStopsThePlayerWithoutPlayingAudio() async throws {
    let pidFile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: pidFile) }
    let (supervisor, writer) = try ProbePlayback.launchPlayer([
        "/bin/sh", "-c", "echo $$ > \"$1.tmp\" && /bin/mv \"$1.tmp\" \"$1\" && exec /bin/sleep 86400", "probe-test", pidFile.path
    ])
    defer { try? writer.close() }
    try await waitForTestEvent("synthetic player to publish its PID") {
        FileManager.default.fileExists(atPath: pidFile.path)
    }
    let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(pid, 0) == 0)
    defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }
    try writer.close()
    try await waitForTestEvent("player supervisor to exit after pipe closure") { !supervisor.isRunning }
    supervisor.waitUntilExit()
    #expect(kill(pid, 0) == -1)
}

@Test func deniedSamplesRemainAGapWhileNextPhraseKeepsItsMeetingPosition() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try ProbeTrack(url: url)
    let clock = try CaptureClock(startUS: 1_000_000)
    var access = try CaptureClock(startUS: 0)
    try access.pause(at: 1_001_000)
    try access.resume(at: 1_003_000)
    try [Float](repeating: 0.25, count: 96).withUnsafeBufferPointer {
        try writer.accept($0, channels: 1, start: clock.origin, end: clock.origin + 4_000, clock: clock, access: access)
    }
    try writer.close(at: 4_000)
    let pcm = try Data(contentsOf: url).dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(pcm == Array(repeating: 8192, count: 24) + Array(repeating: 0, count: 48) + Array(repeating: 8192, count: 24))
    #expect(writer.missing == 48)
}

@Test func externalMarkerPlayerSelectsOnlyItsOwnSpeakerRouteBeforePlayback() throws {
    // Run the production JXA route selection with an in-memory player. No sound device opens.
    let check = """
        function run() {
            let writes = 0, device = 'AirPods';
            const player = {
                get currentDevice() { return $(device); },
                set currentDevice(value) { writes++; device = value; }
            };
            selectOutput(player, ['carrier.wav']);
            if (writes || device !== 'AirPods') throw Error('default route changed');
            selectOutput(player, ['marker.wav', 'speaker']);
            if (writes !== 1 || device !== 'speaker') throw Error('speaker not selected');
            Object.defineProperty(player, 'currentDevice', {get() {return $('AirPods');}, set(value) {}});
            try { selectOutput(player, ['marker.wav', 'speaker']); } catch (error) { return; }
            throw Error('route failure went undetected');
        }
        """
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    child.arguments = ["-l", "JavaScript", "-e", ProbePlayback.playerScript + "\n" + check]
    try child.run()
    child.waitUntilExit()
    #expect(child.terminationStatus == 0)
}

@Test func diagnosticProbeReportsPresentationQueueOverflow() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let track = try ProbeTrack(url: url)
    let clock = try CaptureClock(startUS: 0)
    let samples = Array(repeating: Float(0.25), count: 24_000)
    try samples.withUnsafeBufferPointer { buffer in
        for second: Int64 in 0..<3 {
            try track.accept(buffer, channels: 1, start: second * 1_000_000, end: (second + 1) * 1_000_000,
                             latency: 5_000_000, clock: clock)
        }
        #expect(throws: ProbeFailure.self) {
            try track.accept(buffer, channels: 1, start: 3_000_000, end: 4_000_000, latency: 5_000_000, clock: clock)
        }
    }
}
