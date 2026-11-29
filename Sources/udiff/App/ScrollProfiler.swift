import AppKit
import Foundation

/// Lightweight main-thread scroll & frame profiler writing structured traces to `/tmp/udiff-scroll.log`.
@MainActor
final class ScrollProfiler {
    static let shared = ScrollProfiler()

    private let logPath = "/tmp/udiff-scroll.log"
    private var fileHandle: FileHandle?
    private var started = false
    private let startTime = CFAbsoluteTimeGetCurrent()

    // Per-window (250ms) counters
    private var makeNSViewCount = 0
    private var makeNSViewMs: Double = 0
    private var updateNSViewCount = 0
    private var updateNSViewMs: Double = 0
    private var drawCount = 0
    private var drawMs: Double = 0
    private var ctLineBuilds = 0
    private var ctLineMs: Double = 0
    private var prefChangeCount = 0
    private var sectionBodyCount = 0
    private var rowBodyCount = 0
    private var focusChanges = 0

    // Main-thread hitch detector
    private var lastTickTime = CFAbsoluteTimeGetCurrent()
    private var hitchTimer: Timer?
    private var summaryTimer: Timer?

    // ScrollView height-jump tracker
    private var lastDocHeight: CGFloat = -1
    private var lastVisibleY: CGFloat = -1
    private var isLiveScrolling = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        FileManager.default.createFile(atPath: logPath, contents: nil)
        fileHandle = FileHandle(forWritingAtPath: logPath)
        log("=== udiff scroll profiler started ===")

        // Observe all NSScrollView live-scroll notifications
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: nil, queue: .main) { [weak self] note in
            guard let sv = note.object as? NSScrollView else { return }
            MainActor.assumeIsolated {
                self?.onScrollEvent("START", scrollView: sv)
            }
        }
        nc.addObserver(forName: NSScrollView.didLiveScrollNotification, object: nil, queue: .main) { [weak self] note in
            guard let sv = note.object as? NSScrollView else { return }
            MainActor.assumeIsolated {
                self?.onScrollEvent("LIVE", scrollView: sv)
            }
        }
        nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: nil, queue: .main) { [weak self] note in
            guard let sv = note.object as? NSScrollView else { return }
            MainActor.assumeIsolated {
                self?.onScrollEvent("END", scrollView: sv)
            }
        }

        // 60Hz main-thread hitch detector (fires every 16.7ms; gap > 28ms indicates a main-thread stall)
        lastTickTime = CFAbsoluteTimeGetCurrent()
        let ht = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkHitch()
            }
        }
        RunLoop.main.add(ht, forMode: .common)
        self.hitchTimer = ht

        // Flush per-250ms bucket summary whenever activity happened
        let st = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushBucket()
            }
        }
        RunLoop.main.add(st, forMode: .common)
        self.summaryTimer = st
    }

    private func onScrollEvent(_ phase: String, scrollView: NSScrollView) {
        // Ignore tiny sidebar scroll views; focus on the main diff scroll view (width > 500)
        guard scrollView.bounds.width > 500 else { return }
        let visY = scrollView.contentView.bounds.origin.y
        let docH = scrollView.documentView?.frame.height ?? 0
        let viewH = scrollView.contentView.bounds.height

        if phase == "START" {
            isLiveScrolling = true
            log(String(format: "SCROLL START  y=%.1f docH=%.1f viewH=%.1f", visY, docH, viewH))
        } else if phase == "END" {
            isLiveScrolling = false
            log(String(format: "SCROLL END    y=%.1f docH=%.1f viewH=%.1f", visY, docH, viewH))
        } else if phase == "LIVE" {
            let dh = lastDocHeight >= 0 ? (docH - lastDocHeight) : 0
            let dy = lastVisibleY >= 0 ? (visY - lastVisibleY) : 0
            let nearTop = visY < 40
            let nearBottom = (docH - (visY + viewH)) < 40
            if abs(dh) > 0.5 || nearTop || nearBottom {
                log(String(
                    format: "SCROLL LIVE   y=%.1f (dy=%+.1f) docH=%.1f (dh=%+.1f) top=%d bot=%d",
                    visY, dy, docH, dh, nearTop ? 1 : 0, nearBottom ? 1 : 0
                ))
            }
        }
        lastDocHeight = docH
        lastVisibleY = visY
    }

    private func checkHitch() {
        let now = CFAbsoluteTimeGetCurrent()
        let dtMs = (now - lastTickTime) * 1000.0
        lastTickTime = now
        if dtMs > 28.0 {
            log(String(
                format: "HITCH %.1fms (scrolling=%d make=%d update=%d draw=%d ctLine=%d pref=%d secBody=%d rowBody=%d focus=%d)",
                dtMs, isLiveScrolling ? 1 : 0,
                makeNSViewCount, updateNSViewCount, drawCount, ctLineBuilds,
                prefChangeCount, sectionBodyCount, rowBodyCount, focusChanges
            ))
        }
    }

    func recordMakeNSView(_ ms: Double) {
        makeNSViewCount += 1
        makeNSViewMs += ms
    }

    func recordUpdateNSView(_ ms: Double) {
        updateNSViewCount += 1
        updateNSViewMs += ms
    }

    func recordDraw(_ ms: Double) {
        drawCount += 1
        drawMs += ms
    }

    func recordCTLine(_ ms: Double) {
        ctLineBuilds += 1
        ctLineMs += ms
    }

    func recordPrefChange() {
        prefChangeCount += 1
    }

    func recordSectionBody() {
        sectionBodyCount += 1
    }

    func recordRowBody() {
        rowBodyCount += 1
    }

    func recordFocusChange(_ fileID: String) {
        focusChanges += 1
        log("FOCUS_CHANGE -> \(fileID)")
    }

    private func flushBucket() {
        let totalEvents = makeNSViewCount + updateNSViewCount + drawCount + prefChangeCount + sectionBodyCount + rowBodyCount
        guard totalEvents > 0 else { return }

        log(String(
            format: "BUCKET 250ms  make=%d(%.1fms) update=%d(%.1fms) draw=%d(%.1fms) ctLine=%d(%.1fms) pref=%d secBody=%d rowBody=%d focus=%d",
            makeNSViewCount, makeNSViewMs,
            updateNSViewCount, updateNSViewMs,
            drawCount, drawMs,
            ctLineBuilds, ctLineMs,
            prefChangeCount, sectionBodyCount, rowBodyCount, focusChanges
        ))

        makeNSViewCount = 0; makeNSViewMs = 0
        updateNSViewCount = 0; updateNSViewMs = 0
        drawCount = 0; drawMs = 0
        ctLineBuilds = 0; ctLineMs = 0
        prefChangeCount = 0
        sectionBodyCount = 0
        rowBodyCount = 0
        focusChanges = 0
    }

    func log(_ message: String) {
        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        let line = String(format: "[%7.3fs] %@\n", elapsed, message)
        if let data = line.data(using: .utf8) {
            try? fileHandle?.write(contentsOf: data)
        }
    }
}
