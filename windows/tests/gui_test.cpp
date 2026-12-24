// Drives the real window and Swift bridge against a scratch repository.
// Set UDIFF_SHOTS to a folder to also save screenshots.
#include "bridge.h"
#include "commenteditor.h"
#include "diffview.h"
#include "mainwindow.h"
#include "sidebar.h"
#include "theme.h"

#include <QClipboard>
#include <QDir>
#include <QElapsedTimer>
#include <QJsonArray>
#include <QLineEdit>
#include <QListWidget>
#include <QMessageBox>
#include <QPainter>
#include <QPlainTextEdit>
#include <QProcess>
#include <QPushButton>
#include <QScrollBar>
#include <QStyleHints>
#include <QTabBar>
#include <QTemporaryDir>
#include <QtTest>

class GuiTest : public QObject {
    Q_OBJECT

    QTemporaryDir dir;
    MainWindow *window = nullptr;
    DiffView *view = nullptr;
    QStringList shas;

    QString git(const QStringList &args) {
        QProcess p;
        p.setWorkingDirectory(dir.path());
        p.start("git", QStringList{"-c", "user.name=Test Person", "-c", "user.email=test@example.com", "-c", "core.autocrlf=false",
                                   "-c", "commit.gpgsign=false"} + args);
        p.waitForFinished();
        if (p.exitCode() != 0) qWarning() << args << p.readAllStandardError();
        return QString::fromUtf8(p.readAllStandardOutput()).trimmed();
    }
    void write(const QString &name, const QByteArray &data) {
        QDir(dir.path()).mkpath(QFileInfo(name).path());
        QFile f(dir.filePath(name));
        QVERIFY(f.open(QIODevice::WriteOnly));
        f.write(data);
    }
    void picture(const QString &name, QColor c, int w) {
        QImage i(w, 120, QImage::Format_ARGB32);
        i.fill(Qt::transparent);
        QPainter p(&i);
        p.fillRect(20, 20, w - 40, 80, c);
        p.end();
        i.save(dir.filePath(name));
    }
    QByteArray source(bool changed) {
        QByteArray s = "import Foundation\n\n";
        for (int f = 0; f < 12; f++) {
            s += "func compute" + QByteArray::number(f) + "(value: Int) -> Int {\n";
            for (int l = 0; l < 10; l++) s += "    let step" + QByteArray::number(l) + " = value + " + QByteArray::number(l) + " // note\n";
            if (changed && f == 5) s += "\tlet extra = value * 42\n\tprint(\"extra: \\(extra)\")\n";
            s += changed && f == 2 ? "    return value * 3\n}\n\n" : "    return value * 2\n}\n\n";
        }
        return s;
    }
    void shot(const QString &name) {
        const QString out = qEnvironmentVariable("UDIFF_SHOTS");
        if (out.isEmpty()) return;
        QTest::qWait(150);
        window->grab().save(out + '/' + name + ".png");
    }
    int find(RowType type, int from = 0) {
        for (int i = from; i < view->allRows().size(); i++)
            if (view->allRows()[i].type == type) return i;
        return -1;
    }
    int findText(const QString &text, int side) {
        for (int i = 0; i < view->allRows().size(); i++)
            if (view->allRows()[i].text[side].contains(text)) return i;
        return -1;
    }
    int codeRows() {
        return int(std::count_if(view->allRows().begin(), view->allRows().end(), [](const Row &r) { return r.type == RowType::Code; }));
    }
    void show(int row) {
        QScrollBar *bar = view->verticalScrollBar();
        bar->setValue(bar->value() + view->rowRect(row).top() - view->viewport()->height() / 2);
    }
    void click(QPoint p, Qt::KeyboardModifiers m = {}) { QTest::mouseClick(view->viewport(), Qt::LeftButton, m, p); }
    void press(int row, const QString &label) {
        show(row);
        const QPoint p = view->buttonPoint(row, label);
        QVERIFY2(p.x() >= 0, qPrintable("no button " + label));
        click(p);
    }
    QJsonObject state() { return Bridge::instance().state(); }

private slots:
    void initTestCase() {
        QVERIFY(dir.isValid());
        git({"init", "-q", "-b", "main"});
        write("src/Compute.swift", source(false));
        write("src/old.py", "def gone():\n    return 1\n");
        write("notes.txt", "one\ntwo\n");
        picture("logo.png", Qt::blue, 200);
        git({"add", "-A"});
        git({"commit", "-qm", "First commit"});
        write("src/Compute.swift", source(true));
        write("notes.txt", "one\n\xe4\xb8\xad\xe6\x96\x87 \xf0\x9f\x98\x80 " + QByteArray(400, 'x') + "\n");
        write("added.js", "const answer = 42;\nfunction hi() { return answer; }\n");
        picture("logo.png", Qt::red, 240);
        QFile::remove(dir.filePath("src/old.py"));
        git({"add", "-A"});
        git({"commit", "-qm", "Second commit\n\nExplains <why> at https://example.com/docs."});
        write("notes.txt", "three\n");
        git({"commit", "-qam", "Third commit"});
        shas = git({"log", "--format=%H"}).split('\n');
        QCOMPARE(shas.size(), 3);

        QVERIFY(Bridge::instance().start());
        window = new MainWindow;
        view = window->diffView();
        window->resize(1400, 900);
        window->show();
        QVERIFY(QTest::qWaitForWindowExposed(window));
        shot("empty");
        udiff_open_local(dir.path().toUtf8().constData(), shas[1].toUtf8().constData());
        QTRY_VERIFY_WITH_TIMEOUT(!view->allRows().isEmpty(), 20000);
        QTRY_VERIFY_WITH_TIMEOUT(state()["highlightRevision"].toInt() > 0, 20000);
        QTest::qWait(300);
    }

