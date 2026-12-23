import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import ucrt
import WinSDK
#endif
import UDiffCore

// MARK: - CLI Argument Parsing

struct CLIOptions {
    var mode: Mode = .cli
    var repo: String?
    var pr: String?
    var title: String?
    var contextLines: Int?
    var waitForReview: Bool = false
    var outputFormat: OutputFormat = .markdown
    var positional: [String] = []

    enum Mode {
        case cli
        case app
        case mcp
        case profile
        case help
        case version
    }

    enum OutputFormat: String {
        case markdown
        case json
    }

    static func parse(_ args: [String]) -> CLIOptions {
        var opts = CLIOptions()
        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--mcp":
                opts.mode = .mcp
            case "--app":
                opts.mode = .app
            case "--profile":
                opts.mode = .profile
            case "-h", "--help":
                opts.mode = .help
            case "-v", "--version":
                opts.mode = .version
            case "-w", "--wait":
                opts.waitForReview = true
            case "-r", "--repo":
                guard i + 1 < args.count else {
                    fputs("μdiff error: \(arg) requires a value\n", stderr)
                    exit(2)
                }
                opts.repo = args[i + 1]
                i += 1
            case "--pr":
                guard i + 1 < args.count else {
                    fputs("μdiff error: \(arg) requires a PR URL, number, or owner/repo#number\n", stderr)
                    exit(2)
                }
                opts.pr = args[i + 1]
                i += 1
            case "-t", "--title":
                guard i + 1 < args.count else {
                    fputs("μdiff error: \(arg) requires a value\n", stderr)
                    exit(2)
                }
                opts.title = args[i + 1]
                i += 1
            case "-c", "--context":
                guard i + 1 < args.count, let n = Int(args[i + 1]) else {
                    fputs("μdiff error: \(arg) requires an integer value\n", stderr)
                    exit(2)
                }
                opts.contextLines = n
                i += 1
            case "--format":
                guard i + 1 < args.count else {
                    fputs("μdiff error: --format requires 'md', 'markdown', or 'json'\n", stderr)
                    exit(2)
                }
                let raw = args[i + 1].lowercased()
                if raw == "md" || raw == "markdown" {
                    opts.outputFormat = .markdown
                } else if raw == "json" {
                    opts.outputFormat = .json
                } else {
                    fputs("μdiff error: unsupported format '\(args[i + 1])' (use 'md' or 'json')\n", stderr)
                    exit(2)
                }
                i += 1
            default:
                // Ignore macOS LaunchServices -psn_* argument when launched via .app bundle
                if arg.hasPrefix("-psn_") {
                    opts.mode = .app
                } else if arg.hasPrefix("-") && arg != "-" {
                    fputs("μdiff error: unknown option '\(arg)'. Run 'μdiff --help' for usage.\n", stderr)
                    exit(2)
                } else {
                    opts.positional.append(arg)
                }
            }
            i += 1
        }
        return opts
    }
}

// MARK: - App Launcher & IPC Dispatch

func dispatchToRunningOrNewApp(_ request: IPCRequest) throws -> IPCResponse {
    // Fast path: try sending directly in a single socket connect (avoids extra isServerRunning round-trip)
    do {
        return try IPCClient.send(request)
    } catch IPCError.connectFailed {
        // App is not running yet — launch it and wait for the IPC socket
    }

    let launch = try launchGUIAppInBackground()
    let start = Date()
    let deadline = start.addingTimeInterval(12.0)
    var triedDirectFallback = !launch.usedOpen
    var attempts = 0

    while Date() < deadline {
        do {
            return try IPCClient.send(request)
        } catch IPCError.connectFailed {
            attempts += 1
            if !triedDirectFallback && Date().timeIntervalSince(start) >= 3.0 {
                triedDirectFallback = true
                try? launchGUIAppDirectly(binaryPath: launch.fallbackBinaryPath)
            }
            // Tight 10ms polling for the first 500ms, then 50ms backoff
            Thread.sleep(forTimeInterval: attempts < 50 ? 0.01 : 0.05)
        }
    }
    return try IPCClient.send(request)
}

