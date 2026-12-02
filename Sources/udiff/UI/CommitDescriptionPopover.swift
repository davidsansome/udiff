import AppKit
import SwiftUI
import UDiffCore

// MARK: - Commit Description Card View

private struct CommitDescriptionCardView: View {
    let commit: CommitInfo
    let commitURL: URL?
    let providerName: String
    let attributedSubject: AttributedString
    let attributedBody: AttributedString?
    let scrollableBody: Bool
    let onHoverChange: (Bool) -> Void

    static let cardWidth: CGFloat = 420
    static let maxCardHeight: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Metadata header: short hash (+ copy button), author, date
            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    CommitHashBadge(
                        shortHash: commit.shortHash,
                        url: commitURL,
                        providerName: providerName
                    )
                    CopySHAButton(sha: commit.id)
                }

                if !commit.author.isEmpty {
                    Text(commit.author)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                if !commit.date.isEmpty {
                    Text(commit.date)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            // Full untruncated subject (with clickable URLs / issue refs)
            Text(attributedSubject)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            // Full commit body (if present)
            if let attributedBody {
                Divider()
                    .opacity(0.6)

                if scrollableBody {
                    ScrollView(.vertical, showsIndicators: true) {
                        bodyText(attributedBody)
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    bodyText(attributedBody)
                }
            }
        }
        .padding(12)
        .frame(width: Self.cardWidth, alignment: .leading)
        .background(VisualEffectBackground(material: .popover, blendingMode: .behindWindow))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .environment(\.openURL, OpenURLAction { url in
            NSWorkspace.shared.open(url)
            return .handled
        })
        .onHover { hovering in
            onHoverChange(hovering)
        }
    }

    private func bodyText(_ text: AttributedString) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.primary.opacity(0.9))
            .lineSpacing(2.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }

    static func linkifiedAttributedString(_ text: String, webContext: RepoWebContext?) -> AttributedString {
        var attributed = AttributedString(text)
        let links = CommitMessageLinkifier.detectLinks(in: text, webContext: webContext)
        for item in links {
            guard let swiftRange = Range(item.range, in: text),
                  let lower = AttributedString.Index(swiftRange.lowerBound, within: attributed),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: attributed) else {
                continue
            }
            attributed[lower..<upper].link = item.url
            attributed[lower..<upper].foregroundColor = .accentColor
        }
        return attributed
    }
}

private struct CommitHashBadge: View {
    let shortHash: String
    let url: URL?
    let providerName: String

    @State private var isHovered = false

    var body: some View {
        if let url {
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                HStack(spacing: 3) {
                    Text(shortHash)
                        .underline(isHovered)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .opacity(isHovered ? 1.0 : 0.7)
                }
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    Color.accentColor.opacity(isHovered ? 0.2 : 0.12),
                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHovered = hovering
            }
            .help("Open commit on \(providerName)")
            .accessibilityLabel("Open commit \(shortHash) on \(providerName)")
        } else {
            Text(shortHash)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .textSelection(.enabled)
        }
    }
}

private struct CopySHAButton: View {
    let sha: String

