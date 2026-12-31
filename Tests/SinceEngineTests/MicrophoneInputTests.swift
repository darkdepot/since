import CoreAudio
import Foundation
import Testing
import WhisprMeetings
@testable import WhisprCapture

@Test func microphoneListAndDiagnosticsApplyTheSamePrivacyAndUIDRules() throws {
    func input(_ id: UInt32, _ transport: UInt32, uid: String = "fictional.input",
               aggregate: Bool = false, isPrivate: Bool = false) -> AudioDeviceCandidate {
        // A service-like display name alone is never grounds to remove a microphone.
        AudioDeviceCandidate(id: id, name: "CADefaultAggregate-fictional", uid: uid, transport: transport,
                        aggregate: aggregate, isPrivate: isPrivate)
    }
    let devices = [
        input(1, kAudioDeviceTransportTypeAggregate, aggregate: true, isPrivate: true),
        input(2, kAudioDeviceTransportTypeVirtual, uid: "CADefaultDeviceAggregate-fixture"),
        input(3, kAudioDeviceTransportTypeAggregate, aggregate: true),
        input(4, kAudioDeviceTransportTypeUSB),
        input(5, kAudioDeviceTransportTypeBuiltIn),
        input(6, kAudioDeviceTransportTypeBluetoothLE, uid: "fixture-CADefaultDeviceAggregate")
    ]
    #expect(devices.compactMap(\.playbackOutput).map(\.id) == [3, 4, 5, 6])
    let choices = devices.compactMap(\.microphone)
    #expect(choices.map(\.id) == [3, 4, 5, 6])
    #expect(choices.filter(\.builtIn).map(\.id) == [5])

    let data = try JSONEncoder().encode(devices.map(\.diagnostic))
    let rows = try #require(JSONSerialization.jsonObject(with: data) as? [[String: AnyHashable]])
    let kinds = ["other", "other", "other", "usb", "builtIn", "bluetooth"]
    for (index, row) in rows.enumerated() {
        let expected: [String: AnyHashable] = [
            "connection": kinds[index], "aggregate": [0, 2].contains(index),
            "privateAggregate": index == 0, "serviceIdentifier": index == 1, "visible": index >= 2
        ]
        #expect(row == expected)
    }
    #expect(rows.count == devices.count)
}

@Test func displayAndWirelessTransportKindsFollowCoreAudio() {
    #expect(DeviceConnection(transport: kAudioDeviceTransportTypeHDMI) == .monitor)
    #expect(DeviceConnection(transport: kAudioDeviceTransportTypeDisplayPort) == .monitor)
    #expect(DeviceConnection(transport: kAudioDeviceTransportTypeBluetooth) == .bluetooth)
}

@Test func observingAServiceLikeNameDoesNotChangeItsVisibility() throws {
    let target = AudioDeviceCandidate(id: 7, name: "CADefaultAggregate-12345-0", uid: "fixture.public",
                                 transport: kAudioDeviceTransportTypeAggregate, aggregate: true, isPrivate: false)
    #expect(target.diagnostic(matchingNamePrefix: "Fictional USB") == nil)
    let row = try #require(target.diagnostic(matchingNamePrefix: "CADefaultAggregate-"))
    #expect(row.visible)
    #expect(!row.serviceIdentifier)
    #expect(target.microphone != nil)
}

@Test func diagnosticsKeepReadableInputsAroundADisappearingDevice() throws {
    let rows = try ProbeDeviceIO.microphoneDiagnostics(namePrefix: nil, deviceIDs: { [10, 11, 12] }) { id in
        if id == 11 { throw ProbeFailure("fixture-unplugged") }
        let transport = id == 10 ? kAudioDeviceTransportTypeBuiltIn : kAudioDeviceTransportTypeUSB
        return AudioDeviceCandidate(id: id, name: "Fixture input", uid: "fixture", transport: transport,
                               aggregate: false, isPrivate: false)
    }
    #expect(rows.map(\.connection) == [.builtIn, .usb])
    #expect(rows.map(\.visible) == [true, true])
}
