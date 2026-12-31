import CoreAudio
import WhisprMeetings

extension DeviceConnection {
    init(transport: UInt32) {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeUSB: self = .usb
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: self = .bluetooth
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: self = .monitor
        default: self = .other
        }
    }
}

/// This is the entire device payload allowed to leave the picker in developer output.
package struct MicrophoneDiagnostic: Encodable {
    let connection: DeviceConnection
    let aggregate: Bool
    let privateAggregate: Bool
    let serviceIdentifier: Bool
    let visible: Bool
}

struct AudioDeviceCandidate {
    let id: AudioObjectID
    let name: String?
    private let uid: String
    let diagnostic: MicrophoneDiagnostic

    init(id: AudioObjectID, name: String?, uid: String, transport: UInt32, aggregate: Bool, isPrivate: Bool) {
        self.id = id
        self.name = name
        self.uid = uid
        let service = uid.hasPrefix("CADefaultDeviceAggregate")
        let privateAggregate = aggregate && isPrivate
        diagnostic = MicrophoneDiagnostic(connection: DeviceConnection(transport: transport),
                                          aggregate: aggregate, privateAggregate: privateAggregate,
                                          serviceIdentifier: service, visible: name != nil && !privateAggregate && !service)
    }

    func diagnostic(matchingNamePrefix prefix: String?) -> MicrophoneDiagnostic? {
        if let prefix, name?.hasPrefix(prefix) != true { return nil }
        return diagnostic
    }

    var playbackOutput: PlaybackOutput? {
        guard diagnostic.visible, let name else { return nil }
        return PlaybackOutput(id: id, uid: uid, name: name)
    }

    var microphone: RecordingMicrophone? {
        guard diagnostic.visible, let name else { return nil }
        return RecordingMicrophone(id: id, name: name, builtIn: diagnostic.connection == .builtIn, uid: uid)
    }
}
