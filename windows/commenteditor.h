// Inline comment composer with live Markdown styling.
#pragma once
#include <QFrame>
#include <QString>

class QPlainTextEdit;
class QPushButton;
class QSyntaxHighlighter;

QString markdownToHtml(const QString &text);

class CommentEditor : public QFrame {
    Q_OBJECT
public:
    CommentEditor(const QString &title, const QString &saveLabel, const QString &text, QWidget *parent);
    void focusEditor();
    void refreshTheme();

protected:
    bool eventFilter(QObject *, QEvent *) override;

private:
    void save();
    QPlainTextEdit *edit;
    QPushButton *saveButton;
    QSyntaxHighlighter *highlighter;
};
