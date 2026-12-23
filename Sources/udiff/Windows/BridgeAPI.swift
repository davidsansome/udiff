import Foundation
import UDiffCore
import ucrt

// C interface used by the Qt window. Declarations and documentation live in windows/udiff_bridge.h;
// keep the two in step.

/// Mirrors `udiff_callbacks`.
public struct BridgeCallbacks: @unchecked Sendable {
    var context: UnsafeMutableRawPointer?
    var stateChanged: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    var activate: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    var closeWindow: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    var imageReady: (@convention(c) (UnsafeMutableRawPointer?, Int32, Int32, Int32, Int64, Int64, UnsafePointer<UInt8>?) -> Void)?
}

public typealias CText = UnsafePointer<CChar>
public typealias OwnedText = UnsafeMutablePointer<CChar>

/// Every entry point runs on the GUI thread, which is the process's main thread.
private func onMain<T>(_ body: @MainActor (BridgeController) -> T) -> T {
    nonisolated(unsafe) var result: T?
    MainActor.assumeIsolated { result = body(BridgeController.shared) }
    return result!
}

private func text(_ pointer: CText?) -> String { pointer.map { String(cString: $0) } ?? "" }
private func optionalText(_ pointer: CText?) -> String? {
    let value = text(pointer).trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
}
private func owned(_ string: String) -> OwnedText? { _strdup(string) }
private func side(_ value: Int32) -> DiffSide { value == 0 ? .old : .new }

/// Copies `values` into a malloc'd buffer the caller frees; returns how many `stride`-sized records it holds.
private func emit(_ values: [Int32], stride: Int, to out: UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>) -> Int32 {
    out.pointee = nil
    guard !values.isEmpty, let raw = malloc(values.count * 4) else { return 0 }
    let buffer = raw.bindMemory(to: Int32.self, capacity: values.count)
    buffer.update(from: values, count: values.count)
    out.pointee = buffer
    return Int32(values.count / stride)
}

private func fill(_ values: [Int32], stride: Int, _ out: UnsafeMutablePointer<Int32>, capacity: Int32) -> Int32 {
    let records = min(values.count / stride, Int(capacity))
    for i in 0..<(records * stride) { out[i] = values[i] }
    return Int32(records)
}

// MARK: - Lifecycle

@_cdecl("udiff_start")
public func udiff_start(_ callbacks: UnsafeRawPointer) -> Int32 {
    let table = callbacks.load(as: BridgeCallbacks.self)
    return onMain { $0.start(callbacks: table) } ? 1 : 0
}

@_cdecl("udiff_forward_open")
public func udiff_forward_open(_ path: CText?, _ isDirectory: Int32) -> Int32 {
    let p = text(path)
    let source: DiffSourceSpec = isDirectory != 0 ? .gitLocal(repoPath: p, revSpec: nil) : .patchFile(path: p)
    return (try? IPCClient.send(IPCRequest(source: source))) == nil ? 0 : 1
}

@_cdecl("udiff_shutdown")
public func udiff_shutdown() { onMain { $0.shutdown() } }

@_silgen_name("_dispatch_get_main_queue_handle_4CF")
private func dispatchMainQueueHandle() -> UnsafeMutableRawPointer?

@_silgen_name("_dispatch_main_queue_callback_4CF")
private func dispatchMainQueueCallback(_ message: UnsafeMutableRawPointer?)

@_cdecl("udiff_main_queue_handle")
public func udiff_main_queue_handle() -> UnsafeMutableRawPointer? { dispatchMainQueueHandle() }

@_cdecl("udiff_drain_main_queue")
public func udiff_drain_main_queue() { dispatchMainQueueCallback(nil) }

@_cdecl("udiff_free")
public func udiff_free(_ pointer: UnsafeMutableRawPointer?) { free(pointer) }

// MARK: - Snapshots

@_cdecl("udiff_state_json")
public func udiff_state_json() -> OwnedText? { owned(onMain { $0.stateJSON() }) }

@_cdecl("udiff_document_json")
public func udiff_document_json() -> OwnedText? { owned(onMain { $0.documentJSON() }) }

@_cdecl("udiff_rows")
public func udiff_rows(_ length: UnsafeMutablePointer<Int32>) -> UnsafeMutablePointer<UInt8>? {
    let bytes = onMain { $0.rebuildRows() }
    length.pointee = 0
    guard let raw = malloc(max(1, bytes.count)) else { return nil }
    length.pointee = Int32(bytes.count)
    let buffer = raw.bindMemory(to: UInt8.self, capacity: bytes.count)
    buffer.update(from: bytes, count: bytes.count)
    return buffer
}

@_cdecl("udiff_line_tokens")
public func udiff_line_tokens(_ row: Int32, _ s: Int32, _ out: UnsafeMutablePointer<Int32>, _ capacity: Int32) -> Int32 {
    fill(onMain { $0.tokens(row: Int(row), side: side(s)) }, stride: 3, out, capacity: capacity)
}

