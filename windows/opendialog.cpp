#include "opendialog.h"

#include "udiff_bridge.h"

#include <QDialogButtonBox>
#include <QDir>
#include <QFileDialog>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QSettings>
#include <QTabWidget>
#include <QVBoxLayout>

namespace {
QByteArray value(const QLineEdit *edit) {
    // Paths copied from Explorer arrive wrapped in quotes.
    QString s = edit->text().trimmed();
    if (s.size() > 1 && s.startsWith('"') && s.endsWith('"')) s = s.mid(1, s.size() - 2);
    return s.toUtf8();
}
} // namespace

OpenDialog::OpenDialog(QWidget *parent) : QDialog(parent) {
    setWindowTitle(tr("Open Diff"));
    setMinimumWidth(540);
    tabs = new QTabWidget;

    QVBoxLayout *page = nullptr;
    const auto addPage = [&](const QString &name) {
        auto *w = new QWidget;
        page = new QVBoxLayout(w);
        tabs->addTab(w, name);
    };
    const auto addField = [&](const QString &label, const QString &hint, QWidget *extra = nullptr) {
        auto *caption = new QLabel(label);
        auto *edit = new QLineEdit;
        caption->setBuddy(edit);
        edit->setPlaceholderText(hint);
        page->addWidget(caption);
        auto *row = new QHBoxLayout;
        row->addWidget(edit);
        if (extra) row->addWidget(extra);
        page->addLayout(row);
        connect(edit, &QLineEdit::textChanged, this, &OpenDialog::validate);
        return edit;
    };

    addPage(tr("Local Git"));
    auto *browseRepo = new QPushButton(tr("Browse…"));
    repo = addField(tr("Repository folder"), tr("C:\\path\\to\\repo"), browseRepo);
    rev = addField(tr("Commit or range (optional: blank shows the working tree)"), tr("e.g. HEAD~3..HEAD, main..feature, or abc1234"));
    page->addStretch();

    addPage(tr("GitHub PR"));
    pr = addField(tr("Pull request URL, owner/repo#number, or number"), tr("https://github.com/owner/repo/pull/123"));
    prRepo = addField(tr("Repository (only needed for a bare number)"), tr("owner/repo or C:\\path\\to\\repo"));
    auto *note = new QLabel(tr("Uses your signed-in GitHub CLI (gh) and lists each commit."));
    note->setEnabled(false);
    page->addWidget(note);
    page->addStretch();

    addPage(tr("Remote Git"));
    url = addField(tr("Remote repository, or a commit/compare URL"), tr("https://github.com/owner/repo"));
    urlRev = addField(tr("Commit or range (optional if it's in the URL)"), tr("e.g. main..feature"));
    page->addStretch();

    addPage(tr("Patch File"));
    auto *browsePatch = new QPushButton(tr("Browse…"));
    patch = addField(tr(".diff or .patch file"), tr("C:\\path\\to\\changes.patch"), browsePatch);
    page->addStretch();

    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Open | QDialogButtonBox::Cancel);
    openButton = buttons->button(QDialogButtonBox::Open);
    connect(buttons, &QDialogButtonBox::accepted, this, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
    auto *layout = new QVBoxLayout(this);
    layout->addWidget(tabs);
    layout->addWidget(buttons);

    connect(browseRepo, &QPushButton::clicked, this, [this] {
        const QString dir = QFileDialog::getExistingDirectory(this, tr("Choose a Git repository"), repo->text());
        if (!dir.isEmpty()) repo->setText(QDir::toNativeSeparators(dir));
    });
    connect(browsePatch, &QPushButton::clicked, this, [this] {
        const QString file = QFileDialog::getOpenFileName(this, tr("Choose a patch"), QString(), tr("Patches (*.diff *.patch);;All files (*)"));
        if (!file.isEmpty()) patch->setText(QDir::toNativeSeparators(file));
    });
    connect(tabs, &QTabWidget::currentChanged, this, &OpenDialog::validate);
    repo->setText(QSettings().value("lastRepo").toString());
    validate();
}

void OpenDialog::validate() {
    bool ok = false;
    switch (tabs->currentIndex()) {
    case 0: ok = !value(repo).isEmpty(); break;
    case 1: {
        QByteArray ref = value(pr);
        if (ref.startsWith('#')) ref.remove(0, 1);
        bool bareNumber = false;
        ref.toInt(&bareNumber);
        ok = !ref.isEmpty() && (!bareNumber || !value(prRepo).isEmpty());
        break;
    }
    case 2: ok = !value(url).isEmpty(); break;
    case 3: ok = !value(patch).isEmpty(); break;
    }
    openButton->setEnabled(ok);
}

void OpenDialog::accept() {
    switch (tabs->currentIndex()) {
    case 0:
        QSettings().setValue("lastRepo", QString::fromUtf8(value(repo)));
        udiff_open_local(value(repo).constData(), value(rev).constData());
        break;
    case 1: udiff_open_pr(value(pr).constData(), value(prRepo).constData()); break;
    case 2: udiff_open_remote(value(url).constData(), value(urlRev).constData()); break;
    case 3: udiff_open_patch(value(patch).constData()); break;
    }
    QDialog::accept();
}