#if os(Windows)
/// The GUI is a separate windowed executable that ships next to this console one.
private func guiExecutablePath() -> String {
    if let override = ProcessInfo.processInfo.environment["UDIFF_GUI"], !override.isEmpty {
        return override
    }
    let cli = UDiffPlatform.executablePath() ?? CommandLine.arguments[0]
    return URL(fileURLWithPath: cli).resolvingSymlinksInPath()
        .deletingLastPathComponent().appendingPathComponent("udiff-gui.exe").path
}

private func launchGUIAppDirectly(binaryPath: String) throws {
    let nativePath = binaryPath.replacingOccurrences(of: "/", with: "\\")
    guard FileManager.default.fileExists(atPath: nativePath) else {
        throw DiffLoadError.fileNotFound(nativePath)
    }

    func launch(flags: DWORD) -> Bool {
        var startup = STARTUPINFOW()
        startup.cb = DWORD(MemoryLayout<STARTUPINFOW>.size)
        var process = PROCESS_INFORMATION()
        var commandLine = Array("\"\(nativePath)\"".utf16) + [0]
        let started = nativePath.withCString(encodedAs: UTF16.self) { path in
            // No handle inheritance: a GUI holding our stdout pipe would leave whoever is
            // capturing this command's output (an agent, `git | udiff -`) waiting for EOF.
            CreateProcessW(path, &commandLine, nil, nil, false, flags, nil, nil, &startup, &process)
        }
        if started {
            // Let the new window come to the front even though this console isn't a GUI process.
            _ = AllowSetForegroundWindow(process.dwProcessId)
            CloseHandle(process.hThread)
            CloseHandle(process.hProcess)
        }
        return started
    }

    // Break away from the caller's job object when permitted, so the window outlives an agent's shell.
    let base = DWORD(DETACHED_PROCESS) | DWORD(CREATE_NEW_PROCESS_GROUP)
    guard launch(flags: base | DWORD(CREATE_BREAKAWAY_FROM_JOB)) || launch(flags: base) else {
        throw IPCError.connectFailed(Int32(bitPattern: GetLastError()))
    }
}

private func launchGUIAppInBackground() throws -> (usedOpen: Bool, fallbackBinaryPath: String) {
    let path = guiExecutablePath()
    try launchGUIAppDirectly(binaryPath: path)
    return (usedOpen: false, fallbackBinaryPath: path)
}
#else
private func resolveGUIAppTargets() -> (appBundlePath: String?, binaryPath: String) {
    let execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
    let resolvedExec = URL(fileURLWithPath: execPath).resolvingSymlinksInPath().path
    let fm = FileManager.default

    // 1. If we are inside a .app bundle that still exists on disk, prefer that bundle
    if let appRange = resolvedExec.range(of: ".app/Contents/MacOS/") {
        let appBundlePath = String(resolvedExec[..<appRange.lowerBound]) + ".app"
        if fm.fileExists(atPath: appBundlePath) {
            return (appBundlePath, resolvedExec)
        }
    }

    // When running a non-bundled binary with an isolated test socket, launch that exact binary
    // instead of spawning an installed /Applications/μdiff.app copy.
    if IPCPaths.hasCustomSocket {
        return (nil, resolvedExec)
    }

    // 2. Check /Applications/μdiff.app (or legacy /Applications/udiff.app) if installed
    for installedApp in ["/Applications/μdiff.app", "/Applications/udiff.app"] {
        let bundledBinary = "\(installedApp)/Contents/MacOS/udiff"
        if fm.fileExists(atPath: installedApp), fm.isExecutableFile(atPath: bundledBinary) {
            return (installedApp, bundledBinary)
        }
    }

    // 3. Fallback: this exact binary
    return (nil, resolvedExec)
}

