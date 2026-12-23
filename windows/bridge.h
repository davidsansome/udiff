// Qt-friendly wrapper around the C interface in udiff_bridge.h.
#pragma once
#include "udiff_bridge.h"

#include <QImage>
#include <QJsonObject>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QVector>

struct Span {
    int start = 0;
    int length = 0;
    int end() const { return start + length; }
};

struct Token : Span {
    int capture = 0;
};

// Order matches BridgeController.Tag.
enum class RowType { Spacer, Header, Image, Binary, Empty, Code, Divider, CommentCard, CommentEditor, Composer, Footer };
enum class RowKind { Unchanged, Added, Deleted, Modified };
enum Side { Old = 0, New = 1 };
enum DividerFlag { CanExpandDown = 1, CanExpandUp = 2, Unloaded = 4, SupportsBlocks = 8 };

struct Row {
    RowType type = RowType::Spacer;
    int file = -1;

    // Code. A null QString means that side has no line here; an empty one is a blank line.
    RowKind kind = RowKind::Unchanged;
    int line[2] = {-1, -1};
    QString text[2];
    QVector<Span> changed[2];

    // Divider
    int hiddenLines = 0;
    int flags = 0;

    // Comment card / editor / composer
    QString commentId;
    int side = New;
    int commentLine = 0;
    QString body;
};

struct FindMatch {
    int row = 0;
    int side = 0;
    Span span;
};

struct FindResult {
    QVector<FindMatch> matches;    // Stops for next/previous, in order.
    QVector<FindMatch> highlights; // The same text on the other side of unchanged lines.
};

struct MarkdownSpan {
    enum Kind { Bold, Italic, Strikethrough, InlineCode, CodeBlock } kind;
    Span open, content, close;
};

class Bridge : public QObject {
    Q_OBJECT
public:
    static Bridge &instance();

    bool start(); // False if another window already owns the IPC pipe.

    QJsonObject state() const;
    QJsonObject document() const;
    QVector<Row> rows() const;
    QVector<Token> tokens(int row, int side) const;
    FindResult find(const QString &query, bool caseSensitive) const;
    QVector<Span> occurrences(const QString &word, int row, int side) const;
    QString identifierAt(int row, int side, int column) const;
    QString selectionText(int side, int row0, int column0, int row1, int column1) const;
    QString highlightedWord() const;
    QString reviewMarkdown() const;
    static QVector<MarkdownSpan> markdownSpans(const QString &text);

    void openPath(const QString &path); // A folder opens as a repository, a file as a patch.

signals:
    void stateChanged();
    void activateRequested();
    void closeRequested();
    void imageReady(int request, const QImage &image, qint64 changed, qint64 total);

private:
    Bridge() = default;
};
