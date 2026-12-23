#include "bridge.h"

#include <QDir>
#include <QFileInfo>
#include <QJsonDocument>
#include <QWinEventNotifier>
#include <cstring>

namespace {

QString take(char *owned) {
    const QString text = QString::fromUtf8(owned);
    udiff_free(owned);
    return text;
}

QJsonObject takeJson(char *owned) {
    const QByteArray bytes(owned);
    udiff_free(owned);
    return QJsonDocument::fromJson(bytes).object();
}

// Decodes the packed buffer written by BridgeController.Writer.
class RowReader {
public:
    RowReader(const uint8_t *data, int length) : p(data), end(data + length) {}
    bool atEnd() const { return p >= end; }

    int integer() {
        if (end - p < 4) { p = end; return 0; }
        int32_t v;
        std::memcpy(&v, p, 4);
        p += 4;
        return v;
    }

    QString string() {
        const int units = integer();
        if (units < 0) return QString();
        if ((end - p) / 2 < units) { p = end; return QString(); }
        QString s(units, Qt::Uninitialized);
        std::memcpy(s.data(), p, size_t(units) * 2);
        p += qsizetype(units) * 2;
        return units == 0 ? QStringLiteral("") : s; // empty, but not null
    }

    QVector<Span> spans() {
        QVector<Span> out(qMax(0, integer()));
        for (Span &s : out) { s.start = integer(); s.length = integer(); }
        return out;
    }

private:
    const uint8_t *p;
    const uint8_t *end;
};

Bridge *bridge(void *context) { return static_cast<Bridge *>(context); }

} // namespace

Bridge &Bridge::instance() {
    static Bridge b;
    return b;
}

bool Bridge::start() {
    // Swift's main actor runs on libdispatch's main queue, which Qt's event loop knows nothing about.
    auto *notifier = new QWinEventNotifier(udiff_main_queue_handle(), this);
    connect(notifier, &QWinEventNotifier::activated, this, [] { udiff_drain_main_queue(); });

    udiff_callbacks callbacks{};
    callbacks.context = this;
    callbacks.state_changed = [](void *c) { emit bridge(c)->stateChanged(); };
    callbacks.activate = [](void *c) { emit bridge(c)->activateRequested(); };
    callbacks.close_window = [](void *c) { emit bridge(c)->closeRequested(); };
    callbacks.image_ready = [](void *c, int32_t request, int32_t w, int32_t h, int64_t changed, int64_t total,
                               const uint8_t *pixels) {
        QImage image;
        if (pixels) image = QImage(pixels, w, h, w * 4, QImage::Format_RGBA8888_Premultiplied).copy();
        emit bridge(c)->imageReady(request, image, changed, total);
    };
    return udiff_start(&callbacks) != 0;
}

QJsonObject Bridge::state() const { return takeJson(udiff_state_json()); }
QJsonObject Bridge::document() const { return takeJson(udiff_document_json()); }

QVector<Row> Bridge::rows() const {
    int32_t length = 0;
    uint8_t *data = udiff_rows(&length);
    RowReader in(data, length);
    QVector<Row> rows;
    while (!in.atEnd()) {
        Row r;
        r.type = RowType(in.integer());
        r.file = in.integer();
        switch (r.type) {
        case RowType::Code:
            r.kind = RowKind(in.integer());
            r.line[Old] = in.integer();
            r.line[New] = in.integer();
            r.text[Old] = in.string();
            r.text[New] = in.string();
            r.changed[Old] = in.spans();
            r.changed[New] = in.spans();
            break;
        case RowType::Divider:
            r.hiddenLines = in.integer();
            r.flags = in.integer();
            break;
        case RowType::CommentCard:
        case RowType::CommentEditor:
        case RowType::Composer:
            r.commentId = in.string();
            r.side = in.integer();
            r.commentLine = in.integer();
            r.body = in.string();
            break;
        default:
            break;
        }
        rows.append(r);
    }
    udiff_free(data);
    return rows;
}

QVector<Token> Bridge::tokens(int row, int side) const {
    int32_t raw[3 * 512];
    const int count = udiff_line_tokens(row, side, raw, 512);
    QVector<Token> out(count);
    for (int i = 0; i < count; i++) {
        out[i].start = raw[i * 3];
        out[i].length = raw[i * 3 + 1];
        out[i].capture = raw[i * 3 + 2];
    }
    return out;
}

FindResult Bridge::find(const QString &query, bool caseSensitive) const {
    int32_t *raw = nullptr;
    const int count = udiff_find(query.toUtf8().constData(), caseSensitive, &raw);
    FindResult result;
    for (int i = 0; i < count; i++) {
        const int32_t *r = raw + i * 5;
        (r[4] ? result.matches : result.highlights).append({r[0], r[1], {r[2], r[3]}});
    }
    udiff_free(raw);
    return result;
}

QVector<Span> Bridge::occurrences(const QString &word, int row, int side) const {
    int32_t raw[2 * 256];
    const int count = udiff_word_occurrences(word.toUtf8().constData(), row, side, raw, 256);
    QVector<Span> out(count);
    for (int i = 0; i < count; i++) out[i] = {raw[i * 2], raw[i * 2 + 1]};
    return out;
}

QString Bridge::identifierAt(int row, int side, int column) const { return take(udiff_identifier_at(row, side, column)); }
QString Bridge::highlightedWord() const { return take(udiff_highlighted_word()); }
QString Bridge::reviewMarkdown() const { return take(udiff_review_markdown()); }

QString Bridge::selectionText(int side, int row0, int column0, int row1, int column1) const {
    return take(udiff_selection_text(side, row0, column0, row1, column1));
}

QVector<MarkdownSpan> Bridge::markdownSpans(const QString &text) {
    int32_t *raw = nullptr;
    const int count = udiff_markdown_spans(text.toUtf8().constData(), &raw);
    QVector<MarkdownSpan> out;
    for (int i = 0; i < count; i++) {
        const int32_t *r = raw + i * 7;
        out.append({MarkdownSpan::Kind(r[0]), {r[1], r[2]}, {r[3], r[4]}, {r[5], r[6]}});
    }
    udiff_free(raw);
    return out;
}

void Bridge::openPath(const QString &path) {
    const QByteArray utf8 = QDir::toNativeSeparators(path).toUtf8();
    if (QFileInfo(path).isDir()) udiff_open_local(utf8.constData(), "");
    else udiff_open_patch(utf8.constData());
}
