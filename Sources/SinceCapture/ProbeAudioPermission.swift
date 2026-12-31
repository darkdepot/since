import Darwin
import Foundation

/// Read-only TCC ABI from insidegui/AudioCap at 6f609e8 (BSD-2-Clause).
/// Keep the framework loaded for the lifetime of the resolved function pointer.
struct ProbeAudioPermission: Sendable {
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private static let preflight: Preflight? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_LOCAL | RTLD_NOW)
        else { return nil }
        guard let symbol = dlsym(handle, "TCCAccessPreflight") else {
            dlclose(handle)
            return nil
        }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()

    let raw: Int?
    static func read() -> Self {
        Self(raw: preflight?("kTCCServiceAudioCapture" as CFString, nil))
    }

    var denied: Bool { raw == 1 }

    var fields: [String: Int64] {
        guard let raw else { return ["audioCaptureReaderAvailable": 0, "audioCaptureDenied": 0] }
        return ["audioCaptureReaderAvailable": 1, "audioCaptureRaw": Int64(raw), "audioCaptureDenied": denied ? 1 : 0]
    }

    var description: String {
        switch raw {
        case nil: "интерфейс недоступен"
        case 0: "разрешено (0)"
        case 1: "отказано (1)"
        case let value?: "неизвестный статус (\(value))"
        }
    }
}