private func launchAppBundleViaOpen(_ appBundlePath: String) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    var args: [String] = []
    let env = ProcessInfo.processInfo.environment
    if env["UDIFF_BACKGROUND"] == "1" {
        args.append("-g")
        args.append(contentsOf: ["--env", "UDIFF_BACKGROUND=1"])
    }
    if let customSocket = IPCPaths.customSocketPath {
        args.append(contentsOf: ["--env", "UDIFF_IPC_SOCKET=\(customSocket)"])
    }
    args.append(contentsOf: ["-a", appBundlePath, "--args", "--app"])
    process.arguments = args
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice

    let exitSem = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in
        exitSem.signal()
    }

    do {
        try process.run()
    } catch {
        return false
    }

    if exitSem.wait(timeout: .now() + 3.0) == .timedOut {
        if process.isRunning {
            process.terminate()
        }
        return false
    }
    return process.terminationStatus == 0
}

private func launchGUIAppDirectly(binaryPath: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: binaryPath)
    process.arguments = ["--app"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
}

private func launchGUIAppInBackground() throws -> (usedOpen: Bool, fallbackBinaryPath: String) {
    let targets = resolveGUIAppTargets()
    if let appBundlePath = targets.appBundlePath {
        if launchAppBundleViaOpen(appBundlePath) {
            return (usedOpen: true, fallbackBinaryPath: targets.binaryPath)
        }
        // `open -a` failed or timed out (e.g. LaunchServices error or restricted session) —
        // immediately fall back to launching the bundled executable directly in `--app` mode.
    }
    try launchGUIAppDirectly(binaryPath: targets.binaryPath)
    return (usedOpen: false, fallbackBinaryPath: targets.binaryPath)
}

#endif

func resolveSourceSpec(from opts: CLIOptions) throws -> DiffSourceSpec {
    let cwd = FileManager.default.currentDirectoryPath

    // Explicit --pr mode (GitHub pull request using `gh` CLI credentials)
    if let pr = opts.pr {
        let resolvedRepo: String?
        if let repo = opts.repo {
            let candidatePath = resolvePath(repo, relativeTo: cwd)
            var isDir: ObjCBool = false
            if !isRemoteURL(repo),
               FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDir),
               isDir.boolValue {
                resolvedRepo = candidatePath
            } else {
                resolvedRepo = repo
            }
        } else {
            resolvedRepo = cwd
        }
        return .githubPR(reference: pr, repo: resolvedRepo)
    }

    // Explicit --repo
    if let repo = opts.repo {
        let rev = opts.positional.first
        if isRemoteURL(repo) {
            if rev == nil, GitHubPRLoader.parseURL(repo) != nil {
                return .githubPR(reference: repo, repo: nil)
            }
            return .gitRemote(url: repo, revSpec: rev)
        }
        return .gitLocal(repoPath: resolvePath(repo, relativeTo: cwd), revSpec: rev)
    }

    guard let first = opts.positional.first else {
        // No positional arg: open current git repo working tree / HEAD
        return .gitLocal(repoPath: cwd, revSpec: nil)
    }

    // Stdin unified diff: `git diff | udiff -`
    if first == "-" {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        return .rawDiff(text: text, title: opts.title ?? "Stdin Diff")
    }

    // Remote URL (GitHub PR, GitHub/GitLab commit/compare, remote git repo, or remote .diff/.patch)
    if isRemoteURL(first) {
        let rev = opts.positional.count > 1 ? opts.positional[1] : nil
        if rev == nil, GitHubPRLoader.parseURL(first) != nil {
            return .githubPR(reference: first, repo: nil)
        }
        return .gitRemote(url: first, revSpec: rev)
    }

    // Existing file or directory on disk
    let candidatePath = resolvePath(first, relativeTo: cwd)
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDir) {
        if isDir.boolValue {
            let rev = opts.positional.count > 1 ? opts.positional[1] : nil
            return .gitLocal(repoPath: candidatePath, revSpec: rev)
        } else {
            return .patchFile(path: candidatePath)
        }
    }

    // Otherwise treat positional arg as a git commit / range in cwd (e.g. `udiff HEAD~3..HEAD`)
    return .gitLocal(repoPath: cwd, revSpec: first)
}

