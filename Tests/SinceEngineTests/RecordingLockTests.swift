import Foundation
import Testing
@testable import SinceCapture
import SinceMeetings

@Test func testDataCanBeIsolatedWithoutChangingRecordingLockLocation() throws {
    let standard = try EngineDirectory(root: EngineDirectory.standardRoot)
    #expect(standard.root == URL.applicationSupportDirectory.appending(path: "Since/Recordings", directoryHint: .isDirectory))
    #expect(EngineDirectory.sharedRoot == URL.applicationSupportDirectory.appending(path: "Since Shared", directoryHint: .isDirectory))
    #expect(RecordingLock.defaultDirectory() == EngineDirectory.sharedRoot)
    let isolated = try EngineDirectory(root: "/tmp/isolated data")
    #expect(isolated.probes.path == "/tmp/isolated data/Probes")
    #expect(EngineDirectory.standardRoot == standard.root)
    #expect(throws: CocoaError.self) {
        try EngineDirectory(root: URL(filePath: "relative", relativeTo: isolated.root))
    }
    #expect(throws: CocoaError.self) { try EngineDirectory(root: "relative") }
}

@Test func sharedRecordingLockDoesNotCreateReleaseDirectoryAndRejectsConcurrentRecording() async throws {
    let fm = FileManager.default
    let fakeSupport = fm.temporaryDirectory.appending(path: "since-lock-test-" + UUID().uuidString, directoryHint: .isDirectory)
    try fm.createDirectory(at: fakeSupport, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: fakeSupport) }

    let releaseDir = fakeSupport.appending(path: "Since", directoryHint: .isDirectory)
    let lockDir = RecordingLock.defaultDirectory(in: fakeSupport)
    #expect(lockDir == fakeSupport.appending(path: "Since Shared", directoryHint: .isDirectory))
    #expect(!lockDir.pathComponents.starts(with: releaseDir.pathComponents))

    let first = try RecordingLock.acquire(in: lockDir)
    #expect(fm.fileExists(atPath: lockDir.appending(path: RecordingLock.fileName).path))
    #expect(!fm.fileExists(atPath: releaseDir.path))

    #expect(throws: RecordingLock.Failure.busy) {
        _ = try RecordingLock.acquire(in: lockDir)
    }
    #expect(!fm.fileExists(atPath: releaseDir.path))

    await first.release()
    let second = try RecordingLock.acquire(in: lockDir)
    await second.release()
    #expect(!fm.fileExists(atPath: releaseDir.path))
}

@Test func standRefusesSymlinkToMainMeetingsCatalog() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appending(path: "stand-alias-" + UUID().uuidString, directoryHint: .isDirectory)
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    let stand = try EngineDirectory.stand(in: base)
    #expect(stand.root == base.appending(path: "Stand", directoryHint: .isDirectory))
    #expect(stand.probes == base.appending(path: "Probes", directoryHint: .isDirectory))

    try fm.createSymbolicLink(at: stand.root, withDestinationURL: base)
    #expect(throws: CocoaError.self) { try EngineDirectory.stand(in: base) }
    try fm.removeItem(at: stand.root)

    try fm.createDirectory(at: stand.root, withIntermediateDirectories: true)
    let linkedDB = stand.root.appending(path: EngineDirectory.databaseFileName)
    try fm.createSymbolicLink(at: linkedDB, withDestinationURL: base.appending(path: EngineDirectory.databaseFileName))
    #expect(throws: CocoaError.self) { try EngineDirectory.stand(in: base) }
    try fm.removeItem(at: linkedDB)

    let linkedMeetings = stand.root.appending(path: "Meetings")
    try fm.createSymbolicLink(at: linkedMeetings, withDestinationURL: base.appending(path: "Meetings"))
    #expect(throws: CocoaError.self) { try EngineDirectory.stand(in: base) }
    try fm.removeItem(at: linkedMeetings)

    #expect(try EngineDirectory.stand(in: base).root == stand.root)
}
