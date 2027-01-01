//
//  NativeTextView.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//
//  AppKit `NSTextView` subclass used by the markdown editor. Stored state
//  lives here; behavior is split across `NativeTextView+<Feature>.swift`
//  files in this folder (frame & overscroll, caret workarounds, click remap,
//  paste handling, drag-select boost, task checkbox, spelling policy, Writing
//  Tools).
//
//  Bottom-overscroll math lives in `BottomOverscrollPolicy.swift`.
//  Pasteboard image inspection lives in `PasteboardImageReader.swift`.
//

import AppKit
import UniformTypeIdentifiers

final class NativeTextView: NSTextView {
    var accessibilityLabelOverride: String?
    var accessibilityValueOverride: String?
    private var cachedAccessibilityProjection: AccessibilityTextProjection?
    private var accessibilityProjection: AccessibilityTextProjection? {
        guard let value = accessibilityValueOverride else { cachedAccessibilityProjection = nil; return nil }
        let source = string
        if let cachedAccessibilityProjection, cachedAccessibilityProjection.source.utf16.elementsEqual(source.utf16),
           cachedAccessibilityProjection.value.utf16.elementsEqual(value.utf16) { return cachedAccessibilityProjection }
        let projection = AccessibilityTextProjection(source: source, value: value)
        cachedAccessibilityProjection = projection
        return projection
    }
    override func accessibilityLabel() -> String? {
        accessibilityLabelOverride ?? super.accessibilityLabel()
    }
    override func accessibilityValue() -> String? {
        if let accessibilityValueOverride { return accessibilityValueOverride }
        return super.accessibilityValue()
    }
    override func accessibilityNumberOfCharacters() -> Int {
        accessibilityValueOverride?.utf16.count ?? super.accessibilityNumberOfCharacters()
    }
    override func accessibilityString(for range: NSRange) -> String? {
        if let projection = accessibilityProjection { return projection.string(in: range) }
        return super.accessibilityString(for: range)
    }
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        if let projection = accessibilityProjection { return projection.string(in: range).map { NSAttributedString(string: $0) } }
        return super.accessibilityAttributedString(for: range)
    }
    override func accessibilityRTF(for range: NSRange) -> Data? {
        if let projection = accessibilityProjection {
            guard let text = projection.string(in: range) else { return nil }
            return NSAttributedString(string: text).rtf(from: NSRange(location: 0, length: text.utf16.count), documentAttributes: [:])
        }
        return super.accessibilityRTF(for: range)
    }
    override func accessibilitySelectedTextRange() -> NSRange {
        accessibilityProjection?.valueRange(selectedRange()) ?? super.accessibilitySelectedTextRange()
    }
    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        if let projection = accessibilityProjection {
            let storage = projection.storageRange(range)
            if storage.location != NSNotFound { setSelectedRange(storage) }
        } else { super.setAccessibilitySelectedTextRange(range) }
    }
    override func accessibilitySelectedTextRanges() -> [NSValue]? {
        if let projection = accessibilityProjection { return selectedRanges.map { NSValue(range: projection.valueRange($0.rangeValue)) } }
        return super.accessibilitySelectedTextRanges()
    }
    override func setAccessibilitySelectedTextRanges(_ ranges: [NSValue]?) {
        if let projection = accessibilityProjection {
            let storage = (ranges ?? []).map { projection.storageRange($0.rangeValue) }.filter { $0.location != NSNotFound }
            if !storage.isEmpty { selectedRanges = storage.map { NSValue(range: $0) } }
        } else { super.setAccessibilitySelectedTextRanges(ranges) }
    }
    override func accessibilitySelectedText() -> String? {
        if let projection = accessibilityProjection { return projection.string(in: projection.valueRange(selectedRange())) }
        return super.accessibilitySelectedText()
    }
    override func accessibilityVisibleCharacterRange() -> NSRange {
        if let projection = accessibilityProjection { return projection.valueRange(super.accessibilityVisibleCharacterRange()) }
        return super.accessibilityVisibleCharacterRange()
    }
    override func accessibilityLine(for index: Int) -> Int {
        if let projection = accessibilityProjection {
            guard let storage = projection.storageIndex(index) else { return NSNotFound }
            return super.accessibilityLine(for: storage)
        }
        return super.accessibilityLine(for: index)
    }
    override func accessibilityRange(forLine line: Int) -> NSRange {
        if let projection = accessibilityProjection { return projection.valueRange(super.accessibilityRange(forLine: line)) }
        return super.accessibilityRange(forLine: line)
    }
    override func accessibilityInsertionPointLineNumber() -> Int {
        if accessibilityProjection != nil { return accessibilityLine(for: accessibilitySelectedTextRange().location) }
        return super.accessibilityInsertionPointLineNumber()
    }
    override func accessibilityRange(for index: Int) -> NSRange {
        if let value = accessibilityValueOverride {
            guard index >= 0, index <= value.utf16.count else { return NSRange(location: NSNotFound, length: 0) }
            return index == value.utf16.count ? NSRange(location: index, length: 0) : (value as NSString).rangeOfComposedCharacterSequence(at: index)
        }
        return super.accessibilityRange(for: index)
    }
    override func accessibilityRange(for point: NSPoint) -> NSRange {
        if let projection = accessibilityProjection { return projection.valueRange(super.accessibilityRange(for: point)) }
        return super.accessibilityRange(for: point)
    }
    override func accessibilityStyleRange(for index: Int) -> NSRange {
        if let projection = accessibilityProjection {
            guard let storage = projection.storageIndex(index) else { return NSRange(location: NSNotFound, length: 0) }
            return projection.valueRange(super.accessibilityStyleRange(for: storage))
        }
        return super.accessibilityStyleRange(for: index)
    }
    override func accessibilityFrame(for range: NSRange) -> NSRect {
        if let projection = accessibilityProjection {
            let storage = projection.storageRange(range)
            return storage.location == NSNotFound ? .zero : super.accessibilityFrame(for: storage)
        }
        return super.accessibilityFrame(for: range)
    }

    // AppKit coalesces successive insertions even across spaces and pauses.
    // Keep native undo registration, but end typing runs at editing boundaries.
    private var lastTypingTime: TimeInterval?
    private var lastTypingWasWhitespace = false
    /// Monotonic in production; tests advance input time independently of the run loop.
    var typingUndoTime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string ?? ""
        let now = typingUndoTime()
        let separate = text.count != 1 || replacementRange.length > 0 || text.contains(where: \.isNewline)
        if separate || lastTypingTime.map({ now - $0 >= 0.75 }) == true
            || (lastTypingWasWhitespace && text.first?.isWhitespace == false) {
            breakUndoCoalescing()
        }
        super.insertText(insertString, replacementRange: replacementRange)
        if separate { breakUndoCoalescing() }
        lastTypingTime = now
        lastTypingWasWhitespace = text.last?.isWhitespace == true
    }

    override func insertNewline(_ sender: Any?) {
        breakUndoCoalescing()
        super.insertNewline(sender)
        breakUndoCoalescing()
        lastTypingTime = nil
        lastTypingWasWhitespace = false
    }

    // MARK: Frame & overscroll state
    var baseContentHeight: CGFloat = 0
    var activeBottomOverscroll: CGFloat = 0
    var isApplyingManagedFrameSize = false
    /// Set on switch/resize to force full-layout height measurement until the cascade settles.
    var pendingFullLayoutMeasure = false
    /// Since: the latest reading-width change; an older deferred full measure is skipped.
    var readingWidthMeasureGeneration = 0
    /// UTF-16 offset up to which a large document is laid out; nil when
    /// the whole document is laid out. See `NativeTextView+ProgressiveLayout.swift`.
    var progressiveLayoutOffset: Int?
    /// Bottom of the laid-out prefix in text-container coordinates.
    var progressiveLayoutMaxY: CGFloat = 0
    /// A new document or re-wrap invalidates scheduled slices of the previous one.
    var progressiveLayoutGeneration = 0
    /// Coalesces wide-table overlay updates to once per runloop (resize fires many per frame).
    var pendingWideTableOverlayUpdate = false
    /// Coalesces table restyles to the latest width once per run-loop turn.
    var pendingTableWidthChangeUpdate = false
    var suppressAutoRevealOnce: Bool = false
    // Set by clickedOnLink during a mouseDown: did the delegate fire (so
    // mouseDown can re-dispatch a click AppKit dropped), and did it navigate
    // (so the pre-click caret is restored — a link click isn't caret placement).
    var linkClickDidFire = false
    var linkClickDidNavigate = false

    struct ExtensionLinkPress {
        let characterIndex: Int
        let destination: String
        let source: String
        let point: CGPoint
        let selection: NSRange
        var dragged = false
    }
    var extensionLinkPress: ExtensionLinkPress?
    /// Window coordinates from an actual pointer event. Cleared on exit,
    /// occlusion/exclusion and key loss; never inferred from the global cursor.
    var inlineLinkHoverLocation: NSPoint?
    weak var hoveredInlineLink: InlineLinkContent?
    var inlineLinkHoverRects: [NSRect] = []

    // MARK: Configuration
    var configuration: MarkdownEditorConfiguration = .default {
        didSet {
            overscrollPercent = configuration.overscroll.percent
            maxOverscrollPoints = configuration.overscroll.maxPoints
            minOverscrollPoints = configuration.overscroll.minPoints
        }
    }
    var overscrollPercent: CGFloat = MarkdownEditorConfiguration.default.overscroll.percent
    var maxOverscrollPoints: CGFloat = MarkdownEditorConfiguration.default.overscroll.maxPoints
    var minOverscrollPoints: CGFloat = MarkdownEditorConfiguration.default.overscroll.minPoints

    // MARK: Editor wiring
    var onPasteImage: ((NSPasteboard) -> String?)?
    var onFocusChange: ((Bool) -> Void)?
    private var reportedFocus = false
    /// `nil` preserves AppKit-owned focus. A value represents the latest
    /// explicit host request and stays pending until the view has a window.
    var requestedFocus: Bool? {
        didSet {
            guard requestedFocus != oldValue else { return }
            hasPendingFocusRequest = requestedFocus != nil
        }
    }
    private var hasPendingFocusRequest = false
    weak var layoutBridge: LayoutBridge?
    var baseFont: NSFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)

    // MARK: Caret-workaround state
    var caretIndicatorObservation: NSKeyValueObservation?
    weak var observedCaretIndicator: NSView?
    var isApplyingCaretShift: Bool = false

    // MARK: Drag-select state
    var dragStartMouseScreenLoc: NSPoint?

    // MARK: Placeholder state
    /// Click-through ghost-text label shown while the document is empty;
    /// managed by `NativeTextView+Placeholder.swift`.
    weak var placeholderView: PlaceholderLabelView?

    // MARK: Cursor exclusion
    /// Embedder-supplied predicate that suppresses the I-beam cursor in edit mode.
    /// Called on every mouse-move with the event location in window coordinates.
    /// Return `true` to show the arrow cursor instead of the edit-mode I-beam.
    var isCursorExcluded: ((CGPoint) -> Bool)?

    // MARK: Wide-table overlay state
    /// Live NSScrollView per wide table; keyed by source-ID hash.
    var wideTableOverlays: [Int: WideTableOverlay] = [:]
    /// Persisted horizontal scroll offset per wide table; survives restyles.
    var tableHorizontalScrollOffsets: [Int: CGFloat] = [:]

    /// While Writing Tools slide the text below an edit into place: the rest of the
    /// edited paragraph; fragments from its end on are not drawn (`NativeTextView+WritingTools`).
    var writingToolsHiddenRemainder: NSTextRange?
    /// Where each Writing Tools context starts in the document: its ranges are
    /// relative to it (a proofread's context is one paragraph, a rewrite's the document).
    var writingToolsContextStarts: [UUID: Int] = [:]

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window, window !== newWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            updateInlineLinkHover(at: nil)
            reportFocusLossOnRemoval()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(focusWindowWillClose(_:)),
                name: NSWindow.willCloseNotification, object: window
            )
            NotificationCenter.default.addObserver(self, selector: #selector(clearInlineLinkHover(_:)),
                name: NSWindow.didResignKeyNotification, object: window)
        }
        reconcileRequestedFocus()
    }

    @objc private func clearInlineLinkHover(_ notification: Notification) {
        updateInlineLinkHover(at: nil)
    }

    @objc private func focusWindowWillClose(_ notification: Notification) {
        reportFocusLossOnRemoval()
    }

    private func reportFocusLossOnRemoval() {
        hasPendingFocusRequest = false
        guard reportedFocus else { return }
        reportedFocus = false
        onFocusChange?(false)
    }

    override func becomeFirstResponder() -> Bool {
        let didBecome = super.becomeFirstResponder()
        if didBecome && !reportedFocus {
            reportedFocus = true
            onFocusChange?(true)
        }
        return didBecome
    }

    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign && reportedFocus {
            reportedFocus = false
            onFocusChange?(false)
        }
        return didResign
    }

    func reconcileRequestedFocus() {
        guard hasPendingFocusRequest, let requestedFocus, let window else { return }
        // Consume before calling AppKit: responder callbacks can update the host.
        hasPendingFocusRequest = false
        if requestedFocus {
            if window.firstResponder !== self {
                window.makeFirstResponder(self)
            }
        } else if window.firstResponder === self {
            window.makeFirstResponder(nil)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // Forward appearance changes to the embedder's highlighter via its registered notification.
        if let name = configuration.services.syntaxHighlighter.appearanceDidChangeNotification {
            NotificationCenter.default.post(name: name, object: self)
        }
    }

    // setMarkedText skips textDidChange, so restyle the marked paragraph to apply markdown attrs.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        guard hasMarkedText(),
              let coord = delegate as? NativeTextViewCoordinator else { return }
        let marked = markedRange()
        guard marked.location != NSNotFound, marked.length > 0 else { return }
        // The composition mutated the storage without textDidChange, and
        // shouldChangeTextIn's own parse re-cached the PRE-edit string at the
        // current generation — bump so the restyle below reparses instead of
        // serving that stale document (same-length composition updates).
        coord.parseGeneration &+= 1
        // Census bookkeeping never saw this mutation → next census full-scans.
        coord.backtickCensusNeedsRescan = true
        let nsText = self.string as NSString
        let paragraph = nsText.paragraphRange(for: marked)
        coord.restyleParagraphs([paragraph], in: self)
    }

    deinit { caretIndicatorObservation?.invalidate() }
}
