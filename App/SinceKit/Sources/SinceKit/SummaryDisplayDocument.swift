import Foundation
import MarkdownEngine

/// Display bytes retain their source positions while the existing scanner
/// rewrites markdown. Generated decoration syntax has no source of its own.
struct SummarySourceText: Sendable {
    var bytes: [UInt8] = []
    var origins: [Range<Int>?] = []
    var text: String { String(decoding: bytes, as: UTF8.self) }
    var isEmpty: Bool { bytes.isEmpty }
    var last: UInt8? { bytes.last }
    init() {}
    init(original: String) {
        bytes = Array(original.utf8)
        origins = bytes.indices.map { $0..<($0 + 1) }
    }
    init(generated: String, origin: Range<Int>? = nil) {
        bytes = Array(generated.utf8)
        origins = Array(repeating: origin, count: bytes.count)
    }
    func slice(_ range: Range<Int>) -> Self {
        var result = Self()
        result.bytes = Array(bytes[range]); result.origins = Array(origins[range])
        return result
    }
    func origin(_ range: Range<Int>) -> Range<Int>? {
        var lower: Int?, upper: Int?
        for value in origins[range] {
            guard let value else { continue }
            lower = min(lower ?? value.lowerBound, value.lowerBound)
            upper = max(upper ?? value.upperBound, value.upperBound)
        }
        guard let lower, let upper else { return nil }
        return lower..<upper
    }
    mutating func append(_ other: Self) {
        bytes.append(contentsOf: other.bytes); origins.append(contentsOf: other.origins)
    }
    mutating func append(_ source: Self, range: Range<Int>) {
        bytes.append(contentsOf: source.bytes[range]); origins.append(contentsOf: source.origins[range])
    }
    mutating func appendByte(_ source: Self, at index: Int) {
        bytes.append(source.bytes[index]); origins.append(source.origins[index])
    }
    mutating func appendGenerated(_ text: String, origin: Range<Int>? = nil) {
        append(Self(generated: text, origin: origin))
    }
    mutating func insertGenerated(_ byte: UInt8, at index: Int) {
        bytes.insert(byte, at: index); origins.insert(nil, at: index)
    }
    mutating func removeLast() { bytes.removeLast(); origins.removeLast() }
    func replacing(_ old: String, with replacement: String) -> Self {
        let needle = Array(old.utf8)
        precondition(!needle.isEmpty)
        var result = Self(), index = 0
        while index < bytes.count {
            if index + needle.count <= bytes.count, bytes[index..<(index + needle.count)].elementsEqual(needle) {
                let range = index..<(index + needle.count)
                result.appendGenerated(replacement, origin: origin(range)); index += needle.count
            } else { result.appendByte(self, at: index); index += 1 }
        }
        return result
    }
    /// Compose with the engine's existing wiki-link storage/display transform.
    /// Its metadata owns the ranges; no second markdown parser is involved.
    func wikiDisplay() -> Self {
        let stored = text, state = WikiLinkService.makeDisplayState(from: stored)
        guard state.display != stored else { return self }
        var result = Self(), cursor = 0
        let ns = stored as NSString, shown = state.display as NSString
        for (key, metadata) in state.metadata.sorted(by: { $0.value.storageRange.location < $1.value.storageRange.location }) {
            let displayRange = NSRange(location: key.location, length: key.length)
            let sourceRange = metadata.storageRange
            guard let sourceIndices = Range(sourceRange, in: stored), displayRange.length >= 2 else { continue }
            let start = stored[..<sourceIndices.lowerBound].utf8.count
            let end = stored[..<sourceIndices.upperBound].utf8.count
            result.append(self, range: cursor..<start)
            // With Summary's no-op resolver the label is unchanged; only the
            // opaque suffix before the final ]] is removed by the engine.
            let prefixLength = displayRange.length - 2
            let prefix = ns.substring(with: NSRange(location: sourceRange.location, length: prefixLength))
            result.append(self, range: start..<(start + prefix.utf8.count))
            let close = shown.substring(with: NSRange(location: NSMaxRange(displayRange) - 2, length: 2))
            result.appendGenerated(close, origin: origin((start + prefix.utf8.count)..<end))
            cursor = end
        }
        result.append(self, range: cursor..<bytes.count)
        return result
    }
    func trimmingNewlines() -> Self {
        let value = text, trimmed = value.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty, let range = value.range(of: trimmed) else { return Self() }
        return slice(value[..<range.lowerBound].utf8.count..<value[..<range.upperBound].utf8.count)
    }
}

/// The copy source belongs to the immutable Summary display value. Selection
/// offsets are checked against that exact display before any clipboard write.
public struct SummaryDisplayDocument: MarkdownSelectionCopySource {
    public let markdown: String
    private let original: String
    private let origins: [Range<Int>?]
    private let nativeDisplay: SummarySourceText
    init(original: String, display: SummarySourceText) {
        self.original = original; markdown = display.text; origins = display.origins
        nativeDisplay = display.wikiDisplay()
    }

    public func markdown(for displayedText: String, selection: NSRange) -> String? {
        let selectedOrigins: [Range<Int>?]
        if displayedText.utf8.elementsEqual(markdown.utf8) { selectedOrigins = origins }
        else if displayedText.utf8.elementsEqual(nativeDisplay.bytes) { selectedOrigins = nativeDisplay.origins }
        else { return nil }
        guard selection.location != NSNotFound,
              selection.location >= 0, selection.length >= 0,
              selection.location <= displayedText.utf16.count,
              selection.length <= displayedText.utf16.count - selection.location,
              let selected = Range(selection, in: displayedText) else { return nil }
        if selection.location == 0, selection.length == displayedText.utf16.count { return original }
        let lower = displayedText[..<selected.lowerBound].utf8.count
        let upper = displayedText[..<selected.upperBound].utf8.count
        var ranges: [Range<Int>] = []
        for case let value? in selectedOrigins[lower..<upper] {
            if let last = ranges.last, value.lowerBound <= last.upperBound, value.upperBound >= last.lowerBound {
                ranges[ranges.count - 1] = min(last.lowerBound, value.lowerBound)..<max(last.upperBound, value.upperBound)
            } else if !ranges.contains(where: { $0.lowerBound <= value.lowerBound && $0.upperBound >= value.upperBound }) {
                ranges.append(value)
            }
        }
        let source = Array(original.utf8)
        return ranges.map { String(decoding: source[$0], as: UTF8.self) }.joined()
    }
}
