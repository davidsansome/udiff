import UDiffCore

/// Windows counterpart of the AppKit broadcaster in `CodeLineView.swift`: holds the hovered/pinned
/// word and lets the Qt view repaint when it changes.
@MainActor
final class HoverWordBroadcaster {
    static let shared = HoverWordBroadcaster()

    private var state = WordHighlightState()
    var currentWord: String? { state.activeWord }
    var isPinned: Bool { state.isPinned }

    func setHoveredWord(_ word: String?) -> Bool { state.setHoveredWord(word) }
    func pinWord(_ word: String) -> Bool { state.clickWord(word) }
    func unpinWord() -> Bool { state.unpin(clearHover: true) }
    func clearAll() { _ = state.clearAll() }
}
