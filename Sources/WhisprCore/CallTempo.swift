import Foundation

package struct CallMark: Sendable {
    package enum Kind: String, Codable, CaseIterable, Sendable { case question, interrupt, ugu, silence }
    package let kind: Kind
    package let span: Span
    package init(_ kind: Kind, _ span: Span) { self.kind = kind; self.span = span }
}

package struct CallTimingEvents: Sendable {
    package enum Cause: String, Decodable, Sendable { case owner, collision }
    package struct Cut: Sendable {
        package let cause: Cause
        package let us: Int64
        package init(_ cause: Cause, at us: Int64) { self.cause = cause; self.us = us }
    }
    package var helperStart, helperReady, feedStart, stop: Int64?
    // The recorder closes the journal after flushing playback on Stop. The resulting
    // timestamp can be later than the last presented sample of the cut turn.
    package var stoppedAtEndUS: Int64?
    package var stoppedIndices: Set<Int>?
    package var cuts: [Int: Cut] = [:]
    package init() {}
}

package struct CallTempo: Encodable, Sendable {
    // Report thresholds use integer tenths. Acquisition and silence windows keep their original precision.
    private static func tenths(_ us: Int64) -> Int64 {
        let remainder = us % 100_000
        let whole = us / 100_000
        if remainder >= 50_000 { return whole + 1 }
        if remainder <= -50_000 { return whole - 1 }
        return whole
    }

    package struct Criterion: Encodable, Sendable {
        package let name: String
        package let valueTenths: Int64?
        package let limitTenths: Int64
        package let required: Bool
        package var count: Int?
        package var limitCount: Int?
        package enum Status: String, Encodable, Sendable {
            case passed = "в пределах", failed = "провал", unmeasured = "не измерен"
        }
        package let status: Status

        package var failure: String? {
            switch status {
            case .failed: "Превышен порог критерия «\(name)»."
            case .unmeasured where required: "Не измерен обязательный критерий «\(name)»."
            default: nil
            }
        }

        init(_ name: String, _ us: Int64?, limit: Int64, required: Bool) {
            self.name = name
            valueTenths = us.map(CallTempo.tenths)
            limitTenths = limit
            self.required = required
            status = valueTenths.map { $0 <= limit ? .passed : .failed } ?? .unmeasured
        }

        init(greetingCount: Int?) {
            name = "Повторы приветствия"
            required = true
            valueTenths = nil
            limitTenths = 0
            count = greetingCount
            limitCount = 0
            status = greetingCount.map { $0 == 0 ? .passed : .failed } ?? .unmeasured
        }

        private enum CodingKeys: CodingKey { case name, valueTenths, limitTenths, required, status, count, limitCount }
        package func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name)
            if let limitCount {
                try c.encode(count, forKey: .count)
                try c.encode(limitCount, forKey: .limitCount)
            } else {
                try c.encode(valueTenths, forKey: .valueTenths)
                try c.encode(limitTenths, forKey: .limitTenths)
            }
            try c.encode(required, forKey: .required)
            try c.encode(status, forKey: .status)
        }
    }

    package struct Times: Encodable, Sendable {
        package private(set) var valuesUS: [Int64] = []
        package var medianUS: Int64? {
            let sorted = valuesUS.sorted()
            guard !sorted.isEmpty else { return nil }
            let low = sorted[(sorted.count - 1) / 2], high = sorted[sorted.count / 2]
            // Truncate half a microsecond toward zero, including negative pauses.
            if low < 0 && high >= 0 { return (low + high) / 2 }
            if high < 0 { return high - (high - low) / 2 }
            return low + (high - low) / 2
        }
        package var maximumUS: Int64? { valuesUS.max() }
        enum CodingKeys: CodingKey { case valuesUS, medianUS, maximumUS }
        package func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(valuesUS, forKey: .valuesUS)
            try c.encode(medianUS, forKey: .medianUS)
            try c.encode(maximumUS, forKey: .maximumUS)
        }
        mutating func add(_ us: Int64) { valuesUS.append(us) }
    }

    package struct Counts: Encodable, Sendable {
        package var total = 0, completed = 0, disputed = 0, failed = 0
    }

    package var phraseToLiveUS: Int64?
    package var controlReference: [String: String]?
    package var connectionUS: Int64?
    package var connectionStatus = "не определено"
    package var silenceUS: Int64?
    package var silenceComplete: Bool?
    package var firstAgentUS: Int64?
    package var firstAgentStatus = "не измерен"
    package private(set) var criteria: [Criterion] = []
    package var questions = 0, answered = 0, missing = 0, repeats = 0
    package var responses = Times(), agentPauses = Times(), yields = Times()
    package var longestOverlapUS: Int64?
    package var marks: [String: Counts]?
    package var status = "определён"

    package init() {}

    private struct Audible {
        let turn: CallTurn
        let span: Span
        func contains(_ t: Int64) -> Bool { span.startUS <= t && t < span.endUS }
    }

    package static func score(turns: [CallTurn], owner: [TimedWord], endUS: Int64, events: CallTimingEvents,
                              control: Bool, agents: Int, marks: [CallMark]?, fastStart: Bool = false) -> Self {
        var result = measure(turns: fastStart ? turns.filter { !$0.phrase } : turns, owner: owner, endUS: endUS, events: events, control: control, marks: marks)
        let pair = control && agents == 2
        let first = Criterion("Первый агент", result.firstAgentUS, limit: 60, required: true)
        result.firstAgentStatus = first.status.rawValue
        result.criteria = [
            first,
            Criterion("Медиана ответа владельцу", result.responses.medianUS, limit: 25, required: true),
            Criterion("Наибольший ответ владельцу", result.responses.maximumUS, limit: 40, required: true),
            Criterion("Медиана уступки", result.yields.medianUS, limit: 15, required: pair),
            Criterion("Наибольшая уступка", result.yields.maximumUS, limit: 30, required: pair),
            Criterion("Медиана паузы между агентами", result.agentPauses.medianUS, limit: 25, required: pair),
            Criterion("Наибольшая пауза между агентами", result.agentPauses.maximumUS, limit: 60, required: pair),
            Criterion("Одновременная речь", result.longestOverlapUS, limit: 30, required: false)
        ]
        if fastStart { result.criteria.removeFirst() }
        if control {
            result.controlReference = ["Первый агент": "1,4–1,7 с", "Медиана ответа владельцу": "1,7–2,1 с",
                                       "Наибольший ответ владельцу": "2,6–3,2 с", "Медиана уступки": "1,4–1,9 с",
                                       "Медиана паузы между агентами": "0,8–2,4 с", "Наибольшая пауза между агентами": "4,4–6,1 с"]
        }
        return result
    }

    package mutating func includeGreeting(firstSoundUS: Int64?, repeats: Int?) -> [Criterion] {
        let rows = [Criterion("Первый звук от команды", firstSoundUS, limit: 30, required: true),
                    Criterion(greetingCount: repeats)]
        criteria.insert(contentsOf: rows, at: 0)
        firstAgentUS = firstSoundUS
        firstAgentStatus = rows[0].status.rawValue
        return rows
    }

    package mutating func includeRecordingStart(_ durationUS: Int64?) -> Criterion {
        let row = Criterion("Начало записи от команды", durationUS, limit: 5, required: true)
        criteria.insert(row, at: 0)
        return row
    }

    private static func measure(turns: [CallTurn], owner: [TimedWord], endUS: Int64, events: CallTimingEvents,
                                control: Bool, marks: [CallMark]?) -> Self {
        var result = Self()
        let rows = turns.compactMap { turn in turn.span.map { Audible(turn: turn, span: $0) } }
            .sorted { ($0.span.startUS, $0.turn.index) < ($1.span.startUS, $1.turn.index) }
        if let feed = events.feedStart {
            if let start = events.helperStart {
                result.connectionUS = feed - start
                result.connectionStatus = tenths(feed - start) <= 50 ? "в пределах ориентира" : "дольше ориентира"
            }
            if let first = rows.first(where: { $0.turn.agentOrder == 0 }) {
                let delay = first.span.startUS - feed
                result.firstAgentUS = delay
            }
        }
        let speech: [Span]
        if control {
            guard let marks, let feed = events.feedStart else { result.status = "не измерен"; return result }
            let active = marks.filter { $0.span.startUS >= feed }
            speech = active.filter { $0.kind != .silence }.map(\.span)
            result.controlMarks(active, rows: rows, events: events)
        } else {
            var spans = [Span]()
            for span in owner.map(\.span).sorted(by: { $0.startUS < $1.startUS }) {
                if let last = spans.last, span.startUS - last.endUS < 700_000 {
                    spans[spans.count - 1] = Span(last.startUS, max(last.endUS, span.endUS))!
                } else { spans.append(span) }
            }
            speech = spans
            result.conversation(speech, rows: rows, endUS: endUS)
        }
        let timelines = Dictionary(grouping: rows, by: \.turn.agent).values.map { agent in
            agent.reduce(into: IndexSet()) { $0.insert(integersIn: Int($1.span.startUS)..<Int($1.span.endUS)) }
        }
        if timelines.count == 2 {
            let shared = timelines[0].intersection(timelines[1])
            result.longestOverlapUS = Int64(shared.rangeView.map(\.count).max() ?? 0)
        }
        for (first, second) in zip(rows, rows.dropFirst()) where first.turn.agent != second.turn.agent {
            guard !speech.contains(where: { first.span.startUS <= $0.startUS && $0.startUS < second.span.startUS }) else { continue }
            result.agentPauses.add(second.span.startUS - first.span.endUS)
        }
        return result
    }

    private mutating func conversation(_ speech: [Span], rows: [Audible], endUS: Int64) {
        var interrupted = Set<Int>()
        for (i, span) in speech.enumerated() {
            let playing = rows.filter { $0.contains(span.startUS) }
            if !playing.isEmpty, span.durationUS < 600_000 { continue }
            for row in playing where interrupted.insert(row.turn.index).inserted {
                yields.add(row.span.endUS - span.startUS)
            }
            guard !rows.contains(where: { $0.contains(span.endUS) && $0.span.startUS < span.endUS }) else { continue }
            questions += 1
            let next = rows.first { $0.span.startUS >= span.endUS }?.span.startUS
            let repeatAt = i + 1 < speech.count ? speech[i + 1].startUS : nil
            if let repeatAt, repeatAt < next ?? .max, Self.tenths(repeatAt - span.endUS) <= 40 {
                repeats += 1
            } else if let next, Self.tenths(next - span.endUS) <= 40 {
                answered += 1
                responses.add(next - span.endUS)
            } else if Self.tenths(endUS - span.endUS) >= 40 { missing += 1 }
        }
    }

    private mutating func controlMarks(_ marks: [CallMark], rows: [Audible], events: CallTimingEvents) {
        var counts = Dictionary(uniqueKeysWithValues: CallMark.Kind.allCases.map { ($0.rawValue, Counts()) })
        let finalTurns = Dictionary(grouping: rows, by: \.turn.agent).compactMapValues { $0.last?.turn.index }
        for mark in marks {
            let start = mark.span.startUS, end = mark.span.endUS
            var count = counts[mark.kind.rawValue]!
            count.total += 1
            let playing = rows.filter { $0.contains(start) }
            switch mark.kind {
            case .question:
                questions += 1
                count.completed += 1
                if let response = rows.first(where: { $0.span.startUS >= end }), Self.tenths(response.span.startUS - end) <= 40 {
                    answered += 1
                    responses.add(response.span.startUS - end)
                } else { missing += 1 }
            case .interrupt:
                var completed = false, disputed = false, failed = false
                for row in playing {
                    let latency = row.span.endUS - start
                    yields.add(latency)
                    if Self.tenths(latency) > 30 { failed = true }
                    else if row.turn.cut {
                        switch events.cuts[row.turn.index]?.cause {
                        case .collision: disputed = true
                        case .owner: completed = true
                        case nil:
                            let directStop = events.stop.map { (start...row.span.endUS).contains($0) } ?? false
                            let finalStop = finalTurns[row.turn.agent] == row.turn.index
                                && events.stoppedAtEndUS.map { $0 >= start && Self.tenths($0 - start) <= 30 } == true
                            let stopped = events.stoppedIndices?.contains(row.turn.index) ?? (directStop || finalStop)
                            if !stopped { completed = true }
                        }
                    }
                }
                if failed { count.failed += 1 }
                else if disputed { count.disputed += 1 }
                else if completed { count.completed += 1 }
            case .ugu:
                if playing.contains(where: {
                    guard let cut = events.cuts[$0.turn.index] else { return false }
                    return cut.cause == .owner && cut.us >= start && cut.us - end <= 1_000_000
                }) { count.failed += 1 }
                else if !playing.isEmpty { count.completed += 1 }
            case .silence:
                if events.cuts.values.contains(where: { $0.cause == .owner && $0.us >= start && $0.us < end }) {
                    count.failed += 1
                } else if Self.solo(in: mark.span, rows: rows, events: events) { count.completed += 1 }
            }
            counts[mark.kind.rawValue] = count
        }
        let silence = marks.filter { $0.kind == .silence }.reduce(into: IndexSet()) {
            $0.insert(integersIn: Int($1.span.startUS)..<Int($1.span.endUS))
        }
        silenceUS = Int64(silence.count)
        silenceComplete = silence.count >= 60_000_000 && counts["silence"]!.completed > 0
        self.marks = counts
    }

    private static func solo(in silence: Span, rows: [Audible], events: CallTimingEvents) -> Bool {
        for agent in Set(rows.map(\.turn.agent)) {
            var own = IndexSet(), other = IndexSet()
            for row in rows {
                guard let span = row.span.intersecting(silence) else { continue }
                let range = Int(span.startUS)..<Int(span.endUS)
                if row.turn.agent != agent { other.insert(integersIn: range) }
                else if events.cuts[row.turn.index]?.cause != .owner { own.insert(integersIn: range) }
            }
            if own.subtracting(other).rangeView.contains(where: { $0.count >= 5_000_000 }) { return true }
        }
        return false
    }

    package static func scenarioWindows(_ marks: [CallMark], feedStart: Int64) -> IndexSet {
        var spoken = IndexSet(integersIn: 0..<Int(feedStart))
        for mark in marks where mark.kind != .silence && mark.span.startUS >= feedStart {
            spoken.insert(integersIn: Int(mark.span.startUS)..<Int(mark.span.endUS))
        }
        return spoken
    }

    package static func scenarioVoices(_ speech: [ScoredSpeech], spoken: IndexSet) -> Set<Int> {
        return Set(Dictionary(grouping: speech, by: \.voice).compactMap { voice, segments in
            var time = IndexSet()
            for segment in segments { time.insert(integersIn: Int(segment.span.startUS)..<Int(segment.span.endUS)) }
            return Double(time.intersection(spoken).count) >= Double(time.count) * 0.8 ? voice : nil
        })
    }
}
