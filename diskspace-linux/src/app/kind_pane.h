#pragma once

#include <functional>
#include <set>
#include <string>
#include <vector>

#include "facets.h"
#include "tree_scanner.h"
#include "treemap.h"
#include "widgets.h"
#include "x11.h"

namespace app {

/// The left-hand table: the scan broken down by category or by file type, with
/// what each occupies and how many files it covers. Sorted by clicking a heading.
///
/// A dropdown above the table switches it between Categories (the default) and
/// File types. Rows in either can be picked, several at once with Control or
/// Shift, and the file list and the map then show only the matching files: the
/// pane reports what is picked and the window does the rest. Nothing picked is no
/// filter. Switching the dropdown clears what is picked, since the two lists'
/// rows mean different things.
///
/// The file-type figures come straight from the scanner, which maintains them as
/// entries are applied. The category figures are handed in by the window as each
/// pass of the background engine arrives (see core/facet_engine.h). Either way
/// redrawing costs O(rows) rather than a sweep of every node.
class KindPane {
public:
    enum class Mode { Categories, FileTypes };

    void setBounds(const ui::Rect& bounds) { bounds_ = bounds; }
    const ui::Rect& bounds() const { return bounds_; }

    /// A new scan, or none. Forgets the category figures and what was picked.
    void setScanner(const diskscan::TreeScanner* scanner);
    void setPalette(const KindPalette* palette) { palette_ = palette; }
    void setMetric(diskscan::SizeMetric metric) { metric_ = metric; }
    void setUseLogicalSize(bool logical) { useLogicalSize_ = logical; }
    void refresh();

    Mode mode() const { return mode_; }
    /// Switches the list, which clears what is picked and says so.
    void setMode(Mode mode);
    /// The latest category totals, shown when the list is on Categories.
    void setCategoryTotals(std::vector<diskscan::CategoryTotal> totals);

    /// What is picked, in the form a pass filters by. Empty when nothing is.
    diskscan::FacetSelection selection() const;

    void draw(ui::Canvas& canvas, const Context& context);

    bool mousePress(int x, int y, int button, const Context& context);
    bool mouseDrag(int x, int y);
    void mouseRelease() { scrollbar_.release(); }
    bool scroll(int x, int y, int steps, const Context& context);

    /// Picks the row at this index alone, as a click on it would, or clears what
    /// is picked for -1. For the performance report.
    void clickRow(int row);

    /// What is picked changed, by a click or by switching the list.
    std::function<void()> onSelectionChanged;
    /// The dropdown was clicked: the window owns the one menu there is, and puts
    /// it up at this point.
    std::function<void(int x, int y)> onModeMenu;
    std::function<void()> onNeedsRedraw;

private:
    enum class SortKey { Kind, Size, Files };
    struct Row {
        int id;  // a kind id or a FileCategory, by mode
        int64_t bytes;
        int64_t count;
    };

    void applySort();
    void click(int rowIndex, bool toggle, bool extend);
    std::string label(const Row& row) const;
    uint32_t colour(const Row& row) const;
    /// Left edge of each column at this width. The name takes what is left.
    void columns(const Context& context, int* swatch, int* name, int* size, int* files) const;
    int headerHeight(const Context& context) const;
    /// The strip the dropdown sits in, above the headings.
    int modeHeight(const Context& context) const;
    ui::Rect modeButtonBounds(const Context& context) const;
    void redraw() {
        if (onNeedsRedraw) onNeedsRedraw();
    }

    ui::Rect bounds_;
    Scrollbar scrollbar_;

    const diskscan::TreeScanner* scanner_ = nullptr;
    const KindPalette* palette_ = nullptr;
    diskscan::SizeMetric metric_ = diskscan::SizeMetric::Total;
    bool useLogicalSize_ = false;

    Mode mode_ = Mode::Categories;
    std::vector<diskscan::CategoryTotal> categoryTotals_;
    std::vector<Row> rows_;
    SortKey sortKey_ = SortKey::Size;
    bool ascending_ = false;
    /// Row ids, so what is picked stays picked while a live scan re-sorts.
    std::set<int> selected_;
    /// Where a shift-click measures from: the last row picked without shift.
    int anchor_ = -1;
};

}  // namespace app
