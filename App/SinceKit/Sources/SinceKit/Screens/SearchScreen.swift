import SwiftUI

struct SearchScreen: View {
    @Bindable var model: AppModel
    /// Hover and arrow keys change only this, so they re-render the overlay alone.
    @ObservedObject private var highlight: ListHighlight<UUID>
    var didOpen: () -> Void = {}
    init(model: AppModel, didOpen: @escaping () -> Void = {}) {
        self.model = model; self.didOpen = didOpen; highlight = model.searchHighlight
    }
    var body: some View {
        let _ = RenderProbe.hit("SearchScreen")
        DSSearchOverlay(close: model.closeSearch) { maxHeight in
            VStack(spacing: .zero) {
                DSSearchInput(query: $model.searchQuery, clear: model.clearSearch,
                    move: model.moveSearchHighlight, open: openHighlighted, close: model.closeSearch)
                if !model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let error = model.searchError {
                        DSSetupError(error: error) { DSButton(title: "Try again", action: model.refreshSearch) }
                    } else if model.searchResults.isEmpty {
                        if !model.searchPending { DSSearchNoResults(query: model.searchQuery) }
                    } else {
                        DSSearchResults(count: model.searchResults.count,
                            maxHeight: maxHeight - DSSearchMetrics.input - DSSearchMetrics.footer,
                            scrollRequest: model.searchScrollRequest) {
                            ForEach(model.searchResults) { result in
                                DSSearchResult(result: result, day: model.searchDay(result.date),
                                    time: model.formatted(result.date, "HH:mm"), highlighted: highlight.id == result.id,
                                    highlight: { model.highlightSearchResult(result.id) }, open: {
                                        model.openSearchResult(result.id)
                                        if !model.searchPresented { didOpen() }
                                    }).id(result.id)
                            }
                        }
                    }
                }
                DSSearchFooter()
            }
        }.onExitCommand(perform: model.closeSearch)
    }
    private func openHighlighted() {
        model.openSearchResult()
        if !model.searchPresented { didOpen() }
    }
}
