#include "kind_pane.h"

#include <algorithm>
#include <string>

#include "file_kind.h"
#include "format.h"

namespace app {
namespace {

constexpr int kSizeColumnBase = 90;
constexpr int kFilesColumnBase = 78;

}  // namespace

int KindPane::headerHeight(const Context& context) const {
    return context.metrics.rowHeight;
}

int KindPane::modeHeight(const Context& context) const {
    return context.metrics.rowHeight + 12;
}

ui::Rect KindPane::modeButtonBounds(const Context& context) const {
    return ui::Rect{bounds_.x + 6, bounds_.y + 5, std::max(0, bounds_.width - 12),
                    context.metrics.rowHeight + 2};
}

void KindPane::columns(const Context& context, int* swatch, int* name, int* size,
                       int* files) const {
    const double scale = double(context.metrics.rowHeight) / 22.0;
    const int sizeWidth = int(kSizeColumnBase * scale);
    const int filesWidth = int(kFilesColumnBase * scale);
    const int right = bounds_.right() - (scrollbar_.visible() ? Scrollbar::kWidth : 0);
    *swatch = bounds_.x + 8;
    *name = bounds_.x + 24;
    *files = right - filesWidth - 8;
    *size = *files - sizeWidth;
}

void KindPane::setScanner(const diskscan::TreeScanner* scanner) {
    scanner_ = scanner;
    categoryTotals_.clear();
    selected_.clear();
    anchor_ = -1;
}

void KindPane::setCategoryTotals(std::vector<diskscan::CategoryTotal> totals) {
    categoryTotals_ = std::move(totals);
    if (mode_ == Mode::Categories) {
        refresh();
        redraw();
    }
}

void KindPane::setMode(Mode mode) {
    if (mode == mode_) return;
    mode_ = mode;
    // The two lists' rows mean different things, so what was picked in one says
    // nothing about the other.
    selected_.clear();
    anchor_ = -1;
    scrollbar_.setOffset(0);
    refresh();
    redraw();
    if (onSelectionChanged) onSelectionChanged();
}

std::string KindPane::label(const Row& row) const {
    if (mode_ == Mode::Categories) {
        return diskscan::fileCategoryTitle(diskscan::FileCategory(row.id));
    }
    const std::vector<diskscan::NameString>& names = diskscan::FileKind::names();
    const size_t index = size_t(uint32_t(row.id));
    return index < names.size() ? names[index] : std::string("Other");
}

uint32_t KindPane::colour(const Row& row) const {
    if (mode_ == Mode::Categories) {
        return diskscan::fileCategoryColour(diskscan::FileCategory(row.id));
    }
    return palette_ ? palette_->colour(int16_t(row.id)) : 0x808080u;
}

void KindPane::applySort() {
    std::sort(rows_.begin(), rows_.end(), [&](const Row& a, const Row& b) {
        bool less;
        switch (sortKey_) {
            case SortKey::Kind: less = label(a) < label(b); break;
            case SortKey::Files: less = a.count < b.count; break;
            default: less = a.bytes < b.bytes; break;
        }
        return ascending_ ? less : !less;
    });
}

void KindPane::refresh() {
    rows_.clear();
    if (mode_ == Mode::Categories) {
        for (const diskscan::CategoryTotal& total : categoryTotals_) {
            rows_.push_back({int(total.category), total.bytes, total.count});
        }
    } else if (scanner_) {
        for (const auto& total : scanner_->kindTotals(metric_, useLogicalSize_)) {
            rows_.push_back({int(total.kind), total.bytes, total.count});
        }
    }
    // Rows that occupy nothing under the current measure are noise: switching to
    // "added last month" would otherwise leave a page of zeroes.
    rows_.erase(std::remove_if(rows_.begin(), rows_.end(),
                               [](const Row& row) { return row.bytes <= 0; }),
                rows_.end());
    applySort();
}

// MARK: - Picking rows

diskscan::FacetSelection KindPane::selection() const {
    diskscan::FacetSelection out;
    if (selected_.empty()) return out;
    if (mode_ == Mode::Categories) {
        out.type = diskscan::FacetSelection::Type::Categories;
        for (int id : selected_) out.categories |= 1u << id;
    } else {
        out.type = diskscan::FacetSelection::Type::Kinds;
        // A std::set iterates in order, which is the order a selection compares in.
        for (int id : selected_) out.kinds.push_back(int16_t(id));
    }
    return out;
}

/// A click on a row, or on the space below the last one for -1.
///
/// A plain click picks that row alone, and picking the only picked row again
/// lets it go - the quick way back to no filter. Control adds or removes one
/// row; Shift picks everything from the last plain click to here.
void KindPane::click(int rowIndex, bool toggle, bool extend) {
    const std::set<int> before = selected_;
    if (rowIndex < 0 || rowIndex >= int(rows_.size())) {
        if (!toggle && !extend) {
            selected_.clear();
            anchor_ = -1;
        }
    } else {
        const int id = rows_[size_t(rowIndex)].id;
        int anchorRow = -1;
        for (size_t i = 0; extend && i < rows_.size(); ++i) {
            if (rows_[i].id == anchor_) anchorRow = int(i);
        }
        if (extend && anchorRow >= 0) {
            selected_.clear();
            for (int i = std::min(anchorRow, rowIndex); i <= std::max(anchorRow, rowIndex); ++i) {
                selected_.insert(rows_[size_t(i)].id);
            }
        } else if (toggle) {
            if (!selected_.erase(id)) selected_.insert(id);
            anchor_ = id;
        } else if (selected_.size() == 1 && selected_.count(id)) {
            selected_.clear();
            anchor_ = -1;
        } else {
            selected_.clear();
            selected_.insert(id);
            anchor_ = id;
        }
    }
    if (selected_ == before) return;
    redraw();
    if (onSelectionChanged) onSelectionChanged();
}

void KindPane::clickRow(int row) {
    if (row < 0) {
        click(-1, false, false);
        return;
    }
    if (size_t(row) >= rows_.size()) return;
    // Alone, whatever was picked before: the same thing each time it is asked.
    const int id = rows_[size_t(row)].id;
    if (selected_.size() == 1 && selected_.count(id)) return;
    selected_.clear();
    selected_.insert(id);
    anchor_ = id;
    redraw();
    if (onSelectionChanged) onSelectionChanged();
}

// MARK: - Drawing

void KindPane::draw(ui::Canvas& canvas, const Context& context) {
    const Theme& theme = context.theme;
    canvas.fill(bounds_, theme.well);

    const int rowHeight = context.metrics.rowHeight;
    const int mode = modeHeight(context);
    const int header = headerHeight(context);
    const int top = bounds_.y + mode;
    const int viewport = bounds_.height - mode - header;
    scrollbar_.setGeometry(ui::Rect{bounds_.right() - Scrollbar::kWidth, top + header,
                                    Scrollbar::kWidth, std::max(0, viewport)},
                           int(rows_.size()) * rowHeight, std::max(0, viewport));

    // Which list this is. Drawn as a button that opens the window's menu, the
    // same as the measure's in the header.
    Button modeButton;
    modeButton.bounds = modeButtonBounds(context);
    modeButton.label =
        std::string(mode_ == Mode::Categories ? "Categories" : "File types") + "  \xe2\x96\xbe";
    modeButton.draw(canvas, theme, context.pointer, context.fonts.small);
    canvas.fill(ui::Rect{bounds_.x, top - 1, bounds_.width, 1}, theme.border);

    int swatchX, nameX, sizeX, filesX;
    columns(context, &swatchX, &nameX, &sizeX, &filesX);
    const double scale = double(rowHeight) / 22.0;
    const int sizeWidth = int(kSizeColumnBase * scale);
    const int filesWidth = int(kFilesColumnBase * scale);

    // The headings, with an arrow on whichever column the rows are ordered by.
    auto heading = [&](const char* label, int x, int columnWidth, ui::Align align, SortKey key) {
        std::string value = label;
        if (sortKey_ == key) value += ascending_ ? "  \xe2\x96\xb4" : "  \xe2\x96\xbe";
        canvas.textIn(ui::Rect{x, top, columnWidth, header}, value, context.fonts.small,
                      theme.dimText, align);
    };
    heading(mode_ == Mode::Categories ? "Category" : "Kind", nameX, sizeX - nameX - 8,
            ui::Align::Left, SortKey::Kind);
    heading("Size", sizeX, sizeWidth - 8, ui::Align::Right, SortKey::Size);
    heading("File count", filesX, filesWidth, ui::Align::Right, SortKey::Files);
    canvas.fill(ui::Rect{bounds_.x, top + header - 1, bounds_.width, 1}, theme.border);

    canvas.pushClip(ui::Rect{bounds_.x, top + header, bounds_.width, std::max(0, viewport)});

    const int offset = scrollbar_.offset();
    const int firstRow = std::max(0, offset / rowHeight);
    const int lastRow = std::min(int(rows_.size()), (offset + viewport) / rowHeight + 2);

    for (int i = firstRow; i < lastRow; ++i) {
        const Row& row = rows_[size_t(i)];
        const int y = top + header + i * rowHeight - offset;
        const bool isSelected = selected_.count(row.id) != 0;
        const ui::Rect rowRect{bounds_.x, y, bounds_.width, rowHeight};

        if (isSelected) {
            canvas.fill(rowRect, theme.selection);
        } else if (rowRect.contains(context.pointer.x, context.pointer.y)) {
            canvas.fill(rowRect, theme.dark ? ui::rgba(0xff, 0xff, 0xff, 0x0e)
                                            : ui::rgba(0, 0, 0, 0x0a));
        }

        canvas.fill(ui::Rect{swatchX, y + rowHeight / 2 - 4, 9, 9}, 0xFF000000u | colour(row));

        const ui::Color text = isSelected ? theme.selectionText : theme.text;
        canvas.textIn(ui::Rect{nameX, y, sizeX - nameX - 8, rowHeight}, label(row),
                      context.fonts.small, text);
        canvas.textIn(ui::Rect{sizeX, y, sizeWidth - 8, rowHeight}, humanBytes(row.bytes),
                      context.fonts.small, text, ui::Align::Right);
        canvas.textIn(ui::Rect{filesX, y, filesWidth, rowHeight}, grouped(row.count),
                      context.fonts.small, text, ui::Align::Right);
    }

    canvas.popClip();
    scrollbar_.draw(canvas, theme, context.pointer);
}

bool KindPane::mousePress(int x, int y, int button, const Context& context) {
    if (!bounds_.contains(x, y) || button != 1) return false;
    if (scrollbar_.press(x, y)) {
        redraw();
        return true;
    }

    const int top = bounds_.y + modeHeight(context);
    if (y < top) {
        const ui::Rect mode = modeButtonBounds(context);
        if (mode.contains(x, y) && onModeMenu) onModeMenu(mode.x, mode.bottom() + 2);
        return true;
    }

    int swatchX, nameX, sizeX, filesX;
    columns(context, &swatchX, &nameX, &sizeX, &filesX);
    const int header = headerHeight(context);

    if (y < top + header) {
        // A heading. Clicking the one already sorted by reverses it, which is what
        // every table anyone has used does.
        const SortKey key = x >= filesX  ? SortKey::Files
                            : x >= sizeX ? SortKey::Size
                                         : SortKey::Kind;
        if (sortKey_ == key) {
            ascending_ = !ascending_;
        } else {
            sortKey_ = key;
            // Size and count read biggest first; a name reads A to Z.
            ascending_ = key == SortKey::Kind;
        }
        applySort();
        redraw();
        return true;
    }

    const int index = (y - top - header + scrollbar_.offset()) / context.metrics.rowHeight;
    click(index >= 0 && size_t(index) < rows_.size() ? index : -1, context.pointer.control,
          context.pointer.shift);
    return true;
}

bool KindPane::mouseDrag(int x, int y) {
    if (!scrollbar_.dragging()) return false;
    if (scrollbar_.drag(y)) redraw();
    return true;
}

bool KindPane::scroll(int x, int y, int steps, const Context& context) {
    if (!bounds_.contains(x, y)) return false;
    scrollbar_.scrollBy(steps * context.metrics.rowHeight * 3);
    redraw();
    return true;
}

}  // namespace app
