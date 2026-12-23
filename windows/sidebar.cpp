#include "sidebar.h"

#include "theme.h"

#include <QApplication>
#include <QClipboard>
#include <QCursor>
#include <QDesktopServices>
#include <QHBoxLayout>
#include <QJsonArray>
#include <QLabel>
#include <QListWidget>
#include <QMenu>
#include <QMouseEvent>
#include <QPainter>
#include <QPushButton>
#include <QScreen>
#include <QSplitter>
#include <QStyledItemDelegate>
#include <QTextBrowser>
#include <QTimer>
#include <QUrl>

namespace {
constexpr int DataRole = Qt::UserRole, CountRole = Qt::UserRole + 1;

void paintBackground(QPainter *p, const QStyleOptionViewItem &o, bool selected) {
    const Theme &t = Theme::current();
    const QRectF r = QRectF(o.rect).adjusted(4, 1, -4, -1);
    p->setPen(Qt::NoPen);
    if (selected) p->setBrush(withAlpha(t.accent, 0.18));
    else if (o.state & QStyle::State_MouseOver) p->setBrush(withAlpha(t.text, 0.06));
    else return;
    p->drawRoundedRect(r, 6, 6);
}

class FileDelegate : public QStyledItemDelegate {
public:
    using QStyledItemDelegate::QStyledItemDelegate;
    QSize sizeHint(const QStyleOptionViewItem &, const QModelIndex &) const override { return {100, 42}; }

    void paint(QPainter *p, const QStyleOptionViewItem &o, const QModelIndex &index) const override {
        const Theme &t = Theme::current();
        const QJsonObject f = index.data(DataRole).toJsonObject();
        p->save();
        p->setRenderHint(QPainter::Antialiasing);
        paintBackground(p, o, o.state & QStyle::State_Selected);

        const QString status = f["status"].toString();
        const QColor color = t.statusColor(status);
        const QRect badge(o.rect.left() + 12, o.rect.center().y() - 9, 19, 19);
        p->setPen(Qt::NoPen);
        p->setBrush(withAlpha(color, 0.16));
        p->drawRoundedRect(badge, 4, 4);
        p->setPen(color);
        p->setFont(monoFont(11, QFont::Bold));
        p->drawText(badge, Qt::AlignCenter, Theme::statusLetter(status));

        int right = o.rect.right() - 12;
        const int comments = index.data(CountRole).toInt();
        if (comments > 0) {
            const QString label = QString::number(comments);
            const QFont font = uiFont(11, QFont::DemiBold);
            const int w = qMax(18, QFontMetrics(font).horizontalAdvance(label) + 10);
            const QRect bubble(right - w, o.rect.center().y() - 8, w, 17);
            p->setPen(Qt::NoPen);
            p->setBrush(t.accent);
            p->drawRoundedRect(bubble, 8, 8);
            p->setPen(t.accent.lightnessF() > 0.6 ? Qt::black : Qt::white);
            p->setFont(font);
            p->drawText(bubble, Qt::AlignCenter, label);
            right = bubble.left() - 6;
        }

        const int left = badge.right() + 9, width = right - left;
        const QString dir = f["dir"].toString();
        const QFont name = uiFont(13, QFont::Medium), small = uiFont(11);
        p->setPen(t.text);
        p->setFont(name);
        p->drawText(QRect(left, o.rect.top() + (dir.isEmpty() ? 0 : 4), width, dir.isEmpty() ? o.rect.height() : 18),
                    Qt::AlignVCenter, QFontMetrics(name).elidedText(f["name"].toString(), Qt::ElideMiddle, width));
        p->setPen(t.secondary);
        p->setFont(small);
        p->drawText(QRect(left, o.rect.top() + 22, width, 15), Qt::AlignVCenter, QFontMetrics(small).elidedText(dir, Qt::ElideLeft, width));
        p->restore();
    }
};

class CommitDelegate : public QStyledItemDelegate {
public:
    using QStyledItemDelegate::QStyledItemDelegate;
    QSize sizeHint(const QStyleOptionViewItem &, const QModelIndex &) const override { return {100, 42}; }