    void showsFilesAndHighlights() {
        QCOMPARE(window->sideBar()->fileList()->count(), 5);
        const int row = findText("return value * 3", New);
        QVERIFY(row >= 0);
        QVERIFY(view->allRows()[row].kind == RowKind::Modified);
        QVERIFY(!view->allRows()[row].changed[New].isEmpty());
        QTRY_VERIFY(!Bridge::instance().tokens(row, New).isEmpty());
        // Tabs arrive expanded, with token offsets to match.
        const int tab = findText("extra = value", New);
        QCOMPARE(view->allRows()[tab].text[New], QString("    let extra = value * 42"));
        QCOMPARE(Bridge::instance().tokens(tab, New).first().start, 4);
        view->verticalScrollBar()->setValue(0);
        shot("top");
        window->sideBar()->fileList()->setCurrentRow(3);
        show(row);
        shot("diff");
    }

    void expandsHiddenLines() {
        const int header = view->allRows()[findText("return value * 3", New)].file;
        int headerRow = -1;
        for (int i = 0; i < view->allRows().size(); i++)
            if (view->allRows()[i].type == RowType::Header && view->allRows()[i].file == header) headerRow = i;
        const int before = codeRows();
        const int divider = find(RowType::Divider, headerRow);
        const QString label = view->allRows()[divider].flags & CanExpandDown ? "↓ +10" : "↑ +10";
        press(divider, label);
        QTRY_COMPARE(codeRows(), before + 10);
        press(headerRow, "Expand All");
        QTRY_VERIFY(codeRows() > before + 40);
        press(headerRow, "Collapse");
        QTRY_COMPARE(codeRows(), before);
        udiff_set_context_lines(2);
        QTRY_VERIFY(codeRows() < before);
        udiff_set_context_lines(6);
        QTRY_COMPARE(codeRows(), before);
    }