// MARK: - Text services

@_cdecl("udiff_find")
public func udiff_find(_ query: CText?, _ caseSensitive: Int32, _ out: UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>) -> Int32 {
    let q = text(query)
    return emit(onMain { $0.find(q, caseSensitive: caseSensitive != 0) }, stride: 5, to: out)
}

@_cdecl("udiff_word_occurrences")
public func udiff_word_occurrences(_ word: CText?, _ row: Int32, _ s: Int32, _ out: UnsafeMutablePointer<Int32>, _ capacity: Int32) -> Int32 {
    let w = text(word)
    let ranges = onMain { WordMatcher.occurrences(of: w, in: $0.expandedText(row: Int(row), side: side(s)) ?? "") }
    return fill(ranges.flatMap { [Int32($0.location), Int32($0.length)] }, stride: 2, out, capacity: capacity)
}

@_cdecl("udiff_word_range")
public func udiff_word_range(
    _ row: Int32, _ s: Int32, _ column: Int32,
    _ start: UnsafeMutablePointer<Int32>, _ length: UnsafeMutablePointer<Int32>
) -> Int32 {
    guard let line = onMain({ $0.expandedText(row: Int(row), side: side(s)) }),
          let range = DiffTextSelection.wordRange(atUTF16Offset: Int(column), in: line) else { return 0 }
    start.pointee = Int32(range.location)
    length.pointee = Int32(range.length)
    return 1
}

@_cdecl("udiff_identifier_at")
public func udiff_identifier_at(_ row: Int32, _ s: Int32, _ column: Int32) -> OwnedText? {
    onMain { $0.expandedText(row: Int(row), side: side(s)) }
        .flatMap { WordMatcher.word(atUTF16Offset: Int(column), in: $0) }
        .flatMap(owned)
}

@_cdecl("udiff_selection_text")
public func udiff_selection_text(_ s: Int32, _ row0: Int32, _ column0: Int32, _ row1: Int32, _ column1: Int32) -> OwnedText? {
    owned(onMain {
        $0.selectionText(
            side: side(s),
            anchor: DiffTextPosition(rowIndex: Int(row0), column: Int(column0)),
            head: DiffTextPosition(rowIndex: Int(row1), column: Int(column1))
        )
    })
}

@_cdecl("udiff_markdown_spans")
public func udiff_markdown_spans(_ source: CText?, _ out: UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>) -> Int32 {
    let values = CommentMarkdownParser.parse(text(source)).flatMap { span -> [Int32] in
        let kind: Int32
        switch span.kind {
        case .bold: kind = 0
        case .italic: kind = 1
        case .strikethrough: kind = 2
        case .inlineCode: kind = 3
        case .codeBlock: kind = 4
        }
        return [kind] + [span.openDelimiterRange, span.contentRange, span.closeDelimiterRange]
            .flatMap { [Int32($0.location), Int32($0.length)] }
    }
    return emit(values, stride: 7, to: out)
}

@_cdecl("udiff_hover_word")
public func udiff_hover_word(_ word: CText?) -> Int32 {
    let w = optionalText(word)
    return onMain { _ in HoverWordBroadcaster.shared.setHoveredWord(w) } ? 1 : 0
}

@_cdecl("udiff_pin_word")
public func udiff_pin_word(_ word: CText?) -> Int32 {
    let w = optionalText(word)
    return onMain { _ in
        w.map { HoverWordBroadcaster.shared.pinWord($0) } ?? HoverWordBroadcaster.shared.unpinWord()
    } ? 1 : 0
}

@_cdecl("udiff_highlighted_word")
public func udiff_highlighted_word() -> OwnedText? {
    onMain { _ in HoverWordBroadcaster.shared.currentWord }.flatMap(owned)
}

// MARK: - Opening and navigating

@_cdecl("udiff_open_local")
public func udiff_open_local(_ path: CText?, _ rev: CText?) {
    let (p, r) = (text(path), optionalText(rev))
    onMain { $0.state.open(source: .gitLocal(repoPath: p, revSpec: r)) }
}

@_cdecl("udiff_open_remote")
public func udiff_open_remote(_ url: CText?, _ rev: CText?) {
    let (u, r) = (text(url), optionalText(rev))
    onMain { $0.state.open(source: .gitRemote(url: u, revSpec: r)) }
}

@_cdecl("udiff_open_pr")
public func udiff_open_pr(_ reference: CText?, _ repo: CText?) {
    let (p, r) = (text(reference), optionalText(repo))
    onMain { $0.state.open(source: .githubPR(reference: p, repo: r)) }
}

@_cdecl("udiff_open_patch")
public func udiff_open_patch(_ path: CText?) {
    let p = text(path)
    onMain { $0.state.open(source: .patchFile(path: p)) }
}

@_cdecl("udiff_select_session")
public func udiff_select_session(_ id: CText?) {
    let i = text(id)
    onMain { $0.selectSession(i) }
}

