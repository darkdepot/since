import Foundation
import Testing
@testable import WhisprCapture
import WhisprMeetings

@Test func testDataCanBeIsolatedWithoutChangingRecordingLockLocation() throws {
    let standard = try LocalCallsDirectory(root: LocalCallsDirectory.standardRoot)
    #expect(standard.root == URL.applicationSupportDirectory.appending(path: "LocalCalls", directoryHint: .isDirectory))
    let isolated = try LocalCallsDirectory(root: "/tmp/isolated data")
    #expect(isolated.probes.path == "/tmp/isolated data/Probes")
    #expect(LocalCallsDirectory.standardRoot == standard.root)
    #expect(throws: CocoaError.self) {
        try LocalCallsDirectory(root: URL(filePath: "relative", relativeTo: isolated.root))
    }
    #expect(throws: CocoaError.self) { try LocalCallsDirectory(root: "relative") }
}

@Test func standRefusesSymlinkToMainMeetingsCatalog() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appending(path: "stand-alias-" + UUID().uuidString, directoryHint: .isDirectory)
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    let stand = try LocalCallsDirectory.stand(in: base)
    #expect(stand.root == base.appending(path: "Stand", directoryHint: .isDirectory))
    #expect(stand.probes == base.appending(path: "Probes", directoryHint: .isDirectory))

    try fm.createSymbolicLink(at: stand.root, withDestinationURL: base)
    #expect(throws: CocoaError.self) { try LocalCallsDirectory.stand(in: base) }
    try fm.removeItem(at: stand.root)

    try fm.createDirectory(at: stand.root, withIntermediateDirectories: true)
    let linkedDB = stand.root.appending(path: "localcalls.sqlite")
    try fm.createSymbolicLink(at: linkedDB, withDestinationURL: base.appending(path: "localcalls.sqlite"))
    #expect(throws: CocoaError.self) { try LocalCallsDirectory.stand(in: base) }
    try fm.removeItem(at: linkedDB)

    let linkedMeetings = stand.root.appending(path: "Meetings")
    try fm.createSymbolicLink(at: linkedMeetings, withDestinationURL: base.appending(path: "Meetings"))
    #expect(throws: CocoaError.self) { try LocalCallsDirectory.stand(in: base) }
    try fm.removeItem(at: linkedMeetings)

    #expect(try LocalCallsDirectory.stand(in: base).root == stand.root)
}
