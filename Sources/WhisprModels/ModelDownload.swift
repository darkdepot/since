import Foundation
import WhisprCore

private final class StopRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct ModelDownload {
    let session: URLSession

    init(configuration: URLSessionConfiguration) {
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
    }

    func close() { session.invalidateAndCancel() }

    private func redirect(_ response: HTTPURLResponse, from url: URL, file: ModelFile) throws -> URL {
        guard let location = response.value(forHTTPHeaderField: "Location"),
              let next = URL(string: location, relativeTo: url)?.absoluteURL,
              next.scheme == "https", next.user == nil, next.password == nil, next.port == nil,
              let host = next.host?.lowercased() else { throw ModelPreparationError.redirect(file.path) }
        switch response.statusCode {
        case 302 where host.hasSuffix(".hf.co") && location.lowercased().hasPrefix("https://"):
            return next
        case 307 where host == url.host && location.hasPrefix("/") && !location.hasPrefix("//"):
            return next
        default:
            throw ModelPreparationError.redirect(file.path)
        }
    }

    func copy(_ file: ModelFile, url: URL, to output: FileHandle, offset: Int64,
              report: (Int64) -> Void) async throws {
        var target = url
        for hop in 0...5 {
            try Task.checkCancellation()
            var request = URLRequest(url: target)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw ModelPreparationError.response(file.path, 0) }
            var count = offset
            switch http.statusCode {
            case 300..<400:
                bytes.task.cancel()
                guard hop < 5 else { throw ModelPreparationError.redirect(file.path) }
                target = try redirect(http, from: target, file: file)
                continue
            case 404: throw ModelPreparationError.missing(file.path)
            case 206:
                guard http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(file.size - 1)/\(file.size)" else {
                    throw ModelPreparationError.range(file.path)
                }
            case 200:
                // Some servers ignore Range. Never append a full body to a saved prefix.
                try output.truncate(atOffset: 0)
                count = 0
            default: throw ModelPreparationError.response(file.path, http.statusCode)
            }
            defer { bytes.task.cancel() }
            var buffer = Data()
            buffer.reserveCapacity(64 * 1024)
            func flush() throws {
                defer { buffer.removeAll(keepingCapacity: true) }
                guard !buffer.isEmpty else { return }
                count += Int64(buffer.count)
                guard count <= file.size else { throw ModelPreparationError.integrity(file.path) }
                try output.write(contentsOf: buffer)
                report(count)
            }
            do {
                for try await byte in bytes {
                    buffer.append(byte)
                    if buffer.count == 64 * 1024 {
                        try flush()
                        try Task.checkCancellation()
                    }
                }
            } catch {
                // A short interrupted response may contain less than one disk write.
                try flush()
                throw error
            }
            try flush()
            try Task.checkCancellation()
            guard count == file.size else { throw ModelPreparationError.range(file.path) }
            return
        }
    }
}
