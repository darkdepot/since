/// One budget per traversal. Used by recording lists and transcript cursors.
struct PaginationBudget {
    private static let maximumPages = 200
    private static let maximumConsecutiveUnparseablePages = 3
    private var pages = 0
    private var consecutiveUnparseablePages = 0
    let limitError: PlaudError

    mutating func beginPage() throws {
        guard pages < Self.maximumPages else { throw limitError }
        pages += 1
    }
    mutating func decodedPage() { consecutiveUnparseablePages = 0 }
    mutating func unparseablePage() throws {
        consecutiveUnparseablePages += 1
        guard consecutiveUnparseablePages < Self.maximumConsecutiveUnparseablePages else { throw limitError }
    }
}
