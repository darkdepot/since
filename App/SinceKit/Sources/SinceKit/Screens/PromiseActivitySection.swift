import SwiftUI

/// Activity of the promise page and window: history lines and comment cards mixed
/// by time, replies inside their card (one level, Linear), «Leave a comment…» at the bottom.
struct PromiseActivitySection: View {
    @Bindable var promises: PromisesModel
    let promise: Promise
    @State private var composerFocused = false
    @State private var replyFocus: UUID?
    /// Threads without replies whose reply field was opened with Reply.
    @State private var replyOpen: Set<UUID> = []
    @State private var editingID: UUID?
    @State private var editDraft = ""

    var body: some View {
        let timeline = promises.timeline(promise)
        VStack(alignment: .leading, spacing: DSSpace.s050) {
            Text("Activity").dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).padding(.bottom, DSSpace.s100)
            ForEach(Array(timeline.enumerated()), id: \.element.id) { index, item in
                switch item {
                case .event(let activity):
                    DSPromiseActivityRow(activity: activity, ownerInitials: promises.ownerInitials, ownerName: promises.ownerName,
                                           onRestore: activity.quote.flatMap { promises.restoreAction($0.state) })
                        .padding(.top, Self.followsThread(timeline, index) ? DSSpace.s100 : .zero)
                case .thread(let thread):
                    card(thread).padding(.top, DSPromiseCommentMetrics.threadTop - DSSpace.s050)
                        .dsShellMeasurement("promise-comment")
                }
            }
            composer.padding(.top, DSPromiseCommentMetrics.composerTop - DSSpace.s050)
            DSInlineError(message: promises.commentError, style: .caption).padding(.top, DSSpace.s050)
        }
        .padding(.top, DSSpace.s300)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { DSColor.borderSubtle.color.frame(height: DSBorder.hairline) }
        .dsShellMeasurement("promise-activity")
        .onAppear {
            promises.watchComments(promise.id)
            replyOpen.formUnion(promises.replyDraftThreadIDs(for: promise.id))
        }
        .onDisappear {
            promises.unwatchComments(promise.id)
        }
        .onChange(of: promise.id) { old, new in
            promises.unwatchComments(old); promises.watchComments(new)
            replyOpen = promises.replyDraftThreadIDs(for: new)
            editingID = nil; promises.clearCommentError()
        }
    }

    /// A history line right under a comment card gets the card's breathing room.
    private static func followsThread(_ timeline: [PromiseTimelineItem], _ index: Int) -> Bool {
        guard index > timeline.startIndex, case .thread = timeline[timeline.index(before: index)] else { return false }
        return true
    }

    // MARK: Card

    private func card(_ thread: PromiseCommentThread) -> some View {
        VStack(alignment: .leading, spacing: .zero) {
            item(thread.comment)
            if !thread.replies.isEmpty || replyOpen.contains(thread.id) || !promises.replyDraft(for: promise.id, parent: thread.id).isEmpty {
                VStack(alignment: .leading, spacing: DSSpace.s150) {
                    ForEach(thread.replies) { reply in item(reply) }
                    replyField(thread)
                }
                .padding(.top, DSSpace.s150)
                .overlay(alignment: .top) { DSColor.borderSubtle.color.frame(height: DSBorder.hairline) }
                .padding(.top, DSSpace.s150)
            }
        }
        .padding(.top, DSPromiseCommentMetrics.cardTop).padding(.bottom, DSPromiseCommentMetrics.cardBottom)
        .padding(.horizontal, DSPromiseCommentMetrics.cardSide)
        .modifier(DSPromiseCommentSurface())
    }

    private func item(_ comment: PromiseComment) -> some View {
        let header = DSPromiseCommentHeader(author: promises.commentAuthor(comment), isAgent: comment.isAgent, ownerInitials: promises.ownerInitials,
                                              time: promises.commentTime(comment), exactTime: promises.commentExactTime(comment),
                                              edited: comment.isEdited, menu: menu(comment),
                                              reply: comment.parentID == nil ? { openReply(comment.id) } : nil)
        return DSPromiseCommentItem(comment: comment, header: header, editing: editingID == comment.id ? $editDraft : nil,
                                      commitEdit: { commitEdit(comment) }, cancelEdit: { if editingID == comment.id { editingID = nil } })
    }

    /// Reply sits in the header; it opens the thread's field, or focuses the one already there.
    private func openReply(_ id: UUID) { replyOpen.insert(id); replyFocus = id }
    /// Own comments: Edit and Delete; the agent's: Delete only.
    private func menu(_ comment: PromiseComment) -> [DSGlassMenuItem] {
        var items: [DSGlassMenuItem] = []
        if promises.canEdit(comment) {
            items.append(DSGlassMenuItem(id: "comment-edit", title: "Edit", icon: .pencil) {
                editDraft = comment.body; editingID = comment.id
            })
        }
        items.append(DSGlassMenuItem(id: "comment-delete", title: "Delete", icon: .trash2) { promises.deleteComment(comment) })
        return items
    }

    private func commitEdit(_ comment: PromiseComment) {
        guard editingID == comment.id else { return }
        editingID = nil
        // An emptied comment keeps its text, as an emptied title does.
        let text = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, text != comment.body { promises.editComment(comment, body: text) }
    }

    // MARK: Fields

    private func replyField(_ thread: PromiseCommentThread) -> some View {
        let text = Binding(get: { promises.replyDraft(for: promise.id, parent: thread.id) },
                           set: { promises.setReplyDraft($0, for: promise.id, parent: thread.id) })
        let focused = Binding(get: { replyFocus == thread.id }, set: { if $0 { replyOpen.insert(thread.id); replyFocus = thread.id } else if replyFocus == thread.id { replyFocus = nil } })
        let canSend = PromisesStoreError.commentBody(text.wrappedValue) != nil
        return HStack(alignment: .bottom, spacing: DSSpace.s100) {
            DSCommentField(text: text, placeholder: "Leave a reply…", accessibilityName: "Reply", focused: focused) { sendReply(thread) }
            if canSend { DSPromiseCommentSendButton(enabled: true, label: "Send reply") { sendReply(thread) } }
        }.padding(.leading, DSPromiseCommentMetrics.bodyIndent)
            .dsShellMeasurement("promise-comment-reply")
    }
    private func sendReply(_ thread: PromiseCommentThread) {
        let text = promises.replyDraft(for: promise.id, parent: thread.id)
        guard PromisesStoreError.commentBody(text) != nil else { return }
        promises.addComment(text, to: promise.id, replyTo: thread.id)
    }

    private var composer: some View {
        let text = Binding(get: { promises.commentDraft(for: promise.id) },
                           set: { promises.setCommentDraft($0, for: promise.id) })
        let canSend = PromisesStoreError.commentBody(text.wrappedValue) != nil
        return VStack(alignment: .leading, spacing: DSSpace.s150) {
            DSCommentField(text: text, placeholder: "Leave a comment…", accessibilityName: "Comment", focused: $composerFocused, submit: send)
            HStack(spacing: DSSpace.s100) {
                Spacer(minLength: 0)
                DSPromiseCommentSendButton(enabled: canSend, action: send)
            }
        }
        .padding(.top, DSSpace.s150).padding(.bottom, DSSpace.s125).padding(.horizontal, DSPromiseCommentMetrics.cardSide)
        .modifier(DSPromiseCommentSurface())
        .contentShape(Rectangle())
        .onTapGesture { composerFocused = true }
        .dsShellMeasurement("promise-comment-composer")
    }
    private func send() {
        let text = promises.commentDraft(for: promise.id)
        guard PromisesStoreError.commentBody(text) != nil else { return }
        promises.addComment(text, to: promise.id)
    }
}
