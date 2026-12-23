// File list, commit list, and the hover card describing a commit.
#pragma once
#include <QJsonObject>
#include <QWidget>

class CommitCard;
class QLabel;
class QListWidget;
class QSplitter;
class QTimer;

class Sidebar : public QWidget {
    Q_OBJECT
public:
    explicit Sidebar(QWidget *parent = nullptr);
    void setDocument(const QJsonObject &document);
    void setCommentCounts(const QJsonArray &counts);
    void setCurrentFile(int file); // Doesn't emit fileSelected.

    QWidget *showCommitCard(const QJsonObject &commit);
    QListWidget *fileList() const { return files; }
    QListWidget *commitList() const { return commits; }

signals:
    void fileSelected(int file);
    void commitSelected(const QString &sha);

protected:
    bool eventFilter(QObject *, QEvent *) override;

private:
    void showCommitMenu(const QPoint &);
    void hoverCommit(const QJsonObject &commit, const QRect &globalAnchor);

    QWidget *summary;
    QLabel *title, *subtitle, *counts, *branch, *commitCount;
    QListWidget *files, *commits;
    QWidget *commitPane;
    QSplitter *splitter;
    CommitCard *card;
    QTimer *hoverTimer;
    QJsonObject activeCommit, pendingCommit;
    QRect pendingAnchor;
    QString host, branchURL, commitsKey;
};
