//
//  NativeTextView+ProgressiveLayout.swift
//  MarkdownEngine
//
//  A large document is laid out in order from the top — the visible
//  part synchronously, the rest in time-boxed slices on later run-loop turns —
//  instead of one full-document `ensureLayout` that blocked the main thread for
//  seconds on a 1 MB note.
//
//  Upstream forced the full layout so paragraph heights are known up front: with
//  TextKit 2 viewport layout the fragments above the viewport keep estimated
//  heights, and replacing those later moves the text under the reader (scroll
//  drift). Laying out strictly from the document start keeps that guarantee for
//  everything above the frontier: the viewport opens at the top, and the frontier
//  runs ahead of it. Only the not-yet-laid-out tail is estimated, so a correction
//  there changes the height below the reader, not the text they look at. Once the
//  frontier reaches the end the exact measurement runs as before.
//

import AppKit

extension NativeTextView {
    /// Documents up to this many UTF-16 units keep the single full layout.
    static let progressiveLayoutThreshold = 50_000
    /// Main-thread budget for one background slice.
    static let progressiveLayoutSliceSeconds: CFAbsoluteTime = 0.008

    /// True while part of the document has not been laid out yet.
    var isProgressiveLayoutActive: Bool { progressiveLayoutOffset != nil }

    /// Lays out the document: fully when small, otherwise the visible part now and
    /// the remainder progressively. Replaces `ensureLayout(for: documentRange)` on
    /// document load.
    func layoutDocumentForDisplay() {
        guard let textLayoutManager else { return }
        let length = (textStorage?.length ?? 0)
        guard length > Self.progressiveLayoutThreshold else {
            cancelProgressiveLayout()
            textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
            return
        }
        progressiveLayoutGeneration &+= 1
        progressiveLayoutOffset = 0
        progressiveLayoutMaxY = 0
        progressiveLayoutSlice(minimumMaxY: progressiveViewportTarget, deadline: 0)
        scheduleProgressiveLayoutSlice()
    }

    /// Restarts from the top after a re-wrap (width change) while still progressive.
    func restartProgressiveLayoutIfActive() {
        guard isProgressiveLayoutActive else { return }
        progressiveLayoutGeneration &+= 1
        progressiveLayoutOffset = 0
        progressiveLayoutMaxY = 0
        progressiveLayoutSlice(minimumMaxY: progressiveViewportTarget, deadline: 0)
        scheduleProgressiveLayoutSlice()
    }

    func cancelProgressiveLayout() {
        progressiveLayoutGeneration &+= 1
        progressiveLayoutOffset = nil
        progressiveLayoutMaxY = 0
    }

    /// Text-container Y the first slice must reach: the visible rect plus one more
    /// screen, so the first scroll finds laid-out text. Before the view has a
    /// window the visible rect is empty; one tall screen is assumed.
    private var progressiveViewportTarget: CGFloat {
        let visible = visibleRect
        let screen = max(visible.height, 1200)
        return max(visible.maxY - textContainerOrigin.y, 0) + screen
    }

    /// Height of the whole text while progressive: the laid-out prefix plus the rest
    /// extrapolated by characters. Nil once the layout is complete.
    var progressiveEstimatedTextHeight: CGFloat? {
        guard let offset = progressiveLayoutOffset else { return nil }
        let length = max(textStorage?.length ?? 0, 1)
        guard offset > 0, progressiveLayoutMaxY > 0 else { return progressiveLayoutMaxY }
        let perCharacter = progressiveLayoutMaxY / CGFloat(offset)
        return progressiveLayoutMaxY + perCharacter * CGFloat(max(length - offset, 0))
    }

    /// Lays out fragments from the frontier until both `minimumMaxY` is reached and
    /// `deadline` has passed. Returns true when the document end was reached.
    @discardableResult
    private func progressiveLayoutSlice(minimumMaxY: CGFloat, deadline: CFAbsoluteTime) -> Bool {
        guard let textLayoutManager, let start = progressiveLayoutOffset else { return true }
        let documentStart = textLayoutManager.documentRange.location
        let length = textStorage?.length ?? 0
        guard start < length, let from = textLayoutManager.location(documentStart, offsetBy: start) else {
            completeProgressiveLayout()
            return true
        }
        var end = start
        var maxY = progressiveLayoutMaxY
        textLayoutManager.enumerateTextLayoutFragments(from: from, options: [.ensuresLayout]) { fragment in
            maxY = max(maxY, fragment.layoutFragmentFrame.maxY)
            end = max(end, textLayoutManager.offset(from: documentStart, to: fragment.rangeInElement.endLocation))
            return maxY < minimumMaxY || CFAbsoluteTimeGetCurrent() < deadline
        }
        progressiveLayoutMaxY = maxY
        // A fragment that ends where it started (an empty trailing line) still
        // advances the frontier, so a slice can never loop on the same location.
        progressiveLayoutOffset = max(end, start + 1)
        if end >= length {
            completeProgressiveLayout()
            return true
        }
        return false
    }

    private func scheduleProgressiveLayoutSlice() {
        let generation = progressiveLayoutGeneration
        RunLoop.main.perform(inModes: [.default, .eventTracking]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.progressiveLayoutGeneration == generation, self.isProgressiveLayoutActive else { return }
                // The tail is still being styled (deferred styling): lay it out once,
                // styled, instead of now and again after its fonts change.
                if (self.delegate as? NativeTextViewCoordinator)?.isDeferredStylingActive == true {
                    self.scheduleProgressiveLayoutSlice()
                    return
                }
                let done = self.progressiveLayoutSlice(
                    minimumMaxY: 0,
                    deadline: CFAbsoluteTimeGetCurrent() + Self.progressiveLayoutSliceSeconds
                )
                guard !done else { return }
                // The estimate tightens with every slice; report it so the page's
                // scroll extent follows. Changes land below the frontier only.
                if let scrollView = self.enclosingScrollView {
                    self.recalcOverscroll(for: scrollView, debugTag: "progressive")
                }
                self.scheduleProgressiveLayoutSlice()
            }
        }
    }

    /// The whole document is laid out: hand over to the exact measurement.
    private func completeProgressiveLayout() {
        progressiveLayoutOffset = nil
        progressiveLayoutMaxY = 0
        guard let scrollView = enclosingScrollView else { return }
        recalcOverscroll(for: scrollView)
        (scrollView as? ClampedScrollView)?.clampToInsets()
        updateWideTableOverlays()
    }
}
