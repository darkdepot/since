import Foundation
import WhisprMeetings

/// Output-only system players give the global tap two distinct audio processes.
/// The recording owns the write ends. EOF also stops the players if Whispr exits.
final class ProbePlayback {
    private var players: [(Process, FileHandle)] = []
    private let root: URL
    private let files: [(URL, [String])]

    static let playerScript = """
        ObjC.import('AVFAudio');
        function selectOutput(player, args) {
            if (args.length === 2) {
                player.currentDevice = args[1];
                if (ObjC.unwrap(player.currentDevice) !== args[1]) throw Error('marker route');
            }
        }
        function run(args) {
            const url = $.NSURL.fileURLWithPath(args[0]);
            const player = $.AVAudioPlayer.alloc.initWithContentsOfURLError(url, null);
            selectOutput(player, args);
            if (!player.play) throw Error('playback');
            while (player.playing) $.NSThread.sleepForTimeInterval(0.1);
        }
        """

    init(directory: LocalCallsDirectory, scenario: ProbeScenario, speakerUID: String?, silenceTrial: Bool = false) throws {
        root = directory.probes.appending(path: "session-signals")
        let primary = root.appending(path: scenario == .phrase ? "phrase.wav" : "\(scenario.rawValue)-600.wav")
        if silenceTrial {
            guard let speakerUID else { throw ProbeFailure("marker-speaker") }
            let tones = root.appending(path: "ae1-speaker-v1/silence-600.wav")
            let marker = root.appending(path: "ae1-speaker-v1/silence-marker.wav")
            files = [(tones, ["/usr/bin/afplay", tones.path]),
                     (marker, ["/usr/bin/osascript", "-l", "JavaScript", "-e", Self.playerScript, marker.path, speakerUID])]
        } else {
            switch scenario {
            case .short, .hour:
                guard let speakerUID, !speakerUID.isEmpty else { throw ProbeFailure("marker-speaker") }
                let ae1 = root.appending(path: "ae1-speaker-v1")
                let primary = ae1.appending(path: "\(scenario.rawValue)-600.wav")
                let marker = ae1.appending(path: "\(scenario.rawValue)-marker.wav")
                let secondary = ae1.appending(path: "\(scenario.rawValue)-1000.wav")
                files = [(primary, ["/usr/bin/afplay", primary.path]),
                         (secondary, ["/usr/bin/osascript", "-l", "JavaScript", "-e", Self.playerScript, secondary.path]),
                         (marker, ["/usr/bin/osascript", "-l", "JavaScript", "-e", Self.playerScript, marker.path, speakerUID])]
            case .revoke:
                let phrase = root.appending(path: "revoke-phrase.wav")
                files = [(primary, ["/usr/bin/afplay", primary.path]), (phrase, ["/usr/bin/afplay", phrase.path])]
            case .equipment, .phrase, .silence:
                files = [(primary, ["/usr/bin/afplay", primary.path])]
            default:
                files = []
            }
        }
        guard files.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.0.path) }) else {
            throw ProbeFailure("session-fixtures-missing")
        }
    }

    func playRouteMarker(speakerUID: String) throws {
        let file = root.appending(path: "ae1-speaker-v1/route-marker.wav")
        guard FileManager.default.isReadableFile(atPath: file.path) else { throw ProbeFailure("route-marker") }
        players.append(try Self.launchPlayer(["/usr/bin/osascript", "-l", "JavaScript", "-e", Self.playerScript, file.path, speakerUID]))
    }

    func start() throws {
        for (_, arguments) in files {
            players.append(try Self.launchPlayer(arguments))
        }
    }

    static func launchPlayer(_ arguments: [String]) throws -> (Process, FileHandle) {
        let pipe = Pipe()
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sh")
        let supervise = """
            "$@" </dev/null &
            player=$!
            IFS= read -r ignored
            kill "$player" 2>/dev/null || :
            wait "$player" 2>/dev/null || :
            """
        child.arguments = ["-c", supervise, "probe-player"] + arguments
        child.standardInput = pipe
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        return (child, pipe.fileHandleForWriting)
    }

    func stop() {
        for (_, writer) in players { try? writer.close() }
        for (child, _) in players { child.waitUntilExit() }
        players.removeAll()
    }
}
