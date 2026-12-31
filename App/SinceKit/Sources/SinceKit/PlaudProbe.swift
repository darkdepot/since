import Foundation
import SwiftUI

public struct PlaudProbeResult: Sendable {
    public let recordingsReceived: Int
    public let latest: PlaudRecording?
    public let segments: [PlaudSegment]
    public var transcriptProcessing: Bool { latest != nil && segments.isEmpty }
}

/// Runs the same read path as the panel, independently testable without UI or owner data.
public struct PlaudProbe: Sendable {
    private let source: any PlaudSource
    public init(source: any PlaudSource) { self.source = source }

    public func run() async throws -> PlaudProbeResult {
        let page = try await source.recordings(.init(page: 1, pageSize: 20))
        if let error = page.errors.first { throw error }
        let latest = page.data.max { $0.start < $1.start }
        guard let latest else { return PlaudProbeResult(recordingsReceived: 0, latest: nil, segments: []) }
        let segments = try await PlaudTranscriptReader.read(source: source, recordingID: latest.id)
        return PlaudProbeResult(recordingsReceived: page.data.count, latest: latest, segments: segments)
    }
}

@MainActor
public final class PlaudProbeModel: ObservableObject {
    @Published public private(set) var authentication: PlaudAuthentication?
    @Published public private(set) var result: PlaudProbeResult?
    @Published public private(set) var error: String?
    @Published public private(set) var busy = false
    private let source: any PlaudSource
    private let onAuthenticated: () -> Void

    public convenience init() {
        let defaults = UserDefaults.standard
        self.init(source: MCPPlaudSource(previouslySignedIn: defaults.bool(forKey: "plaudHasConnected")),
                  onAuthenticated: { defaults.set(true, forKey: "plaudHasConnected") })
    }

    public init(source: any PlaudSource, onAuthenticated: @escaping () -> Void = {}) {
        self.source = source
        self.onAuthenticated = onAuthenticated
    }

    public func refreshAuthentication() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            authentication = try await source.authentication()
            if authentication == .signedIn { onAuthenticated() }
            error = nil
        }
        catch { present(error) }
    }

    public func signIn() async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await source.signIn()
            authentication = try await source.authentication()
            if authentication == .signedIn { onAuthenticated() }
        } catch { present(error) }
    }

    public func check() async {
        guard !busy else { return }
        busy = true
        result = nil
        error = nil
        defer { busy = false }
        do {
            result = try await PlaudProbe(source: source).run()
            authentication = .signedIn
            onAuthenticated()
        } catch { present(error) }
    }

    private func present(_ error: Error) {
        let typed = error as? PlaudError ?? (error is CancellationError ? .cancelled : .processFailed)
        if typed == .notSignedIn { authentication = .notSignedIn }
        if typed == .authenticationExpired { authentication = .expired }
        self.error = typed.localizedDescription
    }
}
