#include "mainwindow.h"

#include "diffview.h"
#include "opendialog.h"
#include "sidebar.h"
#include "theme.h"

#include <QApplication>
#include <QClipboard>
#include <QCloseEvent>
#include <QDragEnterEvent>
#include <QFileDialog>
#include <QHBoxLayout>
#include <QJsonArray>
#include <QLabel>
#include <QLineEdit>
#include <QMenuBar>
#include <QMessageBox>
#include <QMimeData>
#include <QPushButton>
#include <QScreen>
#include <QSettings>
#include <QSlider>
#include <QSpinBox>
#include <QSplitter>
#include <QStackedWidget>
#include <QTabBar>
#include <QTimer>
#include <QToolBar>
#include <QToolButton>
#include <QWidgetAction>

#include <windows.h>

namespace {
QString versionString() {
    char *owned = udiff_version();
    const QString v = QString::fromUtf8(owned);
    udiff_free(owned);
    return v;
}
} // namespace

MainWindow::MainWindow() {
    setWindowTitle(QStringLiteral("μdiff"));
    setMinimumSize(960, 620);
    setAcceptDrops(true);

    tabs = new QTabBar;
    tabs->setTabsClosable(true);
    tabs->setDocumentMode(true);
    tabs->setExpanding(false);
    tabs->setElideMode(Qt::ElideRight);
    sidebar = new Sidebar;
    view = new DiffView;
    view->viewport()->installEventFilter(this);
    emptyDiff = new QLabel(tr("No changed files in this diff."));
    emptyDiff->setAlignment(Qt::AlignCenter);

    auto *detail = new QStackedWidget;
    detail->addWidget(view);
    detail->addWidget(emptyDiff);
    splitter = new QSplitter;
    splitter->addWidget(sidebar);
    splitter->addWidget(detail);
    splitter->setStretchFactor(1, 1);
    splitter->setChildrenCollapsible(false);
    sidebar->setMinimumWidth(200);
    sidebar->setMaximumWidth(480);
    splitter->setSizes({270, 1200});

    pages = new QStackedWidget;
    pages->addWidget(buildEmptyPage());
    pages->addWidget(splitter);
    auto *central = new QWidget;
    auto *layout = new QVBoxLayout(central);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);
    layout->addWidget(tabs);
    layout->addWidget(pages, 1);
    setCentralWidget(central);

    buildFindBar();
    loading = new QLabel(tr("Loading diff…"), this);
    loading->setObjectName("loading");
    loading->setAlignment(Qt::AlignCenter);
    loading->setFixedSize(170, 54);
    loading->hide();
    buildActions();
    applyTheme();

    connect(tabs, &QTabBar::currentChanged, this, [this](int i) {
        if (!refreshing && i >= 0) udiff_select_session(tabs->tabData(i).toString().toUtf8().constData());
    });
    connect(tabs, &QTabBar::tabCloseRequested, this, [this](int i) {
        udiff_close_session(tabs->tabData(i).toString().toUtf8().constData());
    });
    connect(sidebar, &Sidebar::fileSelected, this, [this](int file) {
        udiff_select_file(file);
        view->scrollToFile(file);
    });
    connect(sidebar, &Sidebar::commitSelected, this, [](const QString &sha) { udiff_select_commit(sha.toUtf8().constData()); });
    connect(view, &DiffView::visibleFileChanged, sidebar, &Sidebar::setCurrentFile);
    connect(view, &DiffView::findChanged, this, &MainWindow::updateFindLabel);
    connect(view, &DiffView::selectionChanged, this, [this] { copyAction->setEnabled(view->hasSelection()); });

    Bridge &bridge = Bridge::instance();
    connect(&bridge, &Bridge::stateChanged, this, &MainWindow::refresh);
    connect(&bridge, &Bridge::activateRequested, this, &MainWindow::bringToFront);
    connect(&bridge, &Bridge::closeRequested, this, &QWidget::close);

    const QByteArray geometry = QSettings().value("geometry").toByteArray();
    if (geometry.isEmpty() || !restoreGeometry(geometry)) {
        const QRect screen = QGuiApplication::primaryScreen()->availableGeometry();
        resize(screen.size() * 0.85);
        move(screen.center() - rect().center());
    }
    refresh();
}

