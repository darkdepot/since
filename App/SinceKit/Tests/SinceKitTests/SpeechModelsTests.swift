import XCTest
import WhisprModels
@testable import MeetKit

@MainActor final class SpeechModelsTests: XCTestCase {
    func testEmptyKitExplainsEachMissingRoleWithoutStartingADownload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let models = SpeechModels(root: root)
        await models.check()
        guard case let .missing(issues) = models.state else { return XCTFail("An empty kit is not ready") }
        for role in ["Speech recognition", "Speaker identification", "Echo removal"] {
            XCTAssertTrue(issues.contains { $0.hasPrefix(role) && $0.hasSuffix("is missing") })
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testProgressCancellationAndRetryRecheckFilesBeforeShowingReady() async throws {
        let started = expectation(description: "first file")
        let kit = TestKit()
        let models = SpeechModels(inspect: { await kit.issues }, prepare: { report in
            switch await kit.next() {
            case 1:
                await report("Models/test.bin", 21, 50)
                started.fulfill()
                try await Task.sleep(for: .seconds(5))
            case 2: throw ModelPreparationError.response("test.bin", 503)
            default: break
            }
        })
        await models.check()
        XCTAssertEqual(models.state, .missing(["Damaged file"]))
        let first = try XCTUnwrap(models.prepare())
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(models.state, .preparing(file: "test.bin", percent: 42))
        XCTAssertNil(models.prepare())
        await models.check()
        XCTAssertEqual(models.state, .preparing(file: "test.bin", percent: 42))
        models.cancel()
        await first.value
        XCTAssertEqual(models.state, .failed("Preparation cancelled"))
        await models.prepare()?.value
        await models.check() // Returning to the page keeps the reason and retry action.
        XCTAssertEqual(models.state, .failed("Download failed · HTTP 503"))
        await models.prepare()?.value
        XCTAssertEqual(models.state, .missing(["Damaged file"]))
        await models.prepare()?.value
        XCTAssertEqual(models.state, .ready)
    }

    func testVoiceModelDownloadsInBackgroundOnceCoreModelsAreReadyAndRetriesSilently() async throws {
        let attempts = VoiceDownloadCounter()
        let ready = expectation(description: "voice model ready")
        let models = SpeechModels(
            inspect: { [] },
            prepare: { _ in XCTFail("Prepare must not be needed for background voice model download") },
            voiceNamingEnabled: true,
            voiceModelReady: { await attempts.isInstalled },
            prepareVoiceModel: {
                switch await attempts.next() {
                case 1: throw ModelPreparationError.busy
                case 2: throw URLError(.notConnectedToInternet)
                default: await attempts.install()
                }
            },
            voiceRetryDelay: .milliseconds(20)
        )
        models.onVoiceModelReady = { ready.fulfill() }
        await models.check()
        XCTAssertEqual(models.state, .ready)
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(models.state, .ready)
        XCTAssertTrue(models.voiceModelAvailable)
        let count = await attempts.count
        XCTAssertEqual(count, 3)
    }

    func testDisabledVoiceNamingNeverDownloadsVoiceModel() async throws {
        let attempts = VoiceDownloadCounter()
        let models = SpeechModels(
            inspect: { [] },
            prepare: { _ in },
            voiceNamingEnabled: false,
            voiceModelReady: { false },
            prepareVoiceModel: { _ = await attempts.next() },
            voiceRetryDelay: .milliseconds(10)
        )
        await models.check()
        await models.ensureVoiceModelInBackground()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(models.state, .ready)
        let count = await attempts.count
        XCTAssertEqual(count, 0)
    }
}

private actor VoiceDownloadCounter {
    private(set) var count = 0
    private(set) var isInstalled = false
    func next() -> Int { count += 1; return count }
    func install() { isInstalled = true }
}

private actor TestKit {
    private var attempts = 0
    var issues: [String] { attempts >= 4 ? [] : ["Damaged file"] }
    func next() -> Int { attempts += 1; return attempts }
}
