import Foundation

/// One Activity entry: a history line or a comment card with its replies,
/// mixed by time like Linear's issue activity.
public enum PromiseTimelineItem: Identifiable, Equatable {
    case event(PromiseActivity)
    case thread(PromiseCommentThread)
    public var id: String {
        switch self {
        case .event(let event): "event-\(event.id)"
        case .thread(let thread): "comment-" + thread.id.uuidString
        }
    }
}

extension PromisesModel {
    // MARK: Comments

    /// Comment threads of a promise, oldest first. Reads register `commentsToken` only.
    public func threads(_ promise: Promise) -> [PromiseCommentThread] {
        _ = commentsToken
        return PromiseCommentThread.threads(storage.comments(promiseID: promise.id))
    }
    /// Activity: history lines and comment threads by time; a line wins a tie.
    public func timeline(_ promise: Promise) -> [PromiseTimelineItem] {
        let events = activity(promise), threads = threads(promise)
        var result: [PromiseTimelineItem] = []
        result.reserveCapacity(events.count + threads.count)
        var e = 0, t = 0
        while e < events.count || t < threads.count {
            if t >= threads.count || (e < events.count && events[e].at <= threads[t].comment.created) {
                result.append(.event(events[e])); e += 1
            } else {
                result.append(.thread(threads[t])); t += 1
            }
        }
        return result
    }
    /// The page and the window start and stop observing one promise's comments.
    public func watchComments(_ promiseID: UUID) { storage.watchComments(promiseID: promiseID) }
    public func unwatchComments(_ promiseID: UUID) { storage.unwatchComments(promiseID: promiseID) }

    /// Unsent comment text for a promise; empty when none.
    public func commentDraft(for promiseID: UUID) -> String {
        commentDrafts[promiseID]?.text ?? ""
    }
    public func setCommentDraft(_ text: String, for promiseID: UUID) {
        guard commentDraft(for: promiseID) != text else { return }
        var draft = commentDrafts[promiseID] ?? CommentDraft()
        draft.text = text
        if draft.isEmpty { commentDrafts.removeValue(forKey: promiseID) }
        else { commentDrafts[promiseID] = draft }
    }
    /// Unsent reply text for a top-level comment thread; empty when none.
    public func replyDraft(for promiseID: UUID, parent parentID: UUID) -> String {
        commentDrafts[promiseID]?.replies[parentID] ?? ""
    }
    public func setReplyDraft(_ text: String, for promiseID: UUID, parent parentID: UUID) {
        guard replyDraft(for: promiseID, parent: parentID) != text else { return }
        var draft = commentDrafts[promiseID] ?? CommentDraft()
        if text.isEmpty { draft.replies.removeValue(forKey: parentID) }
        else { draft.replies[parentID] = text }
        if draft.isEmpty { commentDrafts.removeValue(forKey: promiseID) }
        else { commentDrafts[promiseID] = draft }
    }
    func replyDraftThreadIDs(for promiseID: UUID) -> Set<UUID> {
        Set(commentDrafts[promiseID]?.replies.keys ?? [:].keys)
    }

    /// Sends a comment or a reply; false (with `commentError`) when it was not saved.
    @discardableResult public func addComment(_ body: String, to promiseID: UUID, replyTo: UUID? = nil) -> Bool {
        guard PromisesStoreError.commentBody(body) != nil else { return false }
        guard commentWrite({ _ = try storage.addComment(body, to: promiseID, replyTo: replyTo) }) else { return false }
        if let replyTo { setReplyDraft("", for: promiseID, parent: replyTo) }
        else { setCommentDraft("", for: promiseID) }
        return true
    }
    @discardableResult public func editComment(_ comment: PromiseComment, body: String) -> Bool {
        commentWrite { try storage.editComment(id: comment.id, body: body) }
    }
    /// «…» › Delete: at once, with Undo in the toast and ⌘Z; a top-level
    /// comment takes its replies and Undo brings them back with the same ids.
    public func deleteComment(_ comment: PromiseComment) {
        var restore: UndoRestore?
        guard commentWrite({ restore = try storage.deleteCommentRestorably(id: comment.id) }), let restore else { return }
        undo?.record("Comment deleted", name: "Delete Comment") { [weak self] in
            guard let self, self.commentWrite({ try restore() }) else { return }
            self.undo?.record("Comment deleted", name: "Delete Comment") { [weak self] in self?.deleteComment(comment) }
        }
    }
    /// The owner edits only the owner's own comments; agent comments can only be deleted.
    public func canEdit(_ comment: PromiseComment) -> Bool { comment.author == .owner }
    public func clearCommentError() { commentError = nil }
    @discardableResult private func commentWrite(_ work: () throws -> Void) -> Bool {
        do { try work(); commentError = nil; commentsToken &+= 1; return true }
        catch { commentError = error.localizedDescription; return false }
    }

    /// The owner (profile name, else «You») or the agent's name.
    public func commentAuthor(_ comment: PromiseComment) -> String {
        comment.isAgent ? (comment.agentName.isEmpty ? "Agent" : comment.agentName) : ownerAuthor
    }
    /// Linear-style relative time: «just now», «5m ago», «3h ago», «2d ago», then «Nov 20».
    public func commentTime(_ comment: PromiseComment) -> String { relativeTime(comment.created) }
    /// The shared relative time of the promise Activity: comments and history lines alike.
    public func relativeTime(_ date: Date) -> String {
        let seconds = now().timeIntervalSince(date)
        switch seconds {
        // A clock ahead of this Mac (another device, a preview) reads as a date, never «in 5m».
        case ..<(-60): return short(date)
        case ..<60: return "just now"
        case ..<3600: return "\(Int(seconds / 60))m ago"
        case ..<86_400: return "\(Int(seconds / 3600))h ago"
        case ..<(7 * 86_400): return "\(Int(seconds / 86_400))d ago"
        default: return short(date)
        }
    }
    /// The tooltip under every Activity time: «Nov 20, 2025 at 14:32» or «Nov 20, 2025 at 2:32 PM».
    public func exactTime(_ date: Date) -> String { format(date, timeFormat.pattern("MMM d, yyyy 'at' HH:mm")) }
    /// The tooltip: «Nov 20, 2025 at 14:32» (or 12-hour); an edited comment adds when.
    public func commentExactTime(_ comment: PromiseComment) -> String {
        let created = exactTime(comment.created)
        return comment.isEdited ? created + " · edited " + exactTime(comment.updated) : created
    }
}