QWidget *MainWindow::buildEmptyPage() {
    auto *page = new QWidget;
    auto *name = new QLabel(QStringLiteral("μdiff"));
    name->setFont(uiFont(28, QFont::DemiBold));
    auto *text = new QLabel(tr("Open a Git commit or range, a GitHub pull request, or a remote repository,\nor drop a folder or .diff / .patch file here."));
    text->setAlignment(Qt::AlignCenter);
    text->setFont(uiFont(13));
    auto *open = new QPushButton(tr("Open Diff…"));
    open->setDefault(true);
    connect(open, &QPushButton::clicked, this, &MainWindow::showOpenDialog);
    auto *patch = new QPushButton(tr("Open Patch File…"));
    connect(patch, &QPushButton::clicked, this, [this] {
        const QString f = QFileDialog::getOpenFileName(this, tr("Choose a patch"), QString(), tr("Patches (*.diff *.patch);;All files (*)"));
        if (!f.isEmpty()) Bridge::instance().openPath(f);
    });
    auto *buttons = new QHBoxLayout;
    buttons->addStretch();
    buttons->addWidget(open);
    buttons->addWidget(patch);
    buttons->addStretch();
    auto *layout = new QVBoxLayout(page);
    layout->setSpacing(14);
    layout->addStretch();
    layout->addWidget(name, 0, Qt::AlignCenter);
    layout->addWidget(text, 0, Qt::AlignCenter);
    layout->addLayout(buttons);
    layout->addStretch();
    return page;
}

QWidget *MainWindow::buildFindBar() {
    findBar = new QFrame(view);
    findBar->setObjectName("findBar");
    findEdit = new QLineEdit;
    findEdit->setObjectName("findEdit");
    findEdit->setPlaceholderText(tr("Find in diff…"));
    findEdit->setFixedWidth(210);
    findEdit->installEventFilter(this);
    findLabel = new QLabel;
    findLabel->setFont(monoFont(12));
    const auto button = [](const QString &text, const QString &tip) {
        auto *b = new QToolButton;
        b->setText(text);
        b->setToolTip(tip);
        b->setAutoRaise(true);
        return b;
    };
    findCase = button(QStringLiteral("Aa"), tr("Match case"));
    findCase->setCheckable(true);
    auto *previous = button(QStringLiteral("↑"), tr("Previous match (Shift+F3)"));
    auto *next = button(QStringLiteral("↓"), tr("Next match (F3)"));
    auto *close = button(QStringLiteral("✕"), tr("Close (Esc)"));
    auto *layout = new QHBoxLayout(findBar);
    layout->setContentsMargins(8, 6, 8, 6);
    layout->setSpacing(4);
    for (QWidget *w : std::initializer_list<QWidget *>{findEdit, findLabel, findCase, previous, next, close}) layout->addWidget(w);
    findBar->hide();

    findTimer = new QTimer(this);
    findTimer->setSingleShot(true);
    findTimer->setInterval(80);
    connect(findTimer, &QTimer::timeout, this, [this] { view->setFind(findEdit->text(), findCase->isChecked(), true); });
    connect(findEdit, &QLineEdit::textChanged, findTimer, qOverload<>(&QTimer::start));
    connect(findCase, &QToolButton::toggled, findTimer, qOverload<>(&QTimer::start));
    connect(previous, &QToolButton::clicked, view, [this] { view->stepFind(-1); });
    connect(next, &QToolButton::clicked, view, [this] { view->stepFind(1); });
    connect(close, &QToolButton::clicked, this, &MainWindow::closeFind);
    return findBar;
}

