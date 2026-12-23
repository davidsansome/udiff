#pragma once
#include <QDialog>

class QLineEdit;
class QPushButton;
class QTabWidget;

class OpenDialog : public QDialog {
    Q_OBJECT
public:
    explicit OpenDialog(QWidget *parent = nullptr);
    void accept() override;

private:
    void validate();
    QTabWidget *tabs;
    QLineEdit *repo, *rev, *pr, *prRepo, *url, *urlRev, *patch;
    QPushButton *openButton;
};
