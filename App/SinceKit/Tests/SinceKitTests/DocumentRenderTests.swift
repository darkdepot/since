import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

/// Document page render fixtures at 1x and 1440×900 for visual
/// «Documents ✓» PNGs 01–09 and 12–15. Set MEET_CAPTURE_SCREENSHOTS=1; files go
/// to the temporary render directory. Menus and the icon picker are
/// popover windows in the app, so these fixtures draw the same SwiftUI content at
/// the trigger's measured frame. The document page keeps no «…» button.
@MainActor final class DocumentRenderTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    private struct Fixture { let db: MeetDatabase; let model: MeetModel; let note: MeetNote; let prep: MeetDocument; let reflection: MeetDocument }

    private func fixture(documents: Bool) async throws -> Fixture {
        let db = try MeetDatabase(url: nil)
        let start = calendarDate("2026-10-28T14:00:00Z")
        let event = meetingEvent("quarry", start, title: "Встреча Quarry")
        let other = meetingEvent("rates", calendarDate("2026-10-30T10:00:00Z"), title: "Меню и напитки с Анной")
        try AgentSummaryTests().seed(db, event: event); try AgentSummaryTests().seed(db, event: other)
        let transcript = """
        **Nolan Vance** · 00:00
        Давайте начнём с площадки. Сейчас всё бронируем вручную по телефону, Анна тратит на это полдня.

        **Robin Montgomery** · 00:40
        Хотим, чтобы бронь подтверждалась сама, сразу с программой.

        **Anna Brooks** · 01:10
        Через сайт площадки это делается, но нужна сверка по датам. Иначе будет накладка.

        **Robin Montgomery** · 01:50
        Даты в основном конец ноября и начало декабря. Можно начать с них.
        """
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "quarry", name: "Встреча Quarry", start: start, duration: 58 * 60), transcript: transcript))
        try await db.link(noteID: note.id, to: event)
        try db.updateCard(note.id, description: "Выезд команды: площадка, питание и трансфер")
        var prep = try db.createDocument(meeting: note.id.uuidString, title: "Prep: Встреча Quarry", icon: .lucide("file-text", color: .green))
        prep = try db.attachDocument(prep.id, toMeeting: other.meetingID.uuidString)
        let reflection = try db.createDocument(meeting: note.id.uuidString, title: "Reflection", body: """
        ### Что получилось
        Быстро сошлись, что бронь нужна заранее и сразу с программой. Анна подтвердила, что площадка это позволяет.

        ### Что можно лучше
        - Не обсудили сроки: непонятно, к какой дате ждать первую версию.
        - Сверку дат отложили, а это главный риск для выезда.

        ### Что дальше
        - Следующую встречу начать с дат.
        - Позвать Нолана с готовой программой.
        """)
        if documents {
            for (url, title) in [("https://linear.app/acme/project/offsite-budget", "Смета выезда"),
                                 ("https://linear.app/acme/issue/I-301", "CSV export spec"), ("https://github.com/acme/quarry", ""),
                                 ("https://figma.com/design/export-settings", "Export settings"), ("https://miro.com/app/board/export-flow", "Export flow"),
                                 ("https://granola.ai/notes/meet", "Meet - Notes"), ("https://notion.so/offsite-plan", "План выезда команды")] {
                try await db.addLink(meeting: note.id.uuidString, url: url, title: title, timeZone: .gmt)
            }
        } else {
            try db.deleteDocument(prep.id); try db.deleteDocument(reflection.id)
        }
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(start.addingTimeInterval(-86400)),
                              timeZone: .gmt, now: { self.now })
        model.selectedID = note.id
        model.selectedTab = .transcript
        for _ in 0..<100 where documents && model.selectedDocuments.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        return Fixture(db: db, model: model, note: note, prep: prep, reflection: reflection)
    }

    func testDocumentScreensAtOneXForApprovedPNGs() async throws {
        guard ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" else {
            throw XCTSkip("Pixel comparison runs on host")
        }
        _ = NSApplication.shared
        MeetTextRendering.configure()
        let empty = try await fixture(documents: false)
        try capture(MeetView(model: empty.model), name: "01-d1-no-resources", schemes: [.dark])

        let full = try await fixture(documents: true)
        try capture(MeetView(model: full.model), name: "06-d2-meeting-with-documents", schemes: [.dark])
        try capture(menu(MeetView(model: full.model), anchor: "note-links-add", width: MeetDocumentMetrics.addMenuWidth,
                         items: MeetAddResourceButton.menuItems(newDocument: {}, addLink: {}), leading: true),
                    name: "02-d1a-add-resource-menu", schemes: [.dark])
        let reflectionMenu = MeetDocumentMenu(document: full.reflection, open: {}, remove: {}, delete: {}).items
        try capture(menu(MeetView(model: full.model).environment(\.meetPreviewState, nil), anchor: "document-actions-\(full.reflection.id)",
                         width: MeetDocumentMetrics.chipMenuWidth, items: reflectionMenu, leading: true),
                    name: "07-d2a-chip-menu", schemes: [.dark])
        let prepMenu = MeetDocumentMenu(document: full.prep, open: {}, remove: {}, delete: {}).items
        try capture(menu(MeetView(model: full.model), anchor: "document-actions-\(full.prep.id)",
                         width: MeetDocumentMetrics.chipMenuWidth, items: prepMenu, leading: true),
                    name: "08-d2b-chip-menu-shared", lightName: "14-d2b-chip-menu-shared-light")
        full.model.requestDocumentDeletion(full.prep)
        try capture(MeetView(model: full.model), name: "09-d2c-delete-confirmation", lightName: "15-d2c-delete-confirmation-light")
        full.model.cancelDocumentDeletion()

        full.model.openDocument(full.reflection.id)
        try await settleEditor(full.model)
        try capture(MeetView(model: full.model), name: "04-d1c-document-open", lightName: "13-d1c-document-open-light")
        try capture(picker(MeetView(model: full.model), model: full.model), name: "05-d1d-document-icon-picker", schemes: [.dark])
        full.model.closeDocument()

        full.model.createDocument()
        try await settleEditor(full.model)
        try capture(MeetView(model: full.model), name: "03-d1b-new-document-untitled", lightName: "12-d1b-new-document-untitled-light")
    }

    /// In-text document link renders (document dark/light, Notes dark).
    func testDocumentLinkScreensAtOneXForApprovedPNGs() async throws {
        guard ProcessInfo.processInfo.environment["MEET_CAPTURE_SCREENSHOTS"] == "1" else {
            throw XCTSkip("Pixel comparison runs on host")
        }
        _ = NSApplication.shared
        MeetTextRendering.configure()
        let full = try await fixture(documents: true)
        let prepURL = MeetDocumentLinks.url(for: full.prep.id).absoluteString
        _ = try full.db.saveDocumentBody(full.reflection.id, body: """
        ### Что получилось
        Быстро сошлись, что бронь нужна заранее и сразу с программой. Анна подтвердила, что площадка это позволяет.

        ### Что можно лучше
        - Не обсудили сроки: непонятно, к какой дате ждать первую версию.
        - Сверку дат отложили, а это главный риск для выезда.

        ### Что дальше
        - Следующую встречу начать с дат, вопросы уже в [Prep: Встреча Quarry](\(prepURL)).
        - Позвать Нолана с готовой программой.
        """)
        try XCTUnwrap(full.model.notesModel).setBody("""
        Анна тратит полдня в неделю на ручную бронь - главный аргумент за автоматизацию.

        ### Что решили
        - Сначала программа, бронь потом, выводы в [Reflection](\(MeetDocumentLinks.url(for: full.reflection.id).absoluteString)).
        - Даты: конец ноября и начало декабря, остальное позже
          - сверку по датам делаем сразу

        ### Мне сделать
        - [x] Проверить цены у площадки
        - [ ] Отправить Нолану список площадок
        - [ ] Спросить Анну про даты
        """, for: full.note.id)
        full.model.selectedTab = .notes
        try await settleEditor(full.model, page: false)
        try capture(MeetView(model: full.model), name: "11-d3a-document-link-in-notes", schemes: [.dark])
        full.model.openDocument(full.reflection.id)
        try await settleEditor(full.model)
        try capture(MeetView(model: full.model), name: "10-d3-document-link-in-document", lightName: "16-d3-document-link-light")
    }

    private func settleEditor(_ model: MeetModel, page: Bool = true) async throws {
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(5)) }
        if page { XCTAssertNotNil(model.documentPage) }
    }
    /// Draws the glass menu where the native popover opens: under the trigger, leading-aligned.
    private func menu<V: View>(_ view: V, anchor: String, width: CGFloat, items: [MeetGlassMenuItem], leading: Bool) -> some View {
        view.environment(\.meetMeasureToolbarGlyphs, true).overlayPreferenceValue(MeetShellBounds.self) { anchors in
            GeometryReader { proxy in
                if let anchor = anchors[anchor] {
                    let frame = proxy[anchor]
                    MeetGlassMenu(width: width, items: items, dismiss: {})
                        .offset(x: leading ? frame.minX : frame.maxX - width, y: frame.maxY + MeetSpace.s050)
                }
            }
        }
    }
    private func picker<V: View>(_ view: V, model: MeetModel) -> some View {
        let recents = RecentIcons(defaults: UserDefaults(suiteName: "test-document-render-" + UUID().uuidString)!)
        let icon = model.currentDocument.map(MeetDocumentIcon.init) ?? MeetDocumentIcon(icon: nil, iconColor: nil)
        return view.environment(\.meetMeasureToolbarGlyphs, true).overlayPreferenceValue(MeetShellBounds.self) { anchors in
            GeometryReader { proxy in
                if let anchor = anchors["document-icon"] {
                    let frame = proxy[anchor]
                    MeetNoteIconPicker(recents: recents, cardID: model.documentPage?.id, currentIcon: icon.pickerValue, tileColor: .gray)
                        .frame(height: proxy.size.height - frame.maxY - MeetSpace.s300 * 5)
                        .offset(x: frame.minX, y: frame.maxY + MeetSpace.s050)
                }
            }
        }
    }
    private func capture<V: View>(_ view: V, name: String, lightName: String? = nil, schemes: [ColorScheme]? = nil) throws {
        let width: CGFloat = 1440, height: CGFloat = 900
        for scheme in schemes ?? [.dark, .light] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            let host = NSHostingView(rootView: view.environment(\.meetNativeControls, false).environment(\.colorScheme, scheme)
                .frame(width: width, height: height))
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds), name)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide, Int(width), name); XCTAssertEqual(bitmap.pixelsHigh, Int(height), name)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("document-renders")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = scheme == .dark ? name : (lightName ?? name + "-light")
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(file + ".png"))
        }
    }
}
