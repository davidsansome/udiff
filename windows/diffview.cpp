#include "diffview.h"

#include "commenteditor.h"
#include "theme.h"

#include <QAbstractTextDocumentLayout>
#include <QApplication>
#include <QClipboard>
#include <QContextMenuEvent>
#include <QJsonObject>
#include <QJsonValue>
#include <QLocale>
#include <QMenu>
#include <QPainter>
#include <QPainterPath>
#include <QScrollBar>
#include <QTextDocument>
#include <QTimer>
#include <QToolTip>
#include <algorithm>
#include <cmath>

namespace {
constexpr int kHeader = 36, kDivider = 30, kSpacer = 14, kFooter = 8, kEditor = 184;
constexpr int kTextPad = 4, kTextRight = 20, kRadius = 8;
constexpr int kImageBar = 32, kImagePad = 28;

bool isOff(const QRect &r) { return r.width() <= 0 || r.height() <= 0; }

QSize fitted(int w, int h, int maxW, int maxH) {
    if (w <= 0 || h <= 0) return QSize(qMin(maxW, 240), qMin(maxH, 140));
    const double s = std::min({1.0, double(maxW) / w, double(maxH) / h});
    return QSize(qMax(1, int(w * s)), qMax(1, int(h * s)));
}

// Columns a line needs, counting CJK and emoji as two.
int visualColumns(const QString &s) {
    int n = 0;
    for (QChar c : s) n += c.unicode() >= 0x1100 && !c.isLowSurrogate() ? 2 : 1;
    return n;
}
} // namespace

DiffView::DiffView(QWidget *parent) : QAbstractScrollArea(parent) {
    setFrameShape(QFrame::NoFrame);
    setFocusPolicy(Qt::StrongFocus);
    viewport()->setMouseTracking(true);
    viewport()->setAttribute(Qt::WA_OpaquePaintEvent);
    verticalScrollBar()->setSingleStep(40);
    setFontSize(fontSetting);

    autoScroll = new QTimer(this);
    autoScroll->setInterval(30);
    connect(autoScroll, &QTimer::timeout, this, [this] {
        const int y = lastMouse.y();
        const int over = y < 0 ? y : y > viewport()->height() ? y - viewport()->height() : 0;
        if (!over || !dragging || selection.anchor.row < 0) return;
        verticalScrollBar()->setValue(verticalScrollBar()->value() + qBound(-60, over, 60));
        const Hit h = hitTest(lastMouse, true);
        if (h.row >= 0) { selection.head = {h.row, h.column}; viewport()->update(); }
    });
    connect(&Bridge::instance(), &Bridge::imageReady, this,
            [this](int request, const QImage &img, qint64 changed, qint64 total) {
                auto it = images.find(request);
                if (it == images.end()) return;
                *it = {img, true, changed, total};
                viewport()->update();
            });
}

DiffView::~DiffView() = default;

// ---- Data ------------------------------------------------------------------------------------

void DiffView::setDocument(const QJsonArray &f) {
    files = f;
    generation++;
    images.clear();
    comments.clear();
    visibleFile = -1;
    clearSelection();
    verticalScrollBar()->setValue(0);
    horizontalScrollBar()->setValue(0);
    reloadRows();
}

void DiffView::setState(const QJsonObject &state) {
    const QJsonArray modes = state["imageModes"].toArray(), compare = state["compareNew"].toArray();
    if (modes == imageModes && compare == compareNew) return;
    imageModes = modes;
    compareNew = compare;
    layoutRows();
}

void DiffView::reloadRows() {
    // Anchor on the first visible line so expanding a gap above it doesn't move what's being read.
    int anchorFile = -1, anchorOld = -1, anchorNew = -1, anchorOffset = 0;
    const int top = verticalScrollBar()->value();
    for (int i = rowAt(top); i >= 0 && i < rows.size(); i++) {
        if (rows[i].type != RowType::Code) continue;
        anchorFile = rows[i].file;
        anchorOld = rows[i].line[Old];
        anchorNew = rows[i].line[New];
        anchorOffset = tops[i] - top;
        break;
    }
    // Row numbers shift, so carry the selection across by line number.
    struct Anchor { int file = -1, line = -1; };
    const auto describe = [this](const Position &p) {
        return p.row >= 0 && p.row < rows.size() ? Anchor{rows[p.row].file, rows[p.row].line[selection.side]} : Anchor{};
    };
    const Anchor a = describe(selection.anchor), h = describe(selection.head);

    rows = Bridge::instance().rows();
    layouts.clear();
    fileHeader.clear();
    contentColumns = 0;
    int maxLine = 0, restore = -1, newAnchor = -1, newHead = -1;
    for (int i = 0; i < rows.size(); i++) {
        const Row &r = rows[i];
        if (r.type == RowType::Header) fileHeader[r.file] = i;
        if (r.type != RowType::Code) continue;
        for (int s : {Old, New}) {
            contentColumns = qMax(contentColumns, visualColumns(r.text[s]));
            maxLine = qMax(maxLine, r.line[s]);
        }
        if (restore < 0 && r.file == anchorFile && r.line[Old] == anchorOld && r.line[New] == anchorNew) restore = i;
        if (selection.active && r.line[selection.side] >= 0) {
            if (r.file == a.file && r.line[selection.side] == a.line) newAnchor = i;
            if (r.file == h.file && r.line[selection.side] == h.line) newHead = i;
        }
    }
    if (newAnchor >= 0 && newHead >= 0) {
        selection.anchor.row = newAnchor;
        selection.head.row = newHead;
    } else {
        clearSelection();
    }
    gutterWidth = qMax(48, int(QFontMetricsF(gutterFont).horizontalAdvance('9') * QString::number(maxLine).size()) + 28);
    hoverGutterRow = -1;
    layoutRows();
    if (restore >= 0) setScrollTop(tops[restore] - anchorOffset);
    runFind(false);
}

void DiffView::reloadHighlights() {
    layouts.clear();
    viewport()->update();
}

void DiffView::setFontSize(double size) {
    fontSetting = size;
    font = codeFont(size);
    gutterFont = monoFont(qMax(10, font.pixelSize() - 2));
    advance = QFontMetricsF(font).horizontalAdvance('M');
    codeHeight = int(std::ceil(font.pixelSize() * 1.5));
    layouts.clear();
    layoutRows();
}

void DiffView::refreshTheme() {
    layouts.clear();
    comments.clear();
    if (editor) editor->refreshTheme();
    viewport()->update();
}

// ---- Geometry --------------------------------------------------------------------------------

