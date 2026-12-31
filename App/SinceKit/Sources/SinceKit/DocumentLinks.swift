import SwiftUI
import MarkdownEngine

/// In-text links to meeting documents:
/// `[Title](meet://document/<uuid>)` in a document, Notes or Summary. The
/// markdown stays as written; Meet draws the link chip with the document's
/// icon and opens the document itself. No system URL scheme is registered.
@MainActor public final class MeetDocumentLinks: InlineLinkActivationHandler {
    nonisolated static let scheme = "meet"
    nonisolated static let host = "document"

    /// What the chip needs from a stored document.
    struct Entry: Equatable, Sendable {
        let icon: String?
        let iconColor: String?
    }

    nonisolated static func url(for id: UUID) -> URL {
        URL(string: "\(scheme)://\(host)/\(id.uuidString.lowercased())")!
    }
    /// The document id of a `meet://document/<uuid>` link, case-insensitive.
    nonisolated static func documentID(_ url: URL) -> UUID? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == host else { return nil }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count == 1 else { return nil }
        return UUID(uuidString: String(parts[0]))
    }

    private(set) var entries: [UUID: Entry] = [:]
    private var watchers: [UUID: [UUID: AsyncStream<Void>.Continuation]] = [:]
    private let open: @MainActor (UUID) -> Void

    init(open: @escaping @MainActor (UUID) -> Void = { _ in }) { self.open = open }

    func entry(_ id: UUID) -> Entry? { entries[id] }

    /// Replaces the directory; chips of changed or removed documents redraw.
    func update(_ next: [UUID: Entry]) {
        let changed = Set(entries.keys).union(next.keys).filter { entries[$0] != next[$0] }
        entries = next
        for id in changed { watchers[id]?.values.forEach { $0.yield() } }
    }

    /// Fires whenever the document's chip appearance changes (icon, color, created, deleted).
    func changes(of id: UUID) -> AsyncStream<Void> {
        let token = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        watchers[id, default: [:]][token] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.watchers[id]?[token] = nil
                if self?.watchers[id]?.isEmpty == true { self?.watchers[id] = nil }
            }
        }
        return stream
    }

    /// Every `meet:` link stays inside Meet: an unknown document does nothing
    /// rather than asking macOS for a handler.
    public func claims(_ url: URL) -> Bool { url.scheme?.lowercased() == Self.scheme }
    public func activate(_ url: URL) {
        guard let id = Self.documentID(url) else { return }
        open(id)
    }
}

private struct MeetDocumentLinksKey: EnvironmentKey { static let defaultValue: MeetDocumentLinks? = nil }
extension EnvironmentValues {
    /// The app model's document directory and opener for Markdown editors.
    var meetDocumentLinks: MeetDocumentLinks? {
        get { self[MeetDocumentLinksKey.self] }
        set { self[MeetDocumentLinksKey.self] = newValue }
    }
}

extension MarkdownEditorConfiguration {
    /// Document chips and in-app opening for Notes, Summary and documents.
    func withDocumentLinks(_ links: MeetDocumentLinks?) -> MarkdownEditorConfiguration {
        var configuration = self
        configuration.services.linkIcons = MeetMarkdownLinkIcons(documents: links)
        configuration.services.linkActivation = links
        return configuration
    }
}
