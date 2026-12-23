#include "theme.h"

#include <QFontDatabase>
#include <QGuiApplication>
#include <QPalette>
#include <QStyleHints>

namespace {

QColor rgb(double r, double g, double b, double a = 1.0) { return QColor::fromRgbF(r, g, b, a); }
QColor white(double w, double a = 1.0) { return rgb(w, w, w, a); }

Theme build() {
    const bool d = QGuiApplication::styleHints()->colorScheme() == Qt::ColorScheme::Dark;
    const auto pick = [d](QColor dark, QColor light) { return d ? dark : light; };
    Theme t;
    t.dark = d;
    t.canvas = pick(white(0.11), rgb(0.95, 0.955, 0.965));
    t.card = pick(white(0.12), white(1.0));
    t.cardBorder = pick(white(1.0, 0.12), white(0.0, 0.12));
    t.header = pick(white(0.17), white(0.985));
    t.gutter = pick(white(1.0, 0.03), white(0.0, 0.02));
    t.separator = pick(white(1.0, 0.10), white(0.0, 0.10));
    t.text = pick(white(0.90), white(0.10));
    t.secondary = pick(white(1.0, 0.58), white(0.0, 0.56));
    t.tertiary = pick(white(1.0, 0.36), white(0.0, 0.36));
    t.accent = QGuiApplication::palette().color(QPalette::Accent);

    t.addedLine = pick(rgb(0.16, 0.44, 0.22, 0.75), rgb(0.66, 0.93, 0.72));
    t.deletedLine = pick(rgb(0.54, 0.18, 0.21, 0.75), rgb(0.97, 0.72, 0.74));
    t.modifiedAdded = pick(rgb(0.10, 0.24, 0.14, 0.65), rgb(0.87, 0.98, 0.89));
    t.modifiedDeleted = pick(rgb(0.30, 0.11, 0.13, 0.65), rgb(0.99, 0.89, 0.90));
    t.emptyPane = pick(white(0.14, 0.6), white(0.95, 0.8));

    t.selection = pick(rgb(0.20, 0.40, 0.68, 0.85), rgb(0.70, 0.84, 1.0));
    t.inactiveSelection = pick(white(0.35, 0.7), white(0.84));
    t.hover = pick(rgb(0.96, 0.78, 0.20, 0.32), rgb(0.98, 0.82, 0.20, 0.45));
    t.hoverBorder = pick(rgb(0.98, 0.82, 0.28, 0.75), rgb(0.82, 0.60, 0.05, 0.75));
    t.find = pick(rgb(0.95, 0.78, 0.18, 0.32), rgb(1.00, 0.88, 0.28, 0.55));
    t.findBorder = pick(rgb(0.98, 0.82, 0.26, 0.65), rgb(0.85, 0.64, 0.05, 0.65));
    t.activeFind = pick(rgb(0.98, 0.52, 0.14, 0.62), rgb(1.00, 0.62, 0.14, 0.72));
    t.activeFindBorder = pick(rgb(1.00, 0.68, 0.25, 0.95), rgb(0.88, 0.42, 0.00, 0.95));

    t.green = pick(rgb(0.25, 0.80, 0.38), rgb(0.12, 0.58, 0.24));
    t.red = pick(rgb(1.00, 0.42, 0.40), rgb(0.82, 0.16, 0.16));
    t.orange = pick(rgb(1.00, 0.65, 0.20), rgb(0.80, 0.44, 0.00));
    t.blue = pick(rgb(0.40, 0.68, 1.00), rgb(0.05, 0.40, 0.85));
    t.purple = pick(rgb(0.78, 0.52, 1.00), rgb(0.52, 0.22, 0.76));

    // Indexed by BridgeController.captureIndex.
    const QColor syntax[12] = {
        pick(rgb(0.99, 0.42, 0.64), rgb(0.61, 0.14, 0.58)), // keyword
        pick(rgb(0.36, 0.84, 0.88), rgb(0.11, 0.36, 0.56)), // type
        pick(rgb(0.44, 0.72, 0.99), rgb(0.22, 0.32, 0.68)), // function
        pick(rgb(0.99, 0.50, 0.44), rgb(0.77, 0.10, 0.09)), // string
        pick(rgb(0.82, 0.75, 0.41), rgb(0.11, 0.00, 0.81)), // number
        pick(rgb(0.49, 0.55, 0.60), rgb(0.36, 0.42, 0.47)), // comment
        pick(rgb(0.49, 0.82, 0.68), rgb(0.24, 0.50, 0.53)), // property
        pick(rgb(0.90, 0.67, 0.38), rgb(0.52, 0.34, 0.14)), // attribute
        pick(rgb(0.74, 0.60, 0.99), rgb(0.42, 0.20, 0.66)), // constant
        pick(rgb(0.82, 0.84, 0.88), rgb(0.30, 0.30, 0.34)), // operator
        pick(rgb(0.68, 0.70, 0.74), rgb(0.38, 0.38, 0.42)), // punctuation
        t.text,                                             // variable
    };
    std::copy(std::begin(syntax), std::end(syntax), t.syntax);
    return t;
}

Theme &storage() {
    static Theme t = build();
    return t;
}

QString monoFamily() {
    static const QString family = [] {
        const QStringList installed = QFontDatabase::families();
        for (const char *name : {"Cascadia Mono", "Consolas"})
            if (installed.contains(QLatin1String(name))) return QString::fromLatin1(name);
        return QFontDatabase::systemFont(QFontDatabase::FixedFont).family();
    }();
    return family;
}

} // namespace

const Theme &Theme::current() { return storage(); }
void Theme::refresh() { storage() = build(); }

QColor Theme::statusColor(const QString &s) const {
    if (s == "added") return green;
    if (s == "deleted") return red;
    if (s == "renamed") return blue;
    if (s == "binary") return purple;
    return orange;
}

QString Theme::statusLetter(const QString &s) { return s.left(1).toUpper(); }

QFont monoFont(int pixels, int weight) {
    QFont f(monoFamily());
    f.setPixelSize(pixels);
    f.setWeight(QFont::Weight(weight));
    f.setStyleHint(QFont::Monospace);
    return f;
}

// The setting is shared with macOS, whose system monospace face looks larger at the same size.
QFont codeFont(double size) { return monoFont(qRound(size + 2)); }

QFont uiFont(int pixels, int weight) {
    QFont f = QGuiApplication::font();
    f.setPixelSize(pixels);
    f.setWeight(QFont::Weight(weight));
    return f;
}

QColor withAlpha(QColor c, double alpha) {
    c.setAlphaF(float(alpha));
    return c;
}