int DiffView::cardWidth() const { return qMax(0, viewport()->width() - 2 * cardLeft()); }
int DiffView::paneLeft(int side) const { return side == Old ? cardLeft() : cardLeft() + cardWidth() / 2 + 1; }
int DiffView::paneWidth(int side) const { return side == Old ? cardWidth() / 2 : cardWidth() - cardWidth() / 2 - 1; }
int DiffView::codeLeft(int side) const { return paneLeft(side) + gutterWidth + kTextPad - horizontalScrollBar()->value(); }

int DiffView::measure(const Row &r) {
    switch (r.type) {
    case RowType::Spacer: return kSpacer;
    case RowType::Header: return kHeader;
    case RowType::Binary: return 44;
    case RowType::Empty: return 40;
    case RowType::Code: return codeHeight;
    case RowType::Divider: return kDivider;
    case RowType::Footer: return kFooter;
    case RowType::CommentEditor:
    case RowType::Composer: return kEditor;
    case RowType::CommentCard: {
        const int width = paneWidth(r.side) - 20 - 24;
        return int(std::ceil(commentDocument(r, qMax(80, width)).size().height())) + 10 + 18 + 24;
    }
    case RowType::Image: {
        const QJsonObject img = files[r.file].toObject()["image"].toObject();
        const QJsonObject o = img["old"].toObject(), n = img["new"].toObject();
        const int ow = o["width"].toInt(), oh = o["height"].toInt(), nw = n["width"].toInt(), nh = n["height"].toInt();
        int area;
        if (imageModes[r.file].toInt() == 0) {
            const int w = qMax(120, cardWidth() / 2 - 28);
            const int a = oh ? fitted(ow, oh, w, 440).height() : 0, b = nh ? fitted(nw, nh, w, 440).height() : 0;
            area = qBound(120, qMax(a, b), 440);
        } else {
            area = qBound(140, fitted(qMax(ow, nw), qMax(oh, nh), qMax(200, cardWidth() - 28), 500).height(), 500);
        }
        return kImageBar + kImagePad + area;
    }
    }
    return 0;
}

void DiffView::layoutRows() {
    tops.resize(rows.size() + 1);
    int y = 0;
    for (int i = 0; i < rows.size(); i++) {
        tops[i] = y;
        y += measure(rows[i]);
    }
    tops[rows.size()] = y;
    updateScrollBars();
    placeEditor();
    viewport()->update();
}

void DiffView::updateScrollBars() {
    const int height = viewport()->height();
    verticalScrollBar()->setPageStep(height);
    verticalScrollBar()->setRange(0, qMax(0, (tops.isEmpty() ? 0 : tops.last()) - height));
    const int visible = qMax(1, paneWidth(Old) - gutterWidth - kTextPad);
    const int needed = int(std::ceil(contentColumns * advance)) + kTextRight;
    horizontalScrollBar()->setPageStep(visible);
    horizontalScrollBar()->setSingleStep(int(advance * 4));
    horizontalScrollBar()->setRange(0, qMax(0, needed - visible));
}

int DiffView::rowAt(int y) const {
    if (rows.isEmpty() || tops.size() != rows.size() + 1) return -1;
    const auto it = std::upper_bound(tops.begin(), tops.end(), y);
    return qBound(0, int(it - tops.begin()) - 1, int(rows.size()) - 1);
}

QRect DiffView::rowRect(int row) const {
    if (row < 0 || row >= rows.size()) return {};
    return QRect(0, tops[row] - verticalScrollBar()->value(), viewport()->width(), tops[row + 1] - tops[row]);
}

QPoint DiffView::columnPoint(int row, int side, int column) const {
    const QRect r = rowRect(row);
    const qreal x = const_cast<DiffView *>(this)->layoutFor(row, side).lineAt(0).cursorToX(column);
    return QPoint(codeLeft(side) + int(x + advance / 2), r.center().y());
}

QPoint DiffView::buttonPoint(int row, const QString &label) {
    for (const Button &b : buttonsFor(row, rowRect(row)))
        if (b.label == label) return b.rect.center();
    return {-1, -1};
}

void DiffView::setScrollTop(int y) { verticalScrollBar()->setValue(y); }

void DiffView::scrollToFile(int file) {
    const int row = headerRow(file);
    if (row >= 0) setScrollTop(tops[row] - kSpacer / 2);
}

void DiffView::centerRow(int row) {
    const QRect r = rowRect(row);
    const int margin = qMin(80, viewport()->height() / 5);
    if (r.top() > kHeader + margin && r.bottom() < viewport()->height() - margin) return;
    const int middle = kHeader + (viewport()->height() - kHeader) / 2;
    setScrollTop((tops[row] + tops[row + 1]) / 2 - middle);
}

// The file whose header is pinned, and how far the next file has pushed it up.
int DiffView::stickyFile(int *offset) const {
    const int top = verticalScrollBar()->value();
    const int index = rowAt(top);
    if (index < 0 || rows[index].file < 0) return -1;
    const int file = rows[index].file, header = headerRow(file);
    if (header < 0 || top <= tops[header]) return -1;
    int end = header;
    while (end < rows.size() && rows[end].file == file && rows[end].type != RowType::Footer) end++;
    const int limit = tops[qMin(end, int(rows.size()) - 1)] - top;
    if (limit <= 0) return -1;
    *offset = qMin(0, limit - kHeader);
    return file;
}

// ---- Painting --------------------------------------------------------------------------------

void DiffView::paintEvent(QPaintEvent *event) {
    const Theme &t = Theme::current();
    QPainter p(viewport());
    p.fillRect(event->rect(), t.canvas);
    if (rows.isEmpty()) return;
    p.setRenderHint(QPainter::Antialiasing);

    const int top = verticalScrollBar()->value();
    const int last = rowAt(top + event->rect().bottom());
    for (int i = rowAt(top + event->rect().top()); i <= last; i++) paintRow(p, i, rowRect(i));

    int offset = 0;
    const int file = stickyFile(&offset);
    if (file >= 0) {
        const QRect r(0, offset, viewport()->width(), kHeader);
        p.fillRect(r, t.canvas);
        paintHeader(p, headerRow(file), r);
        QLinearGradient shadow(0, r.bottom() + 1, 0, r.bottom() + 9);
        shadow.setColorAt(0, QColor(0, 0, 0, t.dark ? 90 : 36));
        shadow.setColorAt(1, QColor(0, 0, 0, 0));
        p.fillRect(QRect(cardLeft(), r.bottom() + 1, cardWidth(), 8), shadow);
    }
    if (layouts.size() > 4000) layouts.clear(); // bounds memory on very long scrolls
}