void MainWindow::buildActions() {
    QMenu *file = menuBar()->addMenu(tr("&File"));
    QAction *open = file->addAction(tr("&Open Diff…"), QKeySequence::Open, this, &MainWindow::showOpenDialog);
    file->addAction(tr("&Close Diff"), QKeySequence(Qt::CTRL | Qt::Key_W), this, [this] {
        const QByteArray id = state["active"].toString().toUtf8();
        if (id.isEmpty()) close();
        else udiff_close_session(id.constData());
    });
    file->addSeparator();
    file->addAction(tr("E&xit"), this, &QWidget::close);

    QMenu *edit = menuBar()->addMenu(tr("&Edit"));
    copyAction = edit->addAction(tr("&Copy"), this, [this] { view->copySelection(); });
    copyAction->setEnabled(false); // Ctrl+C itself is handled by whichever widget has focus.
    edit->addSeparator();
    edit->addAction(tr("&Find…"), QKeySequence::Find, this, &MainWindow::openFind);
    const auto step = [this](int direction) {
        return [this, direction] {
            if (!findBar->isVisible()) openFind();
            else view->stepFind(direction);
        };
    };
    edit->addAction(tr("Find &Next"), QKeySequence(Qt::Key_F3), this, step(1));
    edit->addAction(tr("Find &Previous"), QKeySequence(Qt::SHIFT | Qt::Key_F3), this, step(-1));

    QMenu *viewMenu = menuBar()->addMenu(tr("&View"));
    auto *larger = viewMenu->addAction(tr("&Larger Text"), this, [this] { zoom(1); });
    larger->setShortcuts({QKeySequence(Qt::CTRL | Qt::Key_Equal), QKeySequence(Qt::CTRL | Qt::Key_Plus)});
    viewMenu->addAction(tr("&Smaller Text"), QKeySequence(Qt::CTRL | Qt::Key_Minus), this, [this] { zoom(-1); });
    viewMenu->addAction(tr("&Default Text Size"), QKeySequence(Qt::CTRL | Qt::Key_0), this, [] { udiff_set_font_size(11); });
    menuBar()->addMenu(tr("&Help"))->addAction(tr("&About μdiff"), this, [this] {
        QMessageBox::about(this, tr("About μdiff"), tr("<b>μdiff %1</b><br>Side-by-side diff viewer.<br><br>Built with Qt %2.").arg(versionString(), qVersion()));
    });

    QToolBar *bar = addToolBar(tr("Main"));
    bar->setObjectName("toolbar");
    bar->setStyleSheet("QToolBar{padding:4px 6px;spacing:4px} QToolButton{padding:4px 10px} QToolButton::menu-indicator{image:none}");
    bar->setMovable(false);
    bar->setToolButtonStyle(Qt::ToolButtonTextOnly);
    setContextMenuPolicy(Qt::NoContextMenu);
    bar->addAction(open);
    auto *spacer = new QWidget;
    spacer->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Preferred);
    bar->addWidget(spacer);

    // Viewer settings popup
    contextButton = new QToolButton;
    contextButton->setPopupMode(QToolButton::InstantPopup);
    auto *menu = new QMenu(contextButton);
    auto *panel = new QWidget;
    auto *contextSpin = new QSpinBox;
    contextSpin->setRange(0, 50);
    contextSpin->setObjectName("contextSpin");
    auto *fontSlider = new QSlider(Qt::Horizontal);
    fontSlider->setRange(9, 20);
    fontSlider->setMinimumWidth(130);
    auto *grid = new QGridLayout(panel);
    grid->setContentsMargins(14, 12, 14, 12);
    grid->addWidget(new QLabel(tr("Context lines")), 0, 0);
    grid->addWidget(contextSpin, 0, 1);
    grid->addWidget(new QLabel(tr("Font size")), 1, 0);
    grid->addWidget(fontSlider, 1, 1);
    auto *panelAction = new QWidgetAction(menu);
    panelAction->setDefaultWidget(panel);
    menu->addAction(panelAction);
    contextButton->setMenu(menu);
    connect(menu, &QMenu::aboutToShow, this, [this, contextSpin, fontSlider] {
        const QSignalBlocker a(contextSpin), b(fontSlider);
        contextSpin->setValue(state["effectiveContext"].toInt());
        fontSlider->setValue(qRound(state["fontSize"].toDouble()));
    });
    connect(contextSpin, &QSpinBox::valueChanged, this, [](int v) { udiff_set_context_lines(v); });
    connect(fontSlider, &QSlider::valueChanged, this, [](int v) { udiff_set_font_size(v); });
    bar->addWidget(contextButton);

    copyReview = bar->addAction(tr("Copy Review"), this, [this] {
        QApplication::clipboard()->setText(Bridge::instance().reviewMarkdown());
        copyReview->setText(tr("Copied!"));
        QTimer::singleShot(1500, this, [this] { copyReview->setText(tr("Copy Review (%1)").arg(commentTotal)); });
    });
    copyReview->setToolTip(tr("Copy review comments as Markdown"));
    submitButton = new QPushButton;
    submitButton->setObjectName("submitReview");
    submitButton->setToolTip(tr("Send comments back to the waiting command or agent"));
    // Queued: submitting the last review closes this window.
    connect(submitButton, &QPushButton::clicked, this, [] { udiff_submit_review(); }, Qt::QueuedConnection);
    submitAction = bar->addWidget(submitButton);
}

