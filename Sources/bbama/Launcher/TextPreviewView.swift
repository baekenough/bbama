import AppKit
import SwiftUI

/// One open text preview inside the launcher (⌘Y on HWP/HWPX, ⇧⌘Y on any indexed document).
struct TextPreviewSession: Identifiable, Equatable {
    enum Phase: Equatable {
        case loading
        case loaded(LoadedTextPreview)
        case failed(String)
    }

    let id = UUID()
    let docId: Int64
    let path: String
    let filenameHint: String
    /// Query at the time the preview was opened; used for highlighting.
    let query: String
    /// Opened with ⇧⌘Y, so the preview keeps following the selection for every document type.
    let forced: Bool
    var phase: Phase = .loading
}

/// Replaces the results list while a text preview is open.
struct TextPreviewPane: View {
    let session: TextPreviewSession
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)
            Divider().opacity(0.28)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var loadedDoc: DocumentTextDTO? {
        if case .loaded(let loaded) = session.phase { return loaded.doc }
        return nil
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onClose) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("결과로 돌아가기 (⌘Y 또는 ⎋)")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(loadedDoc?.filename.nonEmpty ?? session.filenameHint)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    let ext = loadedDoc?.ext.nonEmpty ?? (session.path as NSString).pathExtension
                    if !ext.isEmpty { extBadge(ext) }
                    Text("텍스트 미리보기")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.07))
                        .clipShape(Capsule())
                }
                if let doc = loadedDoc, doc.found {
                    Text("\(doc.folder_path.replacingOccurrences(of: "/", with: " › ")) · 수정 \(doc.mtime_date)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !doc.toc_text.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "list.bullet.indent")
                                .font(.system(size: 9.5))
                            Text(doc.toc_text)
                                .lineLimit(2)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch session.phase {
        case .loading:
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("본문 불러오는 중…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message):
            messageView(icon: "exclamationmark.triangle.fill", tint: .orange, message: message)

        case .loaded(let loaded):
            if let message = loaded.emptyMessage {
                messageView(icon: "doc.text.magnifyingglass", tint: .secondary, message: message)
            } else {
                VStack(spacing: 0) {
                    if let notice = loaded.notice {
                        HStack(spacing: 6) {
                            Image(systemName: "scissors")
                                .font(.system(size: 10))
                            Text(notice)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.08))
                    }
                    PreviewTextView(sessionId: session.id, loaded: loaded, query: session.query)
                }
            }
        }
    }

    private func messageView(icon: String, tint: Color, message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(tint)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
            Text("↩ 파일 열기 · ⌘↩ 폴더에서 보기")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func extBadge(_ ext: String) -> some View {
        let lower = ext.lowercased()
        let tint: Color = switch lower {
        case "hwp", "hwpx": .cyan
        case "pdf": .red
        case "xlsx", "xls", "csv": .green
        case "docx", "doc": .blue
        case "pptx", "ppt": .orange
        default: .secondary
        }
        return Text(lower.uppercased())
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.15))
            .foregroundStyle(tint)
            .clipShape(Capsule())
    }
}

/// Read-only, selectable NSTextView: fast for long documents and supports ⌘C on a selection.
private struct PreviewTextView: NSViewRepresentable {
    let sessionId: UUID
    let loaded: LoadedTextPreview
    let query: String

    final class Coordinator {
        var renderedKey: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.isSelectable = true
            tv.isRichText = false
            tv.drawsBackground = false
            tv.textContainerInset = NSSize(width: 14, height: 12)
            tv.isAutomaticLinkDetectionEnabled = false
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let key = "\(sessionId)|\(loaded.doc.doc_id)|\(loaded.doc.returned_chars)|\(query)"
        guard context.coordinator.renderedKey != key,
              let tv = scroll.documentView as? NSTextView else { return }
        context.coordinator.renderedKey = key

        let composed = loaded.composed
        let body = NSMutableAttributedString(string: composed.text, attributes: Self.bodyAttributes)
        for range in composed.headingRanges {
            body.addAttributes(Self.headingAttributes, range: range)
        }
        let highlights = PreviewHighlighter.ranges(
            of: PreviewHighlighter.terms(from: query),
            in: composed.text
        )
        for range in highlights {
            body.addAttributes(Self.highlightAttributes, range: range)
        }
        tv.textStorage?.setAttributedString(body)
        if let first = highlights.first {
            tv.scrollRangeToVisible(first)
        } else {
            tv.scrollToBeginningOfDocument(nil)
        }
    }

    private static var bodyParagraph: NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 3
        p.paragraphSpacing = 4
        return p
    }

    private static var bodyAttributes: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: bodyParagraph,
        ]
    }

    private static var headingAttributes: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ]
    }

    private static var highlightAttributes: [NSAttributedString.Key: Any] {
        [
            .backgroundColor: NSColor.systemYellow.withAlphaComponent(0.45),
            .foregroundColor: NSColor.labelColor,
        ]
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
