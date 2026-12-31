import SwiftUI

// Settings › Promise statuses UI components.

enum MeetPromiseStatusMetrics {
    static let row: CGFloat = 48
    static let stageHeader: CGFloat = 28
    static let iconButton: CGFloat = 24
    static let tag: CGFloat = 20
    static let swatch: CGFloat = 18
    static let swatchHit: CGFloat = 22
    static let menuWidth: CGFloat = 220
    static let colorWidth: CGFloat = 248
    static let dialogWidth: CGFloat = 400
    static let tagText = MeetDocumentType(size: 12, lineHeight: 16, weight: MeetWeight.regular, tracking: 0)
}

/// «Default» pill: 20 pt, hairline strong border, 12 pt secondary text.
struct MeetPromiseStatusDefaultTag: View {
    var body: some View {
        Text("Default").meetDocumentText(MeetPromiseStatusMetrics.tagText).foregroundStyle(MeetColor.textSecondary.color)
            .padding(.horizontal, MeetSpace.s100).frame(height: MeetPromiseStatusMetrics.tag)
            .overlay(Capsule().strokeBorder(MeetColor.borderStrong.color, lineWidth: MeetBorder.hairline))
            .accessibilityLabel("Default status")
    }
}

/// Status colour: the stage colour first, then Linear's palette.
struct MeetPromiseStatusColorPicker: View {
    let status: PromiseStatus
    var choose: (String) -> Void
    var body: some View {
        MeetPickerSurface(width: MeetPromiseStatusMetrics.colorWidth, label: "Status color") {
            Text("Color").meetText(.captionStrong).foregroundStyle(MeetColor.textTertiary.color)
                .padding(.horizontal, MeetSpace.s075).padding(.top, MeetSpace.s025)
            HStack(spacing: MeetSpace.s025) {
                ForEach([""] + PromiseStatusLimit.palette, id: \.self) { hex in
                    Button { choose(hex) } label: {
                        Circle().fill(hex.isEmpty ? status.stage.color : MeetPromiseColor.color(hex: hex)).frame(width: MeetPromiseStatusMetrics.swatch, height: MeetPromiseStatusMetrics.swatch)
                            .overlay { if hex == status.hex { Circle().strokeBorder(MeetColor.textPrimary.color, lineWidth: 1.5).padding(-3) } }
                            .frame(width: MeetPromiseStatusMetrics.swatchHit, height: MeetPromiseStatusMetrics.swatchHit).contentShape(Circle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(hex.isEmpty ? status.stage.title + " color" : hex)
                        .accessibilityAddTraits(hex == status.hex ? .isSelected : [])
                }
            }.padding(.horizontal, MeetSpace.s050).padding(.vertical, MeetSpace.s050)
        }.accessibilityElement(children: .contain).accessibilityLabel("Status color")
    }
}

/// «Delete status “X”?»: where its promises go, then Delete status.
struct MeetPromiseStatusDeleteOverlay: View {
    let status: PromiseStatus
    let count: Int
    let others: [PromiseStatus]
    var cancel: () -> Void = {}
    var delete: (PromiseStatus) -> Void = { _ in }
    @State private var choice: PromiseStatus?
    static func message(_ count: Int) -> String {
        switch count {
        case 0: "No promises use this status."
        case 1: "1 promise uses this status. Move it to:"
        default: "\(count) promises use this status. Move them to:"
        }
    }
    /// The first other status of the same stage, else the default.
    private var fallback: PromiseStatus? {
        others.first { $0.stage == status.stage } ?? others.defaultStatus ?? others.first
    }
    var body: some View {
        let target = choice ?? fallback
        MeetConfirmDialog(title: "Delete status “\(status.name)”?", message: Self.message(count), confirmTitle: "Delete status",
                          label: "Delete status", width: MeetPromiseStatusMetrics.dialogWidth, identifier: "status-delete",
                          cancel: cancel, confirm: { if let target { delete(target) } }) {
            if count > 0 {
                VStack(alignment: .leading, spacing: MeetSpace.s025) {
                    ForEach(others) { other in
                        MeetPickerRow(title: other.name, detail: other.stage.title, selected: other.id == target?.id) {
                            MeetPromiseStatusGlyph(status: other)
                        } action: { choice = other }
                    }
                }
                .padding(MeetSpace.s050)
                .background(MeetColor.bgMain.color, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .accessibilityElement(children: .contain).accessibilityLabel("Move promises to")
            }
        }
        .meetShellMeasurement("status-delete-dialog")
    }
}