    void paint(QPainter *p, const QStyleOptionViewItem &o, const QModelIndex &index) const override {
        const Theme &t = Theme::current();
        const QJsonObject c = index.data(DataRole).toJsonObject();
        const bool active = o.state & QStyle::State_Selected;
        p->save();
        p->setRenderHint(QPainter::Antialiasing);
        paintBackground(p, o, active);

        // Branch rail
        const int x = o.rect.left() + 17, middle = o.rect.center().y();
        p->setPen(QPen(withAlpha(t.text, 0.22), 1.5));
        if (index.row() > 0) p->drawLine(x, o.rect.top(), x, middle);
        if (index.row() < index.model()->rowCount() - 1) p->drawLine(x, middle, x, o.rect.bottom() + 1);
        p->setPen(Qt::NoPen);
        p->setBrush(active ? t.accent : t.secondary);
        const double radius = active ? 4 : 2.75;
        p->drawEllipse(QPointF(x, middle), radius, radius);

        const int left = o.rect.left() + 30, width = o.rect.right() - 10 - left;
        const QFont subject = uiFont(12, active ? QFont::DemiBold : QFont::Normal), small = uiFont(11);
        p->setPen(t.text);
        p->setFont(subject);
        p->drawText(QRect(left, o.rect.top() + 4, width, 18), Qt::AlignVCenter,
                    QFontMetrics(subject).elidedText(c["subject"].toString(), Qt::ElideRight, width));
        QString meta = c["short"].toString();
        if (!c["author"].toString().isEmpty()) meta += QStringLiteral(" · ") + c["author"].toString();
        p->setPen(active ? t.accent : t.secondary);
        p->setFont(small);
        p->drawText(QRect(left, o.rect.top() + 22, width, 15), Qt::AlignVCenter, QFontMetrics(small).elidedText(meta, Qt::ElideRight, width));
        p->restore();
    }
};

QListWidget *makeList(QStyledItemDelegate *delegate) {
    auto *list = new QListWidget;
    delegate->setParent(list);
    list->setItemDelegate(delegate);
    list->setMouseTracking(true);
    list->setUniformItemSizes(true);
    list->setFrameShape(QFrame::NoFrame);
    list->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    list->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    return list;
}
} // namespace

// Stays open while the pointer is over it, so links can be clicked and text selected.
class CommitCard : public QFrame {
public:
    explicit CommitCard(QWidget *parent) : QFrame(parent, Qt::ToolTip) {
        setObjectName("commitCard");
        setAttribute(Qt::WA_ShowWithoutActivating);
        setFixedWidth(440);
        meta = new QLabel;
        meta->setOpenExternalLinks(true);
        copy = new QPushButton(tr("Copy SHA"));
        connect(copy, &QPushButton::clicked, this, [this] {
            QApplication::clipboard()->setText(sha);
            copy->setText(tr("Copied"));
        });
        body = new QTextBrowser;
        body->setOpenExternalLinks(true);
        body->setFrameShape(QFrame::NoFrame);
        body->setFont(uiFont(13));
        auto *top = new QHBoxLayout;
        top->addWidget(meta, 1);
        top->addWidget(copy);
        auto *layout = new QVBoxLayout(this);
        layout->setContentsMargins(14, 10, 14, 12);
        layout->addLayout(top);
        layout->addWidget(body);
        watcher = new QTimer(this);
        watcher->setInterval(120);
        connect(watcher, &QTimer::timeout, this, [this] {
            const QPoint pos = QCursor::pos();
            const QRect zone = geometry().adjusted(-10, -10, 10, 10);
            away = zone.contains(pos) || anchor.contains(pos) ? 0 : away + 1;
            if (away >= 2) hide();
        });
    }

    void present(const QJsonObject &c, const QRect &from) {
        const Theme &t = Theme::current();
        setStyleSheet(QStringLiteral("#commitCard{background:%1;border:1px solid %2} QTextBrowser{background:transparent}")
                          .arg(t.header.name(), t.dark ? "#555" : "#c8c8cc"));
        sha = c["sha"].toString();
        copy->setText(tr("Copy SHA"));
        const QString hash = c["short"].toString().toHtmlEscaped(), url = c["url"].toString();
        meta->setText(QStringLiteral("<span style=\"font-family:'%1'\">%2</span>&nbsp; %3&nbsp; <span style='color:gray'>%4</span>")
                          .arg(monoFont(12).family(), url.isEmpty() ? hash : QStringLiteral("<a href=\"%1\">%2</a>").arg(url.toHtmlEscaped(), hash),
                               c["author"].toString().toHtmlEscaped(), c["date"].toString().toHtmlEscaped()));
        QString html = "<b>" + c["subjectHTML"].toString() + "</b>";
        if (!c["bodyHTML"].toString().isEmpty()) html += "<br><br>" + c["bodyHTML"].toString();
        body->setHtml(html);
        body->document()->setTextWidth(410);
        body->setFixedHeight(qMin(360, int(body->document()->size().height()) + 6));
        adjustSize();
        anchor = from;
        const QRect screen = QGuiApplication::screenAt(from.center()) ? QGuiApplication::screenAt(from.center())->availableGeometry()
                                                                     : QGuiApplication::primaryScreen()->availableGeometry();
        move(qMin(from.right() + 6, screen.right() - width()), qBound(screen.top(), from.top(), qMax(screen.top(), screen.bottom() - height())));
        away = 0;
        show();
        watcher->start();
    }

protected:
    void hideEvent(QHideEvent *) override { watcher->stop(); }

private:
    QLabel *meta;
    QPushButton *copy;
    QTextBrowser *body;
    QTimer *watcher;
    QRect anchor;
    QString sha;
    int away = 0;
};

