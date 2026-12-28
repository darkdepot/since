import Foundation
import GRDB
import Testing
@testable import WhisprCore
@testable import WhisprMeetings

private let second: Int64 = 1_000_000

private struct Speaker {
    let name: String
    let card: String
    let level: Int16
}

private let aglaya = Speaker(name: "Вымышленная Аглая", card: "aglaya.fictional@example.invalid", level: 2_000)
private let boris = Speaker(name: "Вымышленный Борис", card: "boris.fictional@example.invalid", level: 6_000)
private let vlas = Speaker(name: "Вымышленный Влас", card: "vlas.fictional@example.invalid", level: 10_000)

private struct FictionalCatalog {
    let root: URL
    let db: DatabaseQueue

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "voices-test-\(UUID().uuidString)")
        _ = try TestCatalog.directory(at: root)
        FileManager.default.createFile(atPath: root.appending(path: "meetings.lock").path, contents: Data())
        db = try DatabaseQueue(path: root.appending(path: "localcalls.sqlite").path)
    }

    @discardableResult
    func meeting(_ speakers: [Speaker], seconds: Int64 = 35) throws -> UUID {
        let id = UUID(), run = UUID()
        let duration = Int64(speakers.count) * seconds * second
        var pcm = [Int16](repeating: 0, count: Int(duration * 3 / 125))
        try db.write { db in
            let m = id.uuidString
            try db.execute(sql: "INSERT INTO meetings VALUES (?,'saved')", arguments: [m])
            for ch in ["mic", "remote"] {
                try db.execute(sql: "INSERT INTO tracks(meeting,channel,confirmed,closed,finished) VALUES (?,?,?,1,1)",
                               arguments: [m, ch, duration])
            }
            try db.execute(sql: "INSERT INTO runs(id,meeting,stoppedAt,publication,status,nextStep) VALUES (?,?,1,1,'complete',5)",
                           arguments: [run.uuidString, m])
            for (index, speaker) in speakers.enumerated() {
                let voice = index + 1, person = UUID().uuidString
                try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,?)", arguments: [run.uuidString, voice])
                try db.execute(sql: "INSERT INTO people(id,meeting,name,externalID) VALUES (?,?,?,?)",
                               arguments: [person, m, speaker.name, speaker.card])
                try db.execute(sql: "INSERT INTO assignments(run,voice,person) VALUES (?,?,?)", arguments: [run.uuidString, voice, person])
                var start = Int64(index) * seconds * second
                let end = start + seconds * second
                while start < end {
                    let stop = min(end, start + 5 * second)
                    try db.execute(sql: "INSERT INTO activity VALUES (?,?,?,?)", arguments: [run.uuidString, voice, start, stop])
                    for frame in Int(start * 3 / 125)..<Int(stop * 3 / 125) {
                        pcm[frame] = frame.isMultiple(of: 2) ? speaker.level : -speaker.level
                    }
                    start = stop
                }
            }
            let folder = root.appending(path: "Meetings/\(m)/remote")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var frame = 0, number = 0
            while frame < pcm.count {
                let count = min(PartFile.maxSamples, pcm.count - frame)
                let part = try PartFile.seal(samples: Array(pcm[frame..<frame + count]), channel: .remote, number: number,
                                             start: Int64(frame), directory: folder, probe: { _, _ in })
                try db.execute(sql: "INSERT INTO parts(meeting,channel,number,startUS,samples,sha256) VALUES (?,'remote',?,?,?,?)",
                               arguments: [m, number, part.startUS, part.sampleCount, part.sha256])
                frame += count
                number += 1
            }
        }
        return id
    }

    func close() throws {
        try db.close()
        try FileManager.default.removeItem(at: root)
    }
}

