import SwiftUI

// Settings › Promise statuses: Linear-style team workflow
// settings. Stage groups in fixed order, each with «+» and a card of status rows: glyph,
// name, description, Default tag, «…». Drag (or Move up/down) reorders inside a stage.

struct PromiseStatusesSettingsScreen: View {
    private enum Editing: Hashable { case name(String), description(String) }
    private enum HitTarget: Hashable { case color(String), name(String), description(String), menu(String) }
    @Bindable var promises: PromisesModel
    /// Renders: a stage drag in progress (that row's empty slot at `index`).
    var previewDrag: (stage: PromiseStage, id: String, index: Int)? = nil
    var testStageHooks: ((PromiseStage, _ preview: @escaping (String) -> AnyView?, _ jitterTap: @escaping (String, CGPoint) -> Void) -> Void)? = nil
    @State private var editing: Editing?
    @State private var editToken = UUID()
    @State private var editBase = ""
    @State private var refusedDraft: String?
    @State private var draft = ""
    @State private var menuFor: String?
    @State private var colorFor: String?
    @State private var hitFrames: [HitTarget: CGRect] = [:]
    var body: some View {
        let statuses = promises.statuses
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "Promise statuses", detail: "Drag to reorder within a stage.")
            VStack(alignment: .leading, spacing: DSSpace.s250) {
                ForEach(PromiseStage.allCases, id: \.self) { stage in
                    group(stage, statuses.filter { $0.stage == stage })
                }
                DSInlineError(message: promises.statusRenameErrorID == nil ? promises.statusError : nil, style: .caption)
                    .dsShellMeasurement("status-page-error")
            }
        }
        .padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
        .onAppear { if promises.statusRenameErrorID == nil { promises.clearStatusError() } }
        .onDisappear { promises.clearStatusError() }
        .onChange(of: draft) { _, new in
            if let refusedDraft, new != refusedDraft { self.refusedDraft = nil; promises.clearStatusError() }
        }
        .onChange(of: promises.statusRenameErrorID) { old, new in
            if let old, new == nil, refusedDraft != nil, editing == .name(old) { editing = nil; refusedDraft = nil }
        }
    }

    private func group(_ stage: PromiseStage, _ rows: [PromiseStatus]) -> some View {
        let drag = previewDrag.flatMap { $0.stage == stage ? ($0.id, $0.index) : nil }
        return VStack(alignment: .leading, spacing: DSSpace.s075) {
            DSSettingsGroupHeader(title: stage.title) {
                DSIconButton(label: "Add status to " + stage.title, action: {
                    if let added = promises.addStatus(in: stage) {
                        DSEditClickPoint.clear()
                        start(.name(added.id), added.name)
                    }
                }) { DSLucideIcon(name: "plus", size: DSSize.iconMd) }.padding(.trailing, DSSpace.s050)
            }.frame(height: DSPromiseStatusMetrics.stageHeader)
            DSSettingsCard {
                DSReorderList(items: rows, rowHeight: DSPromiseStatusMetrics.row, slotInset: DSSpace.s075,
                                drag: drag, coordinateSpace: stage, clickSlop: DSReorderMetrics.clickSlop + 0.01,
                                canDrag: { editing != .name($0.id) && editing != .description($0.id) },
                                move: { id, index in promises.moveStatus(id, to: index) },
                                tapPoint: { id, point in handleJitterTap(id, at: point) },
                                testHooks: testStageHooks.map { hook in { p, t in hook(stage, p, t) } }) { status, drawnIndex, _ in
                    row(status, drawnIndex: drawnIndex, in: rows, stage: stage)
                }
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel(stage.title)
        .dsShellMeasurement("status-stage-" + stage.rawValue)
    }

    private func row(_ status: PromiseStatus, drawnIndex: Int, in rows: [PromiseStatus], stage: PromiseStage) -> some View {
        let index = rows.firstIndex(of: status) ?? drawnIndex
        let canDelete = rows.count > 1 && !status.isDefault
        return VStack(alignment: .leading, spacing: .zero) {
            HStack(spacing: DSSpace.s150) {
                Button { colorFor = status.id } label: {
                    DSPromiseStatusGlyph(status: status).frame(width: DSSize.iconMd, height: DSSize.iconMd).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Color of " + status.name).help("Color")
                .dsReorderHitFrame(in: stage) { hitFrames[.color(status.id)] = $0 }
                .dsShellMeasurement("status-color-" + status.id)
                .dsPopover(isPresented: Binding(get: { colorFor == status.id }, set: { if !$0 { colorFor = nil } }), constrainToWindow: true) {
                    DSPromiseStatusColorPicker(status: status) { hex in colorFor = nil; promises.setStatusColor(status.id, hex) }
                }
                if editing == .name(status.id) {
                    let target = Editing.name(status.id), token = editToken
                    DSInPlaceTextEditor(text: $draft, style: DSType.footnoteStrong.documentType, color: .textPrimary,
                                          placeholder: "Status name", limit: PromiseStatusLimit.name, accessibilityName: "Status name",
                                          tryCommit: { text, kind in commit(target, token: token, text: text, kind: kind) },
                                          cancel: { cancel(target, token: token) })
                        .id(token)
                } else {
                    Text(status.name).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1).fixedSize()
                        .dsEditTrigger("Rename") { start(.name(status.id), status.name) }
                        .dsReorderHitFrame(in: stage) { hitFrames[.name(status.id)] = $0 }
                        .dsShellMeasurement("status-name-" + status.id)
                    if editing == .description(status.id) {
                        let target = Editing.description(status.id), token = editToken
                        DSInPlaceTextEditor(text: $draft, style: DSType.caption.documentType, color: .textPrimary,
                                              placeholder: "Add a description…", limit: PromiseStatusLimit.description,
                                              accessibilityName: "Status description",
                                              tryCommit: { text, kind in commit(target, token: token, text: text, kind: kind) },
                                              cancel: { cancel(target, token: token) })
                            .id(token)
                    } else {
                        if !status.description.isEmpty {
                            Text(status.description).dsText(.caption).foregroundStyle(DSColor.textTertiary.color)
                                .lineLimit(1).truncationMode(.tail)
                                .dsEditTrigger("Edit description") { start(.description(status.id), status.description) }
                                .dsReorderHitFrame(in: stage) { hitFrames[.description(status.id)] = $0 }
                                .dsShellMeasurement("status-description-" + status.id)
                        }
                        Spacer(minLength: 0)
                    }
                }
                if status.isDefault { DSPromiseStatusDefaultTag() }
                DSIconButton(label: "Actions for " + status.name, size: DSPromiseStatusMetrics.iconButton, active: menuFor == status.id,
                               action: { menuFor = status.id }) { DSIconView(icon: .actionMore, size: DSSize.iconSm) }
                .dsReorderHitFrame(in: stage) { hitFrames[.menu(status.id)] = $0 }
                .dsShellMeasurement("status-menu-" + status.id)
                .dsPopover(isPresented: Binding(get: { menuFor == status.id }, set: { if !$0 { menuFor = nil } }), constrainToWindow: true) {
                    DSLucideMenu(items: menuItems(status, index: index, count: rows.count, canDelete: canDelete), label: "Status actions") { menuFor = nil }
                }
            }
            .padding(.leading, DSSpace.s200).padding(.trailing, DSSpace.s150).padding(.vertical, DSSpace.s100)
            .frame(minHeight: DSPromiseStatusMetrics.row)
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityLabel([status.name, status.description, status.isDefault ? "Default" : ""].filter { !$0.isEmpty }.joined(separator: ", "))
            .accessibilityAction(named: "Rename") { DSEditClickPoint.clear(); start(.name(status.id), status.name) }
            .accessibilityAction(named: "Edit description") { DSEditClickPoint.clear(); start(.description(status.id), status.description) }
            // Only the moves this row can make, as its menu offers them.
            .dsMoveActions(up: index > 0, down: index < rows.count - 1) { promises.moveStatus(status.id, by: $0) }
            .dsShellMeasurement("status-row-" + status.id)
            if promises.statusRenameErrorID == status.id, let error = promises.statusError {
                DSInlineError(message: error, style: .caption)
                    .padding(.leading, DSSpace.s200).padding(.trailing, DSSpace.s150).padding(.bottom, DSSpace.s100)
                    .dsShellMeasurement("status-rename-error-" + status.id)
            }
        }
        .overlay(alignment: .top) {
            if drawnIndex > 0 { DSCardDivider(inset: DSSpace.s200) }
        }
    }

    private func handleJitterTap(_ id: String, at point: CGPoint) {
        guard let status = promises.statuses.first(where: { $0.id == id }) else { return }
        if hitFrames[.color(id)]?.contains(point) == true { colorFor = id }
        else if hitFrames[.menu(id)]?.contains(point) == true { menuFor = id }
        else if hitFrames[.name(id)]?.contains(point) == true { DSEditClickPoint.promoteActiveClick(); start(.name(id), status.name) }
        else if !status.description.isEmpty, hitFrames[.description(id)]?.contains(point) == true {
            DSEditClickPoint.promoteActiveClick(); start(.description(id), status.description)
        }
    }

    private func menuItems(_ status: PromiseStatus, index: Int, count: Int, canDelete: Bool) -> [DSLucideMenu.Item] {
        var items: [DSLucideMenu.Item] = [
            .init(id: "rename", title: "Rename", icon: "pencil") { DSEditClickPoint.clear(); start(.name(status.id), status.name) },
            .init(id: "description", title: status.description.isEmpty ? "Add description" : "Edit description", icon: "pencil") {
                DSEditClickPoint.clear(); start(.description(status.id), status.description)
            },
            .init(id: "color", title: "Color", icon: "palette") { colorFor = status.id }
        ]
        if !status.isDefault, !status.isClosed {
            items.append(.init(id: "default", title: "Make default", icon: "star") { promises.makeDefaultStatus(status.id) })
        }
        if index > 0 { items.append(.init(id: "up", title: "Move up", icon: "arrow-up") { promises.moveStatus(status.id, by: -1) }) }
        if index < count - 1 { items.append(.init(id: "down", title: "Move down", icon: "arrow-down") { promises.moveStatus(status.id, by: 1) }) }
        if canDelete {
            items.append(.init(id: "delete", title: "Delete status…", icon: "trash-2", separated: true) { promises.pendingStatusDeletion = status.id })
        }
        return items
    }
    private func start(_ target: Editing, _ value: String) {
        if let current = editing, current != target {
            if refusedDraft != nil {
                editing = nil; refusedDraft = nil; promises.clearStatusError()
            } else if !commit(current, token: editToken, text: draft, kind: .blur) {
                return
            }
        }
        refusedDraft = nil
        promises.clearStatusError()
        editBase = value
        draft = value
        editing = target
        editToken = UUID()
    }
    private func cancel(_ target: Editing, token: UUID) {
        guard editing == target, editToken == token else { return }
        editing = nil; refusedDraft = nil
        promises.clearStatusError()
    }
    @discardableResult
    private func commit(_ target: Editing, token: UUID, text: String, kind: DSInPlaceTextEditor.CommitKind) -> Bool {
        guard editing == target, editToken == token else { return true }
        if kind == .blur, refusedDraft != nil { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch target {
        case .name(let id):
            if trimmed == editBase {
                editing = nil; refusedDraft = nil
                if promises.statusRenameErrorID == id { promises.clearStatusError() }
                return true
            }
            if promises.renameStatus(id, to: text) {
                editing = nil; refusedDraft = nil
                return true
            }
            refusedDraft = text
            return false
        case .description(let id):
            editing = nil; refusedDraft = nil
            if trimmed != editBase { promises.setStatusDescription(id, text) }
            return true
        }
    }
}
