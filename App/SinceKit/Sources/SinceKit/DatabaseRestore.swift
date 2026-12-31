import Foundation
import GRDB

// An owner delete that is cheap to put back keeps the rows it removed, so Undo
// re-inserts the same rows (same ids, same links) instead of rebuilding them.

/// Rows to remove together: the first selection is the parent row, the rest its links.
struct DeletedRowsSelection {
    let table: String
    let filter: String
    let arguments: StatementArguments
}

extension MeetDatabase {
    /// Reads the selected rows, runs `delete` in the same transaction and returns what puts
    /// them back. The parent row must be free again on Undo (a conflict throws and nothing
    /// changes); a link whose place was taken meanwhile (the card moved elsewhere) stays
    /// with its newer value.
    func deleteRestorably(_ selections: [DeletedRowsSelection], delete: (Database) throws -> Void) throws -> MeetRestore {
        let captured: [(table: String, rows: [Row])] = try writer.write { db in
            let rows = try selections.map { selection in
                (selection.table, try Row.fetchAll(db, sql: "SELECT * FROM \(selection.table) WHERE \(selection.filter) ORDER BY rowid",
                                                   arguments: selection.arguments))
            }
            try delete(db)
            return rows
        }
        return { [writer] in
            try writer.write { db in
                for (index, part) in captured.enumerated() {
                    for row in part.rows {
                        let columns = Array(row.columnNames)
                        let verb = index == 0 ? "INSERT" : "INSERT OR IGNORE"
                        try db.execute(sql: "\(verb) INTO \(part.table) (\(columns.map { "\"\($0)\"" }.joined(separator: ", "))) VALUES (\(databaseQuestionMarks(count: columns.count)))",
                                       arguments: StatementArguments(Array(row.databaseValues)))
                    }
                }
            }
        }
    }

    /// Deletes a space (`deleteSpace`) and returns what restores it with its resources,
    /// cards, proposals, people and calendars.
    public func deleteSpaceRestorably(_ id: UUID) throws -> MeetRestore {
        let key: StatementArguments = [id.uuidString]
        let links = ["spaceResources", "cardSpaces", "cardSpaceProposals", "personSpaces", "calendarSpaces"]
        return try deleteRestorably([DeletedRowsSelection(table: "spaces", filter: "id = ?", arguments: key)]
                                    + links.map { DeletedRowsSelection(table: $0, filter: "spaceID = ?", arguments: key) }) { db in
            guard try Self.space(id, in: db) != nil else { throw SpaceError.notFound(try Self.allSpaces(in: db).map(\.name)) }
            for table in links { try db.execute(sql: "DELETE FROM \(table) WHERE spaceID = ?", arguments: key) }
            try db.execute(sql: "DELETE FROM spaces WHERE id = ?", arguments: key)
        }
    }

    /// Undo of Move to space and Keep in Inbox: the card's row and the agent's proposal
    /// exactly as they were (nil: none), source and dates included.
    public func restoreCardSpace(_ cardID: UUID, row: CardSpace?, proposal: SpaceProposal?) throws {
        try writer.write { db in
            let key = cardID.uuidString
            try db.execute(sql: "DELETE FROM cardSpaces WHERE cardID = ?", arguments: [key])
            try db.execute(sql: "DELETE FROM cardSpaceProposals WHERE cardID = ?", arguments: [key])
            if let row {
                try Self.requireSpace(row.spaceID, in: db)
                try db.execute(sql: "INSERT INTO cardSpaces(cardID, spaceID, source, updatedAt) VALUES (?, ?, ?, ?)",
                               arguments: [key, row.spaceID.uuidString, row.source.rawValue, row.updatedAt])
            }
            if let proposal, try Self.space(proposal.spaceID, in: db) != nil {
                try db.execute(sql: "INSERT INTO cardSpaceProposals(cardID, spaceID, reason, agent, createdAt) VALUES (?, ?, ?, ?, ?)",
                               arguments: [key, proposal.spaceID.uuidString, proposal.reason, proposal.agent, proposal.createdAt])
            }
        }
    }

    /// Deletes a promise comment with its replies (`deletePromiseComment`) and returns what restores them.
    public func deletePromiseCommentRestorably(_ id: UUID) throws -> MeetRestore {
        let key: StatementArguments = [id.uuidString]
        return try deleteRestorably([DeletedRowsSelection(table: "promiseComments", filter: "id = ?", arguments: key),
                                     DeletedRowsSelection(table: "promiseComments", filter: "parentID = ?", arguments: key)]) { db in
            _ = try Self.requireComment(id, in: db)
            try db.execute(sql: "DELETE FROM promiseComments WHERE id = ?", arguments: key)
        }
    }

    /// Deletes a meeting link (`deleteLink`) and returns what restores the same row,
    /// following the meeting to its first linked recording when its own page is gone.
    public func deleteLinkRestorably(_ id: UUID) throws -> MeetRestore {
        let link = try writer.write { db -> NoteLink in
            let link = try Self.link(id, in: db)
            try db.execute(sql: "DELETE FROM noteLinks WHERE id = ? AND cardID = ?", arguments: [link.id.uuidString, link.cardID.uuidString])
            return link
        }
        return { [writer] in
            try writer.write { db in
                let target: UUID
                if try MeetingCardResolver.card(link.cardID, in: db) == nil,
                   let raw = try String.fetchOne(db, sql: """
                       SELECT l.noteID FROM noteMeetings l JOIN notes n ON n.id = l.noteID
                       WHERE l.meetingID = ? AND n.plaudID <> '' AND n.plaudID NOT IN (SELECT plaudID FROM deletedPlaudIDs)
                       ORDER BY l.rowid LIMIT 1
                       """, arguments: [link.cardID.uuidString]),
                   let noteID = UUID(uuidString: raw) {
                    target = noteID
                } else { target = link.cardID }
                try db.execute(sql: "INSERT INTO noteLinks(id, cardID, url, urlKey, title, createdAt) VALUES (?, ?, ?, ?, ?, ?)",
                               arguments: [link.id.uuidString, target.uuidString, link.url, link.urlKey, link.title, link.createdAt])
            }
        }
    }
}