func isRemoteURL(_ value: String) -> Bool {
    value.hasPrefix("http://") || value.hasPrefix("https://")
        || value.hasPrefix("git@") || value.hasPrefix("ssh://")
}

func resolvePath(_ path: String, relativeTo cwd: String) -> String {
    UDiffPlatform.resolvePath(path, relativeTo: cwd)
}

func printUsage() {
    #if os(Windows)
    let platform = "Windows"
    #else
    let platform = "macOS"
    #endif
    let usage = """
    μdiff \(UDiffVersion.current) — Lightweight native \(platform) side-by-side diff viewer

    USAGE:
      μdiff                                   Open working tree (or HEAD) of current git repo
      μdiff <commit | rev1..rev2>             Open commit or commit range in current git repo
      μdiff <file.diff | file.patch>          Open a .diff or .patch file
      μdiff <remote-url> [rev]                Open a remote git repo or GitHub commit/compare/PR URL
      μdiff --pr <url | #num | owner/repo#N>  Open a GitHub pull request's commits via `gh` CLI
      git diff | μdiff -                      Open a unified diff piped from stdin

    OPTIONS:
      -r, --repo <path|url>    Local git repo path or remote git URL (or owner/repo with --pr)
          --pr <ref>           GitHub PR URL, number, or owner/repo#number (uses `gh` credentials)
      -t, --title <title>      Custom window/tab title
      -c, --context <N>        Number of context lines around changes (default: 6)
      -w, --wait               Wait for user to submit inline review comments, then print them
          --format <md|json>   Output format for --wait review comments (default: markdown)
          --app                Launch the native \(platform) GUI app directly
          --mcp                Run as a stdio MCP server (for Antigravity / Claude Code)
      -v, --version            Show version
      -h, --help               Show this help
    """
    print(usage)
}

// MARK: - Main Entry Point

#if os(Windows)
UDiffPlatform.configureStandardIO()
#endif

let options = CLIOptions.parse(CommandLine.arguments)

// Detect Finder / LaunchServices launch explicitly via LSEnvironment (not isatty,
// since agents like Antigravity and Claude Code run CLI commands without a TTY).
// Guard against inherited UDIFF_LS_LAUNCH hijacking any explicit CLI invocation (e.g. `udiff --wait`).
let hasCLIArguments = CommandLine.arguments.dropFirst().contains { !$0.hasPrefix("-psn_") }
let launchedByFinder = ProcessInfo.processInfo.environment["UDIFF_LS_LAUNCH"] == "1"
    && options.mode == .cli
    && !hasCLIArguments

if options.mode == .help {
    printUsage()
    exit(0)
}

if options.mode == .version {
    print("μdiff \(UDiffVersion.current)")
    exit(0)
}