void DiffView::paintRow(QPainter &p, int i, const QRect &r) {
    const Theme &t = Theme::current();
    const QRect card(cardLeft(), r.top(), cardWidth(), r.height());
    switch (rows[i].type) {
    case RowType::Spacer: break;
    case RowType::Header: paintHeader(p, i, r); break;
    case RowType::Code: paintCode(p, i, r); break;
    case RowType::Divider: paintDivider(p, i, r); break;
    case RowType::Image: paintImage(p, i, r); break;
    case RowType::Binary:
    case RowType::Empty:
        p.fillRect(card, t.card);
        p.setFont(uiFont(13));
        p.setPen(t.secondary);
        p.drawText(card, Qt::AlignCenter,
                   rows[i].type == RowType::Binary ? tr("Binary file changed") : tr("No content changes"));
        paintCardSides(p, r);
        break;
    case RowType::CommentCard:
    case RowType::CommentEditor:
    case RowType::Composer: paintComment(p, i, r); break;
    case RowType::Footer: {
        p.save();
        p.setClipRect(r);
        const QRectF shape = QRectF(card).adjusted(0.5, -20, -0.5, -0.5);
        p.setPen(t.cardBorder);
        p.setBrush(t.card);
        p.drawRoundedRect(shape, kRadius, kRadius);
        p.restore();
        break;
    }
    }
}

void DiffView::paintCardSides(QPainter &p, const QRect &r) {
    const QColor c = Theme::current().cardBorder;
    p.fillRect(QRect(cardLeft(), r.top(), 1, r.height()), c);
    p.fillRect(QRect(cardLeft() + cardWidth() - 1, r.top(), 1, r.height()), c);
}

void DiffView::paintHeader(QPainter &p, int i, const QRect &r) {
    const Theme &t = Theme::current();
    const QJsonObject f = files[rows[i].file].toObject();
    const QRect card(cardLeft(), r.top(), cardWidth(), r.height());

    p.save();
    p.setClipRect(r, Qt::IntersectClip);
    p.setPen(t.cardBorder);
    p.setBrush(t.header);
    p.drawRoundedRect(QRectF(card).adjusted(0.5, 0.5, -0.5, 20), kRadius, kRadius);
    p.fillRect(QRect(card.left(), card.bottom(), card.width(), 1), t.cardBorder);

    const QVector<Button> buttons = buttonsFor(i, r);
    int right = buttons.isEmpty() ? card.right() - 12 : buttons.first().rect.left() - 10;

    if (!f.contains("image")) {
        const QFont counts = monoFont(12, QFont::DemiBold);
        p.setFont(counts);
        const QFontMetrics fm(counts);
        const auto count = [&](const QString &s, QColor c) {
            const int w = fm.horizontalAdvance(s);
            p.setPen(c);
            p.drawText(QRect(right - w, r.top(), w, r.height()), Qt::AlignVCenter, s);
            right -= w + 6;
        };
        count(QStringLiteral("-%1").arg(f["deleted"].toInt()), t.red);
        count(QStringLiteral("+%1").arg(f["added"].toInt()), t.green);
        right -= 6;
    }

    // Status badge
    const QString status = f["status"].toString();
    const QColor sc = t.statusColor(status);
    const QRect badge(card.left() + 12, r.center().y() - 9, 19, 19);
    p.setPen(Qt::NoPen);
    p.setBrush(withAlpha(sc, 0.16));
    p.drawRoundedRect(badge, 4, 4);
    p.setPen(sc);
    p.setFont(monoFont(11, QFont::Bold));
    p.drawText(badge, Qt::AlignCenter, Theme::statusLetter(status));

    // Path, then the language badge directly after it
    const QFont badgeFont = uiFont(11, QFont::Medium), pathFont = monoFont(13, QFont::DemiBold);
    const QString type = f["badge"].toString();
    const int typeWidth = QFontMetrics(badgeFont).horizontalAdvance(type) + 14;
    const int left = badge.right() + 9;
    const QFontMetrics pm(pathFont);
    const QString path = pm.elidedText(f["path"].toString(), Qt::ElideMiddle, qMax(0, right - left - typeWidth - 12));
    p.setFont(pathFont);
    p.setPen(t.text);
    p.drawText(QRect(left, r.top(), right - left, r.height()), Qt::AlignVCenter, path);
    const QRect tb(left + pm.horizontalAdvance(path) + 9, r.center().y() - 9, typeWidth, 19);
    if (tb.right() < right) {
        p.setPen(Qt::NoPen);
        p.setBrush(withAlpha(t.text, 0.08));
        p.drawRoundedRect(tb, 9, 9);
        p.setPen(t.secondary);
        p.setFont(badgeFont);
        p.drawText(tb, Qt::AlignCenter, type);
    }
    paintButtons(p, buttons);
    p.restore();
}

