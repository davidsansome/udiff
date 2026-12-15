import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UDiffCore

struct MainWindowView: View {
    private static let sidebarFilesMinHeight: CGFloat = 140
    private static let sidebarCommitsMinHeight: CGFloat = 160

    @Bindable var state: UDiffAppState
    @State private var showSettingsPopover = false
    @State private var copiedBanner = false
    @State private var scrollToFileID: String?

    var body: some View {
        VStack(spacing: 0) {
            if state.sessions.count > 1 {
                sessionTabBar
                Divider()
            }

            if let session = state.activeSession {
                sessionWorkspace(session: session)
            } else {
                emptyState
            }
        }
        .frame(minWidth: 960, minHeight: 620)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    state.showOpenSheet = true
                } label: {
                    Label("Open…", systemImage: "folder.badge.plus")
                }
                .help("Open a local repo, GitHub PR, remote repo, or .diff/.patch file (⌘O)")
                .keyboardShortcut("o", modifiers: .command)
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showSettingsPopover.toggle()
                } label: {
                    let effectiveContext = state.activeSession?.contextLinesOverride ?? state.contextLines
                    Label("Context: \(effectiveContext)", systemImage: "slider.horizontal.3")
                }
                .popover(isPresented: $showSettingsPopover) {
                    SettingsPopoverView(state: state)
                }

                if let session = state.activeSession {
                    Button {
                        let md = session.buildReviewResult(status: "copied").toMarkdown()
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(md, forType: .string)
                        copiedBanner = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedBanner = false
                        }
                    } label: {
                        Label(
                            copiedBanner ? "Copied!" : "Copy Review (\(session.comments.count))",
                            systemImage: copiedBanner ? "checkmark" : "doc.on.clipboard"
                        )
                    }
                    .help("Copy inline review comments as Markdown")

                    if session.isReviewRequested {
                        Button {
                            state.submitReview(for: session)
                        } label: {
                            Label("Submit Review (\(session.comments.count))", systemImage: "paperplane.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .help("Send inline review comments back to the waiting CLI / agent")
                    }
                }
            }
        }
        .sheet(isPresented: $state.showOpenSheet) {
            OpenDiffSheet(state: state)
        }
        .alert("Unable to Load Diff", isPresented: Binding(
            get: { state.errorMessage != nil },
            set: { if !$0 { state.errorMessage = nil } }
        )) {
            Button("OK") { state.errorMessage = nil }
        } message: {
            Text(state.errorMessage ?? "")
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleFileDrop(providers: providers)
        }
        .overlay {
            if state.isLoading {
                ProgressView("Loading diff…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private var sessionTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(state.sessions) { session in
                    let isActive = session.id == state.activeSession?.id
                    HStack(spacing: 6) {
                        if session.isReviewRequested {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                        }
                        Text(session.document.title)
                            .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                            .lineLimit(1)
                        Button {
                            state.closeSession(session)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isActive ? Color.accentColor.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        state.activeSessionID = session.id
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func sessionWorkspace(session: DiffSession) -> some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.document.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(2)
                    if let subtitle = session.document.subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        Text("\(session.document.files.count) file\(session.document.files.count == 1 ? "" : "s")")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text("+\(session.document.totalAdded)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.green)
                        Text("-\(session.document.totalDeleted)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.red)
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
                .commitDescriptionHover(
                    id: "header-\(session.id)-\(session.document.activeCommit?.id ?? "")",
                    commit: session.document.activeCommit,
                    webContext: session.document.branchContext?.webContext
                )

                Divider()

                if let branch = session.document.branchContext, !branch.commits.isEmpty {
                    VSplitView {
                        filesSidebarList(session: session)
                            .frame(minHeight: Self.sidebarFilesMinHeight)

                        BranchCommitsPane(
                            branch: branch,
                            onSelectCommit: { sha in
                                scrollToFileID = nil
                                state.selectCommit(in: session, commitSHA: sha)
                            }
                        )
                        .frame(minHeight: Self.sidebarCommitsMinHeight)
                        .background(
                            CommitsPaneSplitAdjuster(
                                session: session,
                                loadKey: commitsPaneLoadKey(branch: branch),
                                shouldExpand: branch.shouldExpandCommitsPaneOnLoad,
                                minTopHeight: Self.sidebarFilesMinHeight
                            )
                        )
                    }
                } else {
                    filesSidebarList(session: session)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 340)
        } detail: {
            if !session.document.files.isEmpty {
                NativeDiffTableView(
                    session: session,
                    contextLines: session.contextLinesOverride ?? state.contextLines,
                    fontSize: state.fontSize,
                    documentRevision: session.documentRevision,
                    highlightRevision: session.highlightRevision,
                    expansionRevision: session.expansionRevision,
                    commentRevision: session.commentRevision,
                    imageModeRevision: session.imageModeRevision,
                    imageCompareRevision: session.imageCompareRevision,
                    findController: state.findController,
                    isFindPresented: state.findController.isPresented,
                    findQuery: state.findController.query,
                    findCaseSensitive: state.findController.caseSensitive,
                    scrollToFileID: $scrollToFileID
                )
                .overlay(alignment: .topTrailing) {
                    if state.findController.isPresented {
                        FindBarView(controller: state.findController)
                            .padding(.top, 10)
                            .padding(.trailing, 18)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .animation(.easeOut(duration: 0.15), value: state.findController.isPresented)
            } else {
                ContentUnavailableView(
                    "Empty Diff",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("No changed files in this diff.")
                )
            }
        }
    }

    /// Identifies a loaded commit list independently of `activeCommitSHA` so clicking commits
    /// within the same PR/range does not re-trigger initial auto-expansion, while loading a
    /// different commit range does.
    private func commitsPaneLoadKey(branch: BranchCommitContext) -> String {
        "\(branch.commits.count):\(branch.commits.first?.id ?? ""):\(branch.commits.last?.id ?? "")"
    }

    private func filesSidebarList(session: DiffSession) -> some View {
        List(session.document.files, selection: Binding(
            get: { session.selectedFileID },
            set: { newID in
                if let newID, newID != session.selectedFileID {
                    session.selectedFileID = newID
                    scrollToFileID = newID
                }
            }
        )) { file in
            HStack(spacing: 8) {
                StatusBadge(status: file.status)
                VStack(alignment: .leading, spacing: 1) {
                    let displayPath = file.commentFilePath
                    Text((displayPath as NSString).lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    let dir = (displayPath as NSString).deletingLastPathComponent
                    if !dir.isEmpty && dir != "." && dir != "/" {
                        Text(dir)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer()
                let cCount = session.commentCount(for: file)
                if cCount > 0 {
                    Label("\(cCount)", systemImage: "bubble.left.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .tag(file.id)
            .contentShape(Rectangle())
            .onTapGesture {
                session.selectedFileID = file.id
                scrollToFileID = file.id
            }
        }
        .listStyle(.sidebar)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            Text("μdiff")
                .font(.system(size: 24, weight: .semibold))

            Text("Lightweight native macOS side-by-side diff viewer.\nOpen a git commit/range, GitHub pull request, remote repo, or drop a .diff / .patch file here.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            HStack(spacing: 12) {
                Button("Open Git Repo / Patch…") {
                    state.showOpenSheet = true
                }
                .buttonStyle(.borderedProminent)

                Button("Open .patch / .diff File…") {
                    openPatchFilePanel()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openPatchFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .data]
        panel.message = "Select a .diff or .patch file"
        if panel.runModal() == .OK, let url = panel.url {
            state.open(source: .patchFile(path: url.path))
        }
    }

    private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                            state.open(source: .gitLocal(repoPath: url.path, revSpec: nil))
                        } else {
                            state.open(source: .patchFile(path: url.path))
                        }
                    }
                }
                return true
            }
        }
        return false
    }
}

// MARK: - Linear Branch Commits Sidebar Pane

/// Adjusts the enclosing `VSplitView`'s divider on initial load of a PR/commit range
/// so that when more than 4 commits are displayed, the commits pane expands to its
/// maximum height (placing the files list at its minimum height), while preserving
/// user-dragged divider positions per session across commit selections and tab switches.
private struct CommitsPaneSplitAdjuster: NSViewRepresentable {
    let session: DiffSession
    let loadKey: String
    let shouldExpand: Bool
    let minTopHeight: CGFloat

    func makeNSView(context: Context) -> CommitsPaneSplitAnchorView {
        let view = CommitsPaneSplitAnchorView()
        view.configure(
            session: session,
            loadKey: loadKey,
            shouldExpand: shouldExpand,
            minTopHeight: minTopHeight
        )
        return view
    }

    func updateNSView(_ nsView: CommitsPaneSplitAnchorView, context: Context) {
        nsView.configure(
            session: session,
            loadKey: loadKey,
            shouldExpand: shouldExpand,
            minTopHeight: minTopHeight
        )
    }
}

private final class CommitsPaneSplitAnchorView: NSView {
    private weak var activeSession: DiffSession?
    private weak var observedSplitView: NSSplitView?
    private var shouldExpand = false
    private var minTopHeight: CGFloat = 140
    private var lastSyncedSessionID: String?
    private var hasAppliedAnySession = false
    private var pendingApply: (sessionID: String, loadKey: String)?
    private var isApplyScheduled = false
    private var isApplyingProgrammatically = false
    private var lastKnownSplitHeight: CGFloat = 0

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func configure(session: DiffSession, loadKey: String, shouldExpand: Bool, minTopHeight: CGFloat) {
        self.activeSession = session
        self.minTopHeight = minTopHeight
        self.shouldExpand = shouldExpand

        let isNewLoadForSession = session.appliedCommitsPaneLoadKey != loadKey
        let didSwitchSession = lastSyncedSessionID != session.id
        guard isNewLoadForSession || didSwitchSession else {
            pendingApply = nil
            return
        }

        pendingApply = (sessionID: session.id, loadKey: loadKey)
        scheduleApply()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pendingApply != nil {
            scheduleApply()
        }
    }

    override func layout() {
        super.layout()
        if pendingApply != nil {
            scheduleApply()
        }
    }

    private func scheduleApply() {
        guard !isApplyScheduled else { return }
        isApplyScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isApplyScheduled = false
            self.applyIfReady()
        }
    }

    private func applyIfReady() {
        guard let session = activeSession,
              let pending = pendingApply,
              pending.sessionID == session.id else {
            return
        }
        guard window != nil,
              let splitView = enclosingVerticalStackSplitView(),
              splitView.bounds.height > 0,
              splitView.arrangedSubviews.count >= 2 else {
            return
        }

        let key = pending.loadKey
        observeSplitViewIfNeeded(splitView)
        lastKnownSplitHeight = splitView.bounds.height
        pendingApply = nil
        lastSyncedSessionID = session.id

        let isNewLoadForSession = session.appliedCommitsPaneLoadKey != key
        isApplyingProgrammatically = true
        defer { isApplyingProgrammatically = false }

        if isNewLoadForSession {
            session.appliedCommitsPaneLoadKey = key
            if shouldExpand {
                splitView.setPosition(minTopHeight, ofDividerAt: 0)
                splitView.layoutSubtreeIfNeeded()
                session.savedSidebarSplitTopHeight = splitView.arrangedSubviews[0].frame.height
            } else if hasAppliedAnySession {
                // Reset to a balanced split so a <=4-commit session doesn't inherit
                // a previously viewed session's expanded commits pane height.
                let defaultTop = max(minTopHeight, (splitView.bounds.height - splitView.dividerThickness) / 2)
                splitView.setPosition(defaultTop, ofDividerAt: 0)
                splitView.layoutSubtreeIfNeeded()
                session.savedSidebarSplitTopHeight = splitView.arrangedSubviews[0].frame.height
            } else {
                session.savedSidebarSplitTopHeight = splitView.arrangedSubviews[0].frame.height
            }
        } else if let savedTop = session.savedSidebarSplitTopHeight {
            splitView.setPosition(savedTop, ofDividerAt: 0)
            splitView.layoutSubtreeIfNeeded()
        }
        hasAppliedAnySession = true
    }

    private func observeSplitViewIfNeeded(_ splitView: NSSplitView) {
        guard observedSplitView !== splitView else { return }
        if let old = observedSplitView {
            NotificationCenter.default.removeObserver(
                self,
                name: NSSplitView.didResizeSubviewsNotification,
                object: old
            )
        }
        observedSplitView = splitView
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSplitViewDidResize(_:)),
            name: NSSplitView.didResizeSubviewsNotification,
            object: splitView
        )
    }

    @objc private func handleSplitViewDidResize(_ notification: Notification) {
        guard !isApplyingProgrammatically,
              pendingApply == nil,
              let splitView = notification.object as? NSSplitView,
              splitView.arrangedSubviews.count >= 2 else {
            return
        }
        let currentHeight = splitView.bounds.height
        // Only record divider drags (when total split height is unchanged), not window resizes.
        if abs(currentHeight - lastKnownSplitHeight) < 0.5 {
            activeSession?.savedSidebarSplitTopHeight = splitView.arrangedSubviews[0].frame.height
        } else {
            lastKnownSplitHeight = currentHeight
        }
    }

    private func enclosingVerticalStackSplitView() -> NSSplitView? {
        var current = superview
        while let view = current {
            if let splitView = view as? NSSplitView, !splitView.isVertical {
                return splitView
            }
            current = view.superview
        }
        return nil
    }
}

private struct BranchCommitsPane: View {
    let branch: BranchCommitContext
    let onSelectCommit: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(branch.branchName ?? "Commits")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let prURL = branch.repoLocation.pullRequestWebURL {
                    ExternalLinkIconButton(
                        url: prURL,
                        helpText: "Open \(branch.branchName ?? "PR") on GitHub"
                    )
                }
                Spacer(minLength: 4)
                Text("\(branch.commits.count)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))

            Divider()

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(branch.commits.enumerated()), id: \.element.id) { index, commit in
                            let isActive = commit.id == branch.activeCommitSHA
                            let isFirst = index == 0
                            let isLast = index == branch.commits.count - 1

                            CommitSidebarRow(
                                commit: commit,
                                isActive: isActive,
                                isFirst: isFirst,
                                isLast: isLast
                            )
                            .id(commit.id)
                            .contentShape(Rectangle())
                            .commitDescriptionHover(
                                id: "commit-row-\(commit.id)",
                                commit: commit,
                                webContext: branch.webContext
                            )
                            .onTapGesture {
                                CommitHoverPopupController.shared.dismiss()
                                onSelectCommit(commit.id)
                            }
                            .contextMenu {
                                if let webContext = branch.webContext,
                                   let commitURL = webContext.commitURL(forSHA: commit.id) {
                                    Button {
                                        CommitHoverPopupController.shared.dismiss()
                                        NSWorkspace.shared.open(commitURL)
                                    } label: {
                                        Label(
                                            "Open Commit on \(webContext.displayHostName)",
                                            systemImage: "arrow.up.right.square"
                                        )
                                    }

                                    Button {
                                        CommitHoverPopupController.shared.dismiss()
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(commitURL.absoluteString, forType: .string)
                                    } label: {
                                        Label("Copy Commit Link", systemImage: "link")
                                    }

                                    Divider()
                                }

                                Button {
                                    CommitHoverPopupController.shared.dismiss()
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(commit.id, forType: .string)
                                } label: {
                                    Label("Copy Full SHA", systemImage: "doc.on.doc")
                                }

                                Button {
                                    CommitHoverPopupController.shared.dismiss()
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(commit.shortHash, forType: .string)
                                } label: {
                                    Label("Copy Short SHA (\(commit.shortHash))", systemImage: "doc.on.doc")
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                }
                .onAppear {
                    proxy.scrollTo(branch.activeCommitSHA, anchor: .center)
                }
            }
        }
    }
}

private struct ExternalLinkIconButton: View {
    let url: URL
    let helpText: String

    @State private var isHovered = false

    var body: some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            Image(systemName: "arrow.up.right.square")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(isHovered ? Color.primary : Color.secondary)
                .padding(2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}

private struct CommitSidebarRow: View {
    let commit: CommitInfo
    let isActive: Bool
    let isFirst: Bool
    let isLast: Bool

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            // Subtle linear branch rail + node dot
            ZStack {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(isFirst ? Color.clear : Color.secondary.opacity(0.28))
                        .frame(width: 1.5)
                    Rectangle()
                        .fill(isLast ? Color.clear : Color.secondary.opacity(0.28))
                        .frame(width: 1.5)
                }
                Circle()
                    .fill(isActive ? Color.accentColor : Color.secondary.opacity(0.55))
                    .frame(width: isActive ? 8 : 5.5, height: isActive ? 8 : 5.5)
                    .overlay(
                        Circle()
                            .stroke(Color(nsColor: .windowBackgroundColor), lineWidth: isActive ? 1.5 : 0)
                    )
            }
            .frame(width: 12)

            VStack(alignment: .leading, spacing: 2) {
                Text(commit.subject)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    Text(commit.shortHash)
                        .font(.system(size: 10, design: .monospaced))
                    if !commit.author.isEmpty {
                        Text("·")
                            .font(.system(size: 10))
                        Text(commit.author)
                            .font(.system(size: 10))
                            .truncationMode(.tail)
                    }
                }
                .foregroundStyle(isActive ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.75))
                .lineLimit(1)
            }
            .padding(.vertical, 4)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .background(
            isActive
                ? Color.accentColor.opacity(0.14)
                : (isHovered ? Color.primary.opacity(0.05) : Color.clear),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Settings Popover

private struct SettingsPopoverView: View {
    @Bindable var state: UDiffAppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Viewer Settings")
                .font(.headline)

            Stepper(value: $state.contextLines, in: 0...50) {
                HStack {
                    Text("Context lines")
                    Spacer()
                    Text("\(state.contextLines)")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Text("Font size")
                Slider(value: $state.fontSize, in: 9...16, step: 0.5)
                Text(String(format: "%.1f", state.fontSize))
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 30, alignment: .trailing)
            }
        }
        .padding(16)
        .frame(width: 260)
    }
}

// MARK: - Open Diff Sheet

private struct OpenDiffSheet: View {
    @Bindable var state: UDiffAppState
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable {
        case localGit = "Local Git"
        case githubPR = "GitHub PR"
        case remoteGit = "Remote Git"
        case patchFile = "Patch File"
    }

    @State private var mode: Mode = .localGit
    @State private var repoPath: String = FileManager.default.currentDirectoryPath
    @State private var revSpec: String = ""
    @State private var prReference: String = ""
    @State private var prRepo: String = ""
    @State private var remoteURL: String = ""
    @State private var remoteRev: String = ""
    @State private var patchPath: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Open Diff")
                .font(.headline)

            Picker("Source", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            switch mode {
            case .localGit:
                VStack(alignment: .leading, spacing: 8) {
                    Text("Repository Path").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("/path/to/repo", text: $repoPath)
                            .textFieldStyle(.roundedBorder)
                        Button("Browse…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK, let url = panel.url {
                                repoPath = url.path
                            }
                        }
                    }

                    Text("Commit or Range (optional — leave blank for working tree / HEAD)")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("e.g. HEAD~3..HEAD, main..feature, or abc1234", text: $revSpec)
                        .textFieldStyle(.roundedBorder)
                }

            case .githubPR:
                VStack(alignment: .leading, spacing: 8) {
                    Text("Pull Request URL, owner/repo#number, or PR Number")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("https://github.com/owner/repo/pull/123 or owner/repo#123", text: $prReference)
                        .textFieldStyle(.roundedBorder)

                    Text("Repository (optional — only needed for bare PR numbers)")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("owner/repo or /path/to/local/repo", text: $prRepo)
                        .textFieldStyle(.roundedBorder)

                    Text("Uses your authenticated `gh` CLI credentials and lists each PR commit individually.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

            case .remoteGit:
                VStack(alignment: .leading, spacing: 8) {
                    Text("Remote Git URL or GitHub Commit/Compare URL").font(.caption).foregroundStyle(.secondary)
                    TextField("https://github.com/owner/repo or .../commit/sha", text: $remoteURL)
                        .textFieldStyle(.roundedBorder)

                    Text("Commit or Range (optional if embedded in URL)").font(.caption).foregroundStyle(.secondary)
                    TextField("e.g. main..feature or HEAD~1..HEAD", text: $remoteRev)
                        .textFieldStyle(.roundedBorder)
                }

            case .patchFile:
                VStack(alignment: .leading, spacing: 8) {
                    Text(".diff or .patch File Path").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("/path/to/changes.patch", text: $patchPath)
                            .textFieldStyle(.roundedBorder)
                        Button("Browse…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = true
                            panel.canChooseDirectories = false
                            if panel.runModal() == .OK, let url = panel.url {
                                patchPath = url.path
                            }
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
                Button("Open") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [])
                .disabled(isOpenDisabled)
            }
            .padding(.top, 6)
        }
        .padding(20)
        .frame(width: 500)
    }

    private var isOpenDisabled: Bool {
        guard mode == .githubPR else { return false }
        let trimmedRef = prReference.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRef.isEmpty { return true }
        let numPart = trimmedRef.hasPrefix("#") ? String(trimmedRef.dropFirst()) : trimmedRef
        if Int(numPart) != nil && prRepo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    private func submit() {
        switch mode {
        case .localGit:
            state.open(source: .gitLocal(
                repoPath: repoPath,
                revSpec: revSpec.isEmpty ? nil : revSpec
            ))
        case .githubPR:
            let trimmedRepo = prRepo.trimmingCharacters(in: .whitespacesAndNewlines)
            state.open(source: .githubPR(
                reference: prReference.trimmingCharacters(in: .whitespacesAndNewlines),
                repo: trimmedRepo.isEmpty ? nil : trimmedRepo
            ))
        case .remoteGit:
            state.open(source: .gitRemote(
                url: remoteURL,
                revSpec: remoteRev.isEmpty ? nil : remoteRev
            ))
        case .patchFile:
            state.open(source: .patchFile(path: patchPath))
        }
        dismiss()
    }
}
