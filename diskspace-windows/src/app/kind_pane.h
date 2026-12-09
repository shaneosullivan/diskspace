#pragma once

#include <windows.h>

#include <functional>
#include <set>
#include <vector>

#include "../core/facets.h"
#include "../core/tree_scanner.h"
#include "treemap.h"
#include "ui_common.h"

namespace app {

/// The left pane: the scan broken down by category or by file type, with what
/// each occupies and how many files it covers. Sorted by clicking a heading.
///
/// A dropdown above the list switches it between Categories (the default) and
/// File types. Rows in either can be picked, several at once, and the file list
/// and the map then show only the matching files: the pane reports what is
/// picked and the window does the rest. Nothing picked is no filter. Switching
/// the dropdown clears what is picked, since the two lists' rows mean different
/// things.
///
/// The file-type figures come straight from the scanner, which maintains them
/// as entries are applied. The category figures are handed in by the window as
/// each pass of the background engine arrives (see core/facet_engine.h). Either
/// way redrawing this pane costs O(rows) rather than a sweep of every node.
class KindPane {
public:
    enum class Mode { Categories, FileTypes };

    static KindPane* create(HWND parent, int id);
    HWND window() const { return window_; }
    /// The dropdown, which Windows draws and so has to be told the theme.
    HWND modeControl() const { return modeCombo_; }

    /// A new scan, or none. Forgets the category figures and what was picked.
    void setScanner(diskscan::TreeScanner* scanner);
    void setPalette(KindPalette* palette) { palette_ = palette; }
    void setMetric(SizeMetric metric) { metric_ = metric; }
    void setUseLogicalSize(bool logical) { useLogicalSize_ = logical; }
    void refresh();

    Mode mode() const { return mode_; }
    /// The latest category totals, shown when the list is on Categories.
    void setCategoryTotals(std::vector<diskscan::CategoryTotal> totals);

    /// What is picked, in the form a pass filters by. Empty when nothing is.
    diskscan::FacetSelection selection() const;
    /// Drops what is picked without telling `onSelectionChanged`.
    void clearSelection();
    /// Picks the row at this position alone, as a click on it would, or clears
    /// what is picked for -1. For the performance report.
    void clickRow(int row);

    /// What is picked changed, by a click or by switching the list.
    std::function<void()> onSelectionChanged;

    /// Width the pane needs to show every column in full, worked out from the
    /// columns' own widths and not from whatever size the pane is now.
    int preferredWidth() const;

private:
    enum class SortKey { Kind, Size, Files };
    struct Row {
        int id;  // a kind id or a FileCategory, by mode
        int64_t bytes;
        int64_t count;
    };

    static LRESULT CALLBACK proc(HWND window, UINT message, WPARAM w, LPARAM l);
    LRESULT handle(UINT message, WPARAM w, LPARAM l);
    void paint(HDC dc);
    void applySort();
    void updateScrollBar();
    void layoutModeControl();
    void setMode(Mode mode);
    void click(int rowIndex, bool toggle, bool extend);
    const wchar_t* label(const Row& row) const;
    COLORREF colour(const Row& row) const;
    int rowHeight() const;
    int headerHeight() const;
    int modeHeight() const;
    /// Where the rows start: below the dropdown and the headings.
    int rowsTop() const { return modeHeight() + headerHeight(); }
    /// Left edge and width of each column, in device pixels.
    void columns(int width, RECT* colour, RECT* kind, RECT* size, RECT* files) const;

    HWND window_ = nullptr;
    HWND modeCombo_ = nullptr;
    diskscan::TreeScanner* scanner_ = nullptr;
    KindPalette* palette_ = nullptr;
    SizeMetric metric_ = SizeMetric::Total;
    bool useLogicalSize_ = false;
    Mode mode_ = Mode::Categories;
    std::vector<diskscan::CategoryTotal> categoryTotals_;
    std::vector<Row> rows_;
    /// Row ids, so what is picked stays picked while a live scan re-sorts.
    std::set<int> selected_;
    /// Where a shift-click measures from: the last row picked without shift.
    int anchor_ = -1;
    SortKey sortKey_ = SortKey::Size;
    bool ascending_ = false;
    int scrollY_ = 0;
    ui::BackBuffer buffer_;
};

}  // namespace app
