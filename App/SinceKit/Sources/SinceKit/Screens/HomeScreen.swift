import SwiftUI

struct HomeScreen: View {
    @Bindable var model: AppModel
    var calendars: CalendarModel? = nil
    var body: some View {
        let _ = RenderProbe.hit("HomeScreen")
        VStack(alignment: .leading, spacing: DSLayout.feedGap) {
            if let calendars {
                CalendarHomeBlock(model: calendars, open: model.openUpcoming,
                    record: model.recordings?.canRequestRecording == true ? { event in
                        model.record(calendars.liveMeeting(event.meetingID) ?? CalendarMeeting(event: event))
                    } : nil)
            }
            feed
        }
    }
    @ViewBuilder private var feed: some View {
        if model.feedItems.isEmpty && model.databaseError == nil {
            // The first feed value is fetched off the main thread: no empty state before it.
            if model.feedLoaded {
                DSEmptyPlacement {
                    DSEmptyState(
                        detail: DSEmptyState.emptyMeetingsDetail(plaudEnabled: model.plaudEnabled),
                        button: model.recordings?.canRequestRecording == true ? "New recording" : nil,
                        action: { model.record() }
                    )
                }
            }
        } else {
            VStack(alignment: .leading, spacing: DSLayout.feedGap) {
                if let error = model.databaseError {
                    DSErrorBanner(title: "Cannot open meetings", detail: error, retry: model.retryDatabaseObservation)
                }
                HomeFeedList(feed: model.feedState, model: model)
            }
        }
    }
}
/// The days themselves. Observes only the feed state: MeetModel publishes for sync
/// progress, selection, tabs and pickers, and re-diffing hundreds of day sections on
/// each of those cost ~30 ms at 2,000 meetings (Debug).
private struct HomeFeedList: View {
    @ObservedObject var feed: FeedDaysState
    /// Formatting and selection only; not observed.
    let model: AppModel
    var body: some View {
        let _ = RenderProbe.hit("HomeFeedList")
        LazyVStack(alignment: .leading, spacing: DSLayout.feedGap) {
            ForEach(feed.days) { day in
                HomeDaySection(day: day, label: model.searchDay(day.date), timeFormat: feed.timeFormat, presentation: feed.presentation,
                               time: { [model] in model.formatted($0, "HH:mm") }) { [model] in model.selectedID = $0 }
            }
        }
        .accessibilityIdentifier("meetings-feed")
    }
}
/// One day of the feed. Equatable on what it shows, so the many MeetModel changes that do
/// not touch the feed (sync progress, selection, tabs, People) skip its rows. Each section
/// stays its own LazyVStack child, so only visible days are built.
private struct HomeDaySection: View, Equatable {
    let day: NoteDay
    let label: String
    let timeFormat: TimeFormat
    /// Display zone and day: row times change with the zone.
    let presentation: AppModel.FeedPresentation?
    let time: (Date) -> String
    let open: (UUID) -> Void
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.day == rhs.day && lhs.label == rhs.label && lhs.timeFormat == rhs.timeFormat && lhs.presentation == rhs.presentation
    }
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            DSGroupLabel(title: label)
            let details = MeetingCard.recordingDetails(day.notes)
            ForEach(day.notes) { note in
                DSNoteRow(title: note.title,
                    time: time(note.date), icon: note.icon, tileColor: note.tileColor, recording: note.meeting == nil,
                    attendees: note.attendees, cardID: note.id, detail: details[note.id]) { open(note.id) }
            }
        }
    }
}