QVector<DiffView::Button> DiffView::buttonsFor(int i, const QRect &r) {
    QVector<Button> out;
    if (i < 0 || i >= rows.size()) return out;
    const Row &row = rows[i];
    const int file = row.file, right = cardLeft() + cardWidth() - 12, middle = r.center().y();
    const auto width = [](const QString &s, const QFont &f) { return QFontMetrics(f).horizontalAdvance(s); };

    if (row.type == RowType::Header) {
        const QJsonObject f = files[file].toObject();
        const QFont ui = uiFont(12);
        int x = right;
        const auto prepend = [&](const QString &label, bool checked, bool pill, std::function<void()> action) {
            const int w = width(label, ui) + (pill ? 18 : 10);
            x -= w;
            out.prepend({QRect(x, middle - 11, w, 23), label, QString(), checked, pill, std::move(action)});
            x -= 4;
        };
        if (f.contains("image")) {
            const int mode = imageModes[file].toInt();
            prepend(tr("Compare"), mode == 2, true, [file] { udiff_set_image_mode(file, 2); });
            prepend(tr("Pixel Diff"), mode == 1, true, [file] { udiff_set_image_mode(file, 1); });
            prepend(tr("Side by Side"), mode == 0, true, [file] { udiff_set_image_mode(file, 0); });
        } else if (f["expandable"].toBool()) {
            prepend(tr("Collapse"), false, false, [file] { udiff_expand_file(file, 0); });
            prepend(tr("Expand All"), false, false, [file] { udiff_expand_file(file, 1); });
        }
    } else if (row.type == RowType::Divider && !(row.flags & Unloaded)) {
        const QFont mono = monoFont(11, QFont::Medium);
        const auto button = [&](int x, const QString &label, const QString &tip, int action) {
            const int w = width(label, mono) + 16;
            out.append({QRect(x, middle - 9, w, 19), label, tip, false, true, [i, action] { udiff_expand_row(i, action); }});
            return w + 5;
        };
        const bool blocks = row.flags & SupportsBlocks;
        int x = cardLeft() + 12;
        if (row.flags & CanExpandDown) {
            x += button(x, QStringLiteral("↓ +10"), tr("Expand 10 lines downward"), UDIFF_EXPAND_DOWN_10);
            if (blocks) button(x, QStringLiteral("↓ +block"), tr("Expand next code block downward"), UDIFF_EXPAND_DOWN_BLOCK);
        }
        button(cardLeft() + cardWidth() / 2 + 70, QStringLiteral("↕ +all"), tr("Expand entire hidden section"), UDIFF_EXPAND_ALL);
        if (row.flags & CanExpandUp) {
            x = right - width(QStringLiteral("↑ +10"), mono) - 16;
            button(x, QStringLiteral("↑ +10"), tr("Expand 10 lines upward"), UDIFF_EXPAND_UP_10);
            if (blocks) {
                x -= width(QStringLiteral("↑ +block"), mono) + 16 + 5;
                button(x, QStringLiteral("↑ +block"), tr("Expand enclosing code block upward"), UDIFF_EXPAND_UP_BLOCK);
            }
        }
    } else if (row.type == RowType::CommentCard) {
        const QRect box = commentRect(row, r);
        const QByteArray id = row.commentId.toUtf8();
        const QFont ui = uiFont(11);
        const int dw = width(tr("Delete"), ui) + 10, ew = width(tr("Edit"), ui) + 10;
        out.append({QRect(box.right() - 8 - dw - ew, box.top() + 6, ew, 19), tr("Edit"), QString(), false, false,
                    [id] { udiff_edit_comment(id.constData()); }});
        out.append({QRect(box.right() - 8 - dw, box.top() + 6, dw, 19), tr("Delete"), QString(), false, false,
                    [id] { udiff_delete_comment(id.constData()); }});
    } else if (row.type == RowType::Image && imageModes[file].toInt() == 2) {
        const QJsonObject img = files[file].toObject()["image"].toObject();
        const bool hasOld = img["old"].toObject()["bytes"].toInt() >= 0, hasNew = img["new"].toObject()["bytes"].toInt() >= 0;
        const bool showNew = compareNew[file].toBool();
        int x = cardLeft() + 12;
        const auto choice = [&](const QString &label, bool checked, int value) {
            const int w = width(label, uiFont(12)) + 18;
            out.append({QRect(x, r.top() + 5, w, 22), label, QString(), checked, true,
                        [file, value] { udiff_set_compare_new(file, value); }});
            x += w + 4;
        };
        if (hasOld) choice(tr("Before"), !showNew, 0);
        if (hasNew) choice(tr("After"), showNew, 1);
    }
    return out;
}

void DiffView::paintButtons(QPainter &p, const QVector<Button> &buttons) {
    const Theme &t = Theme::current();
    for (const Button &b : buttons) {
        const bool hot = b.rect.contains(lastMouse), mono = b.label.contains('+');
        const qreal radius = mono ? b.rect.height() / 2.0 : 5;
        QColor fill = Qt::transparent, ink = t.accent, line = Qt::transparent;
        if (b.checked || (hot && b.pill && mono)) {
            fill = t.accent;
            ink = t.accent.lightnessF() > 0.6 ? Qt::black : Qt::white;
        } else if (b.pill) {
            fill = withAlpha(t.accent, hot ? 0.2 : 0.10);
            line = withAlpha(t.accent, 0.22);
        } else if (hot) {
            fill = withAlpha(t.text, 0.08);
        }
        p.setPen(line);
        p.setBrush(fill);
        p.drawRoundedRect(QRectF(b.rect).adjusted(0.5, 0.5, -0.5, -0.5), radius, radius);
        p.setPen(ink);
        p.setFont(mono ? monoFont(11, QFont::Medium) : uiFont(b.rect.height() < 20 ? 11 : 12));
        p.drawText(b.rect, Qt::AlignCenter, b.label);
    }
}

void DiffView::paintDivider(QPainter &p, int i, const QRect &r) {
    const Theme &t = Theme::current();
    const Row &row = rows[i];
    const QRect card(cardLeft(), r.top(), cardWidth(), r.height());
    p.fillRect(card, t.card);
    p.fillRect(card, withAlpha(t.accent, 0.05));
    p.fillRect(QRect(card.left(), card.top(), card.width(), 1), withAlpha(t.accent, 0.16));
    p.fillRect(QRect(card.left(), card.bottom(), card.width(), 1), withAlpha(t.accent, 0.16));
    p.setPen(t.secondary);
    p.setFont(uiFont(12));
    const bool one = row.hiddenLines == 1;
    if (row.flags & Unloaded) {
        p.drawText(card, Qt::AlignCenter,
                   one ? tr("⋯ 1 unchanged line omitted in patch") : tr("⋯ %1 unchanged lines omitted in patch").arg(row.hiddenLines));
    } else {
        QString label = one ? tr("1 hidden line") : tr("%1 hidden lines").arg(row.hiddenLines);
        if (files[row.file].toObject()["status"].toString() == "deleted") label = tr("File deleted · ") + label;
        p.drawText(QRect(card.left(), card.top(), cardWidth() / 2 + 60, card.height()), Qt::AlignVCenter | Qt::AlignRight, label);
        paintButtons(p, buttonsFor(i, r));
    }
    paintCardSides(p, r);
}

void DiffView::paintCode(QPainter &p, int i, const QRect &r) {
    const Theme &t = Theme::current();
    p.fillRect(QRect(cardLeft(), r.top(), cardWidth(), r.height()), t.card);
    for (int s : {Old, New}) paintPane(p, i, s, r);
    p.fillRect(QRect(cardLeft() + cardWidth() / 2, r.top(), 1, r.height()), t.separator);
    paintCardSides(p, r);
}

QTextLayout &DiffView::layoutFor(int i, int side) {
    auto &slot = layouts[qint64(i) * 2 + side];
    if (!slot) {
        const Theme &t = Theme::current();
        slot = std::make_shared<QTextLayout>(rows[i].text[side], font);
        QTextOption option;
        option.setWrapMode(QTextOption::NoWrap);
        slot->setTextOption(option);
        QList<QTextLayout::FormatRange> formats;
        for (const Token &token : Bridge::instance().tokens(i, side)) {
            QTextLayout::FormatRange f;
            f.start = token.start;
            f.length = token.length;
            f.format.setForeground(t.syntax[qBound(0, token.capture, 11)]);
            formats.append(f);
        }
        slot->setFormats(formats);
        slot->beginLayout();
        QTextLine line = slot->createLine();
        line.setLineWidth(1e7);
        slot->endLayout();
    }
    return *slot;
}

