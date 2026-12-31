import XCTest
@testable import MeetKit

/// «ё» and «е» are equivalent in meeting search.
@MainActor final class YoSearch361Tests: XCTestCase {
    func testEitherSpellingFindsBothInTitleTranscriptNotesAndByClaude() throws {
        let db = try MeetDatabase(url: nil)
        let plain = try XCTUnwrap(db.save(recording: syntheticRecord("plain", "2026-11-01T08:00:00"),
                                          transcript: "позвали волонтеров к причалу"))
        let yo = try XCTUnwrap(db.save(recording: syntheticRecord("yo", "2026-11-02T08:00:00", title: "Остров Кян: волонтёры"),
                                       transcript: "тишина"))
        let notes = try XCTUnwrap(db.save(recording: syntheticRecord("notes", "2026-11-03T08:00:00"), transcript: "тишина"))
        try db.notesModel.setBody("Записали волонтеров", for: notes.id)
        let calendar = try db.openMeeting(meetingEvent("calendar", calendarDate("2026-11-04T08:00:00Z"), title: "Созвон: волонтёры"))
        try db.notesModel.setBody("Повестка: волонтеры", for: calendar)
        _ = try XCTUnwrap(db.save(recording: syntheticRecord("other", "2026-11-05T08:00:00", title: "Другое"), transcript: "дорогу план"))

        for query in ["волонтёров", "волонтеров", "волонтёр"] {
            XCTAssertEqual(Set(try db.appSearch(query).map(\.id)), [plain.id, yo.id, notes.id, calendar], "\(query) in Meet")
            XCTAssertEqual(Set(try db.search(query).map(\.id)), [plain.id, yo.id], "\(query) via Claude")
            XCTAssertEqual(Set(try claude(db, query).map(\.id)), [plain.id, yo.id, calendar], "\(query) via Claude, paged")
        }
    }

    func testTwoWordsMatchTitleAndTranscriptInTheOtherSpelling() throws {
        let db = try MeetDatabase(url: nil)
        let island = try XCTUnwrap(db.save(recording: syntheticRecord("island", "2026-11-01T08:00:00", title: "Волонтёры"),
                                           transcript: "покрасили зеленый маяк"))
        _ = try XCTUnwrap(db.save(recording: syntheticRecord("other", "2026-11-02T08:00:00", title: "Волонтёры"), transcript: "тишина"))
        XCTAssertEqual(try db.appSearch("волонтеров зелёный").map(\.id), [island.id])
        XCTAssertEqual(try db.search("волонтеров зелёный").map(\.id), [island.id])
        XCTAssertEqual(try claude(db, "волонтеров зелёный").map(\.id), [island.id])
    }

    func testBothSpellingsAreHighlightedAndTheExactSpellingRanksFirst() throws {
        let db = try MeetDatabase(url: nil)
        let island = try XCTUnwrap(db.save(recording: syntheticRecord("island", "2026-11-01T08:00:00",
            title: "Остров Кян: волонтёры"), transcript: "тишина"))
        let plain = try XCTUnwrap(db.save(recording: syntheticRecord("plain", "2026-11-02T08:00:00", title: "Сводка"),
                                          transcript: "волонтеров встретили у причала"))
        let exact = try XCTUnwrap(db.save(recording: syntheticRecord("exact", "2026-11-03T08:00:00", title: "Сводка"),
                                          transcript: "волонтёров встретили у причала"))
        for index in 1...4 {
            _ = try db.save(recording: syntheticRecord("filler-\(index)", "2026-10-0\(index)T08:00:00", title: "Планёрка"), transcript: "погода и море")
        }
        let titled = try XCTUnwrap(db.appSearch("волонтеров").first { $0.id == island.id })
        XCTAssertEqual(titled.title.runs.filter(\.matched).map(\.text), ["волонтёры"])
        let byYo = try db.appSearch("волонтёров")
        XCTAssertEqual(byYo.first?.id, exact.id, "The exact spelling ranks first")
        XCTAssertEqual(byYo.first { $0.id == plain.id }?.snippet.runs.filter(\.matched).map(\.text), ["волонтеров"])
        XCTAssertEqual(try claude(db, "волонтёров").first { $0.id == plain.id }?.snippet.runs.filter(\.matched).map(\.text),
                       ["волонтеров"])
        XCTAssertEqual(try db.appSearch("волонтеров").first?.id, plain.id, "The exact spelling ranks first")
    }

