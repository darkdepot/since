import SwiftUI

// Settings › Promise statuses UI components.

enum DSPromiseStatusMetrics {
    static let row: CGFloat = 48
    static let stageHeader: CGFloat = 28
    static let iconButton: CGFloat = 24
    static let tag: CGFloat = 20
    static let swatch: CGFloat = 18
    static let swatchHit: CGFloat = 22
    static let menuWidth: CGFloat = 220
    static let colorWidth: CGFloat = 248
    static let dialogWidth: CGFloat = 400
    static let tagText = DSDocumentType(size: 12, lineHeight: 16, weight: DSWeight.regular, tracking: 0)
}

/// «Default» pill: 20 pt, hairline strong border, 12 pt secondary text.
struct DSPromiseStatusDefaultTag: View {
    var body: some View {
        Text("Default").dsDocumentText(DSPromiseStatusMetrics.tagText).foregroundStyle(DSColor.textSecondary.color)
            .padding(.horizontal, DSSpace.s100).frame(height: DSPromiseStatusMetrics.tag)
            .overlay(Capsule().strokeBorder(DSColor.borderStrong.color, lineWidth: DSBorder.hairline))
            .accessibilityLabel("Default status")
    }
}

/// Status colour: the stage colour first, then Linear's palette.
struct DSPromiseStatusColorPicker: View {
    let status: PromiseStatus
    var choose: (String) -> Void
    var body: some View {
        DSPickerSurface(width: DSPromiseStatusMetrics.colorWidth, label: "Status color") {
            Text("Color").dsText(.captionStrong).foregroundStyle(DSColor.textTertiary.color)
                .padding(.horizontal, DSSpace.s075).padding(.top, DSSpace.s025)
            HStack(spacing: DSSpace.s025) {
                ForEach([""] + PromiseStatusLimit.palette, id: \.self) { hex in
                    Button { choose(hex) } label: {
                        Circle().fill(hex.isEmpty ? status.stage.color : DSPromiseColor.color(hex: hex)).frame(width: DSPromiseStatusMetrics.swatch, height: DSPromiseStatusMetrics.swatch)
                            .overlay { if hex == status.hex { Circle().strokeBorder(DSColor.textPrimary.color, lineWidth: 1.5).padding(-3) } }
                            .frame(width: DSPromiseStatusMetrics.swatchHit, height: DSPromiseStatusMetrics.swatchHit).contentShape(Circle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(hex.isEmpty ? status.stage.title + " color" : hex)
                        .accessibilityAddTraits(hex == status.hex ? .isSelected : [])
                }
            }.padding(.horizontal, DSSpace.s050).padding(.vertical, DSSpace.s050)
        }.accessibilityElement(children: .contain).accessibilityLabel("Status color")
    }
}

/// «Delete status “X”?»: where its promises go, then Delete status.
struct DSPromiseStatusDeleteOverlay: View {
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
        DSConfirmDialog(title: "Delete status “\(status.name)”?", message: Self.message(count), confirmTitle: "Delete status",
                          label: "Delete status", width: DSPromiseStatusMetrics.dialogWidth, identifier: "status-delete",
                          cancel: cancel, confirm: { if let target { delete(target) } }) {
            if count > 0 {
                VStack(alignment: .leading, spacing: DSSpace.s025) {
                    ForEach(others) { other in
                        DSPickerRow(title: other.name, detail: other.stage.title, selected: other.id == target?.id) {
                            DSPromiseStatusGlyph(status: other)
                        } action: { choice = other }
                    }
                }
                .padding(DSSpace.s050)
                .background(DSColor.bgMain.color, in: RoundedRectangle(cornerRadius: DSRadius.item))
                .accessibilityElement(children: .contain).accessibilityLabel("Move promises to")
            }
        }
        .dsShellMeasurement("status-delete-dialog")
    }
}
