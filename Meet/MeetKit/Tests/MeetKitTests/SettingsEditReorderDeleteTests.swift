import AppKit
import SwiftUI
import XCTest
@testable import MeetKit

/// Settings › Labels and Promise statuses single-click inline edit, drag-to-reorder, and window-level delete dialogs.
@MainActor final class SettingsEditReorderDeleteTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() {
        MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }
        windows.forEach { MeetUITestHelpers.tearDownWindow($0) }
        windows.removeAll(); MeetEditClickPoint.clear(); MeetReorderSession.active = nil; MeetRenderProbe.stop()
        super.tearDown()
    }

    private func click(_ point: NSPoint, in window: NSWindow, host: NSView) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        await MeetUITestHelpers.settle(host)
    }

    private func key(_ code: UInt16, _ chars: String, mods: NSEvent.ModifierFlags = [], in window: NSWindow, host: NSView) async throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)))
        await MeetUITestHelpers.settle(host)
    }

    private func mount<V: View>(_ view: V, width: CGFloat = 1120, height: CGFloat = 760, scheme: ColorScheme = .light,
                                frames: @escaping ([String: CGRect]) -> Void) -> (NSWindow, NSHostingView<AnyView>) {
        MeetTextRendering.configure()
        let app = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let root = AnyView(view.frame(width: width, height: height).background(MeetColor.bgMain.color)
            .environment(\.colorScheme, scheme).environment(\.meetNativeControls, true).environment(\.meetMeasureToolbarGlyphs, true)
            .overlayPreferenceValue(MeetShellBounds.self) { a in GeometryReader { p in let _ = { frames(a.mapValues { p[$0] }) }(); Color.clear } })
        let pair = MeetUITestHelpers.makeWindow(rootView: root, width: width, height: height)
        pair.0.appearance = app; pair.1.appearance = app; pair.0.makeKeyAndOrderFront(nil); windows.append(pair.0)
        return pair
    }

    private func inkRect(in host: NSView, crop: CGRect, scheme: ColorScheme) throws -> CGRect {
        let bmp = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bmp)
        var minX = bmp.pixelsWide, minY = bmp.pixelsHigh, maxX = -1, maxY = -1
        for y in max(0, Int(crop.minY))..<min(bmp.pixelsHigh, Int(crop.maxY)) {
            for x in max(0, Int(crop.minX))..<min(bmp.pixelsWide, Int(crop.maxX)) {
                guard let c = bmp.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let lo = min(c.redComponent, c.greenComponent, c.blueComponent), hi = max(c.redComponent, c.greenComponent, c.blueComponent)
                if hi - lo < 0.08 && c.alphaComponent > 0.9 && (scheme == .dark ? lo > 0.45 : hi < 0.55) {
                    minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
                }
            }
        }
        XCTAssertGreaterThan(maxX, minX, "No ink in \(crop) (\(scheme))")
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    /// Checks 1 & 2: single-click caret placement, empty space ignored, Return/Tab/blur/Esc, glyph alignment <= 1 pt in both themes.
    func testSingleClickCaretCommitKeysAndGlyphAlignment() async throws {
        let companies = CompaniesPreview.model()
        var lf: [String: CGRect] = [:]
        let (lWin, lHost) = mount(LabelsSettingsScreen(companies: companies), width: 700, height: 420) { lf = $0 }
        await MeetUITestHelpers.settle(lHost)
        let partner = try XCTUnwrap(lf["label-name-partner"]), lClick = NSPoint(x: partner.minX + 14, y: lHost.bounds.height - partner.midY)
        XCTAssertEqual(try XCTUnwrap(lf["label-row-partner"]).height, MeetCompaniesMetrics.labelRow, accuracy: 0.5)
        try await click(lClick, in: lWin, host: lHost)
        let lEd = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: lHost))
        let lIdx = lEd.characterIndexForInsertion(at: lEd.convert(lClick, from: nil))
        XCTAssertEqual(lEd.selectedRange().location, lIdx); XCTAssertTrue((1..<lEd.string.count).contains(lIdx))
        try await key(53, "\u{1b}", in: lWin, host: lHost)

        let promises = PromisesPreview.model()
        var sf: [String: CGRect] = [:]
        let (sWin, sHost) = mount(PromiseStatusesSettingsScreen(promises: promises), width: 700, height: 800) { sf = $0 }
        await MeetUITestHelpers.settle(sHost)
        let todoRow = try XCTUnwrap(sf["status-row-todo"])
        try await click(NSPoint(x: todoRow.midX, y: sHost.bounds.height - todoRow.midY), in: sWin, host: sHost)
        XCTAssertNil(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: sHost), "Empty status row space must not edit")
        for (keyName, expected) in [("status-name-new", "New"), ("status-description-new", "Agent found it in a meeting, not reviewed yet")] {
            let r = try XCTUnwrap(sf[keyName]), pt = NSPoint(x: r.minX + 12, y: sHost.bounds.height - r.midY)
            try await click(pt, in: sWin, host: sHost)
            let ed = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: sHost))
            XCTAssertEqual(ed.string, expected)
            XCTAssertEqual(ed.selectedRange().location, ed.characterIndexForInsertion(at: ed.convert(pt, from: nil)))
            ed.setSelectedRange(NSRange(location: 0, length: 3)); XCTAssertNil(MeetReorderSession.active)
            try await key(53, "\u{1b}", in: sWin, host: sHost)
        }

        enum Action { case ret, tab, blur, esc }
        for (action, text, saved) in [(Action.ret, "Alpha", true), (.tab, "Beta", true), (.blur, "Gamma", true), (.esc, "Nope", false)] {
            let p = try XCTUnwrap(lf["label-name-" + companies.labels[2].name.lowercased()])
            try await click(NSPoint(x: p.minX + 6, y: lHost.bounds.height - p.midY), in: lWin, host: lHost)
            let ed = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: lHost)), before = ed.string
            ed.insertText(text, replacementRange: NSRange(location: 0, length: (ed.string as NSString).length))
            switch action {
            case .ret: ed.doCommand(by: #selector(NSResponder.insertNewline(_:))); await MeetUITestHelpers.settle(lHost)
            case .tab: try await key(48, "\t", in: lWin, host: lHost)
            case .blur: lWin.makeFirstResponder(nil); await MeetUITestHelpers.settle(lHost)
            case .esc: try await key(53, "\u{1b}", in: lWin, host: lHost)
            }
            XCTAssertEqual(companies.labels[2].name, saved ? text : before)
        }
        for scheme in [ColorScheme.light, .dark] {
            var rf: [String: CGRect] = [:]
            let (w, h) = mount(LabelsSettingsScreen(companies: CompaniesPreview.model()), width: 700, height: 420, scheme: scheme) { rf = $0 }
            await MeetUITestHelpers.settle(h)
            let box = try XCTUnwrap(rf["label-name-partner"]), rest = try inkRect(in: h, crop: box.insetBy(dx: -2, dy: -2), scheme: scheme)
            try await click(NSPoint(x: box.minX + 10, y: h.bounds.height - box.midY), in: w, host: h)
            let edit = try inkRect(in: h, crop: box.insetBy(dx: -2, dy: -2), scheme: scheme)
            XCTAssertEqual(edit.minX, rest.minX, accuracy: 1); XCTAssertEqual(edit.minY, rest.minY, accuracy: 1); XCTAssertEqual(edit.height, rest.height, accuracy: 1)
        }
    }

    /// Check 3: duplicate/empty refusal keeps editor & caret open, recovery saves, row A -> row B writes each to its own row.
    func testRefusedNameRecoveryAndRowToRowSwitch() async throws {
        let companies = CompaniesPreview.model(); var lf: [String: CGRect] = [:]
        let (lWin, lHost) = mount(LabelsSettingsScreen(companies: companies), width: 700, height: 420) { lf = $0 }
        await MeetUITestHelpers.settle(lHost)
        let team = try XCTUnwrap(lf["label-name-team"]), client = try XCTUnwrap(lf["label-name-client"])
        try await click(NSPoint(x: team.minX + 8, y: lHost.bounds.height - team.midY), in: lWin, host: lHost)
        let ed = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: lHost))
        ed.insertText("Client", replacementRange: NSRange(location: 0, length: (ed.string as NSString).length))
        ed.doCommand(by: #selector(NSResponder.insertNewline(_:))); await MeetUITestHelpers.settle(lHost)
        XCTAssertEqual(companies.labelRenameErrorID, companies.labels[0].id); XCTAssertTrue(lWin.firstResponder === ed)
        // Clicking outside after a rejected Return keeps the typed text and error open.
        lWin.makeFirstResponder(nil); await MeetUITestHelpers.settle(lHost)
        XCTAssertEqual(companies.labelRenameErrorID, companies.labels[0].id)
        XCTAssertTrue(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: lHost) === ed)
        XCTAssertEqual(ed.string, "Client")
        lWin.makeFirstResponder(ed); await MeetUITestHelpers.settle(lHost)
        ed.insertText("Core", replacementRange: NSRange(location: 0, length: (ed.string as NSString).length))
        ed.doCommand(by: #selector(NSResponder.insertNewline(_:))); await MeetUITestHelpers.settle(lHost)
        XCTAssertNil(companies.labelRenameErrorID); XCTAssertEqual(companies.labels[0].name, "Core")
        let core = try XCTUnwrap(lf["label-name-core"])
        try await click(NSPoint(x: core.minX + 8, y: lHost.bounds.height - core.midY), in: lWin, host: lHost)
        let edA = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: lHost))
        edA.insertText("Squad", replacementRange: NSRange(location: 0, length: (edA.string as NSString).length))
        try await click(NSPoint(x: client.minX + 8, y: lHost.bounds.height - client.midY), in: lWin, host: lHost)
        let edB = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: lHost))
        XCTAssertEqual(companies.labels[0].name, "Squad"); XCTAssertEqual(edB.string, "Client")
        edB.insertText("Customer", replacementRange: NSRange(location: 0, length: (edB.string as NSString).length))
        edB.doCommand(by: #selector(NSResponder.insertNewline(_:))); await MeetUITestHelpers.settle(lHost)
        XCTAssertEqual(companies.labels[0].name, "Squad"); XCTAssertEqual(companies.labels[1].name, "Customer")

        let promises = PromisesPreview.model(); var sf: [String: CGRect] = [:]
        let (sWin, sHost) = mount(PromiseStatusesSettingsScreen(promises: promises), width: 700, height: 800) { sf = $0 }
        await MeetUITestHelpers.settle(sHost)
        let todo = try XCTUnwrap(sf["status-name-todo"])
        try await click(NSPoint(x: todo.minX + 8, y: sHost.bounds.height - todo.midY), in: sWin, host: sHost)
        let sEd = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: sHost))
        for bad in ["Backlog", "   "] {
            sEd.insertText(bad, replacementRange: NSRange(location: 0, length: (sEd.string as NSString).length))
            sEd.doCommand(by: #selector(NSResponder.insertNewline(_:))); await MeetUITestHelpers.settle(sHost)
            XCTAssertEqual(promises.statusRenameErrorID, "todo"); XCTAssertTrue(sWin.firstResponder === sEd)
        }
        // Blur after rejected Return keeps field, text, and error intact.
        sWin.makeFirstResponder(nil); await MeetUITestHelpers.settle(sHost)
        XCTAssertEqual(promises.statusRenameErrorID, "todo")
        XCTAssertTrue(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: sHost) === sEd)
        sWin.makeFirstResponder(sEd); await MeetUITestHelpers.settle(sHost)
        sEd.insertText("Planned", replacementRange: NSRange(location: 0, length: (sEd.string as NSString).length))
        sEd.doCommand(by: #selector(NSResponder.insertNewline(_:))); await MeetUITestHelpers.settle(sHost)
        XCTAssertNil(promises.statusRenameErrorID); XCTAssertEqual(promises.status(id: "todo")?.name, "Planned")
    }

    /// Checks 4 & 5: mid-drag render in both themes, model move first<->last, cross-stage stale-dragging isolation, variable heights.
    func testStatusReorderMidDragCrossStageAndVariableHeights() throws {
        let promises = PromisesPreview.model()
        let second = try XCTUnwrap(promises.addStatus(in: .unstarted)), third = try XCTUnwrap(promises.addStatus(in: .unstarted))
        XCTAssertTrue(promises.renameStatus(second.id, to: "Ready")); XCTAssertTrue(promises.renameStatus(third.id, to: "Next"))
        for scheme in [ColorScheme.light, .dark] {
            let text = try MeetUITestHelpers.renderedText(
                PromiseStatusesSettingsScreen(promises: promises, previewDrag: (.unstarted, "todo", 2)).frame(width: 640).environment(\.colorScheme, scheme))
            let r1 = try XCTUnwrap(text.range(of: "Ready")), r2 = try XCTUnwrap(text.range(of: "Next")), r3 = try XCTUnwrap(text.range(of: "Todo"))
            XCTAssertLessThan(r1.lowerBound, r2.lowerBound); XCTAssertLessThan(r2.lowerBound, r3.lowerBound)
        }
        let ids = promises.statuses(in: .unstarted).map(\.id)
        XCTAssertEqual(MeetReorderList<PromiseStatus, EmptyView>.order(ids, dragging: ids[0], target: 2), [ids[1], ids[2], ids[0]])
        XCTAssertTrue(promises.moveStatus(ids[0], to: 2)); XCTAssertEqual(promises.statuses(in: .unstarted).map(\.id), [ids[1], ids[2], ids[0]])
        XCTAssertTrue(promises.moveStatus(ids[0], to: 0)); XCTAssertEqual(promises.statuses(in: .unstarted).map(\.id), ids)
        let stageA = UUID(), stageB = UUID()
        XCTAssertFalse(MeetReorderDropDelegate<String>.accepts(listID: stageA, dragging: "todo", ids: ids, active: .init(listID: stageB, itemID: "backlog")))
        XCTAssertFalse(MeetReorderDropDelegate<String>.accepts(listID: stageA, dragging: "todo", ids: ids, active: nil))
        XCTAssertFalse(MeetReorderDropDelegate<String>.accepts(listID: stageA, dragging: "foreign", ids: ids, active: .init(listID: stageA, itemID: "foreign")))
        XCTAssertTrue(MeetReorderDropDelegate<String>.accepts(listID: stageA, dragging: "todo", ids: ids, active: .init(listID: stageA, itemID: "todo")))
        XCTAssertEqual(MeetReorder.slot(y: 60, heights: [74, 48, 48]), 0); XCTAssertEqual(MeetReorder.slot(y: 75, heights: [74, 48, 48]), 1); XCTAssertEqual(MeetReorder.slot(y: 125, heights: [74, 48, 48]), 2)
        XCTAssertTrue(MeetReorder.isClick(from: .zero, to: CGPoint(x: 4, y: 0), slop: MeetReorderMetrics.clickSlop + 0.01))
    }

    /// Regression (PR #168 live check): mounting the drag preview card must not clobber `hitFrames`
    /// for jitter-clicks on name, description, color, or `…`.
    func testDragPreviewDoesNotClobberJitterTapTargets() async throws {
        let promises = PromisesPreview.model()
        for title in ["Ready", "Next", "Queued"] {
            let added = try XCTUnwrap(promises.addStatus(in: .unstarted))
            XCTAssertTrue(promises.renameStatus(added.id, to: title))
        }
        let target = try XCTUnwrap(promises.statuses(in: .unstarted).dropFirst(2).first)
        promises.setStatusDescription(target.id, "Waiting on design review")
        var sf: [String: CGRect] = [:]
        var makePreview: ((String) -> AnyView?)?
        var jitterTap: ((String, CGPoint) -> Void)?
        let (win, host) = mount(PromiseStatusesSettingsScreen(promises: promises, testStageHooks: { stage, preview, tap in
            if stage == .unstarted { makePreview = preview; jitterTap = tap }
        }), width: 700, height: 900) { sf = $0 }
        await MeetUITestHelpers.settle(host)

        let firstRow = try XCTUnwrap(sf["status-row-todo"])
        let preview = try XCTUnwrap(makePreview?(target.id))
        let (_, previewHost) = mount(preview, width: 700, height: 120) { _ in }
        await MeetUITestHelpers.settle(previewHost)

        func localMid(_ key: String) throws -> CGPoint {
            let r = try XCTUnwrap(sf[key], "Missing frame for \(key)")
            return CGPoint(x: r.midX - firstRow.minX, y: r.midY - firstRow.minY)
        }
        let tap = try XCTUnwrap(jitterTap)

        // 1. Name
        tap(target.id, try localMid("status-name-" + target.id)); await MeetUITestHelpers.settle(host)
        let nameEd = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: host), "Jitter-tap on name must open editor")
        XCTAssertEqual(nameEd.string, target.name)
        try await key(53, "\u{1b}", in: win, host: host)

        // 2. Description
        tap(target.id, try localMid("status-description-" + target.id)); await MeetUITestHelpers.settle(host)
        let descEd = try XCTUnwrap(MeetUITestHelpers.findSubview(of: MeetInPlaceTextView.TextView.self, in: host), "Jitter-tap on description must open editor")
        XCTAssertEqual(descEd.string, "Waiting on design review")
        try await key(53, "\u{1b}", in: win, host: host)

        // 3. Color
        tap(target.id, try localMid("status-color-" + target.id)); await MeetUITestHelpers.settle(host)
        XCTAssertEqual(MeetOpenPopovers.open.count, 1, "Jitter-tap on color must open color picker")
        MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }; await MeetUITestHelpers.settle(host)

        // 4. Actions menu (`…`)
        tap(target.id, try localMid("status-menu-" + target.id)); await MeetUITestHelpers.settle(host)
        XCTAssertEqual(MeetOpenPopovers.open.count, 1, "Jitter-tap on … must open actions menu")
        MeetOpenPopovers.open.reversed().forEach { $0.dismiss() }; await MeetUITestHelpers.settle(host)
    }

    /// Checks 6, 7 & 8: scrim covers sidebar and blocks section switch, Return/Esc/⌘⌫, disappearing item closes dialog, MeetView does not re-render.
    func testWindowLevelDeleteDialogsScrimActionsAndRenderScope() async throws {
        enum Kind { case label, status }
        for kind in [Kind.label, .status] {
            let model = try await MeetUITestHelpers.signedInModel()
            let companies = CompaniesModel(store: CompaniesPreview.store(), people: PeoplePreview.model()), promises = PromisesPreview.model()
            let extra = try XCTUnwrap(promises.addStatus(in: .unstarted))
            let moved = try promises.store.create(PromiseDraft(title: "Carry over", status: extra, direction: .owe, personName: "Alex"))
            var frames: [String: CGRect] = [:]
            let (win, host) = mount(MeetView(model: model, initialSettings: kind == .label ? .labels : .promiseStatuses, promises: promises, companies: companies)) { frames = $0 }
            await MeetUITestHelpers.settle(host)

            MeetRenderProbe.start()
            if kind == .label { companies.pendingLabelDeletion = companies.labels[0].id } else { promises.pendingStatusDeletion = extra.id }
            await MeetUITestHelpers.settle(host)
            XCTAssertEqual(MeetRenderProbe.stop()["MeetView", default: 0], 0, "Opening \(kind) delete must not re-render MeetView")

            let dialogKey = kind == .label ? "label-delete-dialog" : "status-delete-dialog", pageKey = kind == .label ? "labels-add" : "status-stage-unstarted"
            let generalBtn = try XCTUnwrap(frames["General"]), sidebarPt = NSPoint(x: generalBtn.midX, y: host.bounds.height - generalBtn.midY)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames[dialogKey]).width, 1100)
            XCTAssertTrue(host.hitTest(sidebarPt) === host)
            try await click(sidebarPt, in: win, host: host)
            XCTAssertNotNil(frames[pageKey], "Sidebar click must not switch section (\(kind))")
            XCTAssertEqual(companies.labels.count, 4); XCTAssertNotNil(promises.statuses.first { $0.id == extra.id })

            // Re-open (if scrim click dismissed it) before testing Return and Esc.
            if kind == .label { companies.pendingLabelDeletion = companies.labels[0].id } else { promises.pendingStatusDeletion = extra.id }
            await MeetUITestHelpers.settle(host)
            try await key(36, "\r", in: win, host: host)
            if kind == .label { XCTAssertNotNil(companies.pendingLabelDeletion) } else { XCTAssertNotNil(promises.pendingStatusDeletion) }
            try await key(53, "\u{1b}", in: win, host: host)
            // The dialog fades out: wait for it to leave, bounded, not one settle.
            for _ in 0..<500 where frames[dialogKey] != nil { await MeetUITestHelpers.settle(host) }
            XCTAssertTrue(model.settingsPresented); XCTAssertNil(frames[dialogKey])
            if kind == .label {
                let id = companies.labels[0].id
                companies.pendingLabelDeletion = id; companies.deleteLabel(id); XCTAssertNil(companies.pendingLabelDeletion)
                companies.pendingLabelDeletion = companies.labels[0].id; await MeetUITestHelpers.settle(host)
                try await key(51, "\u{8}", mods: .command, in: win, host: host)
                XCTAssertNil(companies.pendingLabelDeletion); XCTAssertEqual(companies.labels.count, 2)
            } else {
                let gone = try XCTUnwrap(promises.addStatus(in: .unstarted))
                promises.pendingStatusDeletion = gone.id; promises.deleteStatus(gone.id, movingTo: "todo"); XCTAssertNil(promises.pendingStatusDeletion)
                promises.pendingStatusDeletion = extra.id; await MeetUITestHelpers.settle(host)
                try await key(51, "\u{8}", mods: .command, in: win, host: host)
                XCTAssertNil(promises.pendingStatusDeletion); XCTAssertNil(promises.statuses.first { $0.id == extra.id })
                XCTAssertEqual(promises.store.promise(id: moved.id)?.status.id, "todo")
            }
            try await click(sidebarPt, in: win, host: host)
            XCTAssertNil(frames[pageKey], "Sidebar switches section after delete dialog closes (\(kind))")
        }
    }
}
