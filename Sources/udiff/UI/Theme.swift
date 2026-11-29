import AppKit
import SwiftUI
import UDiffCore

enum UDiffTheme {
    // MARK: - Dynamic AppKit Colors

    static let addedLineBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.10, green: 0.24, blue: 0.14, alpha: 0.65)
            : NSColor(red: 0.87, green: 0.98, blue: 0.89, alpha: 1.0)
    }

    static let addedIntralineBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.16, green: 0.44, blue: 0.22, alpha: 0.75)
            : NSColor(red: 0.66, green: 0.93, blue: 0.72, alpha: 1.0)
    }

    static let deletedLineBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.30, green: 0.11, blue: 0.13, alpha: 0.65)
            : NSColor(red: 0.99, green: 0.89, blue: 0.90, alpha: 1.0)
    }

    static let deletedIntralineBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.54, green: 0.18, blue: 0.21, alpha: 0.75)
            : NSColor(red: 0.97, green: 0.72, blue: 0.74, alpha: 1.0)
    }

    static let emptyPaneBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.14, alpha: 0.6)
            : NSColor(white: 0.95, alpha: 0.8)
    }

    static let hoveredWordBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.96, green: 0.78, blue: 0.20, alpha: 0.32)
            : NSColor(red: 0.98, green: 0.82, blue: 0.20, alpha: 0.45)
    }

    static let hoveredWordBorder = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.98, green: 0.82, blue: 0.28, alpha: 0.75)
            : NSColor(red: 0.82, green: 0.60, blue: 0.05, alpha: 0.75)
    }

    static let canvasBg = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.11, alpha: 1.0)
            : NSColor(red: 0.95, green: 0.955, blue: 0.965, alpha: 1.0)
    }

    static let cardBorder = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.12)
            : NSColor(white: 0.0, alpha: 0.12)
    }

    static let codeText = NSColor.textColor
    static let lineNumberText = NSColor.secondaryLabelColor

    // MARK: - Syntax Highlight Colors

    static func syntaxColor(for capture: SyntaxCapture) -> NSColor {
        switch capture {
        case .keyword:
            return dynamic(
                light: NSColor(red: 0.61, green: 0.14, blue: 0.58, alpha: 1.0),
                dark: NSColor(red: 0.99, green: 0.42, blue: 0.64, alpha: 1.0)
            )
        case .type:
            return dynamic(
                light: NSColor(red: 0.11, green: 0.36, blue: 0.56, alpha: 1.0),
                dark: NSColor(red: 0.36, green: 0.84, blue: 0.88, alpha: 1.0)
            )
        case .function:
            return dynamic(
                light: NSColor(red: 0.22, green: 0.32, blue: 0.68, alpha: 1.0),
                dark: NSColor(red: 0.44, green: 0.72, blue: 0.99, alpha: 1.0)
            )
        case .string:
            return dynamic(
                light: NSColor(red: 0.77, green: 0.10, blue: 0.09, alpha: 1.0),
                dark: NSColor(red: 0.99, green: 0.50, blue: 0.44, alpha: 1.0)
            )
        case .number:
            return dynamic(
                light: NSColor(red: 0.11, green: 0.00, blue: 0.81, alpha: 1.0),
                dark: NSColor(red: 0.82, green: 0.75, blue: 0.41, alpha: 1.0)
            )
        case .comment:
            return dynamic(
                light: NSColor(red: 0.36, green: 0.42, blue: 0.47, alpha: 1.0),
                dark: NSColor(red: 0.49, green: 0.55, blue: 0.60, alpha: 1.0)
            )
        case .property:
            return dynamic(
                light: NSColor(red: 0.24, green: 0.50, blue: 0.53, alpha: 1.0),
                dark: NSColor(red: 0.49, green: 0.82, blue: 0.68, alpha: 1.0)
            )
        case .attribute:
            return dynamic(
                light: NSColor(red: 0.52, green: 0.34, blue: 0.14, alpha: 1.0),
                dark: NSColor(red: 0.90, green: 0.67, blue: 0.38, alpha: 1.0)
            )
        case .constant:
            return dynamic(
                light: NSColor(red: 0.42, green: 0.20, blue: 0.66, alpha: 1.0),
                dark: NSColor(red: 0.74, green: 0.60, blue: 0.99, alpha: 1.0)
            )
        case .operator:
            return dynamic(
                light: NSColor(red: 0.30, green: 0.30, blue: 0.34, alpha: 1.0),
                dark: NSColor(red: 0.82, green: 0.84, blue: 0.88, alpha: 1.0)
            )
        case .punctuation:
            return dynamic(
                light: NSColor(red: 0.38, green: 0.38, blue: 0.42, alpha: 1.0),
                dark: NSColor(red: 0.68, green: 0.70, blue: 0.74, alpha: 1.0)
            )
        case .variable:
            return NSColor.textColor
        }
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }
}
