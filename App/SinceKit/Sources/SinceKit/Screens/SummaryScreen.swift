import SwiftUI
import MarkdownEngine

struct SummaryScreen: View {
    @Bindable var model: MeetModel
    let note: NoteFeedItem
    var body: some View {
        let _ = MeetRenderProbe.hit("SummaryScreen")
        if let error = model.summaryError {
            MeetEmptyPlacement {
                MeetEmptyState(title: "Cannot open summary", detail: error, icon: .statusAlert,
                    button: model.canRetryDatabaseObservation ? "Try again" : nil, action: model.retryDatabaseObservation)
            }
        } else if let prepared = model.preparedSummary {
            SummaryDocument(prepared: prepared, signature: model.summarySignature(prepared.summary))
                .id(prepared.key)
                .padding(.top, MeetSpace.docContentTop)
        } else if let rewrite = model.summaryRewrite(for: note) {
            SummaryRewriteState(reason: rewrite, prompt: model.summaryPrompt(for: note))
                .padding(.top, MeetSpace.docContentTop)
        } else {
            MeetEmptyPlacement { SummaryEmptyState(prompt: model.summaryPrompt(for: note)) }
        }
    }
}

/// A summary parsed for display once per write; the page keys its view by `key`
/// instead of hashing the whole text on every render.
struct PreparedSummary {
    /// A merge on a card move can keep writtenAt; the length still tells the bodies apart.
    struct Key: Hashable {
        let id: UUID; let writtenAt: String; let length: Int
        init(_ summary: NoteSummary) { id = summary.id; writtenAt = summary.writtenAt; length = summary.body.utf16.count }
    }
    let summary: NoteSummary
    let key: Key
    let document: SummaryDisplayDocument
    let accessibilityText: String
    init(_ summary: NoteSummary) {
        self.summary = summary; key = Key(summary)
        document = SummaryDisplay.document(summary.body)
        accessibilityText = SearchText(summary.body).displayPlainText.text
    }
}

struct SummaryDocument: View {
    let summary: NoteSummary
    let signature: String
    private let footer = MeetDocumentGeometry.footer(documentBottom: 0, width: MeetLayout.content)
    private let prepared: SummaryDisplayDocument
    let accessibilityText: String
    @Environment(\.meetReadingWidth) private var readingWidth
    @Environment(\.meetDocumentLinks) private var documentLinks
    init(summary: NoteSummary, signature: String) { self.init(prepared: PreparedSummary(summary), signature: signature) }
    init(prepared: PreparedSummary, signature: String) {
        summary = prepared.summary; self.signature = signature
        self.prepared = prepared.document
        accessibilityText = prepared.accessibilityText
    }
    private var configuration: MarkdownEditorConfiguration {
        var configuration = SummaryMarkdownTheme.configuration(copySource: prepared).withDocumentLinks(documentLinks)
        configuration.readingWidth = readingWidth
        return configuration
    }
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            NativeTextViewWrapper(text: .constant(prepared.markdown), configuration: configuration,
                fontName: MeetTypography.fontName, fontSize: MeetType.docBody.size,
                documentId: summary.id.uuidString, isEditable: false,
                textViewAccessibilityLabel: "Summary", textViewAccessibilityValue: accessibilityText)
                .fixedSize(horizontal: false, vertical: true)
                .meetShellMeasurement("summary-document")
            VStack(spacing: footer.labelGap) {
                Rectangle().fill(MeetColor.borderSubtle.color).frame(height: footer.ruleHeight)
                HStack(spacing: MeetSpace.s150) {
                    Text(signature).meetDocumentText(footer.labelType).foregroundStyle(MeetColor.textTertiary.color)
                        .accessibilityIdentifier("meeting-summary-signature")
                        .meetShellMeasurement("summary-signature")
                    Spacer(minLength: .zero)
                }
            }.padding(.top, footer.topSpacing)
                .meetShellMeasurement("summary-footer")
        }
        .accessibilityIdentifier("meeting-summary-content")
    }
}

struct SummaryEmptyState: View {
    let prompt: String
    var write: (String) -> Void = TranscriptCopy.writeToPasteboard
    @StateObject private var feedback = SummaryCopyFeedback()
    var body: some View {
        MeetEmptyState(title: SummaryPresentation.emptyTitle, detail: SummaryPresentation.emptyDetail,
            icon: .objectDocument, button: "Copy prompt", copied: feedback.copied) {
            feedback.perform(prompt, write: write)
        }.meetShellMeasurement("summary-empty")
            .onDisappear { feedback.cancel() }
    }
}

/// Screen 08: a part or a trimmed recording asks for a new summary where the old one was,
/// left-aligned like the summary text, with the new meeting's prompt.
struct SummaryRewriteState: View {
    let reason: RecordingEditState.Rewrite
    let prompt: String
    var write: (String) -> Void = TranscriptCopy.writeToPasteboard
    @StateObject private var feedback = SummaryCopyFeedback()
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s100) {
            Text(SummaryPresentation.rewriteTitle).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
            Text(SummaryPresentation.rewriteDetail(reason)).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
            MeetButton(title: feedback.copied ? "Copied" : "Copy prompt", variant: .secondary, size: .sm) {
                feedback.perform(prompt, write: write)
            }.padding(.top, MeetSpace.s100)
        }
        .frame(maxWidth: SummaryRewriteMetrics.width, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityLabel(SummaryPresentation.rewriteTitle)
        .meetShellMeasurement("summary-rewrite")
        .onDisappear { feedback.cancel() }
    }
}

enum SummaryRewriteMetrics {
    /// Screen 08: the text block is 440 wide.
    static let width: CGFloat = 440
}
