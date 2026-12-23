// Colours ported from Sources/udiff/UI/Theme.swift.
#pragma once
#include <QColor>
#include <QFont>
#include <QString>

struct Theme {
    bool dark;
    QColor canvas, card, cardBorder, header, gutter, separator;
    QColor text, secondary, tertiary, accent;
    QColor addedLine, deletedLine, modifiedAdded, modifiedDeleted, emptyPane;
    QColor selection, inactiveSelection;
    QColor hover, hoverBorder, find, findBorder, activeFind, activeFindBorder;
    QColor green, red, orange, blue, purple;
    QColor syntax[12];

    static const Theme &current();
    static void refresh(); // Re-reads the system light/dark setting and accent colour.

    QColor statusColor(const QString &status) const;
    static QString statusLetter(const QString &status);
};

QFont codeFont(double size);          // `size` is the user's font-size setting.
QFont uiFont(int pixels, int weight = QFont::Normal);
QFont monoFont(int pixels, int weight = QFont::Normal);
QColor withAlpha(QColor color, double alpha);
