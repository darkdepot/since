import CoreML
import Darwin
import Foundation
import WhisprCore

public struct RecognitionResult: Sendable {
    /// Intervals are relative to the derived 16 kHz file.
    public let words: [TimedWord]
    public let durationUS: Int64
    /// Recognition process high-water resident memory, in bytes on Darwin.
    public let peakRSS: Int64
}

public enum RecognitionFailure: Error, Sendable {
    case busy, workerFailed, invalidResponse
    case unavailable([ModelFileIssue])
}

/// One active recognition request and one waiting track per client.
public actor RecognitionClient {
    private let transcribe: @Sendable (URL, Channel) async throws -> RecognitionResult
    private var active = false
    private var waiting: (id: UUID, continuation: CheckedContinuation<Void, Error>)?

    package static func removeAbandonedWorkspaces() async throws {
        try await Task.detached(priority: .utility) { try RecognitionWorkspace.removeAbandoned() }.value
    }

    public init(kit: ModelKit) {
        self.init(kit: kit, encoderComputeUnits: GigaAMRecognizer.defaultEncoderUnits)
    }

    init(kit: ModelKit, encoderComputeUnits: MLComputeUnits) {
        let engine = RecognitionEngine(kit: kit, encoderComputeUnits: encoderComputeUnits)
        transcribe = { wav, _ in try await engine.recognize(wav) }
    }

    init(transcribe: @escaping @Sendable (URL, Channel) async throws -> RecognitionResult) {
        self.transcribe = transcribe
    }

    public func recognize(wav: URL, track: Channel) async throws -> RecognitionResult {
        try Task.checkCancellation()
        if active {
            guard waiting == nil else { throw RecognitionFailure.busy }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiting = (id, $0) }
            } onCancel: { Task { await self.removeWaiter(id) } }
        }
        active = true
        defer {
            if let next = waiting {
                waiting = nil
                next.continuation.resume()
            } else {
                active = false
            }
        }
        try Task.checkCancellation()
        return try await transcribe(wav, track)
    }

    private func removeWaiter(_ id: UUID) {
        guard let entry = waiting, entry.id == id else { return }
        waiting = nil
        entry.continuation.resume(throwing: CancellationError())
    }
}

/// Keep synchronous Core ML execution off the admission actor so it can accept or cancel a waiter.
private actor RecognitionEngine {
    let kit: ModelKit
    private var model: GigaAMRecognizer?

    let encoderComputeUnits: MLComputeUnits

    init(kit: ModelKit, encoderComputeUnits: MLComputeUnits) {
        self.kit = kit
        self.encoderComputeUnits = encoderComputeUnits
    }

    func recognize(_ wav: URL) throws -> RecognitionResult {
        do {
            try Task.checkCancellation()
            let models = try kit.recognitionModelDirectory()
            guard wav.isFileURL else { throw RecognitionFailure.invalidResponse }
            let recognizer = try model ?? GigaAMRecognizer(models: models, encoderComputeUnits: encoderComputeUnits)
            model = recognizer
            let samples = try GigaAMAudio.Input(file: wav)
            let words = try recognizer.wholeTrack(samples).words
            try Task.checkCancellation()
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return RecognitionResult(words: words, durationUS: Int64(samples.count) * 1_000_000 / 16_000,
                                     peakRSS: Int64(usage.ru_maxrss))
        } catch {
            model = nil
            if error is CancellationError { throw CancellationError() }
            throw error as? RecognitionFailure ?? .invalidResponse
        }
    }
}
