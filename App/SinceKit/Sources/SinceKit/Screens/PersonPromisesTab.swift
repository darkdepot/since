import SwiftUI

/// «Meetings» and «Promises N» tabs under the person header, the same tab
/// component as the meeting page. N counts the person's open promises.
struct PersonPageTabs: View {
    @Bindable var promises: PromisesModel
    let person: Person
    @Binding var tab: PersonPageTab
    var body: some View {
        let open = promises.personOpenCount(person)
        HStack(spacing: MeetSpace.s050) {
            MeetTab(title: PersonPageTab.meetings.rawValue, selected: tab == .meetings) { tab = .meetings }
            MeetTab(title: PersonPageTab.promises.rawValue, detail: open > 0 ? "\(open)" : nil, selected: tab == .promises) { tab = .promises }
        }.meetShellMeasurement("person-tabs")
    }
}

/// Person Promises tab: «You owe» and «{Name} owes», each with «+» (New promise with this person
/// and that direction). Rows: status, title, due chip, meeting chip in the fixed column, no
/// avatar. A row opens the promise as a window over the page, as on the meeting tab.
struct PersonPromisesTab: View {
    @Bindable var promises: PromisesModel
    let person: Person
    var body: some View {
        let groups = promises.personGroups(person)
        if groups.isEmpty {
            MeetEmptyPlacement {
                MeetEmptyState(title: "No promises yet", detail: "Promises with \(person.displayName) will appear here.", icon: .objectCalendar,
                               button: "New promise") { promises.startNew(direction: .owe, person: person) }
                    .meetShellMeasurement("person-promises-empty")
            }.padding(.top, MeetLayout.transcriptEmptyTop - MeetLayout.emptyTop - MeetSpace.s250)
        } else {
            VStack(alignment: .leading, spacing: MeetSpace.s050) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: .zero) {
                        MeetPromiseGroupHeader(direction: group.direction, title: title(group.direction), count: group.promises.count,
                                               showsChevron: false, add: { promises.startNew(direction: group.direction, person: person) })
                        ForEach(group.promises) { promise in
                            MeetPromiseRow(promise: promise, due: promises.dueChip(promise), urgency: promises.urgency(promise),
                                           meeting: promises.meeting(promise), counterpart: promises.counterpart(promise),
                                           compact: true, showsAvatar: false,
                                           statuses: promises.statuses, open: { promises.present(promise.id) }, setStatus: { promises.setStatus($0, for: promise.id) })
                        }
                    }
                }
            }.meetShellMeasurement("person-promises")
        }
    }
    private func title(_ direction: PromiseDirection) -> String {
        direction == .owe ? "You owe" : PromisesModel.owesTitle(person)
    }
}
