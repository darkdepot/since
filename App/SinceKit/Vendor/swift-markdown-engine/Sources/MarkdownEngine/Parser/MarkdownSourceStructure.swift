import Foundation

/// Source ranges from the engine's block parser. Embedders can prepare display
/// markdown without treating list/quote continuations as top-level paragraphs.
public enum MarkdownSourceStructure {
    public static func topLevelParagraphs(in source: String) -> [NSRange] {
        let text = source as NSString
        var result: [NSRange] = []
        var container = false, separated = true
        for block in BlockParser.computeBlocks(source) {
            switch block.kind {
            case .list, .blockquote:
                container = true; separated = false
            case .blank:
                separated = true
            case .paragraph:
                let first = text.character(at: block.range.location)
                let indented = first == 32 || first == 9
                // The flat parser emits continuation lines as paragraphs. A
                // container survives blank lines only for indented content.
                if !container || (separated && !indented) {
                    result.append(block.range); container = false
                }
                separated = false
            default:
                // An indented heading/table/rule can still belong to the active
                // list. Only an unindented block ends that membership. Such a
                // block also ends lazy paragraph continuation.
                let first = text.character(at: block.range.location)
                if first != 32 && first != 9 { container = false }
                separated = true
            }
        }
        return result
    }
}
