import SwiftUI
import AppKit
import MarkdownEngine

struct NotesEmptyHints: View {
    static let hints = [("#", "heading"), ("-", "list"), ("[ ]", "task"), ("**", "bold"), ("`", "code")]
    var body: some View {
        HStack(spacing: DSSpace.s250) {
            ForEach(Self.hints, id: \.0) { marker, label in
                HStack(spacing: DSSpace.s075) {
                    Text(marker).font(.system(size: DSType.caption.size, design: .monospaced))
                        .foregroundStyle(DSColor.textBody.color)
                        .padding(.horizontal, DSSpace.s075).frame(height: DSSpace.s250)
                        .background(DSColor.bgHover.color, in: RoundedRectangle(cornerRadius: DSRadius.sm))
                    Text(label).dsText(.footnote).foregroundStyle(DSColor.textTertiary.color)
                }
            }
        }.accessibilityElement(children: .combine)
    }
}
enum NotesEditorStyle {
    static let insertionPointSize = NSSize(width: DSBorder.thin, height: DSSize.iconMd)
    static let placeholder = NSAttributedString(string: "Write your notes…", attributes: [
        .font: DSTypography.font(size: DSType.docBody.size, weight: DSType.docBody.weight) as NSFont,
        .foregroundColor: NSColor(DSColor.textTertiary.color)
    ])
    /// An empty document reads «Start writing…».
    static let documentPlaceholder = NSAttributedString(string: "Start writing…", attributes: [
        .font: DSTypography.font(size: DSType.docBody.size, weight: DSType.docBody.weight) as NSFont,
        .foregroundColor: NSColor(DSColor.textTertiary.color)
    ])
    static func color(_ role: DSColor) -> NSColor { NSColor(role.color) }
}
