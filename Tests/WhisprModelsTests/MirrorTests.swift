import Foundation
import Testing
import WhisprAnalysis
import WhisprCore
import WhisprModels

/// Set WHISPR_VERIFY_MODEL_MIRROR to a staged folder or to "published" after pinning the upload.
@Test(.enabled(if: ProcessInfo.processInfo.environment["WHISPR_VERIFY_MODEL_MIRROR"] != nil))
func completeMirrorPreparesAllModelsInAnEmptyKit() async throws {
    let input = try #require(ProcessInfo.processInfo.environment["WHISPR_VERIFY_MODEL_MIRROR"])
    let source: ModelSource
    if input == "published" {
        let revision = try #require(ModelCatalog.ownerRevision)
        try #require(revision.wholeMatch(of: /[0-9a-f]{40}/) != nil)
        try #require(ModelCatalog.models.allSatisfy { $0.ownerRevision == revision })
        source = .huggingFace
    } else {
        try #require(input.hasPrefix("/"))
        source = .folder(URL(filePath: input))
    }

    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let kit = ModelKit(root: root)
    let before = try await kit.readiness()
    try #require(before.allSatisfy { !$0.isReady })
    try await ModelPreparation(root: root).prepare(from: source)
    let after = try await kit.readiness()
    #expect(after.map(\.role) == ModelRole.allCases)
    #expect(after.allSatisfy { $0.isReady })
}