@Test func lineGivenToAnotherPersonLeavesTheVoice() throws {
    let catalog = try FictionalCatalog()
    let meeting = try catalog.meeting([aglaya], seconds: 30)
    try catalog.db.write { db in
        let run = try String.fetchOne(db, sql: "SELECT id FROM runs WHERE meeting=?", arguments: [meeting.uuidString])!
        let other = UUID().uuidString
        try db.execute(sql: "INSERT INTO people(id,meeting,name,externalID) VALUES (?,?,?,?)",
                       arguments: [other, meeting.uuidString, boris.name, boris.card])
        for (i, start) in [0, 10, 20].enumerated() {
            try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,'Метка',?,?)",
                           arguments: [run, i, Int64(start) * second, Int64(start + 4) * second])
            try db.execute(sql: "INSERT INTO turns(run,id,channel,startUS,endUS,speaker,text,overlap) VALUES (?,?,'remote',?,?,1,'Метка',0)",
                           arguments: [run, "remote-\(i)", Int64(start) * second, Int64(start + 4) * second])
        }
        try db.execute(sql: "INSERT INTO assignments(run,turn,lastWord,person) VALUES (?,'remote-1',1,?)", arguments: [run, other])
    }
    let voices = try catalog.db.read { try MeetingStore.signedVoices($0, audioRoot: catalog.root).voices }
    #expect(voices.count == 1)
    #expect(VoiceChunks.speechUS(voices[0].intervals) == 26 * second)
    #expect(!voices[0].intervals.contains { $0.intersecting(Span(10 * second, 14 * second)!) != nil })
    try catalog.close()
}

@Test func nameCopiedToAVoiceWithoutSpeechIsNoAppearance() throws {
    let catalog = try FictionalCatalog()
    let meeting = try catalog.meeting([aglaya])
    try catalog.db.write { db in
        let run = try String.fetchOne(db, sql: "SELECT id FROM runs WHERE meeting=?", arguments: [meeting.uuidString])!
        let person = UUID().uuidString
        try db.execute(sql: "INSERT INTO voiceGroups VALUES (?,2)", arguments: [run])
        try db.execute(sql: "INSERT INTO people(id,meeting,name,externalID) VALUES (?,?,?,?)",
                       arguments: [person, meeting.uuidString, boris.name, boris.card])
        try db.execute(sql: "INSERT INTO assignments(run,voice,person) VALUES (?,2,?)", arguments: [run, person])
    }
    let voices = try catalog.db.read { try MeetingStore.signedVoices($0, audioRoot: catalog.root).voices }
    #expect(voices.map(\.person) == [aglaya.card])
    try catalog.close()
}

@Test func adjacentRepliesOfDifferentVoicesGivenToThirdPersonLeaveBothVoices() throws {
    let catalog = try FictionalCatalog()
    let meeting = try catalog.meeting([aglaya, boris], seconds: 25)
    try catalog.db.write { db in
        let run = try String.fetchOne(db, sql: "SELECT id FROM runs WHERE meeting=?", arguments: [meeting.uuidString])!
        let third = UUID().uuidString
        try db.execute(sql: "INSERT INTO people(id,meeting,name,externalID) VALUES (?,?,?,?)",
                       arguments: [third, meeting.uuidString, vlas.name, vlas.card])
        // Voice 1 speaks 0..25s; its last reply is 20..25s. Voice 2 speaks 25..50s; its first reply is 25.2..30s.
        // Because the pause between 25.0s and 25.2s is under 1.5s, TranscriptLines merges both edited replies into one line.
        let turns: [(Int, Int, Int64, Int64)] = [
            (0, 1, 0, 19 * second),
            (1, 1, 20 * second, 25 * second),
            (2, 2, 25 * second + 200_000, 30 * second),
            (3, 2, 31 * second, 49 * second),
        ]
        for (i, voice, start, end) in turns {
            try db.execute(sql: "INSERT INTO words VALUES (?,'remote',?,'Метка',?,?)", arguments: [run, i, start, end])
            try db.execute(sql: "INSERT INTO turns(run,id,channel,startUS,endUS,speaker,text,overlap) VALUES (?,?,'remote',?,?,?,'Метка',0)",
                           arguments: [run, "remote-\(i)", start, end, voice])
        }
        try db.execute(sql: "INSERT INTO assignments(run,turn,lastWord,person) VALUES (?,'remote-1',1,?)", arguments: [run, third])
        try db.execute(sql: "INSERT INTO assignments(run,turn,lastWord,person) VALUES (?,'remote-2',2,?)", arguments: [run, third])
    }
    let voices = try catalog.db.read { try MeetingStore.signedVoices($0, audioRoot: catalog.root).voices }
    let first = try #require(voices.first { $0.voice == 1 })
    let secondVoice = try #require(voices.first { $0.voice == 2 })
    #expect(!first.intervals.contains { $0.intersecting(Span(20 * second, 25 * second)!) != nil })
    #expect(!secondVoice.intervals.contains { $0.intersecting(Span(25 * second + 200_000, 30 * second)!) != nil })
    #expect(VoiceChunks.speechUS(first.intervals) == 20 * second)
    #expect(VoiceChunks.speechUS(secondVoice.intervals) == 20 * second + 200_000)
    try catalog.close()
}