    void selectsAndCopies() {
        const int row = findText("extra = value", New);
        show(row);
        QTest::mousePress(view->viewport(), Qt::LeftButton, {}, view->columnPoint(row, New, 4) - QPoint(4, 0));
        QTest::mouseMove(view->viewport(), view->columnPoint(row, New, 12));
        QTest::mouseMove(view->viewport(), view->columnPoint(row + 1, New, 9) - QPoint(4, 0));
        QTest::mouseRelease(view->viewport(), Qt::LeftButton, {}, view->columnPoint(row + 1, New, 9) - QPoint(4, 0));
        QCOMPARE(view->selectedText(), QString("let extra = value * 42\n\tprint"));
        shot("selection");
        QTest::mouseDClick(view->viewport(), Qt::LeftButton, {}, view->columnPoint(row, New, 9));
        QCOMPARE(view->selectedText(), QString("extra"));
        QTest::keyClick(view, Qt::Key_Escape);
        QVERIFY(!view->hasSelection());
    }

    void pinsWords() {
        const int row = findText("extra = value", New);
        show(row);
        click(view->columnPoint(row, New, 9));
        QCOMPARE(Bridge::instance().highlightedWord(), QString("extra"));
        shot("word");
        QTest::keyClick(view, Qt::Key_Escape);
        udiff_hover_word(nullptr);
        QVERIFY(Bridge::instance().highlightedWord().isEmpty());
    }

    void finds() {
        window->openFind();
        auto *edit = window->findChild<QLineEdit *>("findEdit");
        edit->setText("RETURN VALUE");
        QTRY_VERIFY(view->matchCount() > 2);
        QCOMPARE(view->activeMatch() >= 0, true);
        const int first = view->activeMatch();
        QTest::keyClick(edit, Qt::Key_Return);
        QCOMPARE(view->activeMatch(), (first + 1) % view->matchCount());
        shot("find");
        edit->setText("no such text");
        QTRY_COMPARE(view->matchCount(), 0);
        QTest::keyClick(edit, Qt::Key_Escape);
        QVERIFY(!edit->isVisible());
    }

    void commentsRoundTrip() {
        int row = findText("return value * 3", New);
        show(row);
        udiff_begin_comment(row, New);
        QTRY_VERIFY(window->findChild<QPlainTextEdit *>("commentText"));
        auto *text = window->findChild<QPlainTextEdit *>("commentText");
        QTest::keyClicks(text, "Why **three** and not `two`?");
        shot("composer");
        QTest::keyClick(text, Qt::Key_Return, Qt::ControlModifier);
        QTRY_VERIFY(find(RowType::CommentCard) >= 0);
        QTRY_VERIFY(!window->findChild<QPlainTextEdit *>("commentText"));
        shot("comment");
        QVERIFY(Bridge::instance().reviewMarkdown().contains("Why **three** and not `two`?"));

        press(find(RowType::CommentCard), "Edit");
        QTRY_VERIFY(window->findChild<QPlainTextEdit *>("commentText"));
        text = window->findChild<QPlainTextEdit *>("commentText");
        QCOMPARE(text->toPlainText(), QString("Why **three** and not `two`?"));
        text->setPlainText("Changed\n```\ncode\n```");
        QTest::mouseClick(window->findChild<QPushButton *>("saveComment"), Qt::LeftButton);
        QTRY_VERIFY(find(RowType::CommentCard) >= 0 && view->allRows()[find(RowType::CommentCard)].body.startsWith("Changed"));
        press(find(RowType::CommentCard), "Delete");
        QTRY_COMPARE(find(RowType::CommentCard), -1);
    }

    void comparesImages() {
        const int row = find(RowType::Image);
        QVERIFY(row >= 0);
        const int file = view->allRows()[row].file;
        view->scrollToFile(file);
        QSignalSpy ready(&Bridge::instance(), &Bridge::imageReady);
        shot("image-side");
        udiff_set_image_mode(file, 1);
        QTRY_VERIFY(state()["imageModes"].toArray()[file].toInt() == 1);
        window->grab();
        QTRY_VERIFY(!ready.isEmpty());
        QTest::qWait(200);
        shot("image-pixel");
        udiff_set_image_mode(file, 2);
        QTRY_VERIFY(view->buttonPoint(row, "Before").x() > 0);
        press(row, "Before");
        QTRY_VERIFY(!state()["compareNew"].toArray()[file].toBool());
        shot("image-compare");
    }