void MainWindow::refresh() {
    state = Bridge::instance().state();
    refreshing = true;
    const QString active = state["active"].toString();

    // Tabs
    const QJsonArray sessions = state["sessions"].toArray();
    while (tabs->count() > sessions.size()) tabs->removeTab(tabs->count() - 1);
    for (int i = 0; i < sessions.size(); i++) {
        QString label = sessions[i]["title"].toString();
        label.replace('&', "&&");
        if (sessions[i]["review"].toBool()) label.prepend(QStringLiteral("● "));
        if (i >= tabs->count()) tabs->addTab(label);
        else if (tabs->tabText(i) != label) tabs->setTabText(i, label);
        tabs->setTabData(i, sessions[i]["id"].toString());
        if (sessions[i]["id"].toString() == active) tabs->setCurrentIndex(i);
    }
    tabs->setVisible(sessions.size() > 1);
    refreshing = false;

    if (state["fontSize"].toDouble() != shownFont) {
        shownFont = state["fontSize"].toDouble();
        view->setFontSize(shownFont);
    }

    const bool open = !active.isEmpty();
    pages->setCurrentIndex(open ? 1 : 0);
    contextButton->setText(tr("Context: %1 ▾").arg(state["effectiveContext"].toInt()));
    commentTotal = state["commentTotal"].toInt();
    copyReview->setText(tr("Copy Review (%1)").arg(commentTotal));
    copyReview->setVisible(open);
    submitButton->setText(tr("Submit Review (%1)").arg(commentTotal));
    submitAction->setVisible(open && state["review"].toBool());

    if (open) {
        const QString document = active + '/' + QString::number(state["documentRevision"].toInt());
        const QString layout = state["layoutRevision"].toString();
        const int highlights = state["highlightRevision"].toInt();
        view->setState(state);
        if (document != shownDocument) {
            shownDocument = document;
            const QJsonObject d = Bridge::instance().document();
            sidebar->setDocument(d);
            view->setDocument(d["files"].toArray());
            view->setState(state);
            static_cast<QStackedWidget *>(splitter->widget(1))->setCurrentIndex(d["files"].toArray().isEmpty() ? 1 : 0);
            setWindowTitle(d["title"].toString() + QStringLiteral(" — μdiff"));
        } else if (layout != shownLayout) {
            view->reloadRows();
        } else if (highlights != shownHighlights) {
            view->reloadHighlights();
        }
        shownLayout = layout;
        shownHighlights = highlights;
        sidebar->setCommentCounts(state["commentCounts"].toArray());
    } else {
        shownDocument.clear();
        setWindowTitle(QStringLiteral("μdiff"));
    }

    loading->setVisible(state["loading"].toBool());
    placeOverlays();

    const QString error = state["error"].toString();
    if (!error.isEmpty()) {
        udiff_clear_error();
        // Not modal: a failed request from the command line mustn't lock the reviews already open.
        auto *box = new QMessageBox(QMessageBox::Warning, tr("Unable to Load Diff"), error, QMessageBox::Ok, this);
        box->setAttribute(Qt::WA_DeleteOnClose);
        box->setModal(false);
        box->show();
    }
}

void MainWindow::showOpenDialog() { OpenDialog(this).exec(); }

void MainWindow::openFind() {
    if (state["active"].toString().isEmpty()) return;
    const QString selected = view->selectedText();
    if (!selected.isEmpty() && !selected.contains('\n')) findEdit->setText(selected);
    findBar->show();
    placeOverlays();
    findEdit->setFocus();
    findEdit->selectAll();
    findTimer->start();
}

void MainWindow::closeFind() {
    findTimer->stop();
    findBar->hide();
    view->setFind(QString(), false, false);
    view->setFocus();
}

