import Foundation
import WhisprCore

public enum ModelSource: Sendable {
    /// The pinned Hugging Face mirror repository, or the upstream FluidInference files before publication.
    case huggingFace
    /// A kit root with the same Models/ hierarchy as the destination.
    case folder(URL)
}

public struct ModelPreparationProgress: Sendable {
    public let file: String
    /// Bytes in completed files plus bytes staged for the current file. Can decrease on repair.
    public let completedBytes: Int64
    public let totalBytes: Int64
}

public enum ModelPreparationError: LocalizedError, Equatable {
    case unpublished(String), missing(String), integrity(String), unsafePath(String)
    case redirect(String), response(String, Int), range(String), busy

    public var errorDescription: String? {
        switch self {
        case .unpublished(let file): "Для \(file) ещё не опубликована закреплённая ревизия. Укажите локальную папку."
        case .missing(let file): "В источнике отсутствует файл модели \(file)."
        case .integrity(let file): "Размер или SHA-256 файла \(file) не совпадает с каталогом моделей."
        case .unsafePath(let file): "Небезопасный путь файла модели \(file)."
        case .redirect(let file): "Запрещённый переход при загрузке \(file)."
        case .response(let file, let status): "Сервер вернул HTTP \(status) при загрузке \(file)."
        case .range(let file): "Сервер вернул неверный диапазон для \(file)."
        case .busy: "Подготовка моделей в этом каталоге уже запущена."
        }
    }
}

public struct ModelPreparation: Sendable {
    let root: URL
    let models: [ModelDescriptor]
    let configuration: URLSessionConfiguration

    public init(root: URL, models: [ModelDescriptor] = ModelCatalog.models) {
        self.init(root: root, models: models, configuration: .ephemeral)
    }

    init(root: URL, models: [ModelDescriptor], configuration: URLSessionConfiguration) {
        self.root = root
        self.models = models
        self.configuration = configuration
    }

    /// Cancel the calling task to stop. A stream created with .bufferingNewest(1) suits a UI.
    public func prepare(from source: ModelSource, progress: AsyncStream<ModelPreparationProgress>.Continuation? = nil) async throws {
        defer { progress?.finish() }
        try Task.checkCancellation()
        let store = try ModelFiles(root: root)
        defer { store.unlock() }
        let total = models.flatMap(\.files).reduce(Int64(0)) { $0 + $1.size }
        let remote = ModelDownload(configuration: configuration)
        defer { remote.close() }
        var completed: Int64 = 0
        for model in models {
            for file in model.files {
                try Task.checkCancellation()
                let base = completed
                func report(_ bytes: Int64) {
                    progress?.yield(.init(file: file.path, completedBytes: base + bytes, totalBytes: total))
                }
                let destination = try store.destination(for: file)
                if try !ModelFiles.verified(destination, file: file) {
                    let part = destination.appendingPathExtension("part")
                    let output = try ModelFiles.openPartial(part)
                    do {
                        try await stage(file, model: model, source: source, remote: remote, output: output,
                                        part: part, report: report)
                        try output.close()
                    } catch {
                        try? output.close()
                        throw error
                    }
                    try Task.checkCancellation()
                    try ModelFiles.install(part, at: destination)
                }
                completed += file.size
                report(file.size)
            }
        }
    }

    private func stage(_ file: ModelFile, model: ModelDescriptor, source: ModelSource, remote: ModelDownload,
                       output: FileHandle, part: URL, report: (Int64) -> Void) async throws {
        var offset = Int64(try output.seekToEnd())
        if offset == file.size, try ModelFiles.verified(part, file: file) { return }
        if case .folder = source {
            // Always authenticate every byte of a local source, even with a saved network prefix.
            try output.truncate(atOffset: 0)
            offset = 0
        } else if offset >= file.size {
            try output.truncate(atOffset: 0)
            offset = 0
        }
        while true {
            report(offset)
            switch source {
            case .folder(let folder):
                try ModelFiles.copy(file, from: folder, to: output, report: report)
            case .huggingFace:
                try await remote.copy(file, url: Self.sourceURL(file, model: model), to: output, offset: offset, report: report)
            }
            if try ModelFiles.verified(part, file: file) { return }
            try output.truncate(atOffset: 0)
            // A saved prefix may itself be damaged. Retry once from byte zero.
            guard offset > 0 else { throw ModelPreparationError.integrity(file.path) }
            offset = 0
        }
    }

    static func sourceURL(_ file: ModelFile, model: ModelDescriptor) throws -> URL {
        let hub = URL(string: "https://huggingface.co")!
        if let revision = model.ownerRevision {
            return hub.appending(path: "\(ModelCatalog.ownerRepository)/resolve/\(revision)/\(file.path)")
        }
        let components = file.path.split(separator: "/")
        let repository: String
        switch components.dropFirst().first {
        case "Nemotron3": repository = "nemotron-3-diarization-coreml"
        case "LocalVQE": repository = "localvqe-coreml"
        case "Silero": repository = "silero-vad-coreml"
        case "SpeakerDiarization": repository = "speaker-diarization-coreml"
        default: throw ModelPreparationError.unpublished(file.path)
        }
        let path = components.dropFirst(2).joined(separator: "/")
        return hub.appending(path: "FluidInference/\(repository)/resolve/\(model.sourceRevision)/\(path)")
    }
}