Sidebar::Sidebar(QWidget *parent) : QWidget(parent) {
    summary = new QWidget;
    title = new QLabel;
    title->setFont(uiFont(14, QFont::DemiBold));
    title->setWordWrap(true);
    title->setTextFormat(Qt::PlainText);
    subtitle = new QLabel;
    subtitle->setFont(uiFont(12));
    subtitle->setTextFormat(Qt::PlainText);
    subtitle->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    counts = new QLabel;
    counts->setFont(uiFont(12));
    auto *summaryLayout = new QVBoxLayout(summary);
    summaryLayout->setContentsMargins(12, 10, 12, 10);
    summaryLayout->setSpacing(3);
    for (QLabel *label : {title, subtitle, counts}) summaryLayout->addWidget(label);

    files = makeList(new FileDelegate);
    commits = makeList(new CommitDelegate);
    commits->setContextMenuPolicy(Qt::CustomContextMenu);

    branch = new QLabel;
    branch->setFont(uiFont(12, QFont::DemiBold));
    branch->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    branch->setOpenExternalLinks(true);
    commitCount = new QLabel;
    commitCount->setFont(uiFont(11));
    commitPane = new QWidget;
    auto *branchRow = new QHBoxLayout;
    branchRow->setContentsMargins(12, 6, 12, 6);
    branchRow->addWidget(branch, 1);
    branchRow->addWidget(commitCount);
    auto *commitLayout = new QVBoxLayout(commitPane);
    commitLayout->setContentsMargins(0, 0, 0, 0);
    commitLayout->setSpacing(0);
    commitLayout->addLayout(branchRow);
    commitLayout->addWidget(commits);

    splitter = new QSplitter(Qt::Vertical);
    splitter->addWidget(files);
    splitter->addWidget(commitPane);
    splitter->setChildrenCollapsible(false);
    files->setMinimumHeight(140);
    commitPane->setMinimumHeight(160);

    auto *layout = new QVBoxLayout(this);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);
    layout->addWidget(summary);
    layout->addWidget(splitter, 1);

    card = new CommitCard(this);
    hoverTimer = new QTimer(this);
    hoverTimer->setSingleShot(true);
    hoverTimer->setInterval(400);
    connect(hoverTimer, &QTimer::timeout, this, [this] {
        // The pointer may have moved on, or another app may be in front.
        if (window()->isActiveWindow() && pendingAnchor.contains(QCursor::pos())) showCommitCard(pendingCommit);
    });
    summary->installEventFilter(this);
    commits->viewport()->installEventFilter(this);

    connect(files, &QListWidget::currentRowChanged, this, [this](int row) { if (row >= 0) emit fileSelected(row); });
    // Clicking the current file scrolls back to it.
    connect(files, &QListWidget::itemClicked, this, [this](QListWidgetItem *item) { emit fileSelected(files->row(item)); });
    connect(commits, &QListWidget::currentItemChanged, this, [this](QListWidgetItem *item) {
        card->hide();
        if (item) emit commitSelected(item->data(DataRole).toJsonObject()["sha"].toString());
    });
    connect(commits, &QWidget::customContextMenuRequested, this, &Sidebar::showCommitMenu);
}

