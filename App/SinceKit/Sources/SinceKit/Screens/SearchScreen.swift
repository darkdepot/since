import SwiftUI

struct SearchScreen: View {
    @Bindable var model: MeetModel
    /// Hover and arrow keys change only this, so they re-render the overlay alone.
    @ObservedObject private var highlight: ListHighlight<UUID>
    var didOpen: () -> Void = {}
    init(model: MeetModel, didOpen: @escaping () -> Void = {}) {
        self.model = model; self.didOpen = didOpen; highlight = model.searchHighlight
    }
    var body: some View {
        let _ = MeetRenderProbe.hit("SearchScreen")
        MeetSearchOverlay(close: model.closeSearch) { maxHeight in
            VStack(spacing: .zero) {
                MeetSearchInput(query: $model.searchQuery, clear: model.clearSearch,
                    move: model.moveSearchHighlight, open: openHighlighted, close: model.closeSearch)
                if !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let error = model.searchError {
                        MeetSetupError(error: error) { MeetButton(title: "Try again", action: model.refreshSearch) }
                    } else if model.searchResults.isEmpty {
                        if !model.searchPending { MeetSearchNoResults(query: model.searchQuery) }
                    } else {
                        MeetSearchResults(count: model.searchResults.count,
                            maxHeight: maxHeight - MeetSearchMetrics.input - MeetSearchMetrics.footer,
                            scrollRequest: model.searchScrollRequest) {
                            ForEach(model.searchResults) { result in
                                MeetSearchResult(result: result, day: model.searchDay(result.date),
                                    time: model.formatted(result.date, "HH:mm"), highlighted: highlight.id == result.id,
                                    highlight: { model.highlightSearchResult(result.id) }, open: {
                                        model.openSearchResult(result.id)
                                        if !model.searchPresented { didOpen() }
                                    }).id(result.id)
                            }
                        }
                    }
                }
                MeetSearchFooter()
            }
        }.onExitCommand(perform: model.closeSearch)
    }
    private func openHighlighted() {
        model.openSearchResult()
        if !model.searchPresented { didOpen() }
    }
}
