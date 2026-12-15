import AppKit
import SwiftUI
import UDiffCore

// MARK: - Viewport Visibility Tracking for Continuous Multi-File Scrolling

private struct FileFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct MultiFileDiffScrollView: View {
    @Bindable var session: DiffSession
    let contextLines: Int
    let fontSize: CGFloat
    @Binding var scrollToFileID: String?

    @State private var viewportHeight: CGFloat = 600
    @State private var isProgrammaticScroll: Bool = false
    @State private var lastFocusUpdateTime: CFAbsoluteTime = 0

    var body: some View {
        GeometryReader { outerGeo in
            ScrollViewReader { proxy in
                ScrollView([.vertical]) {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(session.document.files) { file in
                            FileDiffSectionView(
                                session: session,
                                file: file,
                                contextLines: contextLines,
                                fontSize: fontSize
                            )
                            .id(file.id)
                            .background(
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: FileFramePreferenceKey.self,
                                        value: [file.id: geo.frame(in: .named("diffScrollSpace"))]
                                    )
                                }
                            )
                        }
                    }
                    .padding(.vertical, 12)
                    .padding(.horizontal, 10)
                }
                .coordinateSpace(name: "diffScrollSpace")
                .background(Color(nsColor: .underPageBackgroundColor).opacity(0.45))
                .onPreferenceChange(FileFramePreferenceKey.self) { frames in
                    ScrollProfiler.shared.recordPrefChange()
                    guard !isProgrammaticScroll else { return }
                    updateDominantFile(frames: frames, viewportHeight: outerGeo.size.height)
                }
                .onChange(of: scrollToFileID) { _, targetID in
                    guard let targetID else { return }
                    isProgrammaticScroll = true
                    withAnimation(.easeInOut(duration: 0.22)) {
                        proxy.scrollTo(targetID, anchor: .top)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        isProgrammaticScroll = false
                        if scrollToFileID == targetID {
                            scrollToFileID = nil
                        }
                    }
                }
            }
            .onAppear {
                viewportHeight = outerGeo.size.height
            }
            .onChange(of: outerGeo.size.height) { _, newHeight in
                viewportHeight = newHeight
            }
        }
    }

    private func updateDominantFile(frames: [String: CGRect], viewportHeight: CGFloat) {
        guard viewportHeight > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        // Coalesce focus checks to ~10 Hz so fast 120Hz trackpad flicks don't churn the main thread
        guard now - lastFocusUpdateTime >= 0.10 else { return }
        lastFocusUpdateTime = now

        var bestID: String?
        var bestVisibleHeight: CGFloat = 0

        for file in session.document.files {
            guard let rect = frames[file.id] else { continue }
            let visibleTop = max(0, rect.minY)
            let visibleBottom = min(viewportHeight, rect.maxY)
            let overlap = max(0, visibleBottom - visibleTop)
            if overlap > bestVisibleHeight {
                bestVisibleHeight = overlap
                bestID = file.id
            }
        }

        if let bestID, session.selectedFileID != bestID {
            ScrollProfiler.shared.recordFocusChange(bestID)
            session.selectedFileID = bestID
        }
    }
}

// MARK: - Single File Section Card

struct FileDiffSectionView: View {
    @Bindable var session: DiffSession
    let file: FileDiff
    let contextLines: Int
    let fontSize: CGFloat

    private var items: [DisplayItem] {
        session.displayItems(for: file, contextLines: contextLines)
    }

    private var highlightCache: FileHighlightCache? {
        session.highlightCache[file.id]
    }

