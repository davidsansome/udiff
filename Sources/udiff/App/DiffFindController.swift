import Foundation
import Observation

@MainActor
@Observable
final class DiffFindController {
    var isPresented: Bool = false
    var query: String = ""
    var caseSensitive: Bool = false
    var matchCount: Int = 0
    var activeMatchIndex: Int? = nil
    var focusRequestID: Int = 0

    @ObservationIgnored var onNext: (() -> Void)?
    @ObservationIgnored var onPrevious: (() -> Void)?
    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored var selectedSingleLineTextProvider: (() -> String?)?

    func openFind() {
        if let selected = selectedSingleLineTextProvider?(), !selected.isEmpty {
            query = selected
        }
        isPresented = true
        focusRequestID += 1
    }

    func closeFind() {
        guard isPresented else { return }
        isPresented = false
        onClose?()
    }

    func findNext() {
        guard !query.isEmpty else {
            if !isPresented {
                openFind()
            }
            return
        }
        if !isPresented {
            isPresented = true
            return
        }
        onNext?()
    }

    func findPrevious() {
        guard !query.isEmpty else {
            if !isPresented {
                openFind()
            }
            return
        }
        if !isPresented {
            isPresented = true
            return
        }
        onPrevious?()
    }
}
