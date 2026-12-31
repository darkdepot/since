#if DEBUG
import CryptoKit
import Foundation
import WhisprCore

extension ModelKit {
    package func verifiedRecognitionIdentity() async throws -> (name: String, fingerprint: String) {
        let files = ModelCatalog.recognition.files
        let issues = try issues(in: files)
        guard issues.isEmpty else { throw RecognitionFailure.unavailable(issues) }
        let units = GigaAMRecognizer.defaultEncoderUnits.rawValue
        let runtime = "gigaam-coreml-raw-v8-encoder-\(units)-\(GigaAMSegmentation.maximumSeconds)s"
        return (ModelManifest.recognitionName, Self.recognitionFingerprint(files: files, runtime: runtime))
    }

    static func recognitionFingerprint(files: [ModelFile], runtime: String) -> String {
        let rows = files.sorted { $0.path < $1.path }.map { "\($0.path)\t\($0.sha256)" }
        return digest(Data(([runtime] + rows).joined(separator: "\n").utf8))
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
