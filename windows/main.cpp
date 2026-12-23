#include "bridge.h"
#include "mainwindow.h"

#include <QApplication>
#include <QDir>
#include <QFileInfo>
#include <QIcon>

#include <windows.h>

// git and gh are console programs: started from a windowed app, each would flash up a console window.
// Attaching to an invisible console makes them inherit that instead. Windows only creates one without
// a window for a child process, so borrow a short-lived child's.
static void attachHiddenConsole() {
    if (GetConsoleWindow() || GetConsoleCP()) return; // already have one
    // By full path, or a cmd.exe in the current folder (say, an untrusted repository) could run instead.
    wchar_t program[MAX_PATH];
    const UINT length = GetSystemDirectoryW(program, MAX_PATH);
    if (!length || length + 9 > MAX_PATH) return;
    wcscat(program, L"\\cmd.exe");
    wchar_t command[] = L"cmd.exe /d /c pause";
    STARTUPINFOW startup{};
    startup.cb = sizeof startup;
    PROCESS_INFORMATION child{};
    if (!CreateProcessW(program, command, nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr, nullptr, &startup, &child)) return;
    for (int i = 0; i < 100 && !AttachConsole(child.dwProcessId); i++) Sleep(10); // until the child has started
    TerminateProcess(child.hProcess, 0);
    CloseHandle(child.hThread);
    CloseHandle(child.hProcess);
}

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    QCoreApplication::setOrganizationName("udiff");
    QCoreApplication::setApplicationName("udiff");
    QGuiApplication::setApplicationDisplayName(QStringLiteral("μdiff"));
    app.setWindowIcon(QIcon(":/AppIcon.png"));

    const QStringList paths = app.arguments().mid(1);
    if (!Bridge::instance().start()) {
        // Already running: hand over anything we were asked to open, and bring that window forward.
        AllowSetForegroundWindow(ASFW_ANY);
        for (const QString &path : paths) {
            const QFileInfo info(path);
            udiff_forward_open(QDir::toNativeSeparators(info.absoluteFilePath()).toUtf8().constData(), info.isDir());
        }
        if (paths.isEmpty() && qEnvironmentVariable("UDIFF_BACKGROUND") != "1") PostMessageW(HWND_BROADCAST, MainWindow::activateMessage(), 0, 0);
        return 0;
    }

    attachHiddenConsole();
    MainWindow window;
    if (qEnvironmentVariable("UDIFF_BACKGROUND") == "1") {
        window.setAttribute(Qt::WA_ShowWithoutActivating);
        window.show();
        window.lower();
    } else {
        window.show();
        window.bringToFront();
    }
    for (const QString &path : paths) Bridge::instance().openPath(QFileInfo(path).absoluteFilePath());
    return app.exec();
}
