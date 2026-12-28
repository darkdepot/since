import Foundation
import GRDB

extension CardTextTable {
    static let bodies = CardTextTable(name: "noteBodies", move: { db, from, to in
        guard let source = try Row.fetchOne(db, sql: "SELECT body, updatedAt FROM noteBodies WHERE id = ?", arguments: [from.uuidString]) else { return }
        let target = try Row.fetchOne(db, sql: "SELECT body, updatedAt FROM noteBodies WHERE id = ?", arguments: [to.uuidString])
        let sourceBody: String = source["body"], targetBody: String = target?["body"] ?? ""
        let body = targetBody.isEmpty ? sourceBody : sourceBody.isEmpty ? targetBody : targetBody + "\n\n" + sourceBody
        let timestamp = max(source["updatedAt"] as String, target?["updatedAt"] as String? ?? "")
        try db.execute(sql: """
            INSERT INTO noteBodies(id, body, updatedAt) VALUES (?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET body = excluded.body, updatedAt = excluded.updatedAt
            """, arguments: [to.uuidString, body, timestamp])
        try db.execute(sql: "DELETE FROM noteBodies WHERE id = ?", arguments: [from.uuidString])
    }, erase: { db, id in
        try db.execute(sql: "DELETE FROM noteBodies WHERE id = ?", arguments: [id.uuidString])
    }, hasText: { db, id in
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM noteBodies WHERE id = ? AND body <> '')", arguments: [id.uuidString]) ?? false
    })
}
