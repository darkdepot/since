import SwiftUI

// Settings › Spaces: the sidebar order in one card, as Settings › Promise statuses lists a
// stage (48 rows, hairline dividers, «…» menu). Each row: the space glyph, name and its
// meeting count. Drag a row (the sidebar's drag) or use Move up/down; «New space» opens
// the window's New space sheet and the new space joins the list without leaving Settings.

struct SpacesSettingsScreen: View {
    let spaces: SpacesModel
    /// «Open»: leaves Settings for the space page.
    var openSpace: (UUID) -> Void = { _ in }
    @State private var menuFor: UUID?
    var body: some View {
        let list = spaces.spaces
        let counts = spaces.meetingCounts
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "Spaces", detail: "Drag to reorder.")
            VStack(alignment: .leading, spacing: MeetSpace.s250) {
                VStack(alignment: .leading, spacing: MeetSpace.s075) {
                    MeetSettingsGroupHeader(title: "Sidebar order") {
                        Text("Meetings").meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
                            .padding(.trailing, MeetSpace.s150 + MeetPromiseStatusMetrics.iconButton + MeetSpace.s150)
                    }.frame(height: MeetPromiseStatusMetrics.stageHeader)
                    MeetSettingsCard {
                        MeetReorderList(items: list, rowHeight: MeetPromiseStatusMetrics.row, slotInset: MeetSpace.s075,
                                        move: { id, index in spaces.moveAnnounced(id, to: index) }) { space, index, _ in
                            row(space, index: index, count: counts[space.id] ?? 0, total: list.count)
                        }
                        if !list.isEmpty { MeetCardDivider(inset: MeetSpace.s200) }
                        Button(action: spaces.startNewSpaceInSettings) {
                            HStack(spacing: MeetSpace.s150) {
                                MeetLucideIcon(name: "plus", size: MeetSize.iconMd).foregroundStyle(MeetColor.textSecondary.color)
                                Text("New space").meetText(.footnoteStrong).foregroundStyle(MeetColor.textSecondary.color)
                                Spacer(minLength: 0)
                            }.padding(.horizontal, MeetSpace.s200).frame(height: MeetPromiseStatusMetrics.row).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("New space").meetShellMeasurement("spaces-settings-new")
                    }
                }
                .accessibilityElement(children: .contain).accessibilityLabel("Spaces")
                // The order's own error; New space shows its error in its sheet.
                MeetInlineError(message: spaces.error(for: .list), style: .caption)
            }
        }
        .padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
        .onAppear { spaces.clearError() }
    }

    private func row(_ space: SpaceRecord, index: Int, count: Int, total: Int) -> some View {
        HStack(spacing: MeetSpace.s150) {
            MeetSpaceGlyph(space: space)
            Text(space.name).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(count)").meetText(.caption).monospacedDigit().foregroundStyle(MeetColor.textSecondary.color)
            MeetIconButton(label: "Actions for " + space.name, size: MeetPromiseStatusMetrics.iconButton, active: menuFor == space.id,
                           action: { menuFor = space.id }) { MeetIconView(icon: .actionMore, size: MeetSize.iconSm) }
            .meetPopover(isPresented: Binding(get: { menuFor == space.id }, set: { if !$0 { menuFor = nil } }), constrainToWindow: true) {
                MeetLucideMenu(items: menuItems(space), label: "Space actions") { menuFor = nil }
            }
        }
        .padding(.leading, MeetSpace.s200).padding(.trailing, MeetSpace.s150).frame(height: MeetPromiseStatusMetrics.row)
        .contentShape(Rectangle())
        .overlay(alignment: .top) {
            if index > 0 { MeetCardDivider(inset: MeetSpace.s200) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(space.name + ", " + MeetCount.meetings(count))
        .accessibilityHint("Drag to reorder, or use the Move up and Move down actions.")
        .meetMoveActions(up: spaces.canMove(space.id, by: -1), down: spaces.canMove(space.id, by: 1)) { spaces.moveAnnounced(space.id, by: $0) }
        .accessibilityAction(named: "Open") { openSpace(space.id) }
        .meetShellMeasurement("spaces-settings-row-" + space.name.lowercased())
    }

    private func menuItems(_ space: SpaceRecord) -> [MeetLucideMenu.Item] {
        var items: [MeetLucideMenu.Item] = []
        if spaces.canMove(space.id, by: -1) { items.append(.init(id: "up", title: "Move up", icon: "arrow-up") { spaces.moveAnnounced(space.id, by: -1) }) }
        if spaces.canMove(space.id, by: 1) { items.append(.init(id: "down", title: "Move down", icon: "arrow-down") { spaces.moveAnnounced(space.id, by: 1) }) }
        items.append(.init(id: "open", title: "Open", icon: "arrow-up-right") { openSpace(space.id) })
        // The window's delete confirmation (`SpacesOverlays`), as on the space page.
        items.append(.init(id: "delete", title: "Delete space…", icon: "trash-2", separated: true) { spaces.pendingDeletion = space.id })
        return items
    }
}