void DiffView::paintPane(QPainter &p, int i, int side, const QRect &r) {
    const Theme &t = Theme::current();
    const Row &row = rows[i];
    const int left = paneLeft(side), width = paneWidth(side), h = r.height();
    const QRect pane(left, r.top(), width, h);

    QColor bg;
    switch (row.kind) {
    case RowKind::Added: bg = side == New ? t.addedLine : t.emptyPane; break;
    case RowKind::Deleted: bg = side == Old ? t.deletedLine : t.emptyPane; break;
    case RowKind::Modified: bg = side == New ? t.modifiedAdded : t.modifiedDeleted; break;
    case RowKind::Unchanged: break;
    }
    if (bg.isValid()) p.fillRect(pane, bg);

    const QRect gutter(left, r.top(), gutterWidth, h);
    p.fillRect(gutter, t.gutter);
    if (row.line[side] >= 0) {
        if (hoverGutterRow == i && hoverGutterSide == side) {
            p.fillRect(gutter, withAlpha(t.accent, 0.11));
            const int size = qBound(12, h - 3, 16);
            const QRectF box(left + 4, r.top() + (h - size) / 2.0, size, size);
            p.setPen(Qt::NoPen);
            p.setBrush(t.accent);
            p.drawRoundedRect(box, 3.5, 3.5);
            p.setPen(QPen(t.accent.lightnessF() > 0.6 ? Qt::black : Qt::white, 1.5, Qt::SolidLine, Qt::RoundCap));
            const QPointF c = box.center();
            const double arm = size * 0.27;
            p.drawLine(QPointF(c.x() - arm, c.y()), QPointF(c.x() + arm, c.y()));
            p.drawLine(QPointF(c.x(), c.y() - arm), QPointF(c.x(), c.y() + arm));
        }
        p.setFont(gutterFont);
        p.setPen(t.tertiary);
        p.drawText(gutter.adjusted(0, 0, -6, 0), Qt::AlignVCenter | Qt::AlignRight, QString::number(row.line[side]));
    }

    const QString &text = row.text[side];
    if (text.isNull()) return;

    p.save();
    p.setClipRect(QRect(left + gutterWidth, r.top(), width - gutterWidth, h), Qt::IntersectClip);
    QTextLayout &layout = layoutFor(i, side);
    const QTextLine line = layout.lineAt(0);
    const double origin = codeLeft(side);
    const auto x = [&](int column) { return origin + line.cursorToX(qBound(0, column, int(text.size()))); };
    const auto pill = [&](const Span &s, QColor fill, QColor border, double grow, double radius) {
        const double a = x(s.start), b = x(s.end());
        if (b <= a) return;
        p.setPen(border.isValid() ? QPen(border, 1) : QPen(Qt::NoPen));
        p.setBrush(fill);
        p.drawRoundedRect(QRectF(a - grow, r.top() + 1, b - a + 2 * grow, h - 2), radius, radius);
    };

    for (const Span &s : row.changed[side]) pill(s, side == Old ? t.deletedLine : t.addedLine, QColor(), 0, 2);

    if (hasSelection() && selection.side == side) {
        const Position a = selection.first(), b = selection.last();
        if (i >= a.row && i <= b.row) {
            const double from = i == a.row ? x(a.column) : x(0);
            const double to = i == b.row ? x(b.column) : qMax<double>(x(int(text.size())) + advance, left + width);
            p.fillRect(QRectF(from, r.top(), to - from, h), hasFocus() ? t.selection : t.inactiveSelection);
        }
    }
    if (!hoverWord.isEmpty())
        for (const Span &s : Bridge::instance().occurrences(hoverWord, i, side)) pill(s, t.hover, t.hoverBorder, 1, 3);

    for (const auto &[index, slot] : findByRow.value(i)) {
        const FindMatch &m = index >= 0 ? find.matches[index] : find.highlights[slot];
        if (m.side != side) continue;
        // On unchanged lines the twin of the active match lights up as well.
        bool active = index >= 0 && index == activeFind;
        if (index < 0 && activeFind >= 0) {
            const FindMatch &a = find.matches[activeFind];
            active = a.row == i && a.span.start == m.span.start;
        }
        pill(m.span, active ? t.activeFind : t.find, active ? t.activeFindBorder : t.findBorder, 0.5, 2.5);
    }

    p.setPen(t.text);
    layout.draw(&p, QPointF(origin, r.top() + (h - line.height()) / 2));
    p.restore();
    if (horizontalScrollBar()->value() > 0) p.fillRect(QRect(left + gutterWidth, r.top(), 1, h), t.separator);
}

// ---- Comments --------------------------------------------------------------------------------

QRect DiffView::commentRect(const Row &row, const QRect &r) const {
    return QRect(paneLeft(row.side) + 10, r.top() + 5, paneWidth(row.side) - 20, r.height() - 10);
}

QTextDocument &DiffView::commentDocument(const Row &row, int width) {
    auto &doc = comments[row.commentId + QLatin1Char('\n') + row.body];
    if (!doc) {
        doc = std::make_shared<QTextDocument>();
        doc->setDocumentMargin(0);
        doc->setDefaultFont(uiFont(13));
        doc->setHtml(markdownToHtml(row.body));
    }
    if (int(doc->textWidth()) != width) doc->setTextWidth(width);
    return *doc;
}

void DiffView::paintComment(QPainter &p, int i, const QRect &r) {
    const Theme &t = Theme::current();
    const Row &row = rows[i];
    p.fillRect(QRect(cardLeft(), r.top(), cardWidth(), r.height()), t.card);
    p.fillRect(QRect(paneLeft(1 - row.side), r.top(), gutterWidth, r.height()), t.gutter);
    p.fillRect(QRect(cardLeft() + cardWidth() / 2, r.top(), 1, r.height()), t.separator);
    paintCardSides(p, r);
    if (row.type != RowType::CommentCard) return; // the editor widget covers this area

    const QRect box = commentRect(row, r);
    p.setPen(withAlpha(t.accent, 0.4));
    p.setBrush(t.header);
    p.drawRoundedRect(QRectF(box).adjusted(0.5, 0.5, -0.5, -0.5), 7, 7);
    p.setPen(t.secondary);
    p.setFont(monoFont(11, QFont::DemiBold));
    p.drawText(QRect(box.left() + 12, box.top() + 6, box.width(), 19), Qt::AlignVCenter,
               (row.side == Old ? tr("Old line %1") : tr("New line %1")).arg(row.commentLine));
    paintButtons(p, buttonsFor(i, r));

    p.save();
    p.translate(box.left() + 12, box.top() + 28);
    QTextDocument &doc = commentDocument(row, qMax(80, box.width() - 24));
    QAbstractTextDocumentLayout::PaintContext context;
    context.palette.setColor(QPalette::Text, t.text);
    doc.documentLayout()->draw(&p, context);
    p.restore();
}

