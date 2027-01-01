import os
import SinceCapture
import XCTest
@testable import SinceKit

final class MicrophoneApplicationTests: XCTestCase {
    private typealias App = MicrophoneApplication

    // Synthetic process tree rows covering mic-list helpers, parent PIDs, responsibility,
    // and NSRunningApplication entries. Rows without audio properties are ancestors or owners.
    private struct Row: Decodable {
        let pid, parent, responsible: pid_t
        let application, bundleID: String?
        let input, output: Bool?

        func process(input active: Bool? = nil, output playing: Bool? = nil) throws -> AudioProcessActivity {
            let captured = try XCTUnwrap(input)
            let played = try XCTUnwrap(output)
            return .init(pid: pid, parentPID: parent, bundleID: try XCTUnwrap(bundleID),
                         isRunningInput: active ?? captured, isRunningOutput: playing ?? played)
        }
    }

    func testHelpersResolveEvenWhenRegisteredAsAppsThemselves() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "audio-processes", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: url))
        let byPID = Dictionary(uniqueKeysWithValues: rows.map { ($0.pid, $0) })
        let audio = rows.filter { $0.bundleID != nil }
        var apps = byPID.compactMapValues { $0.application.map { App(bundleID: $0, name: $0) } }
        apps[100_001] = App(bundleID: "com.apple.FaceTime", name: "FaceTime")
        apps[100_002] = App(bundleID: "com.apple.Safari", name: "Safari")
        let resolver = MicrophoneApplicationResolver(apps: apps, responsible: { byPID[$0]?.responsible },
                                                     parent: { byPID[$0]?.parent })
        XCTAssertTrue(try resolver.applications(using: audio.map { try $0.process() }).isEmpty)
        let helpers = [
            "com.example.browser.helper": "com.example.browser",
            "com.example.chat.helper": "com.example.chat",
            "com.electron.wispr-flow.helper": "com.electron.wispr-flow"
        ]
        for (helper, owner) in helpers {
            let matches = audio.filter { $0.bundleID == helper }
            XCTAssertFalse(matches.isEmpty)
            for row in matches {
                XCTAssertEqual(byPID[row.parent]?.application, owner)
                XCTAssertEqual(byPID[row.responsible]?.application, owner)
                XCTAssertEqual(try resolver.resolve(row.process())?.bundleID, owner)
            }
        }
        let gpu = try XCTUnwrap(audio.first { $0.bundleID == "com.apple.WebKit.GPU" })
        XCTAssertEqual(gpu.parent, 1)
        let owner = try XCTUnwrap(byPID[gpu.responsible]?.application)
        XCTAssertEqual(try resolver.resolve(gpu.process())?.bundleID, owner)
        let fallback = MicrophoneApplicationResolver(apps: apps, responsible: nil, parent: { byPID[$0]?.parent })
        XCTAssertEqual(try fallback.resolve(gpu.process())?.name, "Safari")

        // Only simulate activation, leaving all synthetic identities and relationships intact.
        var active = try audio.map { try $0.process(input: true) }
        active.append(process(100_003, "example.orphan"))
        XCTAssertEqual(Set(resolver.applications(using: active, ownPID: -1).map(\.bundleID)),
                       ["com.example.browser", "com.example.chat", owner, "com.apple.FaceTime", "com.example.recorder"])
        XCTAssertEqual(Set(resolver.applications(using: active, ownPID: -1,
                                                 excluding: MicrophoneApplicationResolver.excludedPrefixes + ["com.example.recorder"]).map(\.bundleID)),
                       ["com.example.browser", "com.example.chat", owner, "com.apple.FaceTime"])
    }

    private func process(_ pid: pid_t, _ id: String, parent: pid_t = 1,
                         input: Bool = true, output: Bool = false) -> AudioProcessActivity {
        .init(pid: pid, parentPID: parent, bundleID: id, isRunningInput: input, isRunningOutput: output)
    }

    func testResponsibleAppWinsOverParentServiceAndLongestPrefix() {
        let slack = App(bundleID: "com.tinyspeck.slackmacgap", name: "Slack")
        let webApp = App(bundleID: "example.reader", name: "Reader")
        let safari = App(bundleID: "com.apple.Safari", name: "Safari")
        let resolver = MicrophoneApplicationResolver(
            apps: [10: slack, 20: webApp, 30: safari],
            responsible: { $0 == 40 ? 10 : 20 }, parent: { _ in nil }
        )
        XCTAssertEqual(resolver.resolve(process(40, "example.helper")), slack)
        XCTAssertEqual(resolver.resolve(process(41, "com.apple.WebKit.GPU", parent: 10)), webApp)
        XCTAssertEqual(resolver.resolve(process(42, "com.apple.WebKit.WebContent")), webApp)
        XCTAssertEqual(resolver.resolve(process(43, "com.apple.Safari.helper")), webApp)
    }

    func testMissingResponsibilityFallsBackThroughParentsThenServices() {
        let dia = App(bundleID: "company.thebrowser.dia", name: "Dia")
        let zoom = App(bundleID: "us.zoom.xos", name: "Zoom")
        let firefox = App(bundleID: "org.mozilla.firefox", name: "Firefox")
        let safari = App(bundleID: "com.apple.Safari", name: "Safari")
        let apps: [pid_t: App] = [10: dia, 20: zoom, 30: firefox, 40: safari]
        for lookup: ((pid_t) -> pid_t?)? in [nil, { $0 }, { _ in 99 }] {
            let resolver = MicrophoneApplicationResolver(apps: apps, responsible: lookup,
                                                         parent: { [11: 10, 12: 11, 13: 14, 14: 13][$0] })
            XCTAssertEqual(resolver.resolve(process(50, "company.thebrowser.browser.helper", parent: 12)), dia)
            XCTAssertEqual(resolver.resolve(process(50, "com.apple.WebKit.GPU", parent: 10)), dia)
            XCTAssertEqual(resolver.resolve(process(50, "us.zoom.CptHost", parent: 13)), zoom)
            XCTAssertEqual(resolver.resolve(process(50, "org.mozilla.plugincontainer")), firefox)
            XCTAssertEqual(resolver.resolve(process(50, "com.apple.WebKit.WebContent")), safari)
        }
    }

    func testPrefixIsCaseSensitiveAndEndsAtAComponentBoundary() {
        let arc = App(bundleID: "company.thebrowser.Browser", name: "Arc")
        let child = App(bundleID: "company.thebrowser.Browser.Beta", name: "Beta")
        let resolver = MicrophoneApplicationResolver(apps: [10: arc, 20: child], responsible: nil, parent: { _ in nil })
        XCTAssertNil(resolver.resolve(process(30, "company.thebrowser.browser.helper")))
        XCTAssertNil(resolver.resolve(process(30, "company.thebrowser.BrowserExtra")))
        XCTAssertEqual(resolver.resolve(process(30, "company.thebrowser.Browser.Beta.helper")), child)
        XCTAssertEqual(resolver.resolve(process(30, arc.bundleID)), arc)
        XCTAssertNil(resolver.resolve(process(30, "us.zoom.CptHost")))
    }

    func testEmptyIdentifierRequiresAnAppAtThatPIDAndOutputAloneIsIgnored() {
        let app = App(bundleID: "example.call", name: "Call")
        let resolver = MicrophoneApplicationResolver(apps: [10: app], responsible: { _ in 10 }, parent: { _ in nil })
        XCTAssertEqual(resolver.applications(using: [process(10, "")], ownPID: 99), [app])
        XCTAssertTrue(resolver.applications(using: [
            process(11, "", parent: 10), process(10, app.bundleID, input: false), process(99, app.bundleID)
        ], ownPID: 99).isEmpty)
    }

    func testExcludedProcessAndOwnerEachSuppressTheCall() {
        let call = App(bundleID: "example.call", name: "Call")
        let exclusions = [
            "io.darkdepot.since", "io.darkdepot.since.dev", "com.electron.wispr-flow", "com.superduper.superwhisper",
            "com.goodsnooze.MacWhisper", "com.prakashjoshipax.VoiceInk", "ai.plaud.desktop.plaud",
            "com.apple.accessibility.heard", "com.apple.CoreSpeech", "com.apple.assistantd",
            "com.apple.cmio.ContinuityCaptureAgent", "com.apple.replayd", "com.apple.iphonesimulator",
            "com.anthropic.claudefordesktop", "com.openai.chat", "com.openai.codex"
        ]
        for id in exclusions {
            let resolver = MicrophoneApplicationResolver(
                apps: [10: call, 20: App(bundleID: id, name: "Excluded")],
                responsible: { $0 == 30 ? 20 : 10 }, parent: { _ in nil }
            )
            let active = [process(30, "example.helper"), process(31, id), process(32, id + ".helper"), process(20, "")]
            XCTAssertTrue(resolver.applications(using: active, ownPID: 99).isEmpty, id)
        }
    }

    func testExtraExclusionIsDataAndDoesNotMatchSiblingComponents() {
        let call = App(bundleID: "example.call", name: "Call")
        let resolver = MicrophoneApplicationResolver(apps: [10: call], responsible: nil, parent: { _ in nil })
        let prefixes = MicrophoneApplicationResolver.excludedPrefixes + ["example.call.dictate"]
        let dictation = process(20, "example.call.dictate.helper")
        XCTAssertEqual(resolver.applications(using: [dictation], ownPID: 99), [call])
        XCTAssertTrue(resolver.applications(using: [dictation], ownPID: 99, excluding: prefixes).isEmpty)
        XCTAssertEqual(resolver.applications(using: [process(21, "example.call.dictateMore")],
                                             ownPID: 99, excluding: prefixes), [call])
    }

    func testExcludedMicrophoneAppsDefaultExcludesAppAndSubBundlesWithoutAffectingUnconfiguredDefaults() {
        let suite = "MicrophoneApplicationTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let recorder = App(bundleID: "com.example.recorder", name: "Recorder")
        let sibling = App(bundleID: "com.example.recorderMore", name: "Recorder More")
        let call = App(bundleID: "example.call", name: "Call")
        let resolver = MicrophoneApplicationResolver(
            apps: [10: recorder, 11: sibling, 12: call],
            responsible: { $0 == 20 ? 10 : nil },
            parent: { _ in nil }
        )
        let active = [
            process(10, recorder.bundleID),
            process(20, "com.example.helper"),
            process(21, recorder.bundleID + ".helper"),
            process(11, sibling.bundleID),
            process(12, call.bundleID),
        ]

        // Without the setting, behavior matches the built-in list.
        XCTAssertTrue(MicrophoneApplicationResolver.userExcludedPrefixes(defaults: defaults).isEmpty)
        XCTAssertEqual(resolver.applications(using: active, ownPID: 99, defaults: defaults), [recorder, sibling, call])

        // With ExcludedMicrophoneApps configured, the listed bundle ID and its helpers are excluded.
        defaults.set(["  com.example.recorder  ", "", "   "], forKey: MicrophoneApplicationResolver.excludedAppsDefaultsKey)
        XCTAssertEqual(MicrophoneApplicationResolver.userExcludedPrefixes(defaults: defaults), ["com.example.recorder"])
        XCTAssertEqual(resolver.applications(using: active, ownPID: 99, defaults: defaults), [sibling, call])

        // Single-string value is also accepted defensively.
        defaults.set("com.example.recorder", forKey: MicrophoneApplicationResolver.excludedAppsDefaultsKey)
        XCTAssertEqual(resolver.applications(using: active, ownPID: 99, defaults: defaults), [sibling, call])
    }

    func testExcludedMicrophoneAppIsNotTreatedAsCallAndDoesNotStopRecording() {
        let suite = "MicrophoneApplicationTests-Call-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let recorder = App(bundleID: "com.example.recorder", name: "Recorder")
        let resolver = MicrophoneApplicationResolver(apps: [10: recorder], responsible: nil, parent: { _ in nil })
        let activeProcesses = [process(10, recorder.bundleID)]

        func runFlow(defaults: UserDefaults) -> (hints: [CallHint], stopQuestion: CallEndDetector.Question?) {
            let origin = SuspendingClock.Instant.now
            var hints = CallHintTracker()
            for second in 0...10 {
                let apps = resolver.applications(using: activeProcesses, ownPID: 99, defaults: defaults)
                hints.read(.applications(apps), at: origin + .seconds(second), recording: false)
            }
            var detector = CallEndDetector(start: origin)
            for second in 0...25 {
                let apps = resolver.applications(using: activeProcesses, ownPID: 99, defaults: defaults)
                detector.read(.applications(apps), at: origin + .seconds(second))
            }
            for second in 26...45 {
                detector.read(.applications([]), at: origin + .seconds(second))
            }
            return (hints.hints, detector.question)
        }

        // Unconfigured: treated as a call and triggers microphone call-end stop after release.
        let unconfigured = runFlow(defaults: defaults)
        XCTAssertEqual(unconfigured.hints.map(\.application), [recorder])
        if case .microphone(let app, _)? = unconfigured.stopQuestion?.reason {
            XCTAssertEqual(app, recorder)
        } else {
            XCTFail("Expected microphone call-end question when ExcludedMicrophoneApps is unset")
        }

        // Configured: ignored for both call hints and call-end detection.
        defaults.set([recorder.bundleID], forKey: MicrophoneApplicationResolver.excludedAppsDefaultsKey)
        let configured = runFlow(defaults: defaults)
        XCTAssertTrue(configured.hints.isEmpty)
        XCTAssertNil(configured.stopQuestion)
    }

    // Sample bundle IDs are regression data, never an allowlist.
    private let callBundleIDs = [
        "com.hnc.Discord", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop",
        "com.tdesktop.Telegram", "org.whispersystems.signal-desktop", "com.apple.FaceTime", "us.zoom.xos",
        "com.microsoft.teams2", "com.microsoft.teams", "com.tinyspeck.slackmacgap", "Cisco-Systems.Spark",
        "com.cisco.webexmeetingsapp", "com.viber.osx", "jp.naver.line.mac", "com.tencent.xinWeChat",
        "com.google.Chrome", "company.thebrowser.Browser", "company.thebrowser.dia", "com.microsoft.edgemac",
        "com.brave.Browser", "org.mozilla.firefox", "com.apple.Safari"
    ]

    func testEveryCallAppAndAnUnknownBrowserCanUseTheMicrophone() {
        for id in callBundleIDs + ["com.openai.browser", "com.openai.chatBrowser"] {
            let app = App(bundleID: id, name: "Display Name")
            let resolver = MicrophoneApplicationResolver(apps: [10: app], responsible: nil, parent: { _ in nil })
            XCTAssertEqual(resolver.applications(using: [process(10, id), process(11, id + ".helper")],
                                                 ownPID: 99), [app], id)
        }
    }

    func testOutputOnlyHelpersResolveIdenticallyToMicrophoneAndRespectExclusions() {
        let suite = "MicrophoneApplicationTests-Output-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let discord = App(bundleID: "com.hnc.Discord", name: "Discord")
        let zoom = App(bundleID: "us.zoom.xos", name: "Zoom")
        let facetime = App(bundleID: "com.apple.FaceTime", name: "FaceTime")
        let excluded = App(bundleID: "com.example.excluded", name: "Excluded")
        let own = App(bundleID: "example.self", name: "Self")
        let resolver = MicrophoneApplicationResolver(
            apps: [10: discord, 20: zoom, 30: facetime, 40: excluded, 99: own],
            responsible: { $0 == 11 ? 10 : nil },
            parent: { $0 == 41 ? 40 : nil }
        )
        let processes = [
            process(11, "com.hnc.Discord.helper", input: false, output: true),
            process(21, "us.zoom.CptHost", input: false, output: true),
            process(31, "com.apple.avconferenced", input: false, output: true),
            process(41, "com.example.excluded.helper", parent: 40, input: false, output: true),
            process(99, own.bundleID, input: false, output: true),
        ]

        defaults.set([excluded.bundleID], forKey: MicrophoneApplicationResolver.excludedAppsDefaultsKey)
        let snapshot = resolver.activity(using: processes, ownPID: 99, defaults: defaults)
        XCTAssertTrue(snapshot.input.isEmpty)
        XCTAssertEqual(snapshot.output, [discord, zoom, facetime])
        XCTAssertTrue(resolver.applications(using: processes, ownPID: 99, defaults: defaults).isEmpty)
    }

    func testSubscribersShareOneSecondPollAndRecoverAfterUnavailableSample() async throws {
        enum Failure: Error { case unreadable }
        let reads = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
        let app = App(bundleID: "example.call", name: "Call")
        let discord = App(bundleID: "com.hnc.Discord", name: "Discord")
        let source = MicrophoneApplicationSource {
            let number = reads.withLock { times in
                times.append(.now)
                return times.count
            }
            switch number {
            case 1: return .init()
            case 2: throw Failure.unreadable
            default: return .init(input: [app], output: [discord])
            }
        }
        let first = await source.updates()
        var one = first.makeAsyncIterator()
        let empty = await one.next()
        XCTAssertEqual(empty, .applications([]))

        let second = await source.updates()
        var two = second.makeAsyncIterator()
        for expected in [MicrophoneSample.unavailable, .applications([app], output: [discord])] {
            let a = await one.next()
            let b = await two.next()
            XCTAssertEqual(a, expected)
            XCTAssertEqual(b, expected)
        }
        let times = reads.withLock { $0 }
        XCTAssertEqual(times.count, 3)
        for (start, end) in zip(times, times.dropFirst()) {
            XCTAssertGreaterThanOrEqual(end - start, .milliseconds(950))
        }
    }

    func testCancellingTheLastSubscriberStopsPolling() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let source = MicrophoneApplicationSource {
            reads.withLock { $0 += 1 }
            return .init()
        }
        let first = expectation(description: "initial sample")
        let consumer = Task {
            var samples = await source.updates().makeAsyncIterator()
            guard await samples.next() != nil else { return }
            first.fulfill()
            while await samples.next() != nil {}
        }
        await fulfillment(of: [first], timeout: 5)
        consumer.cancel()
        await consumer.value
        let count = reads.withLock { $0 }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(reads.withLock { $0 }, count)
    }
}
