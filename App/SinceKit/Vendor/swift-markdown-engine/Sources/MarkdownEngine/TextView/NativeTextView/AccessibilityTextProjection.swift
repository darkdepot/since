import Foundation

/// Coordinates for a read-only AX value when the renderer keeps hidden syntax
/// in storage. Standard-library diff maps the two UTF-16 strings; no Markdown
/// parsing or display/storage mutation happens in accessibility callbacks.
struct AccessibilityTextProjection {
    let source: String
    let value: String
    private let sourceOffsets: [Int]
    var length: Int { sourceOffsets.count - 1 }

    init(source: String, value: String) {
        self.source = source; self.value = value
        let original = Array(source.utf16), visible = Array(value.utf16)
        let difference = visible.difference(from: original)
        let removed = Set(difference.removals.map { change -> Int in if case .remove(let i, _, _) = change { return i }; preconditionFailure() })
        let inserted = Set(difference.insertions.map { change -> Int in if case .insert(let i, _, _) = change { return i }; preconditionFailure() })
        let retained = original.indices.filter { !removed.contains($0) }
        var offsets: [Int] = [], cursor = 0, previousEnd = 0
        for index in visible.indices {
            if inserted.contains(index) { offsets.append(previousEnd) }
            else {
                let offset = retained[cursor]
                offsets.append(offset); previousEnd = offset + 1; cursor += 1
            }
        }
        offsets.append(original.count)
        sourceOffsets = offsets
    }

    func storageIndex(_ index: Int) -> Int? { (0...length).contains(index) ? sourceOffsets[index] : nil }
    func storageRange(_ range: NSRange) -> NSRange {
        guard Self.valid(range, length: length) else { return NSRange(location: NSNotFound, length: 0) }
        let start = sourceOffsets[range.location], end = sourceOffsets[range.location + range.length]
        return NSRange(location: start, length: end - start)
    }
    func valueRange(_ range: NSRange) -> NSRange {
        guard Self.valid(range, length: source.utf16.count) else { return NSRange(location: NSNotFound, length: 0) }
        func boundary(_ offset: Int) -> Int {
            var lower = 0, upper = sourceOffsets.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if sourceOffsets[middle] < offset { lower = middle + 1 } else { upper = middle }
            }
            return min(lower, length)
        }
        let start = boundary(range.location), end = boundary(range.location + range.length)
        return NSRange(location: start, length: end - start)
    }
    func string(in range: NSRange) -> String? {
        Self.valid(range, length: length) ? (value as NSString).substring(with: range) : nil
    }
    private static func valid(_ range: NSRange, length: Int) -> Bool {
        range.location >= 0 && range.location <= length && range.length >= 0 && range.length <= length - range.location
    }
}
