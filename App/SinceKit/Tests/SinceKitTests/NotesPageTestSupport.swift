import XCTest
import AppKit
@testable import SinceKit

@MainActor extension NotesModel {
    /// Bare AppKit consumers acquire ownership synchronously; queued UI work
    /// uses the captured owner/id/document overload and cannot acquire a page.
    func mountTestEditor(_ editor: NSTextView, to id: UUID) throws {
        let owner = UUID()
        try mountPage(owner: owner, id: id)
        let current = try XCTUnwrap(page)
        XCTAssertTrue(try attach(editor, owner: owner, id: id, document: current.document))
        editor.isEditable = true
    }
}
