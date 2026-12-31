import SwiftUI
import MarkdownEngine

struct SummaryScreen: View {
    @Bindable var model: AppModel
    let note: NoteFeedItem
    var body: some View {
        let _ = RenderProbe.hit("SummaryScreen")
        if let error = model.summaryError {
            DSEmptyPlacement {
                DSEmptyState(title: "Cannot open summary", detail: error, icon: .statusAlert,
                    button: model.canRetryDatabaseObservation ? "Try again" : nil, action: model.retryDatabaseObservation)
            }
        } else if let prepared = model.preparedSummary {
            SummaryDocument(prepared: prepared, signature: model.summarySignature(prepared.summary))
                .id(prepared.key)
                .padding(.top, DSSpace.docContentTop)
        } else if let rewrite = model.summaryRewrite(for: note) {
            SummaryRewriteState(reason: rewrite, prompt: model.summaryPrompt(for: note))
                .padding(.top, DSSpace.docContentTop)
        } else {
            DSEmptyPlacement { SummaryEmptyState(prompt: model.summaryPrompt(for: note)) }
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
    private let footer = DSDocumentGeometry.footer(documentBottom: 0, width: DSLayout.content)
    private let prepared: SummaryDisplayDocument
    let accessibilityText: String
    @Environment(\.dsReadingWidth) private var readingWidth
    @Environment(\.documentLinks) private var documentLinks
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
                fontName: DSTypography.fontName, fontSize: DSType.docBody.size,
                documentId: summary.id.uuidString, isEditable: false,
                textViewAccessibilityLabel: "Summary", textViewAccessibilityValue: accessibilityText)
                .fixedSize(horizontal: false, vertical: true)
                .dsShellMeasurement("summary-document")
            VStack(spacing: footer.labelGap) {
                Rectangle().fill(DSColor.borderSubtle.color).frame(height: footer.ruleHeight)
                HStack(spacing: DSSpace.s150) {
                    Text(signature).dsDocumentText(footer.labelType).foregroundStyle(DSColor.textTertiary.color)
                        .accessibilityIdentifier("meeting-summary-signature")
                        .dsShellMeasurement("summary-signature")
                    Spacer(minLength: .zero)
                }
            }.padding(.top, footer.topSpacing)
                .dsShellMeasurement("summary-footer")
        }
        .accessibilityIdentifier("meeting-summary-content")
    }
}

struct SummaryEmptyState: View {
    let prompt: String
    var write: (String) -> Void = TranscriptCopy.writeToPasteboard
    @StateObject private var feedback = SummaryCopyFeedback()
    var body: some View {
        DSEmptyState(title: SummaryPresentation.emptyTitle, detail: SummaryPresentation.emptyDetail,
            icon: .objectDocument, button: "Copy prompt", copied: feedback.copied) {
            feedback.perform(prompt, write: write)
        }.dsShellMeasurement("summary-empty")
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
        VStack(alignment: .leading, spacing: DSSpace.s100) {
            Text(SummaryPresentation.rewriteTitle).dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
            Text(SummaryPresentation.rewriteDetail(reason)).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
            DSButton(title: feedback.copied ? "Copied" : "Copy prompt", variant: .secondary, size: .sm) {
                feedback.perform(prompt, write: write)
            }.padding(.top, DSSpace.s100)
        }
        .frame(maxWidth: SummaryRewriteMetrics.width, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityLabel(SummaryPresentation.rewriteTitle)
        .dsShellMeasurement("summary-rewrite")
        .onDisappear { feedback.cancel() }
    }
}

enum SummaryRewriteMetrics {
    /// Screen 08: the text block is 440 wide.
    static let width: CGFloat = 440
}
