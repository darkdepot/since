import CryptoKit
import Foundation
import WhisprCore

public struct ModelFileIssue: Hashable, Sendable {
    public enum Reason: Hashable, Sendable { case missing, damaged, notExecutable }
    public let name: String
    public let directory: URL
    public let reason: Reason
}

public struct ModelReadiness: Sendable {
    public let role: ModelRole
    public let issues: [ModelFileIssue]
    public var isReady: Bool { issues.isEmpty }
}

public struct ModelKit: Sendable {
    public let root: URL
    private let models: [ModelDescriptor]

    public init(root: URL) {
        self.init(root: root, models: ModelCatalog.models)
    }

    init(root: URL, models: [ModelDescriptor]) {
        self.root = root
        self.models = models
    }

    /// Returns one result per model role. Use `states.allSatisfy(\.isReady)` for the whole kit.
    public func readiness() async throws -> [ModelReadiness] {
        try ModelRole.allCases.map { role in
            let files = models.filter { $0.role == role }.flatMap(\.files)
            return ModelReadiness(role: role, issues: try issues(in: files))
        }
    }

    func issues(in files: [ModelFile]) throws -> [ModelFileIssue] {
        try files.compactMap { try verify($0.path, hash: $0.sha256, size: $0.size) }
    }

    package func recognitionModelDirectory() throws -> URL {
        let failures = try issues(in: ModelCatalog.recognition.files)
        guard failures.isEmpty else { throw RecognitionFailure.unavailable(failures) }
        return root.appending(path: "Models/GigaAMCoreML")
    }

    public func echoModelDirectory() throws -> URL {
        let directory = root.appending(path: "Models/LocalVQE")
        let files = models.filter { $0.role == .echo }.flatMap(\.files)
        if try !issues(in: files).isEmpty { throw EchoModelUnavailable(directory: directory) }
        return directory
    }

    public func voiceEmbeddingModelDirectory() throws -> URL {
        let failures = try issues(in: ModelCatalog.voiceEmbedding.files)
        guard failures.isEmpty else { throw VoiceModelError.unavailable }
        return root.appending(path: ModelCatalog.voiceEmbeddingBundle)
    }

    #if DEBUG
    public static let liveEchoRevision = "4205430781c240397073d6f7bf676fb4c732fc12"
    public static let liveEchoBundle = "localvqe-v1.2-1.3M-16ms.mlmodelc"

    public func liveEchoModel() throws -> URL {
        try liveEchoModel(files: ModelManifest.liveEchoFiles)
    }

    func liveEchoModel(files: [(path: String, sha256: String)]) throws -> URL {
        for file in files {
            if try verify(file.path, hash: file.sha256) != nil {
                throw EchoModelUnavailable(directory: root)
            }
        }
        return root.appending(path: "Models/LocalVQE").appending(path: Self.liveEchoBundle)
    }

    public static var liveEchoRemotePaths: [String] {
        ModelManifest.liveEchoFiles.map { String($0.path.dropFirst("Models/LocalVQE/".count)) }
    }
    #endif

    private func issue(_ url: URL, _ reason: ModelFileIssue.Reason) -> ModelFileIssue {
        ModelFileIssue(name: url.lastPathComponent, directory: url.deletingLastPathComponent(), reason: reason)
    }

    private func verify(_ path: String, hash: String, size: Int64? = nil) throws -> ModelFileIssue? {
        try Task.checkCancellation()
        let url = root.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return issue(url, .missing) }
        do {
            if let size {
                let info = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey])
                guard info.fileSize.map(Int64.init) == size else { return issue(url, .damaged) }
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var digest = SHA256()
            var bytesRead: Int
            repeat {
                try Task.checkCancellation()
                // FileHandle bridges through autoreleased NSData. Drop each block before reading the next.
                bytesRead = try autoreleasepool {
                    guard let chunk = try file.read(upToCount: 1024 * 1024) else { return 0 }
                    digest.update(data: chunk)
                    return chunk.count
                }
            } while bytesRead > 0
            return Self.matches(digest.finalize(), hash) ? nil : issue(url, .damaged)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return issue(url, .damaged)
        }
    }

    private static func matches(_ digest: SHA256.Digest, _ expected: String) -> Bool {
        let hex = Array("0123456789abcdef".utf8)
        return digest.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }.elementsEqual(expected.utf8)
    }
}

public struct EchoModelUnavailable: Error, Sendable {
    public let directory: URL
}
