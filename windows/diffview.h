// The scrolling side-by-side diff: every row is painted here except the comment editor.
#pragma once
#include "bridge.h"

#include <QAbstractScrollArea>
#include <QHash>
#include <QJsonArray>
#include <QTextLayout>
#include <functional>
#include <memory>

class CommentEditor;
class QTextDocument;

class DiffView : public QAbstractScrollArea {
    Q_OBJECT
public:
    explicit DiffView(QWidget *parent = nullptr);
    ~DiffView() override;

    void setDocument(const QJsonArray &files); // New document: scrolls to the top.
    void setState(const QJsonObject &state);   // Per-file image modes and similar.
    void reloadRows();                         // Same document, different rows: keeps the scroll position.
    void reloadHighlights();
    void setFontSize(double size);
    void refreshTheme();
    void scrollToFile(int file);

    void setFind(const QString &query, bool caseSensitive, bool scroll);
    void stepFind(int direction);
    int matchCount() const { return int(find.matches.size()); }
    int activeMatch() const { return activeFind; }

    bool hasSelection() const { return selection.active && !selection.empty(); }
    QString selectedText() const;
    void copySelection();

    const QVector<Row> &allRows() const { return rows; }
    QRect rowRect(int row) const; // In viewport coordinates.
    QPoint columnPoint(int row, int side, int column) const;
    QPoint buttonPoint(int row, const QString &label);

signals:
    void visibleFileChanged(int file);
    void findChanged();
    void selectionChanged();

protected:
    void paintEvent(QPaintEvent *) override;
    void resizeEvent(QResizeEvent *) override;
    void scrollContentsBy(int, int) override;
    void mouseMoveEvent(QMouseEvent *) override;
    void mousePressEvent(QMouseEvent *) override;
    void mouseReleaseEvent(QMouseEvent *) override;
    void mouseDoubleClickEvent(QMouseEvent *) override;
    void wheelEvent(QWheelEvent *) override;
    void keyPressEvent(QKeyEvent *) override;
    void contextMenuEvent(QContextMenuEvent *) override;
    void focusInEvent(QFocusEvent *) override;
    void focusOutEvent(QFocusEvent *) override;
    bool viewportEvent(QEvent *) override;

private:
    struct Button {
        QRect rect;
        QString label, tip;
        bool checked = false;
        bool pill = true;
        std::function<void()> action;
    };
    struct Position {
        int row = -1, column = 0;
        bool operator<(const Position &o) const { return row != o.row ? row < o.row : column < o.column; }
        bool operator==(const Position &o) const { return row == o.row && column == o.column; }
    };
    struct Selection {
        bool active = false;
        int side = New;
        Position anchor, head;
        bool empty() const { return anchor == head; }
        Position first() const { return anchor < head ? anchor : head; }
        Position last() const { return anchor < head ? head : anchor; }
    };
    struct Hit {
        int row = -1, side = -1, column = -1; // column is -1 past the end of the text
        bool gutter = false;
    };
    struct CachedImage {
        QImage image;
        bool ready = false;
        qint64 changed = 0, total = 0;
    };

    // Geometry
    int cardLeft() const { return 10; }
    int cardWidth() const;
    int paneLeft(int side) const;
    int paneWidth(int side) const;
    int codeLeft(int side) const;
    int measure(const Row &row);
    void layoutRows();
    int rowAt(int y) const; // y in content coordinates
    int headerRow(int file) const { return fileHeader.value(file, -1); }
    int stickyFile(int *offset) const;
    void updateScrollBars();
    void setScrollTop(int y);
    void centerRow(int row);

    // Painting
    void paintRow(QPainter &, int index, const QRect &);
    void paintCode(QPainter &, int index, const QRect &);
    void paintPane(QPainter &, int index, int side, const QRect &);
    void paintHeader(QPainter &, int index, const QRect &);
    void paintDivider(QPainter &, int index, const QRect &);
    void paintComment(QPainter &, int index, const QRect &);
    void paintImage(QPainter &, int index, const QRect &);
    void paintImagePane(QPainter &, int file, int which, const QString &title, QColor dot, const QRect &);
    void paintButtons(QPainter &, const QVector<Button> &);
    void paintCardSides(QPainter &, const QRect &);
    QVector<Button> buttonsFor(int index, const QRect &);
    QTextLayout &layoutFor(int index, int side);
    QTextDocument &commentDocument(const Row &row, int width);
    QRect commentRect(const Row &row, const QRect &) const;
    CachedImage &image(int file, int which);

    // Interaction
    Hit hitTest(const QPoint &, bool clampToText = false) const;
    void updateHover(const QPoint &);
    void placeEditor();
    void runFind(bool scroll);
    void clearSelection();

    QJsonArray files;
    QJsonArray imageModes, compareNew;
    QVector<Row> rows;
    QVector<int> tops; // rows.size() + 1 entries
    QHash<int, int> fileHeader;
    double fontSetting = 11;
    QFont font, gutterFont;
    int codeHeight = 18;
    double advance = 8;
    int contentColumns = 0;
    int gutterWidth = 48;

    QHash<qint64, std::shared_ptr<QTextLayout>> layouts;
    QHash<QString, std::shared_ptr<QTextDocument>> comments;
    QHash<int, CachedImage> images; // keyed by request id: generation, file, which
    int generation = 0;

    Selection selection;
    bool dragging = false;
    QPoint pressPoint, lastMouse{-1, -1};
    QTimer *autoScroll = nullptr;
    int hoverGutterRow = -1, hoverGutterSide = 0;
    QString hoverWord;
    int visibleFile = -1;

    QString findQuery;
    bool findCaseSensitive = false;
    FindResult find;
    QHash<int, QVector<QPair<int, int>>> findByRow; // row -> (index, or -1 for a highlight-only twin; slot)
    int activeFind = -1;

    CommentEditor *editor = nullptr;
    QString editorKey;
};