if options.mode == .profile {
    do {
        let source = try resolveSourceSpec(from: options)
        let t0 = CFAbsoluteTimeGetCurrent()
        let doc = try DiffLoader.load(source: source, customTitle: options.title)
        let tLoad = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        print(String(format: "DiffLoader.load: %.1f ms (%d files, +%d -%d)", tLoad, doc.files.count, doc.totalAdded, doc.totalDeleted))

        var totalHL = 0.0
        for file in doc.files {
            let t1 = CFAbsoluteTimeGetCurrent()
            let items = SideBySideBuilder.buildDisplayItems(for: file, contextLines: options.contextLines ?? 6)
            let tItems = (CFAbsoluteTimeGetCurrent() - t1) * 1000

            let t2 = CFAbsoluteTimeGetCurrent()
            if let oldLines = file.oldLines {
                _ = TreeSitterEngine.shared.highlightLines(oldLines, language: file.language)
            }
            if let newLines = file.newLines {
                _ = TreeSitterEngine.shared.highlightLines(newLines, language: file.language)
            }
            let tHL = (CFAbsoluteTimeGetCurrent() - t2) * 1000
            totalHL += tHL
            print(String(format: "  %@ rows=%-5d items=%-4d buildItems=%.1fms highlight=%.1fms (%@)",
                         file.newPath.padding(toLength: max(50, file.newPath.count), withPad: " ", startingAt: 0), file.rows.count, items.count, tItems, tHL, file.language.rawValue))
        }
        print(String(format: "Total highlight: %.1f ms | Grand total: %.1f ms", totalHL, tLoad + totalHL))
    } catch {
        fputs("profile error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
    exit(0)
}

if options.mode == .mcp {
    #if canImport(Darwin)
    signal(SIGPIPE, SIG_IGN)
    #endif
    let server = MCPServer { request in
        try dispatchToRunningOrNewApp(request)
    }
    var binaryMonitor: BinaryChangeMonitor?
    if let execPath = BinaryChangeMonitor.currentExecutablePath() {
        let monitor = BinaryChangeMonitor(path: execPath) { [weak server] in
            fputs("μdiff: executable updated on disk; exiting MCP server once idle.\n", stderr)
            server?.requestGracefulExit()
        }
        monitor.start()
        binaryMonitor = monitor
    }
    server.runStdioLoop()
    binaryMonitor?.stop()
    exit(0)
}

if options.mode == .app || launchedByFinder {
    let initial: IPCRequest?
    if !options.positional.isEmpty || options.repo != nil || options.pr != nil {
        initial = (try? resolveSourceSpec(from: options)).map {
            IPCRequest(
                source: $0,
                title: options.title,
                contextLines: options.contextLines,
                waitForReview: false
            )
        }
    } else {
        initial = nil
    }
    #if os(Windows)
    // The window lives in udiff-gui.exe; hand it the request (starting it if needed) and return.
    do {
        if let initial {
            let response = try dispatchToRunningOrNewApp(initial)
            if !response.ok {
                fputs("μdiff error: \(response.error ?? "unknown error")\n", stderr)
                exit(1)
            }
        } else if !IPCClient.isServerRunning() {
            _ = try launchGUIAppInBackground()
        }
        exit(0)
    } catch {
        fputs("μdiff error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
    #else
    // If another udiff GUI is already running, forward the request and exit cleanly
    let isIsolatedBackgroundLaunch = ProcessInfo.processInfo.environment["UDIFF_BACKGROUND"] == "1"
    if !isIsolatedBackgroundLaunch || IPCPaths.hasCustomSocket {
        if let initial {
            do {
                let response = try IPCClient.send(initial)
                if !response.ok {
                    fputs("μdiff error: \(response.error ?? "unknown error")\n", stderr)
                    exit(1)
                }
                exit(0)
            } catch IPCError.connectFailed {
                // No running GUI instance — proceed to launch this one
            } catch {
                fputs("μdiff error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        } else if IPCClient.isServerRunning() {
            exit(0)
        }
    }
    MainActor.assumeIsolated {
        UDiffGUIHost.run(initialRequest: initial)
    }
    exit(0)
    #endif
}

// Default CLI mode: send request to running udiff app (or launch it)
do {
    let source = try resolveSourceSpec(from: options)
    let request = IPCRequest(
        source: source,
        title: options.title,
        contextLines: options.contextLines,
        waitForReview: options.waitForReview
    )
    let response = try dispatchToRunningOrNewApp(request)
    if !response.ok {
        fputs("μdiff error: \(response.error ?? "unknown error")\n", stderr)
        exit(1)
    }
    if options.waitForReview, let review = response.review {
        switch options.outputFormat {
        case .json:
            print(review.toJSON())
        case .markdown:
            print(review.toMarkdown())
        }
    }
} catch {
    fputs("μdiff error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