@_cdecl("udiff_close_session")
public func udiff_close_session(_ id: CText?) {
    let i = text(id)
    onMain { bridge in
        if let session = bridge.state.sessions.first(where: { $0.id == i }) { bridge.state.closeSession(session) }
    }
}

@_cdecl("udiff_select_commit")
public func udiff_select_commit(_ sha: CText?) {
    let s = text(sha)
    onMain { bridge in
        if let session = bridge.state.activeSession { bridge.state.selectCommit(in: session, commitSHA: s) }
    }
}

@_cdecl("udiff_select_file")
public func udiff_select_file(_ file: Int32) {
    onMain { bridge in
        if let target = bridge.file(file) { bridge.state.activeSession?.selectedFileID = target.id }
    }
}

@_cdecl("udiff_clear_error")
public func udiff_clear_error() { onMain { $0.state.errorMessage = nil } }

@_cdecl("udiff_set_context_lines")
public func udiff_set_context_lines(_ lines: Int32) { onMain { $0.state.contextLines = max(0, min(50, Int(lines))) } }

@_cdecl("udiff_set_font_size")
public func udiff_set_font_size(_ size: Double) { onMain { $0.state.fontSize = CGFloat(size) } }

// MARK: - Hidden sections

@_cdecl("udiff_expand_row")
public func udiff_expand_row(_ row: Int32, _ action: Int32) { onMain { $0.expand(row: Int(row), action: action) } }

@_cdecl("udiff_expand_file")
public func udiff_expand_file(_ file: Int32, _ expanded: Int32) {
    onMain { bridge in
        guard let session = bridge.state.activeSession, let target = bridge.file(file) else { return }
        if expanded != 0 {
            session.expandAllInFile(target, contextLines: bridge.contextLines)
        } else {
            session.collapseAllInFile(target)
        }
    }
}

// MARK: - Images

@_cdecl("udiff_set_image_mode")
public func udiff_set_image_mode(_ file: Int32, _ mode: Int32) {
    onMain { bridge in
        guard let target = bridge.file(file), ImageDiffMode.allCases.indices.contains(Int(mode)) else { return }
        bridge.state.activeSession?.setImageMode(ImageDiffMode.allCases[Int(mode)], for: target.id)
    }
}

@_cdecl("udiff_set_compare_new")
public func udiff_set_compare_new(_ file: Int32, _ showNew: Int32) {
    onMain { bridge in
        if let target = bridge.file(file) {
            bridge.state.activeSession?.setCompareShowingNew(showNew != 0, for: target.id)
        }
    }
}

@_cdecl("udiff_request_image")
public func udiff_request_image(_ file: Int32, _ which: Int32, _ request: Int32) {
    onMain { $0.requestImage(file: file, which: which, request: request) }
}

// MARK: - Review comments

@_cdecl("udiff_begin_comment")
public func udiff_begin_comment(_ row: Int32, _ s: Int32) { onMain { $0.beginComment(row: Int(row), side: side(s)) } }

@_cdecl("udiff_edit_comment")
public func udiff_edit_comment(_ id: CText?) {
    let i = text(id)
    onMain { bridge in UUID(uuidString: i).map { bridge.state.activeSession?.beginEditingComment(id: $0) } }
}

@_cdecl("udiff_delete_comment")
public func udiff_delete_comment(_ id: CText?) {
    let i = text(id)
    onMain { bridge in UUID(uuidString: i).map { bridge.state.activeSession?.deleteComment(id: $0) } }
}

@_cdecl("udiff_set_draft")
public func udiff_set_draft(_ draft: CText?) {
    let d = text(draft)
    onMain { bridge in
        guard let session = bridge.state.activeSession else { return }
        if session.editingCommentID != nil {
            session.editingCommentDraftText = d
        } else {
            session.commentDraftText = d
        }
    }
}

@_cdecl("udiff_save_draft")
public func udiff_save_draft() {
    onMain { bridge in
        guard let session = bridge.state.activeSession else { return }
        if session.editingCommentID != nil { session.saveEditedComment() } else { session.saveDraftComment() }
    }
}

@_cdecl("udiff_cancel_draft")
public func udiff_cancel_draft() {
    onMain { bridge in
        guard let session = bridge.state.activeSession else { return }
        if session.editingCommentID != nil { session.cancelEditingComment() } else { session.cancelDraftComment() }
    }
}

@_cdecl("udiff_review_markdown")
public func udiff_review_markdown() -> OwnedText? {
    owned(onMain { $0.state.activeSession?.buildReviewResult(status: "copied").toMarkdown() ?? "" })
}

@_cdecl("udiff_submit_review")
public func udiff_submit_review() {
    onMain { bridge in
        if let session = bridge.state.activeSession { bridge.state.submitReview(for: session) }
    }
}

@_cdecl("udiff_version")
public func udiff_version() -> OwnedText? { owned(UDiffVersion.current) }
