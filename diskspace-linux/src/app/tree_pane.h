#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <unordered_set>
#include <vector>

#include "node_arena.h"
#include "treemap.h"
#include "widgets.h"
#include "x11.h"

namespace app {

using diskscan::NodeArena;
namespace NodeFlags = diskscan::NodeFlags;
using diskscan::SizeMetric;

/// The file list: every folder ranked by whichever measure is selected, with the
/// biggest first and folders expandable in place.
///
/// Drawn rather than assembled out of widgets, which was true under GTK too and
/// is the reason losing the toolkit cost this file so little. A scan reaches
/// millions of nodes, and a list model that materialised a widget per row - or
/// even per visible row, rebuilt ten times a second while the scan runs - would
/// spend more time in the toolkit than in the scan. Only the rows on screen are
/// ever touched.
class TreePane {
public:
    /// The whole pane. A strip `headerHeight` tall at the top holds the column
    /// titles and the collapse button; the rows have what is left.
    void setBounds(const ui::Rect& bounds, int headerHeight);
    const ui::Rect& bounds() const { return outer_; }

    /// Closes every folder but the root, so the list is the root's own children
    /// again: the way back from a list opened ten levels deep. The button in the
    /// header does this.
    void collapseToRoot();

    void setArena(const NodeArena* arena);
    void setPalette(const KindPalette* palette);
    void setRoot(int32_t node);
    void setMetric(SizeMetric metric);
    void setUseLogicalSize(bool logical);
    /// When the left pane has something picked: the bytes of the matching files
    /// beneath each node (see TreemapOptions::filteredSizes). Every figure in the
    /// list is then that one, the order follows it, and a row holding none of
    /// what is picked is left out. Null is no filter.
    void setFilteredSizes(std::shared_ptr<const std::vector<int64_t>> sizes);

    /// Rebuild the visible rows from the arena. Called on every scan tick.
    void refresh();

    void selectNode(int32_t node);
    /// The one row that actions without a selection apply to: the last one
    /// touched. -1 when nothing is selected.
    int32_t selected() const { return selected_; }
    /// Every selected row, which is usually just the one. Actions that can work
    /// on several - deleting, most obviously - use this.
    const std::unordered_set<int32_t>& selection() const { return selection_; }

    /// The rows on screen, for anything that has to drive the list without a
    /// pointer - the performance report, which opens and selects rows as a user
    /// would. -1 past the end.
    int rowCount() const { return int(rows_.size()); }
    int32_t nodeAtRow(int row) const {
        return row >= 0 && row < int(rows_.size()) ? rows_[size_t(row)].node : -1;
    }
    void setExpanded(int32_t node, bool expanded);
    /// Selects the row, as a click on it would, telling `onSelected`.
    void selectRow(int row);
    void clearSelection();

    /// Expand from the root down to `node` so it can be shown, then select it.
    void revealNode(int32_t node);

    void draw(ui::Canvas& canvas, const Context& context);

    /// Each returns true when the pane handled the event.
    bool mousePress(int x, int y, int button, int clicks, const Context& context);
    bool mouseDrag(int x, int y);
    void mouseRelease() { scrollbar_.release(); }
    bool scroll(int x, int y, int steps, const Context& context);
    /// Up, down, left and right, when the list has the keyboard.
    bool key(unsigned long keysym, const Context& context);

    std::function<void(int32_t)> onSelected;
    std::function<void(int32_t)> onActivated;
    std::function<void(int32_t, int, int)> onContextMenu;
    /// Something changed that needs a repaint.
    std::function<void()> onNeedsRedraw;

private:
    struct Row {
        int32_t node = 0;
        int depth = 0;
        bool hasChildren = false;
        bool expanded = false;
    };

    void appendRows(int32_t node, int depth);
    void rebuild();
    void keepAnchorInView(int rowHeight);
    int64_t sizeOf(int32_t node) const;
    /// Index of the row at window coordinate `y`, or -1.
    int rowAt(int y, const Context& context) const;
    void toggle(int32_t node);
    /// Takes out of the selection every row the filter has just hidden.
    void dropHiddenFromSelection();
    /// Select from the anchor to `node`, taking only rows that sit beside the
    /// anchor: same parent, same depth. A range that swept up whatever happened
    /// to be expanded in between would select things the user cannot see the
    /// relationship to.
    void selectRangeTo(int32_t node);
    void selectOnly(int32_t node);
    void scrollToRow(int index, const Context& context);
    void redraw() {
        if (onNeedsRedraw) onNeedsRedraw();
    }

    void drawHeader(ui::Canvas& canvas, const Context& context);
    ui::Rect collapseButton() const;

    ui::Rect outer_;
    ui::Rect header_;
    /// Where the rows are drawn: the pane less its header.
    ui::Rect bounds_;
    Scrollbar scrollbar_;

    const NodeArena* arena_ = nullptr;
    const KindPalette* palette_ = nullptr;

    std::vector<Row> rows_;
    std::unordered_set<int32_t> expanded_;
    /// Where a shift-click measures from: the last row picked without shift.
    ///
    /// Kept separately from the selection because a range has to be re-drawn from
    /// its starting point every time the other end moves, and the selection at
    /// that moment is the result rather than the input.
    int32_t anchor_ = -1;
    std::unordered_set<int32_t> selection_;
    int32_t root_ = 0;
    int32_t selected_ = -1;
    /// A row to bring into view at the next draw.
    ///
    /// Deferred because revealing needs the row height, which is scaled and
    /// lives in the draw context - and the caller that wants a node revealed
    /// (the treemap, usually) has no business holding one.
    int pendingReveal_ = -1;

    /// The row to hold still across a scan update: which node it is, where it
    /// sat, and what the list was scrolled to at the time.
    ///
    /// A live scan re-sorts every folder as the totals come in, so a row does
    /// not stay at one index for long: the row someone just picked slides up or
    /// down the list and out of the window, and drilling into a large folder
    /// becomes a game of catching it. If the row has left the visible area it is
    /// put back the same distance below the top edge as it was, as close to that
    /// as the ends of the list allow.
    int32_t pendingAnchor_ = -1;
    int pendingAnchorRow_ = 0;
    int pendingAnchorScroll_ = 0;
    SizeMetric metric_ = SizeMetric::Total;
    bool useLogicalSize_ = false;
    std::shared_ptr<const std::vector<int64_t>> filter_;
};

}  // namespace app
