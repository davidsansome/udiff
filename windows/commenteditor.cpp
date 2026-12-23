#include "commenteditor.h"

#include "bridge.h"
#include "theme.h"

#include <QHBoxLayout>
#include <QKeyEvent>
#include <QLabel>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QSyntaxHighlighter>
#include <QTextDocument>

namespace {

class MarkdownHighlighter : public QSyntaxHighlighter {
public:
    using QSyntaxHighlighter::QSyntaxHighlighter;

protected:
    void highlightBlock(const QString &text) override {
        const Theme &t = Theme::current();
        const int base = currentBlock().position();
        const auto apply = [&](const Span &s, const QTextCharFormat &f) {
            const int from = qMax(0, s.start - base), to = qMin(int(text.size()), s.end() - base);
            if (to > from) setFormat(from, to - from, f);
        };
        // Fenced code spans blocks, so ranges are computed over the whole document.
        if (cachedText != document()->toPlainText()) {
            cachedText = document()->toPlainText();
            cached = Bridge::markdownSpans(cachedText);
        }
        for (const MarkdownSpan &s : cached) {
            QTextCharFormat f, marker;
            marker.setForeground(t.tertiary);
            switch (s.kind) {
            case MarkdownSpan::Bold: f.setFontWeight(QFont::Bold); break;
            case MarkdownSpan::Italic: f.setFontItalic(true); break;
            case MarkdownSpan::Strikethrough: f.setFontStrikeOut(true); break;
            default:
                f.setFontFamilies({monoFont(12).family()});
                f.setBackground(withAlpha(t.text, 0.08));
            }
            apply(s.open, marker);
            apply(s.content, f);
            apply(s.close, marker);
        }
    }

private:
    QString cachedText;
    QVector<MarkdownSpan> cached;
};

QString escaped(const QString &s) {
    QString out = s.toHtmlEscaped();
    out.replace(QLatin1Char('\n'), QStringLiteral("<br>"));
    return out;
}

} // namespace

QString markdownToHtml(const QString &text) {
    const QString codeBackground = Theme::current().dark ? QStringLiteral("#3a3a3a") : QStringLiteral("#ececef");
    const QString mono = monoFont(12).family();
    QString html;
    int cursor = 0;
    for (const MarkdownSpan &s : Bridge::markdownSpans(text)) {
        const int start = s.open.start;
        if (start < cursor) continue;
        html += escaped(text.mid(cursor, start - cursor));
        const QString body = text.mid(s.content.start, s.content.length);
        switch (s.kind) {
        case MarkdownSpan::Bold: html += "<b>" + escaped(body) + "</b>"; break;
        case MarkdownSpan::Italic: html += "<i>" + escaped(body) + "</i>"; break;
        case MarkdownSpan::Strikethrough: html += "<s>" + escaped(body) + "</s>"; break;
        case MarkdownSpan::InlineCode:
            html += QStringLiteral("<span style=\"font-family:'%1';background-color:%2\">%3</span>").arg(mono, codeBackground, escaped(body));
            break;
        case MarkdownSpan::CodeBlock:
            if (html.endsWith("<br>")) html.chop(4);
            html += QStringLiteral("<table width=\"100%\" cellpadding=\"6\" bgcolor=\"%2\"><tr><td><pre style=\"font-family:'%1';margin:0\">%3</pre></td></tr></table>")
                        .arg(mono, codeBackground, body.toHtmlEscaped());
            break;
        }
        cursor = qMax(s.content.end(), s.close.end());
        if (s.kind == MarkdownSpan::CodeBlock && cursor < text.size() && text[cursor] == '\n') cursor++;
    }
    return html + escaped(text.mid(cursor));
}

CommentEditor::CommentEditor(const QString &title, const QString &saveLabel, const QString &text, QWidget *parent) : QFrame(parent) {
    setObjectName("commentEditor");
    setCursor(Qt::ArrowCursor);
    auto *heading = new QLabel(title);
    heading->setFont(uiFont(12, QFont::DemiBold));
    auto *hint = new QLabel(tr("Ctrl+Enter to save"));
    hint->setFont(uiFont(11));
    hint->setEnabled(false);

    edit = new QPlainTextEdit;
    edit->setObjectName("commentText");
    edit->setFont(uiFont(13));
    edit->setTabChangesFocus(true);
    edit->setPlaceholderText(tr("Leave a comment…"));
    edit->installEventFilter(this);
    highlighter = new MarkdownHighlighter(edit->document());
    edit->setPlainText(text);

    auto *cancel = new QPushButton(tr("Cancel"));
    saveButton = new QPushButton(saveLabel);
    saveButton->setObjectName("saveComment");
    saveButton->setDefault(true);

    auto *top = new QHBoxLayout;
    top->addWidget(heading);
    top->addStretch();
    top->addWidget(hint);
    auto *bottom = new QHBoxLayout;
    bottom->addStretch();
    bottom->addWidget(cancel);
    bottom->addWidget(saveButton);
    auto *layout = new QVBoxLayout(this);
    layout->setContentsMargins(10, 8, 10, 8);
    layout->setSpacing(6);
    layout->addLayout(top);
    layout->addWidget(edit);
    layout->addLayout(bottom);

    const auto sync = [this] { saveButton->setEnabled(!edit->toPlainText().trimmed().isEmpty()); };
    sync();
    connect(edit, &QPlainTextEdit::textChanged, this, [this, sync] {
        udiff_set_draft(edit->toPlainText().toUtf8().constData());
        sync();
    });
    // Queued: saving rebuilds the rows, which destroys this widget.
    connect(saveButton, &QPushButton::clicked, this, &CommentEditor::save, Qt::QueuedConnection);
    connect(cancel, &QPushButton::clicked, this, [] { udiff_cancel_draft(); }, Qt::QueuedConnection);
    refreshTheme();
}

void CommentEditor::refreshTheme() {
    const Theme &t = Theme::current();
    setStyleSheet(QStringLiteral("#commentEditor{background:%1;border:1px solid %2;border-radius:7px}").arg(t.header.name(), t.accent.name()));
    highlighter->rehighlight();
}

void CommentEditor::focusEditor() {
    edit->setFocus();
    edit->moveCursor(QTextCursor::End);
}

void CommentEditor::save() {
    if (saveButton->isEnabled()) udiff_save_draft();
}

bool CommentEditor::eventFilter(QObject *object, QEvent *event) {
    if (event->type() == QEvent::KeyPress) {
        const auto *key = static_cast<QKeyEvent *>(event);
        if ((key->key() == Qt::Key_Return || key->key() == Qt::Key_Enter) && key->modifiers() & Qt::ControlModifier) {
            QMetaObject::invokeMethod(this, &CommentEditor::save, Qt::QueuedConnection);
            return true;
        }
        if (key->key() == Qt::Key_Escape) {
            QMetaObject::invokeMethod(this, [] { udiff_cancel_draft(); }, Qt::QueuedConnection);
            return true;
        }
    }
    return QFrame::eventFilter(object, event);
}