    func testWordsWithoutYoOrEShortWordsAndLatinKeepOneSpelling() {
        for token in ["план", "площадка", "лето", "ещё", "plans", "2026", "волонтерq"] {
            XCTAssertEqual(SearchStem.prefixes(token), [SearchStem.stem(token)], token)
        }
        XCTAssertEqual(SearchStem.prefixes("волонтеров"), ["волонтер", "волонтёр"])
        XCTAssertEqual(SearchStem.prefixes("волонтёров"), ["волонтер", "волонтёр"])
        XCTAssertEqual(SearchStem.prefixes("зелёный"), ["зелен", "зёлен", "зелён"])
        XCTAssertEqual(SearchStem.prefixes("зеленый"), ["зелен", "зёлен", "зелён"])
    }

    func testAWordWithYoInItsEndingFindsItsOtherForms() throws {
        let db = try MeetDatabase(url: nil)
        let calendar = try XCTUnwrap(db.save(recording: syntheticRecord("calendar", "2026-11-01T08:00:00"),
                                             transcript: "обновление календаря"))
        let housing = try XCTUnwrap(db.save(recording: syntheticRecord("housing", "2026-11-02T08:00:00"), transcript: "аренда жилья"))
        for query in ["календарём", "календарем"] { XCTAssertEqual(try db.appSearch(query).map(\.id), [calendar.id], query) }
        for query in ["жильё", "жилье"] { XCTAssertEqual(try db.appSearch(query).map(\.id), [housing.id], query) }
    }

    func testARareOtherSpellingNeverPushesTheTypedSpellingOutOfTheList() throws {
        let db = try MeetDatabase(url: nil)
        let typed = try (1...MeetDatabase.appSearchLimit).map { index in
            try XCTUnwrap(db.save(recording: syntheticRecord("plain-\(index)", "2026-11-01T08:00:00"),
                                  transcript: "позвали волонтеров к причалу")).id
        }
        let other = try XCTUnwrap(db.save(recording: syntheticRecord("yo", "2026-11-02T08:00:00"),
                                          transcript: "позвали волонтёров к причалу"))
        XCTAssertEqual(Set(try db.appSearch("волонтеров").map(\.id)), Set(typed))
        XCTAssertEqual(try db.search("волонтеров").count, typed.count + 1)
        XCTAssertEqual(try db.search("волонтеров").last?.id, other.id)
        XCTAssertEqual(try db.search("волонтёров").first?.id, other.id)
    }

    /// A word with two «ё» keeps finding its other forms in its own spelling.
    func testAWordWithTwoYoStillFindsItsOtherFormsInItsSpelling() throws {
        let db = try MeetDatabase(url: nil)
        let form = try XCTUnwrap(db.save(recording: syntheticRecord("form", "2026-11-01T08:00:00"),
                                         transcript: "четырёхколёсного прицепа"))
        let plain = try XCTUnwrap(db.save(recording: syntheticRecord("plain", "2026-11-02T08:00:00"),
                                          transcript: "четырехколесный прицеп"))
        XCTAssertEqual(Set(try db.appSearch("четырёхколёсный").map(\.id)), [form.id, plain.id])
    }

    /// The Claude (MCP) search_meetings read, as MeetMCPServer calls it.
    private func claude(_ db: MeetDatabase, _ query: String) throws -> [NoteSearchResult] {
        try db.search(query, from: nil, to: nil, after: nil, limit: 100,
                      includeSummaries: true, includeNotes: true, includeDocuments: true).results
    }
}
