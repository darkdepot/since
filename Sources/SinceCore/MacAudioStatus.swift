/// Evidence from a single observation window on the common host clock.
public enum MacAudioStatus: Equatable, Sendable {
    case waiting, sound, silence
    case denied, noData(sinceUS: Int64)

    public static func evaluate(accessCode: Int?, nowUS: Int64, originUS: Int64,
                                lastPacketEndUS: Int64?, receivedSamples: Bool,
                                nonzero: Bool, playingSinceUS: Int64? = 0) -> Self {
        if accessCode == 1 { return .denied }
        if receivedSamples && nonzero { return .sound }
        guard let playingSinceUS else { return .silence }
        let boundary = max(originUS, lastPacketEndUS ?? originUS, playingSinceUS)
        if !receivedSamples && nowUS - boundary >= (lastPacketEndUS == nil ? 3_000_000 : 2_000_000) {
            return .noData(sinceUS: boundary)
        }
        return receivedSamples ? .silence : .waiting
    }
}
