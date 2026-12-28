import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

/// The actual NoteScreen content renders at 1x with synthetic data. PNGs go only to
/// TMPDIR for visual inspection on a GUI host.
@MainActor final class SummaryRenderTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    static let fixture = """
    # Итоги встречи

    Обсудили выезд команды и [памятку для участников](https://example.com/guide).

    > Хотим, чтобы всё было готово заранее, без суеты в последний день.

    ## Решения

    - Первая версия программы: два дня за городом
      - Площадка в городе остаётся запасным вариантом
    - **Важно:** трансфер бронируем заранее
    - ~~Ужин в ресторане~~ больше не нужен

    ## Задачи

    - [ ] Подготовить программу
    - [x] Проверить площадку

    ### План подготовки

    1. Собрать список гостей
    2. Разложить по домикам через `room_map`

    #### Формат файла

    ```csv
    date,description,amount,category
    2026-10-28,Cabin deposit,1250.00,Venue
    ```

    ##### Расходы

    | Статья | Доля бюджета | Когда | Оплачено |
    | --- | ---: | --- | --- |
    | Площадка | 62% | v1 | Да |
    | Питание | 31% | v1 | Да |
    | Остальное | 7% | Позже | - |

    ---

    ###### Открытые вопросы

    Стоимость трансфера пока не подтверждена[^1].

    ![Экран из демо](https://example.com/a.png)

    [^1]: Нолан уточнит у перевозчика до выезда.
    """
    func testSummaryAndEmptyUse700ColumnApprovedOrderColorsAndOneXImagesInBothThemes() async throws {
        for scheme in [ColorScheme.light, .dark] {
            for content in [Optional(Self.fixture), nil, "", " \n\r\t"] {
                let db = try MeetDatabase(url: nil)
                let record = try syntheticRecord(UUID().uuidString, "2026-10-28T14:00:00", title: "Встреча Quarry")
                let note = try XCTUnwrap(db.save(recording: record, transcript: "Transcript"))
                if let content { _ = try await db.setSummary(id: note.id, markdown: content) }
                let model = MeetModel(source: ImportSource([[]]), database: db,
                    preferences: MemoryFeedPreferences(calendarDate("2026-10-01T00:00:00Z")), timeZone: .gmt, now: { self.now })
                model.selectedID = note.id; model.selectedTab = .summary
                let item = try XCTUnwrap(model.selectedNote)
                var frames: [String: CGRect] = [:]
                let populated = content == Self.fixture
                let height: CGFloat = populated ? 1800 : 820
                let view = NoteScreen(model: model, note: item)
                    .frame(width: MeetLayout.content).padding(.top, MeetLayout.noteTop)
                    .environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true)
                    .environment(\.meetPreviewState, .hover).environment(\.colorScheme, scheme)
                    .frame(width: 1280, height: height, alignment: .top)
                    .background(MeetColor.bgMain.color)
                    .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                        GeometryReader { proxy in
                            let _ = { frames = anchors.mapValues { proxy[$0] } }()
                            Color.clear
                        }
                    }
                _ = NSApplication.shared
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                host.frame = CGRect(x: 0, y: 0, width: 1280, height: height)
                for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
                let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                XCTAssertEqual(bitmap.pixelsWide, 1280); XCTAssertEqual(bitmap.pixelsHigh, Int(height))
                let tabs = try XCTUnwrap(frames["note-tabs"])
                XCTAssertEqual(tabs.height, 32)
                if populated {
                    let document = try XCTUnwrap(frames["summary-document"])
                    let footer = try XCTUnwrap(frames["summary-footer"])
                    let signature = try XCTUnwrap(frames["summary-signature"])
                    XCTAssertNil(frames["summary-copy"], "Summary footer contains only its signature")
                    XCTAssertEqual(document.width, MeetLayout.content, accuracy: 0.5)
                    XCTAssertEqual(document.minY - tabs.maxY, 20, accuracy: 0.5)
                    XCTAssertEqual(footer.width, MeetLayout.content, accuracy: 0.5)
                    XCTAssertGreaterThanOrEqual(footer.minY, document.maxY - 0.5)
                    XCTAssertGreaterThan(signature.minY, document.maxY)
                    XCTAssertLessThanOrEqual(signature.maxY, height, "Fixture must include the footer in its capture")
                    XCTAssertGreaterThan(count(.textTertiary, in: signature, bitmap: bitmap, scheme: scheme), 10)
                } else {
                    let empty = try XCTUnwrap(frames["summary-empty"])
                    XCTAssertEqual(empty.minY - tabs.maxY, 64, accuracy: 0.5)
                    XCTAssertEqual(empty.width, MeetLayout.content, accuracy: 0.5)
                    XCTAssertNil(frames["summary-document"]); XCTAssertNil(frames["summary-footer"])
                    XCTAssertGreaterThan(count(.textPrimary, in: empty, bitmap: bitmap, scheme: scheme), 10)
                    XCTAssertGreaterThan(count(.textSecondary, in: empty, bitmap: bitmap, scheme: scheme), 10)
                }
                // Save one populated and one missing-row fixture per theme.
                if populated || content == nil {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("summary-renders")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        .write(to: directory.appendingPathComponent("\(populated ? "summary" : "empty")-\(scheme).png"))
                }
            }
        }
    }
    func testEmptyStateTextOrderAndStableCopyPromptLabel() throws {
        let view = SummaryEmptyState(prompt: "Prompt", write: { _ in }).frame(width: 700)
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        ImageRenderer(content: view).render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        let text = try XCTUnwrap(PDFDocument(data: data as Data)?.string)
        let title = try XCTUnwrap(text.range(of: "No summary yet"))
        let detail = try XCTUnwrap(text.range(of: "Ask your agent"))
        let button = try XCTUnwrap(text.range(of: "Copy prompt"))
        XCTAssertLessThan(title.lowerBound, detail.lowerBound)
        XCTAssertLessThan(detail.lowerBound, button.lowerBound)
    }
    private func count(_ role: MeetColor, in rect: CGRect, bitmap: NSBitmapImageRep, scheme: ColorScheme) -> Int {
        let target = MeetColor.nsColor(hex: WonderReference.colors[role.rawValue]![scheme == .dark ? "dark" : "light"]!).usingColorSpace(.sRGB)!
        var count = 0
        let left = max(0, Int(rect.minX)), right = min(bitmap.pixelsWide, Int(rect.maxX))
        let top = max(0, Int(rect.minY)), bottom = min(bitmap.pixelsHigh, Int(rect.maxY))
        guard left < right, top < bottom else { return 0 }
        for y in top..<bottom {
            for x in left..<right {
                guard let p = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(p.redComponent-target.redComponent) < 0.04 && abs(p.greenComponent-target.greenComponent) < 0.04 && abs(p.blueComponent-target.blueComponent) < 0.04 { count += 1 }
            }
        }
        return count
    }
}