    void switchesTabsAndClosesThem() {
        udiff_open_local(dir.path().toUtf8().constData(), (shas[2] + ".." + shas[0]).toUtf8().constData());
        auto *tabs = window->findChild<QTabBar *>();
        QTRY_COMPARE_WITH_TIMEOUT(tabs->count(), 2, 20000);
        shot("tabs");
        const QString second = state()["active"].toString();
        tabs->setCurrentIndex(0);
        QTRY_VERIFY(state()["active"].toString() != second);
        udiff_close_session(second.toUtf8().constData());
        QTRY_COMPARE(tabs->count(), 1);
        QCOMPARE(window->sideBar()->fileList()->count(), 5);
    }

    void reportsErrors() {
        udiff_open_local(dir.path().toUtf8().constData(), "no-such-revision");
        QTRY_VERIFY_WITH_TIMEOUT(window->findChild<QMessageBox *>(), 20000);
        QVERIFY(!QApplication::activeModalWidget()); // the window stays usable
        window->findChild<QMessageBox *>()->close();
        QTRY_VERIFY(!window->findChild<QMessageBox *>());
        QCOMPARE(window->sideBar()->fileList()->count(), 5);
    }

    void describesCommits() {
        QJsonObject commit = Bridge::instance().document()["commit"].toObject();
        QCOMPARE(commit["subject"].toString(), QString("Second commit"));
        QVERIFY(commit["bodyHTML"].toString().contains("&lt;why&gt;"));
        QVERIFY(commit["bodyHTML"].toString().contains("<a href=\"https://example.com/docs\">"));
        QWidget *card = window->sideBar()->showCommitCard(commit);
        QVERIFY(card->isVisible());
        if (qEnvironmentVariableIsSet("UDIFF_SHOTS")) card->grab().save(qEnvironmentVariable("UDIFF_SHOTS") + "/card.png");
        card->hide();
    }

    void followsDarkMode() {
        const bool dark = Theme::current().dark;
        QGuiApplication::styleHints()->setColorScheme(dark ? Qt::ColorScheme::Light : Qt::ColorScheme::Dark);
        QTRY_COMPARE(Theme::current().dark, !dark);
        udiff_begin_comment(findText("return value * 3", New), New);
        QTRY_VERIFY(window->findChild<QPlainTextEdit *>("commentText"));
        show(findText("return value * 3", New));
        shot("dark");
        udiff_cancel_draft();
        QTRY_VERIFY(!window->findChild<QPlainTextEdit *>("commentText"));
        QGuiApplication::styleHints()->unsetColorScheme();
        QTRY_COMPARE(Theme::current().dark, dark);
    }

    void paintsQuickly() {
        QScrollBar *bar = view->verticalScrollBar();
        QElapsedTimer timer;
        timer.start();
        int frames = 0;
        for (; frames < 200; frames++) {
            bar->setValue(int(qint64(bar->maximum()) * frames / 200));
            view->viewport()->repaint();
        }
        const double each = double(timer.elapsed()) / frames;
        qInfo() << "ms per frame:" << each;
        QVERIFY(each < 50); // catches big regressions; CI machines are several times slower than a PC
    }
};

int main(int argc, char **argv) {
    // Private pipe and no focus stealing, so a running μdiff is left alone.
    qputenv("UDIFF_IPC_SOCKET", "udiff-gui-test-" + QByteArray::number(QDateTime::currentMSecsSinceEpoch()));
    qputenv("UDIFF_BACKGROUND", "1");
    QApplication app(argc, argv);
    QCoreApplication::setOrganizationName("udiff-gui-test"); // keeps window settings apart
    app.setFont(QFont("Segoe UI", 9));
    GuiTest test;
    return QTest::qExec(&test, argc, argv);
}

#include "gui_test.moc"
