// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

#include <QAbstractListModel>
#include <QHBoxLayout>
#include <QKeyEvent>
#include <QLabel>
#include <QListView>
#include <QPainter>
#include <QPainterPath>
#include <QPushButton>
#include <QStyledItemDelegate>
#include <QTreeView>
#include "citra_qt/game_grid.h"
#include "citra_qt/game_list_p.h"

class GameGridModel final : public QAbstractListModel {
public:
    using QAbstractListModel::QAbstractListModel;

    int rowCount(const QModelIndex& parent = {}) const override {
        return parent.isValid() ? 0 : static_cast<int>(rows.size());
    }

    QModelIndex Source(const QModelIndex& index) const {
        return rows.value(index.row());
    }

    QVariant data(const QModelIndex& index, int role) const override {
        const QModelIndex source = Source(index);
        if (role == Qt::DisplayRole || role == Qt::AccessibleTextRole) {
            const QString title = source.data(GameListItemPath::TitleRole).toString().simplified();
            return title.isEmpty()
                       ? QFileInfo(source.data(GameListItemPath::FullPathRole).toString())
                             .completeBaseName()
                       : title;
        }
        if (role == Qt::ToolTipRole) {
            return source.data(GameListItemPath::FullPathRole);
        }
        return source.data(role);
    }

    int Rebuild(const QTreeView& tree, const QModelIndex& selected) {
        beginResetModel();
        rows.clear();
        const auto* library = tree.model();
        int current = 0;
        for (int i = 0; i < library->rowCount(); ++i) {
            const auto dir = library->index(i, 0);
            // Favorites are duplicates of entries in the source folders.
            if (dir.data(GameListItem::TypeRole).value<GameListItemType>() ==
                GameListItemType::Favorites)
                continue;
            for (int j = 0; j < library->rowCount(dir); ++j) {
                const auto game = library->index(j, 0, dir);
                if (!tree.isRowHidden(j, dir) &&
                    game.data(GameListItem::TypeRole).value<GameListItemType>() ==
                        GameListItemType::Game) {
                    if (game == selected)
                        current = static_cast<int>(rows.size());
                    rows.append(game);
                }
            }
        }
        endResetModel();
        return current;
    }

private:
    QList<QPersistentModelIndex> rows;
};

namespace {
class TileDelegate final : public QStyledItemDelegate {
public:
    using QStyledItemDelegate::QStyledItemDelegate;

    QSize sizeHint(const QStyleOptionViewItem&, const QModelIndex&) const override {
        return static_cast<const QListView*>(parent())->gridSize();
    }

    void paint(QPainter* p, const QStyleOptionViewItem& option,
               const QModelIndex& index) const override {
        const bool selected = option.state & QStyle::State_Selected;
        const bool hover = option.state & QStyle::State_MouseOver;
        const QRect cell = option.rect;
        const int side = cell.width() - (selected ? 20 : 32);
        const QRect tile(cell.center().x() - side / 2, cell.y() + (selected ? 7 : 13), side, side);
        p->save();
        p->setRenderHints(QPainter::Antialiasing | QPainter::SmoothPixmapTransform);
        QLinearGradient glass(tile.topLeft(), tile.bottomRight());
        glass.setColorAt(0, QColor(255, 255, 255, (selected || hover) ? 128 : 82));
        glass.setColorAt(1, QColor(165, 176, 224, 50));
        p->setBrush(glass);
        p->setPen(selected ? QPen(QColor(191, 148, 255), 3) : QPen(QColor(255, 255, 255, 85)));
        p->drawRoundedRect(tile, 24, 24);
        const QRect icon = tile.adjusted(9, 9, -9, -9);
        QPainterPath clip;
        clip.addRoundedRect(icon, 16, 16);
        p->save();
        p->setClipPath(clip);
        const auto pixmap = index.data(Qt::DecorationRole).value<QPixmap>();
        const QString title = index.data().toString();
        p->setPen(Qt::white);
        QFont font = option.font;
        font.setBold(true);
        font.setPixelSize(side / 3);
        p->setFont(font);
        p->drawText(icon, Qt::AlignCenter, title.left(1).toUpper());
        p->drawPixmap(icon, pixmap);
        p->restore();
        if (UISettings::values.favorited_ids.contains(
                index.data(GameListItemPath::ProgramIdRole).toULongLong())) {
            p->setPen(QPen(QColor(40, 32, 72), 2));
            p->setBrush(QColor(255, 206, 106));
            p->drawEllipse(tile.topRight() + QPoint(-8, 8), 6, 6);
        }
        font = option.font;
        font.setBold(selected);
        p->setFont(font);
        p->setPen(selected ? Qt::white : QColor(222, 222, 241));
        const QRect label(cell.x() + 4, cell.bottom() - 26, cell.width() - 8, 24);
        p->drawText(label, Qt::AlignCenter,
                    p->fontMetrics().elidedText(title, Qt::ElideRight, label.width()));
        p->restore();
    }
};
} // namespace

