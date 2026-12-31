import Foundation

/// Match effective group names by source speech time. Voice numbers are local to a run.
package struct AssignmentTransfer {
    package let groups: [Int: String]
    package let voiceMap: [Int: Int]
    package let untransferred: Int

    package init(from source: [Turn], to target: [Turn], groups: [Int: String], before limit: Int64 = .max) {
        let old = source.filter { $0.channel == .remote }
        let new = target.filter { $0.channel == .remote }
        let sourceTime = Self.voiceTime(old, before: limit)
        let targetTime = Self.voiceTime(new, before: limit)
        var targetsBySource: [Int: [Int]] = [:]
        var sourceCount: [Int: Int] = [:]
        for (voice, time) in sourceTime {
            for (next, other) in targetTime {
                let shared = time.intersection(other).count
                if shared > time.count / 2 && shared > other.count / 2 {
                    targetsBySource[voice, default: []].append(next)
                    sourceCount[next, default: 0] += 1
                }
            }
        }
        var voiceMap: [Int: Int] = [:]
        for (voice, matches) in targetsBySource where matches.count == 1 {
            if let next = matches.first, sourceCount[next] == 1 {
                voiceMap[voice] = next
            }
        }
        var names: [Int: String] = [:]
        for (voice, person) in groups {
            if let next = voiceMap[voice] {
                names[next] = person
            }
        }
        self.voiceMap = voiceMap
        self.groups = names

        untransferred = groups.count - names.count
    }

    // IndexSet stores disjoint ranges, so overlapping turns of one voice count once.
    private static func voiceTime(_ turns: [Turn], before limit: Int64) -> [Int: IndexSet] {
        var time: [Int: IndexSet] = [:]
        for turn in turns {
            guard turn.span.startUS < limit, case .remote(let voice) = turn.speaker else { continue }
            time[voice, default: []].insert(integersIn: Int(turn.span.startUS)..<Int(min(turn.span.endUS, limit)))
        }
        return time
    }
}
