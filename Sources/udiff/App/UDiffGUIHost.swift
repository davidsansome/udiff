import AppKit
import SwiftUI
import UDiffCore

@MainActor
final class UDiffAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let state = UDiffAppState()
    private var window: NSWindow?
    private var ipcServer: IPCServer?
    private let initialRequest: IPCRequest?
    private var hasFinishedLaunching = false
    private let isIsolatedBackground = ProcessInfo.processInfo.environment["UDIFF_BACKGROUND"] == "1"
    private var shouldRunIPCServer: Bool { !isIsolatedBackground || IPCPaths.hasCustomSocket }
    private var pendingBackgroundLaunch = ProcessInfo.processInfo.environment["UDIFF_BACKGROUND"] == "1"

    init(initialRequest: IPCRequest? = nil) {
        self.initialRequest = initialRequest
        super.init()
    }

    /// Starts the IPC server and any initial diff load *before* `NSApplication.run()`
    /// so CLI requests connect immediately and `DiffLoader.load` overlaps with AppKit/SwiftUI startup.
    func startEarlyServices() {
        if shouldRunIPCServer {
            startIPCServer()
        }
        if let req = initialRequest {
            state.open(
                source: req.source,
                title: req.title,
                contextLines: req.contextLines,
                waitForReview: req.waitForReview,
                requestID: req.id
            )
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hasFinishedLaunching = true
        NSApp.setActivationPolicy(.regular)
        if ProcessInfo.processInfo.environment["UDIFF_SCROLL_PROFILE"] == "1" {
            ScrollProfiler.shared.start()
        }
        if ipcServer == nil && shouldRunIPCServer {
            startIPCServer()
        }
        setupMenuBar()
        state.onRequestWindowClose = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.state.sessions.isEmpty, !self.state.hasInFlightOpens else { return }
                self.ipcServer?.stop()
                self.ipcServer = nil
                self.window?.close()
                NSApp.terminate(nil)
            }
        }
        createAndShowMainWindow()

        // Pre-warm remaining Tree-sitter queries lazily after startup settles so they don't compete with initial load
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 0.6) {
            for lang in DiffLanguage.allCases where lang != .plainText {
                _ = TreeSitterEngine.shared.highlightQuery(for: lang)
            }
        }

        if pendingBackgroundLaunch {
            pendingBackgroundLaunch = false
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === window {
            window = nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.finishAllWaitingSessions()
        ipcServer?.stop()
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        for file in filenames {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: file, isDirectory: &isDir), isDir.boolValue {
                state.open(source: .gitLocal(repoPath: file, revSpec: nil))
            } else {
                state.open(source: .patchFile(path: file))
            }
        }
        bringToFront()
        sender.reply(toOpenOrPrint: .success)
    }

    private func createAndShowMainWindow() {
        let rootView = MainWindowView(state: state)
        let hosting = NSHostingController(rootView: rootView)

        let win = NSWindow(contentViewController: hosting)
        win.isReleasedWhenClosed = false
        win.title = "μdiff"
        win.acceptsMouseMovedEvents = true
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.titlebarAppearsTransparent = false
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 940)
        win.setFrame(screenFrame, display: true)
        win.delegate = self
        if pendingBackgroundLaunch {
            win.orderBack(nil)
        } else {
            win.makeKeyAndOrderFront(nil)
        }
        self.window = win
    }

    private func bringToFront() {
        if ipcServer == nil && shouldRunIPCServer {
            startIPCServer()
        }
        if window == nil {
            createAndShowMainWindow()
        }
        if pendingBackgroundLaunch || isIsolatedBackground {
            window?.orderBack(nil)
        } else {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func startIPCServer() {
        let appState = self.state
        let server = IPCServer { [weak self] request, reply in
            // Kick off DiffLoader.load immediately on this background IPC thread (no @MainActor hop first!)
            UDiffAppState.openFromBackground(
                appState: appState,
                source: request.source,
                title: request.title,
                contextLines: request.contextLines,
                waitForReview: request.waitForReview,
                requestID: request.id,
                onActivate: { [weak self] in
                    guard let self, self.hasFinishedLaunching else { return }
                    self.bringToFront()
                },
                completion: reply
            )
        }
        do {
            try server.start()
            self.ipcServer = server
        } catch IPCError.alreadyRunning {
            // Another GUI instance already owns the IPC socket. If this instance was launched
            // with no initial diff (e.g. a concurrent cold-start launch), exit cleanly instead
            // of opening a duplicate empty window.
            if initialRequest == nil && !hasFinishedLaunching {
                exit(0)
            }
            fputs("μdiff: warning: IPC server already owned by another instance.\n", stderr)
        } catch {
            fputs("μdiff: warning: IPC server failed to start: \(error.localizedDescription)\n", stderr)
        }
    }

    private func setupMenuBar() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About μdiff", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Hide μdiff", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit μdiff", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        // File Menu
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        let openItem = NSMenuItem(title: "Open Diff…", action: #selector(openDiffAction), keyEquivalent: "o")
        openItem.target = self
        fileMenu.addItem(openItem)
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu

        // Edit Menu (enables standard copy/paste/select-all in TextEditor & TextFields)
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(NSMenuItem.separator())

        let findSubmenuItem = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        let findSubmenu = NSMenu(title: "Find")
        let findItem = NSMenuItem(title: "Find…", action: #selector(findAction), keyEquivalent: "f")
        findItem.target = self
        findSubmenu.addItem(findItem)
        let findNextItem = NSMenuItem(title: "Find Next", action: #selector(findNextAction), keyEquivalent: "g")
        findNextItem.target = self
        findSubmenu.addItem(findNextItem)
        let findPrevItem = NSMenuItem(title: "Find Previous", action: #selector(findPreviousAction), keyEquivalent: "G")
        findPrevItem.target = self
        findSubmenu.addItem(findPrevItem)
        findSubmenuItem.submenu = findSubmenu
        editMenu.addItem(findSubmenuItem)

        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func openDiffAction() {
        state.showOpenSheet = true
    }

    @objc private func findAction() {
        guard !state.showOpenSheet,
              let session = state.activeSession,
              !session.document.files.isEmpty else { return }
        state.findController.openFind()
    }

    @objc private func findNextAction() {
        guard !state.showOpenSheet,
              let session = state.activeSession,
              !session.document.files.isEmpty else { return }
        state.findController.findNext()
    }

    @objc private func findPreviousAction() {
        guard !state.showOpenSheet,
              let session = state.activeSession,
              !session.document.files.isEmpty else { return }
        state.findController.findPrevious()
    }
}

@MainActor
enum UDiffGUIHost {
    private static var retainedDelegate: UDiffAppDelegate?

    static func run(initialRequest: IPCRequest? = nil) {
        let app = NSApplication.shared
        let delegate = UDiffAppDelegate(initialRequest: initialRequest)
        retainedDelegate = delegate
        delegate.startEarlyServices()
        app.delegate = delegate
        app.run()
    }
}