GameGrid::GameGrid(QTreeView* tree_, QWidget* parent)
    : QWidget(parent), tree(tree_), games(new QListView(this)), model(new GameGridModel(this)),
      count(new QLabel(this)) {
    auto* layout = new QVBoxLayout(this);
    layout->setContentsMargins(18, 12, 18, 10);
    auto* bar = new QHBoxLayout;
    auto* title = new QLabel(tr("Azahar"), this);
    title->setStyleSheet(QStringLiteral("color: white; font-size: 21px; font-weight: bold"));
    count->setStyleSheet(QStringLiteral("color: #d8d3ee"));
    bar->addWidget(title);
    bar->addSpacing(6);
    bar->addWidget(count);
    bar->addStretch();
    auto* density = new QPushButton(tr("Compact"), this);
    density->setCheckable(true);
    auto* add = new QPushButton(tr("+ Add folder"), this);
    for (auto* button : {density, add}) {
        button->setStyleSheet(QStringLiteral(
            "QPushButton {color: white; background: #423f65; border: 1px solid #777497;"
            "border-radius: 13px; padding: 6px 14px} QPushButton:hover, QPushButton:checked "
            "{background: #7450b8}"));
        bar->addWidget(button);
    }
    layout->addLayout(bar);
    layout->addWidget(games);
    games->setModel(model);
    games->setViewMode(QListView::IconMode);
    games->setMovement(QListView::Static);
    games->setResizeMode(QListView::Adjust);
    games->setGridSize({156, 174});
    games->setUniformItemSizes(true);
    games->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    games->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    games->setEditTriggers(QAbstractItemView::NoEditTriggers);
    games->setMouseTracking(true);
    games->setStyleSheet(
        QStringLiteral("QListView { background: transparent; border: none; color: white; }"));
    games->setItemDelegate(new TileDelegate(games));
    games->setContextMenuPolicy(Qt::CustomContextMenu);
    games->installEventFilter(this);
    connect(density, &QPushButton::toggled, this, [this](bool compact) {
        games->setGridSize(compact ? QSize(116, 134) : QSize(156, 174));
        games->scrollTo(games->currentIndex());
    });
    connect(add, &QPushButton::clicked, this, &GameGrid::AddDirectory);
    connect(games, &QListView::activated, this,
            [this](const QModelIndex& index) { emit Activated(model->Source(index)); });
    connect(games, &QListView::customContextMenuRequested, this, [this](const QPoint& pos) {
        emit ContextRequested(model->Source(games->indexAt(pos)),
                              games->viewport()->mapToGlobal(pos));
    });
}

bool GameGrid::eventFilter(QObject* object, QEvent* event) {
    if (object == games && event->type() == QEvent::KeyPress) {
        const auto key = static_cast<QKeyEvent*>(event)->key();
        if (key == Qt::Key_Return || key == Qt::Key_Enter) {
            if (games->currentIndex().isValid())
                emit Activated(model->Source(games->currentIndex()));
            return true;
        }
    }
    return QWidget::eventFilter(object, event);
}

void GameGrid::Refresh() {
    const auto selected = model->Source(games->currentIndex());
    const int row = model->Rebuild(*tree, selected);
    games->setCurrentIndex(model->index(row));
    count->setText(model->rowCount() ? QString::number(model->rowCount()) : tr("No games found"));
}

void GameGrid::FocusGames() {
    games->setFocus(Qt::TabFocusReason);
}

void GameGrid::paintEvent(QPaintEvent*) {
    QPainter p(this);
    p.setRenderHint(QPainter::Antialiasing);
    QLinearGradient sky(rect().topLeft(), rect().bottomRight());
    sky.setColorAt(0, QColor(68, 47, 111));
    sky.setColorAt(0.52, QColor(29, 29, 55));
    sky.setColorAt(1, QColor(40, 58, 94));
    p.fillRect(rect(), sky);
    p.setPen(QColor(201, 200, 252, 46));
    for (int i = 0; i < 6; ++i) {
        p.drawEllipse(QRectF(width() * 0.36 + i * 15, height() * 0.12 + i * 8, width() * 1.55,
                             height() * 1.9));
    }
    p.setPen(QColor(228, 220, 255, 116));
    for (int i = 1; i <= 80; ++i)
        p.drawPoint((i * 229) % 997 * width() / 997, (i * i * 13) % 991 * height() / 991);
}
