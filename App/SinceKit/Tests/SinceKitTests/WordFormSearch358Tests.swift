import XCTest
@testable import MeetKit

/// A Russian query word finds its other case and number forms.
@MainActor final class WordFormSearch358Tests: XCTestCase {
    private let pairs: [(query: String, form: String)] = [
        ("обсерватория", "обсерватории"), ("обсерватория", "обсерваторию"), ("обсерватория", "обсерваторией"),
        ("волонтёры", "волонтёров"), ("волонтёры", "волонтёрам"),
        ("объявление", "объявления"), ("объявление", "объявлений"),
        ("бюджетом", "бюджет"),
    ]

    func testEveryFormIsFoundInTitleTranscriptNotesDescriptionAndByClaude() throws {
        for (query, form) in pairs {
            let db = try MeetDatabase(url: nil)
            let title = try XCTUnwrap(db.save(recording: syntheticRecord("title", "2026-11-01T08:00:00", title: "Остров Кян: \(form)"), transcript: "тишина"))
            let transcript = try XCTUnwrap(db.save(recording: syntheticRecord("transcript", "2026-11-02T08:00:00"), transcript: "говорили про \(form) вчера"))
            let notes = try XCTUnwrap(db.save(recording: syntheticRecord("notes", "2026-11-03T08:00:00"), transcript: "тишина"))
            try db.notesModel.setBody("Записали: \(form)", for: notes.id)
            let description = try XCTUnwrap(db.save(recording: syntheticRecord("description", "2026-11-04T08:00:00"), transcript: "тишина"))
            try db.updateCard(description.id, description: "Про \(form)")
            let calendar = try db.openMeeting(meetingEvent("calendar", calendarDate("2026-11-05T08:00:00Z"), title: "Созвон: \(form)"))
            try db.notesModel.setBody("Повестка: \(form)", for: calendar)
            _ = try XCTUnwrap(db.save(recording: syntheticRecord("other", "2026-11-06T08:00:00", title: "Другое"), transcript: "дорогу план"))

            XCTAssertEqual(Set(try db.appSearch(query).map(\.id)), [title.id, transcript.id, notes.id, description.id, calendar],
                           "\(query) → \(form) in Meet")
            XCTAssertEqual(Set(try db.search(query).map(\.id)), [title.id, transcript.id], "\(query) → \(form) via Claude")
            XCTAssertEqual(Set(try claude(db, query).map(\.id)),
                           [title.id, transcript.id, calendar], "\(query) → \(form) via Claude, paged")
        }
    }

    func testShortLatinNumberAndSingleLetterWordsKeepTheirExactPrefix() {
        for token in ["лев", "дом", "план", "plans", "meetings", "2026", "а", "q3", "обсерваторияq"] {
            XCTAssertEqual(SearchStem.stem(token), token)
        }
        XCTAssertEqual(SearchStem.stem("обсерватория"), "обсерватор")
        XCTAssertEqual(SearchStem.stem("волонтёры"), "волонтёр")
        XCTAssertEqual(SearchStem.stem("объявление"), "объявлен")
        XCTAssertEqual(SearchStem.stem("бюджетом"), "бюджет")
        XCTAssertEqual(SearchStem.stem("линия"), "лини", "The stem keeps at least four letters")
    }

    func testOldQueriesStillMatchAndUnrelatedWordsStayOut() throws {
        let db = try MeetDatabase(url: nil)
        let plan = try XCTUnwrap(db.save(recording: syntheticRecord("plan", "2026-11-01T08:00:00", title: "Планы на 2026"), transcript: "Lighthouse plans"))
        let payment = try XCTUnwrap(db.save(recording: syntheticRecord("payment", "2026-11-02T08:00:00", title: "Платёж"), transcript: "договор подписан"))
        let road = try XCTUnwrap(db.save(recording: syntheticRecord("road", "2026-11-03T08:00:00", title: "Дорогу ремонтируют"), transcript: "тишина"))
        XCTAssertEqual(try db.appSearch("план").map(\.id), [plan.id])
        XCTAssertEqual(try db.appSearch("договор").map(\.id), [payment.id])
        XCTAssertEqual(try db.appSearch("обсерватори").map(\.id), [])
        XCTAssertEqual(try db.appSearch("light").map(\.id), [plan.id])
        XCTAssertEqual(try db.appSearch("2026").map(\.id), [plan.id])
        XCTAssertEqual(Set(try db.appSearch("п").map(\.id)), [plan.id, payment.id], "One letter still searches titles only")
        XCTAssertEqual(try db.appSearch("д").map(\.id), [road.id])
        XCTAssertEqual(try db.appSearch("планы платёж").map(\.id), [], "Every word is still required")
        XCTAssertEqual(try db.search("дорога").map(\.id), [road.id])
    }

    func testWholeFoundFormIsHighlightedAndTheExactFormRanksFirst() throws {
        let db = try MeetDatabase(url: nil)
        let island = try XCTUnwrap(db.save(recording: syntheticRecord("island", "2026-11-01T08:00:00",
            title: "Остров Кян: обсерватория, волонтёры и правила связи"), transcript: "Волонтёрам нужна обсерватория"))
        let exact = try XCTUnwrap(db.save(recording: syntheticRecord("exact", "2026-11-02T08:00:00", title: "Сводка"),
                                          transcript: "волонтёров встретили у причала"))
        // Unrelated meetings make word rarity (bm25) meaningful for the rank check.
        for index in 1...4 {
            _ = try db.save(recording: syntheticRecord("filler-\(index)", "2026-10-0\(index)T08:00:00", title: "Планёрка"), transcript: "погода и море")
        }
        let result = try XCTUnwrap(db.appSearch("обсерваторией").first)
        XCTAssertEqual(result.id, island.id)
        XCTAssertEqual(result.title.runs.filter(\.matched).map(\.text), ["обсерватория"])
        XCTAssertEqual(result.snippet.runs.filter(\.matched).map(\.text), ["обсерватория"])
        let volunteers = try db.appSearch("волонтёров")
        XCTAssertEqual(volunteers.map(\.id), [exact.id, island.id], "The exact form ranks above other forms")
        XCTAssertEqual(volunteers.last?.title.runs.filter(\.matched).map(\.text), ["волонтёры"])
        XCTAssertEqual(volunteers.last?.snippet.runs.filter(\.matched).map(\.text), ["Волонтёрам"])
        let paged = try XCTUnwrap(claude(db, "волонтёров").last)
        XCTAssertEqual(paged.id, island.id)
        XCTAssertEqual(paged.snippet.runs.filter(\.matched).map(\.text), ["Волонтёрам"])
    }

    /// The Claude (MCP) search_meetings read, as MeetMCPServer calls it.
    private func claude(_ db: MeetDatabase, _ query: String) throws -> [NoteSearchResult] {
        try db.search(query, from: nil, to: nil, after: nil, limit: 100,
                      includeSummaries: true, includeNotes: true, includeDocuments: true).results
    }
}