void DiffView::placeEditor() {
    int index = -1;
    for (int i = 0; i < rows.size(); i++)
        if (rows[i].type == RowType::CommentEditor || rows[i].type == RowType::Composer) index = i;
    if (index < 0) {
        if (editor) {
            const bool hadFocus = editor->isAncestorOf(QApplication::focusWidget());
            editor->deleteLater();
            editor = nullptr;
            editorKey.clear();
            if (hadFocus) setFocus();
        }
        return;
    }
    const Row &row = rows[index];
    const QString key = QStringLiteral("%1/%2/%3/%4/%5").arg(generation).arg(row.commentId).arg(row.file).arg(row.side).arg(row.commentLine);
    if (!editor || key != editorKey) {
        delete editor;
        editorKey = key;
        const QString side = row.side == Old ? tr("old") : tr("new");
        const bool editing = row.type == RowType::CommentEditor;
        editor = new CommentEditor((editing ? tr("Edit comment on %1 line %2") : tr("Comment on %1 line %2")).arg(side).arg(row.commentLine),
                                   editing ? tr("Save") : tr("Add Comment"), row.body, viewport());
        editor->show();
        editor->focusEditor();
    }
    const QRect box = commentRect(row, rowRect(index));
    editor->setGeometry(box);
    // Slide under the pinned header instead of over it.
    int offset = 0;
    const int covered = stickyFile(&offset) >= 0 ? kHeader + offset - box.top() : 0;
    if (covered > 0) editor->setMask(QRect(0, covered, box.width(), qMax(1, box.height() - covered)));
    else editor->clearMask();
}

// ---- Images ----------------------------------------------------------------------------------

DiffView::CachedImage &DiffView::image(int file, int which) {
    const int request = (generation & 0x3ff) << 20 | (file & 0x3ffff) << 2 | which;
    auto it = images.find(request);
    if (it == images.end()) {
        it = images.insert(request, {});
        udiff_request_image(file, which, request);
    }
    return *it;
}

void DiffView::paintImage(QPainter &p, int i, const QRect &r) {
    const Theme &t = Theme::current();
    const int file = rows[i].file, mode = imageModes[file].toInt();
    const QRect card(cardLeft(), r.top(), cardWidth(), r.height());
    p.fillRect(card, t.card);
    if (mode == 0) {
        paintImagePane(p, file, 0, tr("Before"), t.red, QRect(paneLeft(Old), r.top(), paneWidth(Old), r.height()));
        paintImagePane(p, file, 1, tr("After"), t.green, QRect(paneLeft(New), r.top(), paneWidth(New), r.height()));
        p.fillRect(QRect(cardLeft() + cardWidth() / 2, r.top(), 1, r.height()), t.separator);
    } else if (mode == 1) {
        paintImagePane(p, file, 2, tr("Pixel Diff"), t.purple, card);
    } else {
        paintImagePane(p, file, compareNew[file].toBool() ? 1 : 0, QString(), Qt::transparent, card);
        paintButtons(p, buttonsFor(i, r));
    }
    paintCardSides(p, r);
}

void DiffView::paintImagePane(QPainter &p, int file, int which, const QString &title, QColor dot, const QRect &r) {
    const Theme &t = Theme::current();
    const QJsonObject img = files[file].toObject()["image"].toObject();
    const QJsonObject o = img["old"].toObject(), n = img["new"].toObject(), info = which == 0 ? o : n;
    const QRect bar(r.left(), r.top(), r.width(), kImageBar);
    p.fillRect(bar, t.header);
    p.fillRect(QRect(bar.left(), bar.bottom(), bar.width(), 1), t.separator);
    if (!title.isEmpty()) {
        p.setPen(Qt::NoPen);
        p.setBrush(dot);
        p.drawEllipse(QRectF(bar.left() + 13, bar.center().y() - 3, 7, 7));
        p.setPen(t.secondary);
        p.setFont(uiFont(12, QFont::DemiBold));
        p.drawText(bar.adjusted(27, 0, 0, 0), Qt::AlignVCenter, title);
    }

    QString detail, missing;
    const bool absent = which < 2 && info["bytes"].toInt() < 0;
    CachedImage cached;
    if (absent) missing = which == 0 ? tr("No previous image (file added)") : tr("Image deleted");
    else {
        cached = image(file, which);
        if (cached.ready && cached.image.isNull()) missing = tr("This image can't be shown");
    }
    if (which < 2 && !absent) {
        detail = QStringLiteral("%1 × %2   %3").arg(info["width"].toInt()).arg(info["height"].toInt())
                     .arg(QLocale().formattedDataSize(info["bytes"].toInt(), 1, QLocale::DataSizeTraditionalFormat));
    } else if (which == 2 && cached.ready && !cached.image.isNull()) {
        const double percent = cached.total ? 100.0 * cached.changed / cached.total : 0;
        detail = cached.changed == 0 ? tr("Identical pixels")
                                     : tr("%1 changed px (%2)").arg(QLocale().toString(cached.changed),
                                                                    percent < 0.05 ? QStringLiteral("<0.1%") : QString::number(percent, 'f', 1) + '%');
    }
    p.setPen(t.secondary);
    p.setFont(monoFont(11));
    p.drawText(bar.adjusted(0, 0, -12, 0), Qt::AlignVCenter | Qt::AlignRight, detail);

    const QRect area(r.left(), bar.bottom() + 1, r.width(), r.height() - kImageBar);
    if (!missing.isEmpty()) {
        p.setFont(uiFont(12));
        p.drawText(area, Qt::AlignCenter, missing);
        return;
    }
    if (cached.image.isNull()) return;
    const bool half = r.width() < cardWidth();
    const QSize size = fitted(cached.image.width(), cached.image.height(), r.width() - 28, half ? 440 : 500);
    QRect target(QPoint(0, 0), size);
    target.moveCenter(area.center());
    p.save();
    p.setClipRect(target, Qt::IntersectClip);
    p.fillRect(target, t.dark ? QColor(48, 48, 48) : QColor(255, 255, 255));
    for (int y = 0; y * 8 < size.height(); y++)
        for (int x = y % 2; x * 8 < size.width(); x += 2)
            p.fillRect(QRect(target.left() + x * 8, target.top() + y * 8, 8, 8), t.dark ? QColor(60, 60, 60) : QColor(232, 232, 232));
    p.setRenderHint(QPainter::SmoothPixmapTransform);
    p.drawImage(target, cached.image);
    p.restore();
    p.setPen(t.separator);
    p.setBrush(Qt::NoBrush);
    p.drawRect(QRectF(target).adjusted(-0.5, -0.5, 0.5, 0.5));
}

