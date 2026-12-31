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
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "Spaces", detail: "Drag to reorder.")
            VStack(alignment: .leading, spacing: DSSpace.s250) {
                VStack(alignment: .leading, spacing: DSSpace.s075) {
                    DSSettingsGroupHeader(title: "Sidebar order") {
                        Text("Meetings").dsText(.caption).foregroundStyle(DSColor.textTertiary.color)
                            .padding(.trailing, DSSpace.s150 + DSPromiseStatusMetrics.iconButton + DSSpace.s150)
                    }.frame(height: DSPromiseStatusMetrics.stageHeader)
                    DSSettingsCard {
                        DSReorderList(items: list, rowHeight: DSPromiseStatusMetrics.row, slotInset: DSSpace.s075,
                                        move: { id, index in spaces.moveAnnounced(id, to: index) }) { space, index, _ in
                            row(space, index: index, count: counts[space.id] ?? 0, total: list.count)
                        }
                        if !list.isEmpty { DSCardDivider(inset: DSSpace.s200) }
                        Button(action: spaces.startNewSpaceInSettings) {
                            HStack(spacing: DSSpace.s150) {
                                DSLucideIcon(name: "plus", size: DSSize.iconMd).foregroundStyle(DSColor.textSecondary.color)
                                Text("New space").dsText(.footnoteStrong).foregroundStyle(DSColor.textSecondary.color)
                                Spacer(minLength: 0)
                            }.padding(.horizontal, DSSpace.s200).frame(height: DSPromiseStatusMetrics.row).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("New space").dsShellMeasurement("spaces-settings-new")
                    }
                }
                .accessibilityElement(children: .contain).accessibilityLabel("Spaces")
                // The order's own error; New space shows its error in its sheet.
                DSInlineError(message: spaces.error(for: .list), style: .caption)
            }
        }
        .padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
        .onAppear { spaces.clearError() }
    }

    private func row(_ space: SpaceRecord, index: Int, count: Int, total: Int) -> some View {
        HStack(spacing: DSSpace.s150) {
            DSSpaceGlyph(space: space)
            Text(space.name).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(count)").dsText(.caption).monospacedDigit().foregroundStyle(DSColor.textSecondary.color)
            DSIconButton(label: "Actions for " + space.name, size: DSPromiseStatusMetrics.iconButton, active: menuFor == space.id,
                           action: { menuFor = space.id }) { DSIconView(icon: .actionMore, size: DSSize.iconSm) }
            .dsPopover(isPresented: Binding(get: { menuFor == space.id }, set: { if !$0 { menuFor = nil } }), constrainToWindow: true) {
                DSLucideMenu(items: menuItems(space), label: "Space actions") { menuFor = nil }
            }
        }
        .padding(.leading, DSSpace.s200).padding(.trailing, DSSpace.s150).frame(height: DSPromiseStatusMetrics.row)
        .contentShape(Rectangle())
        .overlay(alignment: .top) {
            if index > 0 { DSCardDivider(inset: DSSpace.s200) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(space.name + ", " + CountFormat.meetings(count))
        .accessibilityHint("Drag to reorder, or use the Move up and Move down actions.")
        .dsMoveActions(up: spaces.canMove(space.id, by: -1), down: spaces.canMove(space.id, by: 1)) { spaces.moveAnnounced(space.id, by: $0) }
        .accessibilityAction(named: "Open") { openSpace(space.id) }
        .dsShellMeasurement("spaces-settings-row-" + space.name.lowercased())
    }

    private func menuItems(_ space: SpaceRecord) -> [DSLucideMenu.Item] {
        var items: [DSLucideMenu.Item] = []
        if spaces.canMove(space.id, by: -1) { items.append(.init(id: "up", title: "Move up", icon: "arrow-up") { spaces.moveAnnounced(space.id, by: -1) }) }
        if spaces.canMove(space.id, by: 1) { items.append(.init(id: "down", title: "Move down", icon: "arrow-down") { spaces.moveAnnounced(space.id, by: 1) }) }
        items.append(.init(id: "open", title: "Open", icon: "arrow-up-right") { openSpace(space.id) })
        // The window's delete confirmation (`SpacesOverlays`), as on the space page.
        items.append(.init(id: "delete", title: "Delete space…", icon: "trash-2", separated: true) { spaces.pendingDeletion = space.id })
        return items
    }
}
