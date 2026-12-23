#pragma once
#include "bridge.h"

#include <QMainWindow>

class DiffView;
class QAction;
class QLabel;
class QLineEdit;
class QPushButton;
class QSplitter;
class QStackedWidget;
class QTabBar;
class QTimer;
class QToolButton;
class Sidebar;

class MainWindow : public QMainWindow {
    Q_OBJECT
public:
    MainWindow();
    void bringToFront();
    static unsigned activateMessage(); // Broadcast by a second launch to surface this window.

    DiffView *diffView() const { return view; }
    Sidebar *sideBar() const { return sidebar; }

public slots:
    void refresh();
    void openFind();

protected:
    bool nativeEvent(const QByteArray &type, void *message, qintptr *result) override;
    void closeEvent(QCloseEvent *) override;
    void changeEvent(QEvent *) override;
    void resizeEvent(QResizeEvent *) override;
    void dragEnterEvent(QDragEnterEvent *) override;
    void dropEvent(QDropEvent *) override;
    bool eventFilter(QObject *, QEvent *) override;

private:
    void buildActions();
    QWidget *buildFindBar();
    QWidget *buildEmptyPage();
    void showOpenDialog();
    void closeFind();
    void placeOverlays();
    void applyTheme();
    void updateFindLabel();
    void zoom(double delta);

    QStackedWidget *pages;
    QTabBar *tabs;
    QSplitter *splitter;
    Sidebar *sidebar;
    DiffView *view;
    QLabel *emptyDiff, *loading;
    QWidget *findBar;
    QLineEdit *findEdit;
    QToolButton *findCase, *contextButton;
    QLabel *findLabel;
    QTimer *findTimer;
    QPushButton *submitButton;
    QAction *submitAction, *copyReview, *copyAction;

    QJsonObject state;
    QString shownDocument, shownLayout;
    int shownHighlights = -1;
    double shownFont = 0;
    int commentTotal = 0;
    bool refreshing = false;
};