void Sidebar::setDocument(const QJsonObject &d) {
    const Theme &t = Theme::current();
    title->setText(d["title"].toString());
    subtitle->setText(d["subtitle"].toString());
    subtitle->setToolTip(d["subtitle"].toString());
    subtitle->setVisible(!d["subtitle"].toString().isEmpty());
    const QJsonArray list = d["files"].toArray();
    counts->setText(tr("%1 file%2").arg(list.size()).arg(list.size() == 1 ? "" : "s")
                    + QStringLiteral("&nbsp; <b style='color:%1'>+%2</b>&nbsp; <b style='color:%3'>-%4</b>")
                          .arg(t.green.name()).arg(d["added"].toInt()).arg(t.red.name()).arg(d["deleted"].toInt()));

    {
        const QSignalBlocker block(files);
        files->clear();
        for (const QJsonValue &v : list) {
            auto *item = new QListWidgetItem(files);
            item->setData(DataRole, v.toObject());
            item->setData(Qt::AccessibleTextRole, v["path"].toString());
            item->setToolTip(v["path"].toString());
        }
        files->setCurrentRow(list.isEmpty() ? -1 : 0);
    }

    activeCommit = d["commit"].toObject();
    const QJsonObject b = d["branch"].toObject();
    const QJsonArray history = b["commits"].toArray();
    commitPane->setVisible(!history.isEmpty());
    host = b["host"].toString();
    // QLabel can't elide rich text, so shorten long range names here; the tooltip has the rest.
    const QString name = branch->fontMetrics().elidedText(b["name"].toString(), Qt::ElideMiddle, qMax(120, width() - 70)).toHtmlEscaped(), url = b["url"].toString();
    branch->setToolTip(b["name"].toString());
    branch->setText(url.isEmpty() ? name : QStringLiteral("<a href=\"%1\">%2</a>").arg(url.toHtmlEscaped(), name));
    commitCount->setText(QString::number(history.size()));

    // Stepping through one branch keeps its list (and scroll position); only the selection moves.
    const QSignalBlocker block(commits);
    const QString key = history.isEmpty() ? QString()
                                          : QStringLiteral("%1:%2:%3").arg(history.size()).arg(history.first()["sha"].toString(), history.last()["sha"].toString());
    const bool rebuilt = key != commitsKey;
    if (rebuilt) {
        commitsKey = key;
        commits->clear();
        for (const QJsonValue &v : history) {
            auto *item = new QListWidgetItem(commits);
            item->setData(DataRole, v.toObject());
            item->setData(Qt::AccessibleTextRole, v["subject"].toString());
        }
        const int height = qMax(300, splitter->height());
        splitter->setSizes(b["expandCommits"].toBool() ? QList<int>{140, height - 140} : QList<int>{height / 2, height / 2});
    }
    for (int i = 0; i < history.size(); i++) {
        if (history[i]["sha"].toString() != b["active"].toString()) continue;
        commits->setCurrentRow(i);
        commits->scrollToItem(commits->item(i), rebuilt ? QAbstractItemView::PositionAtCenter : QAbstractItemView::EnsureVisible);
    }
}

void Sidebar::setCommentCounts(const QJsonArray &c) {
    for (int i = 0; i < files->count() && i < c.size(); i++) files->item(i)->setData(CountRole, c[i].toInt());
}

void Sidebar::setCurrentFile(int file) {
    const QSignalBlocker block(files);
    files->setCurrentRow(file);
    if (file >= 0 && file < files->count()) files->scrollToItem(files->item(file));
}

QWidget *Sidebar::showCommitCard(const QJsonObject &commit) {
    card->present(commit, pendingAnchor);
    return card;
}

void Sidebar::hoverCommit(const QJsonObject &commit, const QRect &anchor) {
    if (commit.isEmpty() || (card->isVisible() && anchor == pendingAnchor)) return;
    if (anchor != pendingAnchor) card->hide();
    pendingCommit = commit;
    pendingAnchor = anchor;
    hoverTimer->start();
}

bool Sidebar::eventFilter(QObject *object, QEvent *event) {
    if (object == summary && event->type() == QEvent::Enter) {
        hoverCommit(activeCommit, QRect(summary->mapToGlobal(QPoint()), summary->size()));
    } else if (object == commits->viewport() && event->type() == QEvent::MouseMove) {
        if (const auto *item = commits->itemAt(static_cast<QMouseEvent *>(event)->pos())) {
            const QRect r = commits->visualItemRect(item);
            hoverCommit(item->data(DataRole).toJsonObject(), QRect(commits->viewport()->mapToGlobal(r.topLeft()), r.size()));
        }
    } else if (event->type() == QEvent::Leave) {
        hoverTimer->stop();
    }
    return QWidget::eventFilter(object, event);
}

void Sidebar::showCommitMenu(const QPoint &pos) {
    const QListWidgetItem *item = commits->itemAt(pos);
    if (!item) return;
    hoverTimer->stop();
    card->hide();
    const QJsonObject c = item->data(DataRole).toJsonObject();
    const QString url = c["url"].toString(), sha = c["sha"].toString(), shortSha = c["short"].toString();
    const auto copy = [](const QString &text) { return [text] { QApplication::clipboard()->setText(text); }; };
    QMenu menu(this);
    if (!url.isEmpty()) {
        menu.addAction(tr("Open Commit on %1").arg(host), this, [url] { QDesktopServices::openUrl(QUrl(url)); });
        menu.addAction(tr("Copy Commit Link"), this, copy(url));
        menu.addSeparator();
    }
    menu.addAction(tr("Copy Full SHA"), this, copy(sha));
    menu.addAction(tr("Copy Short SHA (%1)").arg(shortSha), this, copy(shortSha));
    menu.exec(commits->viewport()->mapToGlobal(pos));
}
