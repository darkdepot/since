import Foundation

struct FaviconResponse: Sendable {
    let status: Int
    var location: String? = nil
    var data = Data()
    var remoteAddresses: [String?] = []
}

enum FaviconFailure: Error { case response, address, limit, timeout }

enum FaviconBody: Sendable {
    case page, image, photo
    var limit: Int {
        switch self {
        case .page: return 1024 * 1024
        case .image: return 512 * 1024
        case .photo: return PersonPhoto.urlLimit
        }
    }
}

/// The streaming boundary shared by the real URLSession delegate and limit tests.
struct FaviconBuffer {
    let body: FaviconBody
    private(set) var data = Data()
    private(set) var complete = false

    mutating func append(_ chunk: Data) throws {
        guard !complete, !chunk.isEmpty else { return }
        let previousCount = data.count
        let remaining = body.limit - previousCount
        data.append(chunk.prefix(remaining))
        if body == .page {
            // ASCII comparison preserves original bytes even for malformed UTF-8;
            // only the new chunk and six boundary bytes need scanning.
            let marker = Array("</head>".utf8)
            if data.count >= marker.count {
                for index in max(0, previousCount - 6)...(data.count - marker.count) {
                    if marker.indices.allSatisfy({ data[index + $0] | 32 == marker[$0] }) {
                        data = Data(data.prefix(index + marker.count))
                        complete = true
                        break
                    }
                }
            }
            if data.count == body.limit { complete = true }
        } else if chunk.count > remaining { throw FaviconFailure.limit }
    }
}

/// One hop only. The caller validates metrics before it can request another URL.
protocol FaviconTransport: Sendable {
    func get(_ url: URL, body: FaviconBody, timeout: TimeInterval) async throws -> FaviconResponse
}

struct URLSessionFaviconTransport: FaviconTransport {
    static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpAdditionalHeaders = ["User-Agent": "Since/1.0 (macOS)"]
        return config
    }

    func get(_ url: URL, body: FaviconBody, timeout: TimeInterval) async throws -> FaviconResponse {
        let delegate = FaviconTaskDelegate(body: body)
        let session = URLSession(configuration: Self.configuration(timeout: timeout), delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // Cancellation finishes the current hop; no subsequent request is admitted.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
                request.setValue("Since/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
                delegate.continuation = continuation
                session.dataTask(with: request).resume()
            }
        } onCancel: { session.invalidateAndCancel() }
    }
}

/// Callbacks are serialized by URLSession's delegate queue. The continuation is
/// assigned before resume. We collect only the bounded response prefix.
private final class FaviconTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let body: FaviconBody
    var continuation: CheckedContinuation<FaviconResponse, Error>?
    private var response: HTTPURLResponse?
    private var buffer: FaviconBuffer
    private var addresses: [String?] = []
    private var stoppedAtHead = false
    private var failure: Error?

    init(body: FaviconBody) { self.body = body; self.buffer = FaviconBuffer(body: body) }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        self.response = response
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response as? HTTPURLResponse
        completionHandler(self.response == nil ? .cancel : .allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        do {
            try buffer.append(chunk)
            if buffer.complete { stoppedAtHead = true; dataTask.cancel() }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        addresses = metrics.transactionMetrics.map(\.remoteAddress)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let failure { continuation.resume(throwing: failure) }
        else if let error, !stoppedAtHead { continuation.resume(throwing: error) }
        else if let response {
            continuation.resume(returning: FaviconResponse(status: response.statusCode,
                location: response.value(forHTTPHeaderField: "Location"), data: buffer.data, remoteAddresses: addresses))
        } else { continuation.resume(throwing: FaviconFailure.response) }
    }
}
