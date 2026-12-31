import Foundation
import Observation
import WhisprAnalysis
import WhisprCore
import WhisprModels

@MainActor @Observable final class SpeechModels {
    enum State: Equatable {
        case checking, ready
        case missing([String])
        case preparing(file: String, percent: Int)
        case failed(String)
    }
    typealias Progress = @MainActor @Sendable (String, Int64, Int64) -> Void
    typealias Prepare = @Sendable (@escaping Progress) async throws -> Void
    private let inspect: @Sendable () async throws -> [String]
    private let prepareFiles: Prepare
    private let voiceNamingEnabled: Bool
    private let voiceModelReady: @Sendable () async -> Bool
    private let prepareVoiceModel: @Sendable () async throws -> Void
    private let voiceRetryDelay: Duration
    private(set) var state: State = .checking
    @ObservationIgnored private(set) var voiceModelAvailable = false
    @ObservationIgnored var onVoiceModelReady: (@MainActor () -> Void)?
    private var preparation: Task<Void, Never>?
    @ObservationIgnored private var voicePreparation: Task<Void, Never>?

    init(inspect: @escaping @Sendable () async throws -> [String],
         prepare: @escaping Prepare,
         voiceNamingEnabled: Bool = false,
         voiceModelReady: @escaping @Sendable () async -> Bool = { false },
         prepareVoiceModel: @escaping @Sendable () async throws -> Void = {},
         voiceRetryDelay: Duration = .seconds(60)) {
        self.inspect = inspect
        self.prepareFiles = prepare
        self.voiceNamingEnabled = voiceNamingEnabled
        self.voiceModelReady = voiceModelReady
        self.prepareVoiceModel = prepareVoiceModel
        self.voiceRetryDelay = voiceRetryDelay
    }

    deinit {
        voicePreparation?.cancel()
    }

    convenience init(root: URL, voiceNamingEnabled: Bool = false) {
        self.init(inspect: {
            try await ModelKit(root: root).readiness().flatMap { model in
                let name: String = switch model.role {
                case .recognition: "Speech recognition"
                case .voices: "Speaker identification"
                case .echo: "Echo removal"
                }
                return model.issues.map { issue in
                    let reason: String = switch issue.reason {
                    case .missing: "missing"
                    case .damaged: "damaged"
                    case .notExecutable: "not executable"
                    }
                    return "\(name) · \(issue.name) is \(reason)"
                }
            }
        }, prepare: { progress in
            let (events, sink) = AsyncStream<ModelPreparationProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
            async let download: Void = ModelPreparation(root: root).prepare(from: .huggingFace, progress: sink)
            for await event in events {
                await progress(event.file, event.completedBytes, event.totalBytes)
            }
            try await download
        }, voiceNamingEnabled: voiceNamingEnabled, voiceModelReady: {
            (try? ModelKit(root: root).voiceEmbeddingModelDirectory()) != nil
        }, prepareVoiceModel: {
            try await ModelPreparation(root: root, models: [ModelCatalog.voiceEmbedding]).prepare(from: .huggingFace)
        })
    }

    func check() async {
        guard preparation == nil else { return }
        if case .failed = state { return }
        state = .checking
        do { try await verify() }
        catch { if !Task.isCancelled { state = .failed(Self.reason(error)) } }
    }

    private func verify() async throws {
        let issues = try await inspect()
        try Task.checkCancellation()
        state = issues.isEmpty ? .ready : .missing(issues)
        if issues.isEmpty { scheduleVoiceModelIfNeeded() }
    }

    /// Background check on app launch: downloads the voice model once core models are ready
    /// without altering the visible `state` or surfacing download errors.
    func ensureVoiceModelInBackground() async {
        guard voiceNamingEnabled, voicePreparation == nil, !voiceModelAvailable else { return }
        let issues = (try? await inspect()) ?? ["unavailable"]
        guard !Task.isCancelled, issues.isEmpty else { return }
        scheduleVoiceModelIfNeeded()
    }

    private func scheduleVoiceModelIfNeeded() {
        guard voiceNamingEnabled, voicePreparation == nil, !voiceModelAvailable else { return }
        voicePreparation = Task(priority: .utility) { [weak self] in
            defer { self?.voicePreparation = nil }
            while !Task.isCancelled {
                guard let self else { return }
                if await self.voiceModelReady() {
                    self.voiceModelAvailable = true
                    self.onVoiceModelReady?()
                    return
                }
                do {
                    try await self.prepareVoiceModel()
                    if await self.voiceModelReady() { continue }
                } catch is CancellationError {
                    return
                } catch {
                    // Busy downloader or offline network: stay silent and retry later.
                }
                do {
                    try await Task.sleep(for: self.voiceRetryDelay)
                } catch {
                    return
                }
            }
        }
    }

    @discardableResult func prepare() -> Task<Void, Never>? {
        guard preparation == nil else { return nil }
        state = .preparing(file: "", percent: 0)
        preparation = Task { [self] in
            defer { preparation = nil }
            do {
                try await prepareFiles { [weak self] file, completed, total in
                    guard total > 0, !Task.isCancelled else { return }
                    let percent = Int(min(1, max(0, Double(completed) / Double(total))) * 100)
                    self?.state = .preparing(file: URL(filePath: file).lastPathComponent, percent: percent)
                }
                try Task.checkCancellation()
                state = .checking
                try await verify()
            } catch {
                state = .failed(Task.isCancelled ? "Preparation cancelled" : Self.reason(error))
            }
        }
        return preparation
    }

    func cancel() { preparation?.cancel() }

    private static func reason(_ error: Error) -> String {
        switch error {
        case ModelPreparationError.busy: "Preparation already in progress"
        case ModelPreparationError.integrity: "Damaged download"
        case ModelPreparationError.response(_, let code): "Download failed · HTTP \(code)"
        case ModelPreparationError.missing, ModelPreparationError.unpublished: "Model file unavailable"
        case ModelPreparationError.unsafePath: "Invalid model folder"
        case ModelPreparationError.range, ModelPreparationError.redirect: "Invalid download response"
        case is URLError: "Couldn’t connect to the model server"
        case CocoaError.fileWriteOutOfSpace: "Not enough disk space"
        default: "Couldn’t read or save model files"
        }
    }
}
