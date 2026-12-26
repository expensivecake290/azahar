// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#pragma once

#include <QPersistentModelIndex>
#include <QWidget>

class QListView;
class QLabel;
class QTreeView;
class GameGridModel;

// A flat view of the existing library. The tree owns the entries and the search filter.
class GameGrid final : public QWidget {
    Q_OBJECT

public:
    explicit GameGrid(QTreeView* tree, QWidget* parent);
    void Refresh();
    void FocusGames();

signals:
    void Activated(const QModelIndex& source);
    void ContextRequested(const QModelIndex& source, const QPoint& global_pos);
    void AddDirectory();

protected:
    void paintEvent(QPaintEvent*) override;
    bool eventFilter(QObject* object, QEvent* event) override;

private:
    QTreeView* tree;
    QListView* games;
    GameGridModel* model;
    QLabel* count;
};