// ---- Input -----------------------------------------------------------------------------------

DiffView::Hit DiffView::hitTest(const QPoint &pos, bool clampToText) const {
    Hit hit;
    if (rows.isEmpty()) return hit;
    int index = rowAt(pos.y() + verticalScrollBar()->value());
    if (clampToText) {
        // Dragging: stay in the selection's side and file, and skip rows with no text there.
        const int file = rows[selection.anchor.row].file, side = selection.side;
        const int step = index < selection.anchor.row ? 1 : -1;
        while (index != selection.anchor.row
               && (rows[index].type != RowType::Code || rows[index].file != file || rows[index].text[side].isNull()))
            index += step;
        const QTextLine line = const_cast<DiffView *>(this)->layoutFor(index, side).lineAt(0);
        hit.row = index;
        hit.side = side;
        hit.column = line.xToCursor(pos.x() - codeLeft(side));
        return hit;
    }
    int offset = 0;
    if (stickyFile(&offset) >= 0 && pos.y() < kHeader + offset) return hit;
    if (rows[index].type != RowType::Code) return hit;
    for (int side : {Old, New}) {
        const int x = pos.x() - paneLeft(side);
        if (x < 0 || x >= paneWidth(side)) continue;
        hit.row = index;
        hit.side = side;
        if (x < gutterWidth) {
            hit.gutter = true;
        } else if (!rows[index].text[side].isNull()) {
            const QTextLine line = const_cast<DiffView *>(this)->layoutFor(index, side).lineAt(0);
            const double tx = pos.x() - codeLeft(side);
            if (tx >= 0 && tx < line.naturalTextWidth()) hit.column = line.xToCursor(tx, QTextLine::CursorOnCharacter);
        }
    }
    return hit;
}

void DiffView::updateHover(const QPoint &pos) {
    lastMouse = pos;
    const Hit h = hitTest(pos);
    const bool onNumber = h.gutter && rows[h.row].line[h.side] >= 0;
    const QString word = h.column >= 0 ? Bridge::instance().identifierAt(h.row, h.side, h.column) : QString();
    udiff_hover_word(word.isEmpty() ? nullptr : word.toUtf8().constData());
    hoverWord = Bridge::instance().highlightedWord();
    hoverGutterRow = onNumber ? h.row : -1;
    hoverGutterSide = h.side;

    Qt::CursorShape shape = Qt::ArrowCursor;
    if (onNumber) shape = Qt::PointingHandCursor;
    else if (h.row >= 0 && !h.gutter) shape = Qt::IBeamCursor;
    int offset = 0;
    const int sticky = stickyFile(&offset);
    const bool pinned = sticky >= 0 && pos.y() < kHeader + offset;
    const int index = pinned ? headerRow(sticky) : rowAt(pos.y() + verticalScrollBar()->value());
    for (const Button &b : buttonsFor(index, pinned ? QRect(0, offset, viewport()->width(), kHeader) : rowRect(index)))
        if (b.rect.contains(pos)) shape = Qt::PointingHandCursor;
    viewport()->setCursor(shape);
    viewport()->update();
}

void DiffView::mouseMoveEvent(QMouseEvent *e) {
    if (dragging) {
        lastMouse = e->pos();
        if ((e->pos() - pressPoint).manhattanLength() < 3 && selection.empty()) return;
        const Hit h = hitTest(e->pos(), true);
        selection.active = true;
        selection.head = {h.row, h.column};
        if (!autoScroll->isActive()) autoScroll->start();
        viewport()->update();
        return;
    }
    updateHover(e->pos());
}

void DiffView::mousePressEvent(QMouseEvent *e) {
    if (e->button() != Qt::LeftButton) return;
    setFocus();
    lastMouse = e->pos();
    int offset = 0;
    const int sticky = stickyFile(&offset);
    const bool pinned = sticky >= 0 && e->pos().y() < kHeader + offset;
    const int index = pinned ? headerRow(sticky) : rowAt(e->pos().y() + verticalScrollBar()->value());
    if (index < 0) return;
    for (const Button &b : buttonsFor(index, pinned ? QRect(0, offset, viewport()->width(), kHeader) : rowRect(index))) {
        if (b.rect.contains(e->pos())) {
            const auto action = b.action; // may rebuild the rows this button belongs to
            action();
            return;
        }
    }
    if (pinned) {
        scrollToFile(sticky);
        return;
    }
    const Hit h = hitTest(e->pos());
    if (h.row < 0) { clearSelection(); return; }
    if (h.gutter) {
        if (rows[h.row].line[h.side] >= 0) udiff_begin_comment(h.row, h.side);
        return;
    }
    if (rows[h.row].text[h.side].isNull()) { clearSelection(); return; }

    pressPoint = e->pos();
    dragging = true;
    if (e->modifiers() & Qt::ShiftModifier && selection.active && selection.side == h.side
        && rows[selection.anchor.row].file == rows[h.row].file) {
        const Hit to = hitTest(e->pos(), true);
        selection.head = {to.row, to.column};
    } else {
        selection = {};
        selection.side = h.side;
        selection.anchor = selection.head = {h.row, 0};
        const Hit at = hitTest(e->pos(), true);
        selection.anchor = selection.head = {at.row, at.column};
    }
    emit selectionChanged();
    viewport()->update();
}

void DiffView::mouseReleaseEvent(QMouseEvent *e) {
    if (!dragging) return;
    dragging = false;
    autoScroll->stop();
    if (selection.empty()) {
        // A plain click pins the word under it, or clears the pin.
        selection.active = false;
        const Hit h = hitTest(e->pos());
        const QString word = h.column >= 0 ? Bridge::instance().identifierAt(h.row, h.side, h.column) : QString();
        udiff_pin_word(word.isEmpty() ? nullptr : word.toUtf8().constData());
    }
    updateHover(e->pos());
    emit selectionChanged();
}

void DiffView::mouseDoubleClickEvent(QMouseEvent *e) {
    const Hit h = hitTest(e->pos());
    if (e->button() != Qt::LeftButton || h.row < 0 || h.gutter || h.column < 0) {
        mousePressEvent(e); // so rapid clicks on +10 all count
        return;
    }
    int32_t start = 0, length = 0;
    if (!udiff_word_range(h.row, h.side, h.column, &start, &length)) return;
    selection = {true, h.side, {h.row, start}, {h.row, start + length}};
    emit selectionChanged();
    viewport()->update();
}

