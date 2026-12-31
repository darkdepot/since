import Foundation

/// Optional source for a read-only display transform. The embedder maps the
/// selection back to its immutable source before the normal clipboard writer
/// creates any representation. Nil/invalid mappings must never copy display
/// control syntax. Unconfigured editors keep their existing raw-markdown copy.
public protocol MarkdownSelectionCopySource: Sendable {
    func markdown(for displayedText: String, selection: NSRange) -> String?
}
