import AppKit
import Observation
import SwiftUI
import UDiffCore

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

struct FindBarView: View {
    @Bindable var controller: DiffFindController

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)

            FindSearchTextField(
                text: $controller.query,
                focusRequestID: controller.focusRequestID,
                onNext: { controller.findNext() },
                onPrevious: { controller.findPrevious() },
                onCancel: { controller.closeFind() }
            )
            .frame(width: 190, height: 20)

            if !controller.query.isEmpty {
                Text(matchCountLabel)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(controller.matchCount == 0 ? Color.red.opacity(0.85) : Color.secondary)
                    .fixedSize()
            }

            Button {
                controller.caseSensitive.toggle()
            } label: {
                Text("Aa")
                    .font(.system(size: 10.5, weight: controller.caseSensitive ? .bold : .medium, design: .monospaced))
                    .foregroundStyle(controller.caseSensitive ? Color.white : Color.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        controller.caseSensitive ? Color.accentColor : Color.secondary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .help("Match Case")
            .accessibilityLabel("Match Case")

            Divider()
                .frame(height: 14)

            FindBarIconButton(
                systemName: "chevron.up",
                help: "Previous Match (⇧↩ / ⇧⌘G)",
                disabled: controller.matchCount == 0,
                action: { controller.findPrevious() }
            )

            FindBarIconButton(
                systemName: "chevron.down",
                help: "Next Match (↩ / ⌘G)",
                disabled: controller.matchCount == 0,
                action: { controller.findNext() }
            )

            FindBarIconButton(
                systemName: "xmark",
                help: "Close Find (Esc)",
                disabled: false,
                action: { controller.closeFind() }
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.85), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.16), radius: 8, x: 0, y: 2)
    }

    private var matchCountLabel: String {
        if controller.matchCount == 0 {
            return "No matches"
        }
        let current = (controller.activeMatchIndex ?? 0) + 1
        return "\(current) / \(controller.matchCount)"
    }
}

private struct FindBarIconButton: View {
    let systemName: String
    let help: String
    let disabled: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.35) : (isHovered ? Color.primary : Color.secondary))
                .frame(width: 22, height: 22)
                .background(
                    (!disabled && isHovered) ? Color.primary.opacity(0.08) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Native AppKit `NSTextField` wrapper for the Find input so `Cmd+F` reliably focuses & selects all,
/// `Return` steps forward, `Shift+Return` steps backward, and `Escape` closes the bar without beeping.
private struct FindSearchTextField: NSViewRepresentable {
    @Binding var text: String
    let focusRequestID: Int
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onNext: onNext, onPrevious: onPrevious, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "Find in diff…"
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12.5)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.delegate = context.coordinator
        field.stringValue = text
        context.coordinator.lastFocusRequestID = focusRequestID
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.textBinding = $text
        context.coordinator.onNext = onNext
        context.coordinator.onPrevious = onPrevious
        context.coordinator.onCancel = onCancel

        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusRequestID != focusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            DispatchQueue.main.async { [weak nsView] in
                guard let nsView, let window = nsView.window else { return }
                window.makeFirstResponder(nsView)
                nsView.currentEditor()?.selectAll(nil)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var textBinding: Binding<String>
        var onNext: () -> Void
        var onPrevious: () -> Void
        var onCancel: () -> Void
        var lastFocusRequestID: Int = -1

        init(
            text: Binding<String>,
            onNext: @escaping () -> Void,
            onPrevious: @escaping () -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.textBinding = text
            self.onNext = onNext
            self.onPrevious = onPrevious
            self.onCancel = onCancel
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if textBinding.wrappedValue != field.stringValue {
                textBinding.wrappedValue = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.contains(.shift) {
                    onPrevious()
                } else {
                    onNext()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                onCancel()
                return true
            }
            return false
        }
    }
}
