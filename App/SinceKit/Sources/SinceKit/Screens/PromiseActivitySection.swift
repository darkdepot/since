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
        VStack(alignment: .leading, spacing: MeetSpace.s050) {
            Text("Activity").meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).padding(.bottom, MeetSpace.s100)
            ForEach(Array(timeline.enumerated()), id: \.element.id) { index, item in
                switch item {
                case .event(let activity):
                    MeetPromiseActivityRow(activity: activity, ownerInitials: promises.ownerInitials, ownerName: promises.ownerName,
                                           onRestore: activity.quote.flatMap { promises.restoreAction($0.state) })
                        .padding(.top, Self.followsThread(timeline, index) ? MeetSpace.s100 : .zero)
                case .thread(let thread):
                    card(thread).padding(.top, MeetPromiseCommentMetrics.threadTop - MeetSpace.s050)
                        .meetShellMeasurement("promise-comment")
                }
            }
            composer.padding(.top, MeetPromiseCommentMetrics.composerTop - MeetSpace.s050)
            MeetInlineError(message: promises.commentError, style: .caption).padding(.top, MeetSpace.s050)
        }
        .padding(.top, MeetSpace.s300)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { MeetColor.borderSubtle.color.frame(height: MeetBorder.hairline) }
        .meetShellMeasurement("promise-activity")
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
                VStack(alignment: .leading, spacing: MeetSpace.s150) {
                    ForEach(thread.replies) { reply in item(reply) }
                    replyField(thread)
                }
                .padding(.top, MeetSpace.s150)
                .overlay(alignment: .top) { MeetColor.borderSubtle.color.frame(height: MeetBorder.hairline) }
                .padding(.top, MeetSpace.s150)
            }
        }
        .padding(.top, MeetPromiseCommentMetrics.cardTop).padding(.bottom, MeetPromiseCommentMetrics.cardBottom)
        .padding(.horizontal, MeetPromiseCommentMetrics.cardSide)
        .modifier(MeetPromiseCommentSurface())
    }

    private func item(_ comment: PromiseComment) -> some View {
        let header = MeetPromiseCommentHeader(author: promises.commentAuthor(comment), isAgent: comment.isAgent, ownerInitials: promises.ownerInitials,
                                              time: promises.commentTime(comment), exactTime: promises.commentExactTime(comment),
                                              edited: comment.isEdited, menu: menu(comment),
                                              reply: comment.parentID == nil ? { openReply(comment.id) } : nil)
        return MeetPromiseCommentItem(comment: comment, header: header, editing: editingID == comment.id ? $editDraft : nil,
                                      commitEdit: { commitEdit(comment) }, cancelEdit: { if editingID == comment.id { editingID = nil } })
    }

    /// Reply sits in the header; it opens the thread's field, or focuses the one already there.
    private func openReply(_ id: UUID) { replyOpen.insert(id); replyFocus = id }
    /// Own comments: Edit and Delete; the agent's: Delete only.
    private func menu(_ comment: PromiseComment) -> [MeetGlassMenuItem] {
        var items: [MeetGlassMenuItem] = []
        if promises.canEdit(comment) {
            items.append(MeetGlassMenuItem(id: "comment-edit", title: "Edit", icon: .pencil) {
                editDraft = comment.body; editingID = comment.id
            })
        }
        items.append(MeetGlassMenuItem(id: "comment-delete", title: "Delete", icon: .trash2) { promises.deleteComment(comment) })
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
        return HStack(alignment: .bottom, spacing: MeetSpace.s100) {
            MeetCommentField(text: text, placeholder: "Leave a reply…", accessibilityName: "Reply", focused: focused) { sendReply(thread) }
            if canSend { MeetPromiseCommentSendButton(enabled: true, label: "Send reply") { sendReply(thread) } }
        }.padding(.leading, MeetPromiseCommentMetrics.bodyIndent)
            .meetShellMeasurement("promise-comment-reply")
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
        return VStack(alignment: .leading, spacing: MeetSpace.s150) {
            MeetCommentField(text: text, placeholder: "Leave a comment…", accessibilityName: "Comment", focused: $composerFocused, submit: send)
            HStack(spacing: MeetSpace.s100) {
                Spacer(minLength: 0)
                MeetPromiseCommentSendButton(enabled: canSend, action: send)
            }
        }
        .padding(.top, MeetSpace.s150).padding(.bottom, MeetSpace.s125).padding(.horizontal, MeetPromiseCommentMetrics.cardSide)
        .modifier(MeetPromiseCommentSurface())
        .contentShape(Rectangle())
        .onTapGesture { composerFocused = true }
        .meetShellMeasurement("promise-comment-composer")
    }
    private func send() {
        let text = promises.commentDraft(for: promise.id)
        guard PromisesStoreError.commentBody(text) != nil else { return }
        promises.addComment(text, to: promise.id)
    }
}