void DiffView::wheelEvent(QWheelEvent *e) {
    if (e->modifiers() & Qt::ShiftModifier) {
        const int delta = e->angleDelta().y() ? e->angleDelta().y() : e->angleDelta().x();
        horizontalScrollBar()->setValue(horizontalScrollBar()->value() - delta / 2);
        e->accept();
        return;
    }
    QAbstractScrollArea::wheelEvent(e);
}

void DiffView::keyPressEvent(QKeyEvent *e) {
    QScrollBar *v = verticalScrollBar();
    if (e->matches(QKeySequence::Copy)) copySelection();
    else if (e->matches(QKeySequence::SelectAll)) {
        const int file = hasSelection() ? rows[selection.anchor.row].file : visibleFile;
        const int side = selection.side;
        int first = -1, last = -1;
        for (int i = 0; i < rows.size(); i++) {
            if (rows[i].type != RowType::Code || rows[i].file != file || rows[i].text[side].isNull()) continue;
            if (first < 0) first = i;
            last = i;
        }
        if (first < 0) return;
        selection = {true, side, {first, 0}, {last, int(rows[last].text[side].size())}};
        emit selectionChanged();
        viewport()->update();
    } else if (e->key() == Qt::Key_Escape) {
        clearSelection();
        udiff_pin_word(nullptr);
        hoverWord.clear();
        viewport()->update();
    } else if (e->key() == Qt::Key_Home) v->setValue(v->minimum());
    else if (e->key() == Qt::Key_End) v->setValue(v->maximum());
    else if (e->key() == Qt::Key_Space) v->triggerAction(e->modifiers() & Qt::ShiftModifier ? QScrollBar::SliderPageStepSub : QScrollBar::SliderPageStepAdd);
    else QAbstractScrollArea::keyPressEvent(e);
}

void DiffView::contextMenuEvent(QContextMenuEvent *e) {
    const Hit h = hitTest(viewport()->mapFrom(this, e->pos()));
    QMenu menu(this);
    QAction *copy = menu.addAction(tr("Copy"), this, &DiffView::copySelection);
    copy->setEnabled(hasSelection());
    if (h.row >= 0 && rows[h.row].line[h.side] >= 0)
        menu.addAction(tr("Add Comment"), this, [h] { udiff_begin_comment(h.row, h.side); });
    if (h.row >= 0) {
        const QString path = files[rows[h.row].file].toObject()["path"].toString();
        menu.addAction(tr("Copy File Path"), this, [path] { QApplication::clipboard()->setText(path); });
    }
    menu.exec(e->globalPos());
}

bool DiffView::viewportEvent(QEvent *e) {
    if (e->type() == QEvent::Leave && !dragging) {
        lastMouse = {-1, -1};
        hoverGutterRow = -1;
        udiff_hover_word(nullptr);
        hoverWord = Bridge::instance().highlightedWord();
        viewport()->update();
    } else if (e->type() == QEvent::ToolTip) {
        const auto *help = static_cast<QHelpEvent *>(e);
        const int index = rowAt(help->pos().y() + verticalScrollBar()->value());
        for (const Button &b : buttonsFor(index, rowRect(index)))
            if (b.rect.contains(help->pos()) && !b.tip.isEmpty()) {
                QToolTip::showText(help->globalPos(), b.tip, viewport(), b.rect);
                return true;
            }
        QToolTip::hideText();
        return true;
    }
    return QAbstractScrollArea::viewportEvent(e);
}

void DiffView::focusInEvent(QFocusEvent *e) { QAbstractScrollArea::focusInEvent(e); viewport()->update(); }
void DiffView::focusOutEvent(QFocusEvent *e) { QAbstractScrollArea::focusOutEvent(e); viewport()->update(); }
void DiffView::resizeEvent(QResizeEvent *) { layoutRows(); }

void DiffView::scrollContentsBy(int, int) {
    placeEditor();
    viewport()->update();
    const int index = rowAt(verticalScrollBar()->value() + kHeader + kSpacer);
    const int file = index >= 0 ? rows[index].file : -1;
    if (file >= 0 && file != visibleFile) {
        visibleFile = file;
        emit visibleFileChanged(file);
    }
}

void DiffView::clearSelection() {
    selection = {};
    dragging = false;
    autoScroll->stop();
    emit selectionChanged();
    viewport()->update();
}

QString DiffView::selectedText() const {
    if (!hasSelection()) return {};
    return Bridge::instance().selectionText(selection.side, selection.anchor.row, selection.anchor.column,
                                            selection.head.row, selection.head.column);
}

void DiffView::copySelection() {
    const QString text = selectedText();
    if (!text.isEmpty()) QApplication::clipboard()->setText(text);
}

// ---- Find ------------------------------------------------------------------------------------

void DiffView::setFind(const QString &query, bool caseSensitive, bool scroll) {
    findQuery = query;
    findCaseSensitive = caseSensitive;
    runFind(scroll);
}

void DiffView::runFind(bool scroll) {
    const int previous = activeFind;
    find = findQuery.isEmpty() ? FindResult() : Bridge::instance().find(findQuery, findCaseSensitive);
    findByRow.clear();
    for (int i = 0; i < find.matches.size(); i++) findByRow[find.matches[i].row].append({i, i});
    for (int i = 0; i < find.highlights.size(); i++) findByRow[find.highlights[i].row].append({-1, i});
    activeFind = -1;
    if (!find.matches.isEmpty()) {
        if (!scroll && previous >= 0 && previous < find.matches.size()) {
            activeFind = previous;
        } else {
            const int top = rowAt(verticalScrollBar()->value() + kHeader);
            activeFind = 0;
            for (int i = 0; i < find.matches.size(); i++)
                if (find.matches[i].row >= top) { activeFind = i; break; }
        }
        if (scroll) centerRow(find.matches[activeFind].row);
    }
    emit findChanged();
    viewport()->update();
}

void DiffView::stepFind(int direction) {
    const int n = int(find.matches.size());
    if (!n) return;
    activeFind = activeFind < 0 ? 0 : (activeFind + direction + n) % n;
    const FindMatch &m = find.matches[activeFind];
    centerRow(m.row);
    const double x = layoutFor(m.row, m.side).lineAt(0).cursorToX(m.span.start);
    QScrollBar *h = horizontalScrollBar();
    if (x < h->value() || x > h->value() + h->pageStep() - 40) h->setValue(int(x) - h->pageStep() / 3);
    emit findChanged();
    viewport()->update();
}