    var body: some View {
        let _ = ScrollProfiler.shared.recordSectionBody()
        VStack(spacing: 0) {
            fileHeader
            Divider()

            if let imageDiff = file.imageDiff {
                ImageDiffCardContentView(
                    file: file,
                    imageDiff: imageDiff,
                    mode: session.imageMode(for: file.id),
                    compareShowsNew: session.isCompareShowingNew(for: file),
                    onToggleCompareSide: { showNew in
                        session.setCompareShowingNew(showNew, for: file.id)
                    },
                    includeCardChrome: false
                )
                .frame(height: ImageDiffLayout.rowHeight(
                    for: imageDiff,
                    mode: session.imageMode(for: file.id),
                    cardWidth: 900
                ))
            } else if file.status == .binary {
                HStack(spacing: 8) {
                    Image(systemName: "doc.zipper")
                        .foregroundStyle(.secondary)
                    Text("Binary file — cannot be shown as a text diff.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background(Color(nsColor: .textBackgroundColor))
            } else if file.rows.isEmpty {
                let message: String = switch file.status {
                case .added: "New empty file (0 lines)."
                case .deleted: "Empty file deleted."
                default: "No line edits (file renamed or mode changed)."
                }
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .foregroundStyle(.secondary)
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .background(Color(nsColor: .textBackgroundColor))
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        switch item {
                        case .row(let row):
                            DiffRowView(
                                session: session,
                                file: file,
                                row: row,
                                oldTokens: row.oldLineNumber.flatMap { highlightCache?.oldLineTokens[$0] } ?? [],
                                newTokens: row.newLineNumber.flatMap { highlightCache?.newLineTokens[$0] } ?? [],
                                fontSize: fontSize
                            )
                        case .divider(let divider):
                            CollapsedDividerView(
                                divider: divider,
                                isDeletedFile: file.status == .deleted,
                                onExpandDown10: { session.expand10(file: file, gapIndex: divider.gapIndex, direction: .down) },
                                onExpandDownBlock: { session.expandBlock(file: file, divider: divider, direction: .down) },
                                onExpandAll: { session.expandAll(file: file, gapIndex: divider.gapIndex) },
                                onExpandUp10: { session.expand10(file: file, gapIndex: divider.gapIndex, direction: .up) },
                                onExpandUpBlock: { session.expandBlock(file: file, divider: divider, direction: .up) }
                            )
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 1)
        )
        .onAppear {
            session.ensureHighlighted(for: file)
        }
    }

    private var fileHeader: some View {
        HStack(spacing: 8) {
            StatusBadge(status: file.status)

            Text(file.displayPath)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Text(file.typeBadgeLabel)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.12), in: Capsule())

            Spacer()

            if file.isImage {
                Picker("Image diff mode", selection: Binding(
                    get: { session.imageMode(for: file.id) },
                    set: { session.setImageMode($0, for: file.id) }
                )) {
                    ForEach(ImageDiffMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            } else {
                HStack(spacing: 6) {
                    Text("+\(file.addedCount)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.green)
                    Text("-\(file.deletedCount)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.red)
                }

                if file.hasFullSource || (file.status == .deleted && !file.rows.isEmpty) {
                    Divider().frame(height: 13)
                    Button("Expand All") {
                        session.expandAllInFile(file, contextLines: contextLines)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))

                    Button("Collapse") {
                        session.collapseAllInFile(file)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

// MARK: - Single Side-by-Side Row + Inline Comments

private struct DiffRowView: View {
    @Bindable var session: DiffSession
    let file: FileDiff
    let row: SideBySideRow
    let oldTokens: [SyntaxToken]
    let newTokens: [SyntaxToken]
    let fontSize: CGFloat

    private var rowComments: [ReviewComment] {
        session.commentsForRow(
            filePath: file.commentFilePath,
            oldLine: row.oldLineNumber,
            newLine: row.newLineNumber
        )
    }

    private var isDraftingOnThisRow: Bool {
        guard let target = session.activeCommentTarget,
              target.filePath == file.commentFilePath else { return false }
        switch target.side {
        case .old: return row.oldLineNumber == target.lineNumber
        case .new: return row.newLineNumber == target.lineNumber
        }
    }

    var body: some View {
        let _ = ScrollProfiler.shared.recordRowBody()
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // LEFT PANE (OLD)
                paneView(
                    side: .old,
                    lineNumber: row.oldLineNumber,
                    text: row.oldText,
                    tokens: oldTokens,
                    intraline: row.oldHighlights,
                    intralineColor: UDiffTheme.deletedIntralineBg,
                    background: oldBackground
                )

                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.6))
                    .frame(width: 1)

                // RIGHT PANE (NEW)
                paneView(
                    side: .new,
                    lineNumber: row.newLineNumber,
                    text: row.newText,
                    tokens: newTokens,
                    intraline: row.newHighlights,
                    intralineColor: UDiffTheme.addedIntralineBg,
                    background: newBackground
                )
            }

            // Existing inline review comments for this row
            if !rowComments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(rowComments) { comment in
                        if session.editingCommentID == comment.id {
                            InlineCommentComposer(
                                headerText: "Edit review comment on \(comment.side == .old ? "old" : "new") line \(comment.lineNumber)",
                                saveButtonTitle: "Save",
                                draftText: $session.editingCommentDraftText,
                                onSave: { session.saveEditedComment() },
                                onCancel: { session.cancelEditingComment() }
                            )
                        } else {
                            InlineCommentCard(
                                comment: comment,
                                onEdit: { session.beginEditingComment(id: comment.id) },
                                onDelete: { session.deleteComment(id: comment.id) }
                            )
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
            }

            // Active inline comment composer
            if isDraftingOnThisRow, let target = session.activeCommentTarget {
                InlineCommentComposer(
                    headerText: "Add review comment on \(target.side == .old ? "old" : "new") line \(target.lineNumber)",
                    saveButtonTitle: "Add Comment",
                    draftText: $session.commentDraftText,
                    onSave: { session.saveDraftComment() },
                    onCancel: { session.cancelDraftComment() }
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor))
            }
        }
    }

    private var oldBackground: Color {
        UDiffTheme.paneBackground(for: row.kind, side: .old).map(Color.init(nsColor:)) ?? .clear
    }

    private var newBackground: Color {
        UDiffTheme.paneBackground(for: row.kind, side: .new).map(Color.init(nsColor:)) ?? .clear
    }

    @ViewBuilder
    private func paneView(
        side: DiffSide,
        lineNumber: Int?,
        text: String?,
        tokens: [SyntaxToken],
        intraline: [CharacterRange],
        intralineColor: NSColor,
        background: Color
    ) -> some View {
        HStack(spacing: 0) {
            // Slim Gutter: subtle comment '+' button + line number (no per-row SwiftUI hover state)
            HStack(spacing: 1) {
                if let ln = lineNumber {
                    GutterCommentButton {
                        session.beginComment(
                            file: file,
                            side: side,
                            lineNumber: ln,
                            codeSnippet: text ?? ""
                        )
                    }
                    .help("Add inline review comment on \(side == .old ? "old" : "new") line \(ln)")
                    .frame(width: 14)
                } else {
                    Spacer().frame(width: 14)
                }

                Text(lineNumber.map(String.init) ?? "")
                    .font(.system(size: max(9, fontSize - 1.5), design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: 30, alignment: .trailing)
                    .padding(.trailing, 4)
            }
            .frame(width: 48)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))

            if let text {
                CodeLineView(
                    text: text,
                    tokens: tokens,
                    intralineHighlights: intraline,
                    intralineColor: intralineColor,
                    fontSize: fontSize
                )
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer()
                    .frame(maxWidth: .infinity, minHeight: ceil(fontSize * 1.55))
            }
        }
        .frame(maxWidth: .infinity)
        .background(background)
    }
}

// MARK: - Lightweight Gutter Comment Button (zero per-row NSTrackingArea)

private struct GutterCommentButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(Color.secondary.opacity(0.32))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Refined Collapsed Divider Bar (+10, +block on each side, +all in center)

private struct CollapsedDividerView: View {
    let divider: CollapsedDivider
    var isDeletedFile: Bool = false
    let onExpandDown10: () -> Void
    let onExpandDownBlock: () -> Void
    let onExpandAll: () -> Void
    let onExpandUp10: () -> Void
    let onExpandUpBlock: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if divider.isUnloaded {
                Spacer()
                Label(
                    "\(divider.hiddenLineCount) unchanged line\(divider.hiddenLineCount == 1 ? "" : "s") omitted in patch",
                    systemImage: "ellipsis"
                )
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                Spacer()
            } else {
                // Left side: expand downward from top edge (into the collapsed section)
                HStack(spacing: 5) {
                    if divider.canExpandDown {
                        DividerActionButton(
                            icon: "chevron.down",
                            label: "+10",
                            help: "Expand 10 lines downward",
                            action: onExpandDown10
                        )
                        if divider.supportsBlockExpansion {
                            DividerActionButton(
                                icon: "curlybraces",
                                label: "+block",
                                help: "Expand next code block downward",
                                action: onExpandDownBlock
                            )
                        }
                    }
                }
                .frame(minWidth: 136, alignment: .leading)

                Spacer()

                // Center: hidden line count + +all button
                HStack(spacing: 8) {
                    let countLabel = "\(divider.hiddenLineCount) hidden line\(divider.hiddenLineCount == 1 ? "" : "s")"
                    Text(isDeletedFile ? "File deleted · \(countLabel)" : countLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    DividerActionButton(
                        icon: "arrow.up.and.down",
                        label: "+all",
                        help: isDeletedFile ? "Show full deleted file" : "Expand entire unchanged section",
                        action: onExpandAll
                    )
                }

                Spacer()

                // Right side: expand upward from bottom edge (into the collapsed section)
                HStack(spacing: 5) {
                    if divider.canExpandUp {
                        if divider.supportsBlockExpansion {
                            DividerActionButton(
                                icon: "curlybraces",
                                label: "+block",
                                help: "Expand enclosing code block upward",
                                action: onExpandUpBlock
                            )
                        }
                        DividerActionButton(
                            icon: "chevron.up",
                            label: "+10",
                            help: "Expand 10 lines upward",
                            action: onExpandUp10
                        )
                    }
                }
                .frame(minWidth: 136, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(
            LinearGradient(
                colors: [
                    Color.accentColor.opacity(0.055),
                    Color.accentColor.opacity(0.03),
                    Color.accentColor.opacity(0.055)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.accentColor.opacity(0.14))
                .frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.accentColor.opacity(0.14))
                .frame(height: 1)
        }
    }
}

private struct DividerActionButton: View {
    let icon: String
    let label: String
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(isHovered ? Color.white : Color.accentColor)
            .background(
                isHovered ? Color.accentColor : Color.accentColor.opacity(0.10),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke(Color.accentColor.opacity(isHovered ? 0.0 : 0.22), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .help(help)
    }
}

// MARK: - Inline Review Comments UI

private struct InlineCommentCard: View {
    let comment: ReviewComment
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("\(comment.side == .old ? "Old" : "New") line \(comment.lineNumber)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(action: onEdit) {
                        Image(systemName: "pencil")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Edit comment")

                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .help("Delete comment")
                }

                Text(comment.body)
                    .font(.system(size: 12.5))
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
    }
}

private struct InlineCommentComposer: View {
    let headerText: String
    let saveButtonTitle: String
    @Binding var draftText: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(headerText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("⌘↩ to save")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }

            TextEditor(text: $draftText)
                .font(.system(size: 12.5))
                .frame(minHeight: 54, maxHeight: 110)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
                Button(saveButtonTitle, action: onSave)
                    .buttonStyle(.borderedProminent)
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.5), lineWidth: 1)
        )
    }
}

struct StatusBadge: View {
    let status: FileChangeStatus

    var body: some View {
        Text(letter)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .frame(width: 18, height: 18)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
    }

    private var letter: String {
        switch status {
        case .modified: return "M"
        case .added: return "A"
        case .deleted: return "D"
        case .renamed: return "R"
        case .binary: return "B"
        }
    }

    private var color: Color {
        switch status {
        case .modified: return .orange
        case .added: return .green
        case .deleted: return .red
        case .renamed: return .blue
        case .binary: return .purple
        }
    }
}