void MainWindow::updateFindLabel() {
    if (findEdit->text().isEmpty()) findLabel->clear();
    else if (!view->matchCount()) findLabel->setText(tr("No matches"));
    else findLabel->setText(QStringLiteral("%1 / %2").arg(view->activeMatch() + 1).arg(view->matchCount()));
    placeOverlays();
}

void MainWindow::placeOverlays() {
    findBar->adjustSize();
    findBar->move(view->viewport()->width() - findBar->width() - 18, 10);
    findBar->raise();
    loading->move(rect().center() - loading->rect().center());
    loading->raise();
}

void MainWindow::zoom(double delta) { udiff_set_font_size(qBound(9.0, state["fontSize"].toDouble() + delta, 20.0)); }

void MainWindow::applyTheme() {
    Theme::refresh();
    const Theme &t = Theme::current();
    const QString border = t.dark ? "#555" : "#c8c8cc";
    const QString onAccent = t.accent.lightnessF() > 0.6 ? "black" : "white";
    const QString panel = QStringLiteral("background:%1;border:1px solid %2;border-radius:8px").arg(t.header.name(), border);
    findBar->setStyleSheet(QStringLiteral("#findBar{%1}").arg(panel));
    loading->setStyleSheet(QStringLiteral("#loading{%1}").arg(panel));
    submitButton->setStyleSheet(QStringLiteral("QPushButton{background:%1;color:%2;border:none;border-radius:5px;padding:5px 12px;font-weight:600}"
                                               "QPushButton:hover{background:%3}")
                                    .arg(t.accent.name(), onAccent, t.accent.lighter(112).name()));
    view->refreshTheme();
    shownDocument.clear(); // colours are baked into the sidebar summary
}

void MainWindow::bringToFront() {
    if (isMinimized()) showNormal();
    else show();
    raise();
    activateWindow();
    // Windows may refuse to hand over focus; flash the taskbar button so the request isn't missed.
    if (GetForegroundWindow() != reinterpret_cast<HWND>(winId())) QApplication::alert(this);
}

unsigned MainWindow::activateMessage() {
    static const unsigned message = RegisterWindowMessageW(L"udiff-activate");
    return message;
}

bool MainWindow::nativeEvent(const QByteArray &type, void *message, qintptr *result) {
    if (static_cast<MSG *>(message)->message == activateMessage()) bringToFront();
    return QMainWindow::nativeEvent(type, message, result);
}

void MainWindow::closeEvent(QCloseEvent *e) {
    QSettings().setValue("geometry", saveGeometry());
    udiff_shutdown(); // releases any command still waiting for a review
    e->accept();
}

void MainWindow::changeEvent(QEvent *e) {
    QMainWindow::changeEvent(e);
    if (e->type() == QEvent::ThemeChange || e->type() == QEvent::ApplicationPaletteChange) {
        applyTheme();
        refresh();
    }
}

void MainWindow::resizeEvent(QResizeEvent *e) {
    QMainWindow::resizeEvent(e);
    placeOverlays();
}

void MainWindow::dragEnterEvent(QDragEnterEvent *e) {
    if (e->mimeData()->hasUrls() && e->mimeData()->urls().first().isLocalFile()) e->acceptProposedAction();
}

void MainWindow::dropEvent(QDropEvent *e) {
    for (const QUrl &url : e->mimeData()->urls())
        if (url.isLocalFile()) Bridge::instance().openPath(url.toLocalFile());
    e->acceptProposedAction();
}

bool MainWindow::eventFilter(QObject *object, QEvent *event) {
    if (object == findEdit && event->type() == QEvent::KeyPress) {
        const auto *key = static_cast<QKeyEvent *>(event);
        if (key->key() == Qt::Key_Escape) { closeFind(); return true; }
        if (key->key() == Qt::Key_Return || key->key() == Qt::Key_Enter) {
            if (findTimer->isActive()) {
                findTimer->stop();
                view->setFind(findEdit->text(), findCase->isChecked(), true);
            } else {
                view->stepFind(key->modifiers() & Qt::ShiftModifier ? -1 : 1);
            }
            return true;
        }
    } else if (object == view->viewport() && event->type() == QEvent::Resize) {
        placeOverlays();
    }
    return QMainWindow::eventFilter(object, event);
}
