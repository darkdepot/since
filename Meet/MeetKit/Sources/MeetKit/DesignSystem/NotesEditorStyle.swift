import SwiftUI
import AppKit
import MarkdownEngine

struct NotesEmptyHints: View {
    static let hints = [("#", "heading"), ("-", "list"), ("[ ]", "task"), ("**", "bold"), ("`", "code")]
    var body: some View {
        HStack(spacing: MeetSpace.s250) {
            ForEach(Self.hints, id: \.0) { marker, label in
                HStack(spacing: MeetSpace.s075) {
                    Text(marker).font(.system(size: MeetType.caption.size, design: .monospaced))
                        .foregroundStyle(MeetColor.textBody.color)
                        .padding(.horizontal, MeetSpace.s075).frame(height: MeetSpace.s250)
                        .background(MeetColor.bgHover.color, in: RoundedRectangle(cornerRadius: MeetRadius.sm))
                    Text(label).meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color)
                }
            }
        }.accessibilityElement(children: .combine)
    }
}
enum NotesEditorStyle {
    static let insertionPointSize = NSSize(width: MeetBorder.thin, height: MeetSize.iconMd)
    static let placeholder = NSAttributedString(string: "Write your notes…", attributes: [
        .font: MeetTypography.font(size: MeetType.docBody.size, weight: MeetType.docBody.weight) as NSFont,
        .foregroundColor: NSColor(MeetColor.textTertiary.color)
    ])
    /// An empty document reads «Start writing…».
    static let documentPlaceholder = NSAttributedString(string: "Start writing…", attributes: [
        .font: MeetTypography.font(size: MeetType.docBody.size, weight: MeetType.docBody.weight) as NSFont,
        .foregroundColor: NSColor(MeetColor.textTertiary.color)
    ])
    static func color(_ role: MeetColor) -> NSColor { NSColor(role.color) }
}