    @State private var isHovered = false
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(sha, forType: .string)
            copied = true
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled else { return }
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(copied ? Color.green : (isHovered ? Color.primary : Color.secondary))
                .frame(width: 18, height: 18)
                .background(
                    isHovered ? Color.primary.opacity(0.08) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
        .help(copied ? "Copied!" : "Copy full commit SHA")
        .accessibilityLabel("Copy full commit SHA")
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

// MARK: - Non-Activating Floating Hover Panel Controller

private final class HoverCommitPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class CommitHoverPopupController {
    static let shared = CommitHoverPopupController()

    private var panel: HoverCommitPanel?
    private weak var anchorWindow: NSWindow?
    private var currentAnchorID: String?
    private var pendingAnchorID: String?
    private var isHoveredOnPanel = false
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        // Reset controller state (not just visual visibility) when app resigns active
        observers.append(
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.dismiss()
                }
            }
        )
        let windowDismissNotifications: [Notification.Name] = [
            NSWindow.willCloseNotification,
            NSWindow.willMoveNotification,
            NSWindow.willStartLiveResizeNotification
        ]
        for name in windowDismissNotifications {
            observers.append(
                center.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] notification in
                    let win = notification.object as? NSWindow
                    MainActor.assumeIsolated {
                        guard let self, let win else { return }
                        if win === self.anchorWindow {
                            self.dismiss()
                        }
                    }
                }
            )
        }
    }

    func hoverChanged(
        anchorID: String,
        commit: CommitInfo,
        webContext: RepoWebContext?,
        isHovering: Bool,
        anchorView: NSView?
    ) {
        if isHovering {
            if currentAnchorID == anchorID {
                hideTask?.cancel()
                hideTask = nil
                if panel?.isVisible == true {
                    return
                }
            }

            showTask?.cancel()
            pendingAnchorID = anchorID

            let delayMs = (panel?.isVisible == true) ? 60 : 320
            showTask = Task { @MainActor [weak self, weak anchorView] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled,
                      let self,
                      self.pendingAnchorID == anchorID,
                      let view = anchorView,
                      view.window != nil else { return }
                self.show(anchorID: anchorID, commit: commit, webContext: webContext, anchorView: view)
            }
        } else {
            if pendingAnchorID == anchorID {
                showTask?.cancel()
                showTask = nil
                pendingAnchorID = nil
                if panel?.isVisible == true, !isHoveredOnPanel, let activeID = currentAnchorID {
                    scheduleHide(forAnchorID: activeID, delayMs: 180)
                }
            }
            if currentAnchorID == anchorID {
                scheduleHide(forAnchorID: anchorID, delayMs: 180)
            }
        }
    }

    func dismiss(ifAnchorID anchorID: String? = nil) {
        if let anchorID {
            if pendingAnchorID == anchorID {
                showTask?.cancel()
                showTask = nil
                pendingAnchorID = nil
            }
            guard currentAnchorID == anchorID else { return }
        } else {
            showTask?.cancel()
            showTask = nil
            pendingAnchorID = nil
        }

        hideTask?.cancel()
        hideTask = nil
        currentAnchorID = nil
        anchorWindow = nil
        isHoveredOnPanel = false
        panel?.orderOut(nil)
    }

    private func panelHoverChanged(_ hovering: Bool) {
        isHoveredOnPanel = hovering
        if hovering {
            hideTask?.cancel()
            hideTask = nil
        } else if let activeID = currentAnchorID {
            scheduleHide(forAnchorID: activeID, delayMs: 150)
        }
    }

    private func scheduleHide(forAnchorID expectedAnchorID: String, delayMs: Int) {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled,
                  let self,
                  self.currentAnchorID == expectedAnchorID,
                  !self.isHoveredOnPanel else { return }
            self.currentAnchorID = nil
            self.anchorWindow = nil
            self.panel?.orderOut(nil)
        }
    }

    private func show(anchorID: String, commit: CommitInfo, webContext: RepoWebContext?, anchorView: NSView) {
        guard let parentWindow = anchorView.window else { return }

        hideTask?.cancel()
        hideTask = nil

        let panel = ensurePanel()
        anchorWindow = parentWindow
        currentAnchorID = anchorID
        pendingAnchorID = nil
        isHoveredOnPanel = false

        let width = CommitDescriptionCardView.cardWidth
        let maxHeight = CommitDescriptionCardView.maxCardHeight
        let commitURL = webContext?.commitURL(forSHA: commit.id)
        let providerName = webContext?.displayHostName ?? "Browser"
        let attributedSubject = CommitDescriptionCardView.linkifiedAttributedString(commit.subject, webContext: webContext)
        let formattedBody = commit.formattedBody
        let attributedBody: AttributedString? = formattedBody.isEmpty
            ? nil
            : CommitDescriptionCardView.linkifiedAttributedString(formattedBody, webContext: webContext)

        // Measure natural height with an explicit width constraint before turning off NSHostingView sizing
        let unclippedView = CommitDescriptionCardView(
            commit: commit,
            commitURL: commitURL,
            providerName: providerName,
            attributedSubject: attributedSubject,
            attributedBody: attributedBody,
            scrollableBody: false,
            onHoverChange: { [weak self] hovering in
                self?.panelHoverChanged(hovering)
            }
        )
        let naturalSize = NSHostingController(rootView: unclippedView)
            .sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude))

        let needsScroll = naturalSize.height > maxHeight
        let finalHeight = needsScroll ? maxHeight : max(naturalSize.height, 44)
        let finalView = needsScroll
            ? CommitDescriptionCardView(
                commit: commit,
                commitURL: commitURL,
                providerName: providerName,
                attributedSubject: attributedSubject,
                attributedBody: attributedBody,
                scrollableBody: true,
                onHoverChange: { [weak self] hovering in
                    self?.panelHoverChanged(hovering)
                }
            )
            : unclippedView

        let popupSize = NSSize(width: width, height: ceil(finalHeight))
        let hosting = NSHostingView(rootView: finalView)
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.frame = NSRect(origin: .zero, size: popupSize)
        panel.contentView = hosting

        // Position trailing to the hovered view, clamped inside the active screen's visible frame
        let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreenRect = parentWindow.convertToScreen(rectInWindow)
        let screenFrame = (parentWindow.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let gap: CGFloat = 8
        let margin: CGFloat = 8

        var x = anchorScreenRect.maxX + gap
        if x + popupSize.width > screenFrame.maxX - margin {
            let leftX = anchorScreenRect.minX - popupSize.width - gap
            if leftX >= screenFrame.minX + margin {
                x = leftX
            } else {
                x = max(screenFrame.minX + margin, screenFrame.maxX - popupSize.width - margin)
            }
        }

        var y = anchorScreenRect.maxY - popupSize.height
        if y < screenFrame.minY + margin {
            y = screenFrame.minY + margin
        }
        if y + popupSize.height > screenFrame.maxY - margin {
            y = screenFrame.maxY - popupSize.height - margin
        }

        panel.setFrame(NSRect(origin: NSPoint(x: round(x), y: round(y)), size: popupSize), display: true)
        panel.orderFront(nil)
    }

    private func ensurePanel() -> HoverCommitPanel {
        if let panel { return panel }
        let p = HoverCommitPanel(
            contentRect: NSRect(x: 0, y: 0, width: CommitDescriptionCardView.cardWidth, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = true
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        self.panel = p
        return p
    }
}

// MARK: - SwiftUI Hover Modifier & Anchor

private final class WeakNSViewBox {
    weak var view: NSView?
}

private final class PassthroughAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private struct HoverAnchorRepresentable: NSViewRepresentable {
    let box: WeakNSViewBox

    func makeNSView(context: Context) -> PassthroughAnchorNSView {
        let view = PassthroughAnchorNSView(frame: .zero)
        box.view = view
        return view
    }

    func updateNSView(_ nsView: PassthroughAnchorNSView, context: Context) {
        box.view = nsView
    }
}

private struct CommitDescriptionHoverModifier: ViewModifier {
    let id: String
    let commit: CommitInfo?
    let webContext: RepoWebContext?

    @State private var anchorBox = WeakNSViewBox()

    func body(content: Content) -> some View {
        content
            .background(HoverAnchorRepresentable(box: anchorBox))
            .onHover { hovering in
                guard let commit else {
                    if !hovering {
                        CommitHoverPopupController.shared.dismiss(ifAnchorID: id)
                    }
                    return
                }
                CommitHoverPopupController.shared.hoverChanged(
                    anchorID: id,
                    commit: commit,
                    webContext: webContext,
                    isHovering: hovering,
                    anchorView: anchorBox.view
                )
            }
            .onChange(of: id) { oldID, _ in
                CommitHoverPopupController.shared.dismiss(ifAnchorID: oldID)
            }
            .onDisappear {
                CommitHoverPopupController.shared.dismiss(ifAnchorID: id)
            }
    }
}

extension View {
    func commitDescriptionHover(
        id: String,
        commit: CommitInfo?,
        webContext: RepoWebContext? = nil
    ) -> some View {
        modifier(CommitDescriptionHoverModifier(id: id, commit: commit, webContext: webContext))
    }
}
