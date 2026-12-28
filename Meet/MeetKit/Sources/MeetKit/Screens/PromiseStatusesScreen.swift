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
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "Promise statuses", detail: "Drag to reorder within a stage.")
            VStack(alignment: .leading, spacing: MeetSpace.s250) {
                ForEach(PromiseStage.allCases, id: \.self) { stage in
                    group(stage, statuses.filter { $0.stage == stage })
                }
                MeetInlineError(message: promises.statusRenameErrorID == nil ? promises.statusError : nil, style: .caption)
                    .meetShellMeasurement("status-page-error")
            }
        }
        .padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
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
        return VStack(alignment: .leading, spacing: MeetSpace.s075) {
            MeetSettingsGroupHeader(title: stage.title) {
                MeetIconButton(label: "Add status to " + stage.title, action: {
                    if let added = promises.addStatus(in: stage) {
                        MeetEditClickPoint.clear()
                        start(.name(added.id), added.name)
                    }
                }) { MeetLucideIcon(name: "plus", size: MeetSize.iconMd) }.padding(.trailing, MeetSpace.s050)
            }.frame(height: MeetPromiseStatusMetrics.stageHeader)
            MeetSettingsCard {
                MeetReorderList(items: rows, rowHeight: MeetPromiseStatusMetrics.row, slotInset: MeetSpace.s075,
                                drag: drag, coordinateSpace: stage, clickSlop: MeetReorderMetrics.clickSlop + 0.01,
                                canDrag: { editing != .name($0.id) && editing != .description($0.id) },
                                move: { id, index in promises.moveStatus(id, to: index) },
                                tapPoint: { id, point in handleJitterTap(id, at: point) },
                                testHooks: testStageHooks.map { hook in { p, t in hook(stage, p, t) } }) { status, drawnIndex, _ in
                    row(status, drawnIndex: drawnIndex, in: rows, stage: stage)
                }
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel(stage.title)
        .meetShellMeasurement("status-stage-" + stage.rawValue)
    }

    private func row(_ status: PromiseStatus, drawnIndex: Int, in rows: [PromiseStatus], stage: PromiseStage) -> some View {
        let index = rows.firstIndex(of: status) ?? drawnIndex
        let canDelete = rows.count > 1 && !status.isDefault
        return VStack(alignment: .leading, spacing: .zero) {
            HStack(spacing: MeetSpace.s150) {
                Button { colorFor = status.id } label: {
                    MeetPromiseStatusGlyph(status: status).frame(width: MeetSize.iconMd, height: MeetSize.iconMd).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Color of " + status.name).help("Color")
                .meetReorderHitFrame(in: stage) { hitFrames[.color(status.id)] = $0 }
                .meetShellMeasurement("status-color-" + status.id)
                .meetPopover(isPresented: Binding(get: { colorFor == status.id }, set: { if !$0 { colorFor = nil } }), constrainToWindow: true) {
                    MeetPromiseStatusColorPicker(status: status) { hex in colorFor = nil; promises.setStatusColor(status.id, hex) }
                }
                if editing == .name(status.id) {
                    let target = Editing.name(status.id), token = editToken
                    MeetInPlaceTextEditor(text: $draft, style: MeetType.footnoteStrong.documentType, color: .textPrimary,
                                          placeholder: "Status name", limit: PromiseStatusLimit.name, accessibilityName: "Status name",
                                          tryCommit: { text, kind in commit(target, token: token, text: text, kind: kind) },
                                          cancel: { cancel(target, token: token) })
                        .id(token)
                } else {
                    Text(status.name).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1).fixedSize()
                        .meetEditTrigger("Rename") { start(.name(status.id), status.name) }
                        .meetReorderHitFrame(in: stage) { hitFrames[.name(status.id)] = $0 }
                        .meetShellMeasurement("status-name-" + status.id)
                    if editing == .description(status.id) {
                        let target = Editing.description(status.id), token = editToken
                        MeetInPlaceTextEditor(text: $draft, style: MeetType.caption.documentType, color: .textPrimary,
                                              placeholder: "Add a description…", limit: PromiseStatusLimit.description,
                                              accessibilityName: "Status description",
                                              tryCommit: { text, kind in commit(target, token: token, text: text, kind: kind) },
                                              cancel: { cancel(target, token: token) })
                            .id(token)
                    } else {
                        if !status.description.isEmpty {
                            Text(status.description).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
                                .lineLimit(1).truncationMode(.tail)
                                .meetEditTrigger("Edit description") { start(.description(status.id), status.description) }
                                .meetReorderHitFrame(in: stage) { hitFrames[.description(status.id)] = $0 }
                                .meetShellMeasurement("status-description-" + status.id)
                        }
                        Spacer(minLength: 0)
                    }
                }
                if status.isDefault { MeetPromiseStatusDefaultTag() }
                MeetIconButton(label: "Actions for " + status.name, size: MeetPromiseStatusMetrics.iconButton, active: menuFor == status.id,
                               action: { menuFor = status.id }) { MeetIconView(icon: .actionMore, size: MeetSize.iconSm) }
                .meetReorderHitFrame(in: stage) { hitFrames[.menu(status.id)] = $0 }
                .meetShellMeasurement("status-menu-" + status.id)
                .meetPopover(isPresented: Binding(get: { menuFor == status.id }, set: { if !$0 { menuFor = nil } }), constrainToWindow: true) {
                    MeetLucideMenu(items: menuItems(status, index: index, count: rows.count, canDelete: canDelete), label: "Status actions") { menuFor = nil }
                }
            }
            .padding(.leading, MeetSpace.s200).padding(.trailing, MeetSpace.s150).padding(.vertical, MeetSpace.s100)
            .frame(minHeight: MeetPromiseStatusMetrics.row)
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityLabel([status.name, status.description, status.isDefault ? "Default" : ""].filter { !$0.isEmpty }.joined(separator: ", "))
            .accessibilityAction(named: "Rename") { MeetEditClickPoint.clear(); start(.name(status.id), status.name) }
            .accessibilityAction(named: "Edit description") { MeetEditClickPoint.clear(); start(.description(status.id), status.description) }
            // Only the moves this row can make, as its menu offers them.
            .meetMoveActions(up: index > 0, down: index < rows.count - 1) { promises.moveStatus(status.id, by: $0) }
            .meetShellMeasurement("status-row-" + status.id)
            if promises.statusRenameErrorID == status.id, let error = promises.statusError {
                MeetInlineError(message: error, style: .caption)
                    .padding(.leading, MeetSpace.s200).padding(.trailing, MeetSpace.s150).padding(.bottom, MeetSpace.s100)
                    .meetShellMeasurement("status-rename-error-" + status.id)
            }
        }
        .overlay(alignment: .top) {
            if drawnIndex > 0 { MeetCardDivider(inset: MeetSpace.s200) }
        }
    }

    private func handleJitterTap(_ id: String, at point: CGPoint) {
        guard let status = promises.statuses.first(where: { $0.id == id }) else { return }
        if hitFrames[.color(id)]?.contains(point) == true { colorFor = id }
        else if hitFrames[.menu(id)]?.contains(point) == true { menuFor = id }
        else if hitFrames[.name(id)]?.contains(point) == true { MeetEditClickPoint.promoteActiveClick(); start(.name(id), status.name) }
        else if !status.description.isEmpty, hitFrames[.description(id)]?.contains(point) == true {
            MeetEditClickPoint.promoteActiveClick(); start(.description(id), status.description)
        }
    }

    private func menuItems(_ status: PromiseStatus, index: Int, count: Int, canDelete: Bool) -> [MeetLucideMenu.Item] {
        var items: [MeetLucideMenu.Item] = [
            .init(id: "rename", title: "Rename", icon: "pencil") { MeetEditClickPoint.clear(); start(.name(status.id), status.name) },
            .init(id: "description", title: status.description.isEmpty ? "Add description" : "Edit description", icon: "pencil") {
                MeetEditClickPoint.clear(); start(.description(status.id), status.description)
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
    private func commit(_ target: Editing, token: UUID, text: String, kind: MeetInPlaceTextEditor.CommitKind) -> Bool {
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
