#include "kind_pane.h"

#include <windowsx.h>

#include <algorithm>
#include <cwchar>

#include "../core/file_kind.h"
#include "preferences.h"

namespace app {
namespace {

constexpr const wchar_t* kClassName = L"DiskSpaceKindPane";
constexpr int kRowHeight = 18;
constexpr int kHeaderHeight = 24;
/// The strip the dropdown sits in, above the headings.
constexpr int kModeHeight = 34;
constexpr int kModeControlId = 1;
constexpr int kColourWidth = 20;
constexpr int kKindWidth = 132;
constexpr int kSizeWidth = 74;
/// Wide enough for "File count" with the sort arrow beside it.
constexpr int kFilesWidth = 92;

}  // namespace

KindPane* KindPane::create(HWND parent, int id) {
    ui::registerClass(kClassName, proc);
    auto* pane = new KindPane();
    pane->window_ =
        CreateWindowExW(0, kClassName, L"", WS_CHILD | WS_VISIBLE | WS_VSCROLL | WS_CLIPCHILDREN, 0,
                        0, 0, 0, parent, HMENU(intptr_t(id)), GetModuleHandleW(nullptr), pane);

    // Which list this is. A standard control rather than a drawn one: it is the
    // same dropdown as the measure's in the toolbar, and should look like it.
    pane->modeCombo_ = CreateWindowExW(0, L"COMBOBOX", L"", WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST,
                                       0, 0, 0, 0, pane->window_, HMENU(intptr_t(kModeControlId)),
                                       GetModuleHandleW(nullptr), nullptr);
    SendMessageW(pane->modeCombo_, WM_SETFONT,
                 WPARAM(ui::font(pane->window_, ui::FontRole::Body)), TRUE);
    // In the order of the Mode enum, which is what the selection index means.
    SendMessageW(pane->modeCombo_, CB_ADDSTRING, 0, LPARAM(L"Categories"));
    SendMessageW(pane->modeCombo_, CB_ADDSTRING, 0, LPARAM(L"File types"));
    SendMessageW(pane->modeCombo_, CB_SETCURSEL, WPARAM(int(pane->mode_)), 0);
    pane->layoutModeControl();
    return pane;
}

LRESULT CALLBACK KindPane::proc(HWND window, UINT message, WPARAM w, LPARAM l) {
    if (message == WM_NCCREATE) {
        auto* create = reinterpret_cast<CREATESTRUCTW*>(l);
        SetWindowLongPtrW(window, GWLP_USERDATA, LONG_PTR(create->lpCreateParams));
        reinterpret_cast<KindPane*>(create->lpCreateParams)->window_ = window;
    }
    auto* pane = reinterpret_cast<KindPane*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!pane) return DefWindowProcW(window, message, w, l);
    return pane->handle(message, w, l);
}

int KindPane::rowHeight() const {
    return ui::scaled(window_, Preferences::shared().smallFontKinds() ? kRowHeight - 2 : kRowHeight);
}
int KindPane::headerHeight() const { return ui::scaled(window_, kHeaderHeight); }
int KindPane::modeHeight() const { return ui::scaled(window_, kModeHeight); }

int KindPane::preferredWidth() const {
    // From what the columns need, never from the pane's current width: the name
    // column stretches to fill whatever it is given, so measuring that would
    // read back the width the pane already had.
    return ui::scaled(window_, kColourWidth + kKindWidth + kSizeWidth + kFilesWidth) +
           GetSystemMetrics(SM_CXVSCROLL);
}

void KindPane::columns(int width, RECT* colour, RECT* kind, RECT* size, RECT* files) const {
    int x = 0;
    int colourWidth = ui::scaled(window_, kColourWidth);
    int sizeWidth = ui::scaled(window_, kSizeWidth);
    int filesWidth = ui::scaled(window_, kFilesWidth);
    // The kind column absorbs whatever width is left, so widening the pane makes
    // long type names readable rather than adding empty space at the edge.
    int kindWidth = (std::max)(ui::scaled(window_, 60), width - colourWidth - sizeWidth - filesWidth);
    *colour = {x, 0, x + colourWidth, 0};
    x += colourWidth;
    *kind = {x, 0, x + kindWidth, 0};
    x += kindWidth;
    *size = {x, 0, x + sizeWidth, 0};
    x += sizeWidth;
    *files = {x, 0, x + filesWidth, 0};
}

void KindPane::layoutModeControl() {
    if (!modeCombo_) return;
    RECT client;
    GetClientRect(window_, &client);
    const int pad = ui::scaled(window_, 6);
    const int height = ui::scaled(window_, 24);
    // The height given to a dropdown is that of its list when open; the closed
    // control sizes itself from its font.
    MoveWindow(modeCombo_, pad, (modeHeight() - height) / 2, (std::max)(0L, client.right - 2 * pad),
               ui::scaled(window_, 200), TRUE);
}

void KindPane::setScanner(diskscan::TreeScanner* scanner) {
    scanner_ = scanner;
    categoryTotals_.clear();
    selected_.clear();
    anchor_ = -1;
}

void KindPane::setCategoryTotals(std::vector<diskscan::CategoryTotal> totals) {
    categoryTotals_ = std::move(totals);
    if (mode_ == Mode::Categories) refresh();
}

const wchar_t* KindPane::label(const Row& row) const {
    if (mode_ == Mode::Categories) {
        return diskscan::fileCategoryTitle(diskscan::FileCategory(row.id));
    }
    return diskscan::FileKind::names()[size_t(row.id)].c_str();
}

COLORREF KindPane::colour(const Row& row) const {
    if (mode_ == Mode::Categories) {
        const uint32_t c = diskscan::fileCategoryColour(diskscan::FileCategory(row.id));
        return RGB((c >> 16) & 0xFF, (c >> 8) & 0xFF, c & 0xFF);
    }
    return palette_ ? palette_->gdiColour(int16_t(row.id)) : RGB(0x80, 0x80, 0x80);
}

void KindPane::refresh() {
    rows_.clear();
    if (mode_ == Mode::Categories) {
        rows_.reserve(categoryTotals_.size());
        for (const diskscan::CategoryTotal& total : categoryTotals_) {
            rows_.push_back({int(total.category), total.bytes, total.count});
        }
    } else if (scanner_) {
        const auto totals = scanner_->kindTotals(metric_, useLogicalSize_);
        rows_.reserve(totals.size());
        for (const auto& total : totals) rows_.push_back({int(total.kind), total.bytes, total.count});
    }
    applySort();
    updateScrollBar();
    InvalidateRect(window_, nullptr, FALSE);
}

void KindPane::applySort() {
    switch (sortKey_) {
        case SortKey::Kind:
            std::sort(rows_.begin(), rows_.end(), [this](const Row& a, const Row& b) {
                return std::wcscmp(label(a), label(b)) < 0;
            });
            break;
        case SortKey::Files:
            std::sort(rows_.begin(), rows_.end(),
                      [](const Row& a, const Row& b) { return a.count < b.count; });
            break;
        default:
            std::sort(rows_.begin(), rows_.end(),
                      [](const Row& a, const Row& b) { return a.bytes < b.bytes; });
            break;
    }
    if (!ascending_) std::reverse(rows_.begin(), rows_.end());
}

void KindPane::updateScrollBar() {
    RECT client;
    GetClientRect(window_, &client);
    int viewport = (std::max)(0L, client.bottom - rowsTop());
    SCROLLINFO info{};
    info.cbSize = sizeof(info);
    info.fMask = SIF_RANGE | SIF_PAGE | SIF_POS;
    info.nMin = 0;
    info.nMax = (std::max)(0, int(rows_.size()) * rowHeight() - 1);
    info.nPage = UINT(viewport);
    int maximum = (std::max)(0, int(rows_.size()) * rowHeight() - viewport);
    scrollY_ = (std::max)(0, (std::min)(scrollY_, maximum));
    info.nPos = scrollY_;
    SetScrollInfo(window_, SB_VERT, &info, TRUE);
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

void KindPane::clearSelection() {
    if (selected_.empty()) return;
    selected_.clear();
    anchor_ = -1;
    InvalidateRect(window_, nullptr, FALSE);
}

void KindPane::setMode(Mode mode) {
    if (mode == mode_) return;
    mode_ = mode;
    // The two lists' rows mean different things, so what was picked in one
    // says nothing about the other.
    selected_.clear();
    anchor_ = -1;
    scrollY_ = 0;
    SendMessageW(modeCombo_, CB_SETCURSEL, WPARAM(int(mode_)), 0);
    refresh();
    if (onSelectionChanged) onSelectionChanged();
}

/// A click on a row, or on the space below the last one for -1.
///
/// A plain click picks that row alone, and picking the only picked row again
/// lets it go - the quick way back to no filter. Ctrl adds or removes one row;
/// Shift picks everything from the last plain click to here.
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
            for (int i = (std::min)(anchorRow, rowIndex); i <= (std::max)(anchorRow, rowIndex); ++i) {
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
    InvalidateRect(window_, nullptr, FALSE);
    if (onSelectionChanged) onSelectionChanged();
}

void KindPane::clickRow(int row) {
    if (row < 0) {
        click(-1, false, false);
        return;
    }
    if (row >= int(rows_.size())) return;
    // Alone, whatever was picked before: the same thing each time it is asked.
    const int id = rows_[size_t(row)].id;
    if (selected_.size() == 1 && selected_.count(id)) return;
    selected_.clear();
    selected_.insert(id);
    anchor_ = id;
    InvalidateRect(window_, nullptr, FALSE);
    if (onSelectionChanged) onSelectionChanged();
}

// MARK: - Drawing

void KindPane::paint(HDC target) {
    RECT client;
    GetClientRect(window_, &client);
    int width = client.right;
    int height = client.bottom;
    HDC dc = buffer_.begin(target, width, height);
    if (!dc) return;

    const ui::Theme& t = ui::theme();
    ui::fill(dc, client, t.paneBackground);

    RECT colour, kind, size, files;
    columns(width, &colour, &kind, &size, &files);

    const int rowH = rowHeight();
    const int top = rowsTop();
    const bool small = Preferences::shared().smallFontKinds();
    HFONT font = ui::font(window_, small ? ui::FontRole::Small : ui::FontRole::Body);
    int pad = ui::scaled(window_, 5);
    int first = scrollY_ / rowH;
    int y = top - (scrollY_ % rowH);
    int swatch = ui::scaled(window_, 12);

    // The rows first, and the strips above them drawn over the top: a row
    // scrolled part way out of view is then cut off by them rather than drawn
    // across them.
    for (int i = first; i < int(rows_.size()) && y < height; ++i, y += rowH) {
        const Row& row = rows_[size_t(i)];
        const bool picked = selected_.count(row.id) != 0;
        RECT bounds{0, y, width, y + rowH};
        ui::fill(dc, bounds, picked ? t.selection : ((i & 1) ? t.alternateRow : t.paneBackground));
        const COLORREF text = picked ? t.selectionText : t.text;
        const COLORREF dim = picked ? t.selectionText : t.secondaryText;

        int swatchTop = y + (rowH - swatch) / 2;
        RECT block{colour.left + ui::scaled(window_, 3), swatchTop,
                   colour.left + ui::scaled(window_, 3) + swatch, swatchTop + swatch};
        ui::fill(dc, block, this->colour(row));

        RECT box{kind.left + ui::scaled(window_, 2), y, kind.right - pad, y + rowH};
        ui::drawText(dc, label(row), box, text, font,
                     DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
        box = {size.left, y, size.right - pad, y + rowH};
        ui::drawText(dc, ui::formatBytes(row.bytes), box, text, font,
                     DT_RIGHT | DT_VCENTER | DT_SINGLELINE);
        box = {files.left, y, files.right - pad, y + rowH};
        ui::drawText(dc, ui::formatCount(row.count), box, dim, font,
                     DT_RIGHT | DT_VCENTER | DT_SINGLELINE);
    }

    // The strip the dropdown sits in. The control paints itself; this is what
    // shows around it.
    RECT strip{0, 0, width, modeHeight()};
    ui::fill(dc, strip, t.paneBackground);

    RECT header{0, modeHeight(), width, top};
    ui::fill(dc, header, t.headerBackground);
    RECT edge{0, header.bottom - 1, width, header.bottom};
    ui::fill(dc, edge, t.separator);
    RECT upperEdge{0, header.top, width, header.top + 1};
    ui::fill(dc, upperEdge, t.separator);
    HFONT headerFont = ui::font(window_, ui::FontRole::Header);

    auto heading = [&](const RECT& column, const wchar_t* title, SortKey key, UINT align) {
        RECT box{column.left + pad, header.top, column.right - pad, header.bottom - 1};
        std::wstring text = title;
        // The arrow goes in the heading rather than in a separate indicator, so
        // which column is sorted is legible at a glance in a narrow pane.
        if (sortKey_ == key) text += ascending_ ? L"  ↑" : L"  ↓";
        ui::drawText(dc, text, box, t.headerText, headerFont, align | DT_VCENTER | DT_SINGLELINE);
    };
    heading(kind, mode_ == Mode::Categories ? L"Category" : L"Kind", SortKey::Kind, DT_LEFT);
    heading(size, L"Size", SortKey::Size, DT_RIGHT);
    heading(files, L"File count", SortKey::Files, DT_RIGHT);

    buffer_.blit(target, width, height);
}

LRESULT KindPane::handle(UINT message, WPARAM w, LPARAM l) {
    switch (message) {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(window_, &ps);
            paint(dc);
            EndPaint(window_, &ps);
            return 0;
        }
        case WM_SIZE:
            layoutModeControl();
            updateScrollBar();
            return 0;
        case WM_COMMAND:
            if (LOWORD(w) == kModeControlId && HIWORD(w) == CBN_SELCHANGE) {
                const int index = int(SendMessageW(modeCombo_, CB_GETCURSEL, 0, 0));
                setMode(index == int(Mode::FileTypes) ? Mode::FileTypes : Mode::Categories);
                return 0;
            }
            break;
        case WM_VSCROLL: {
            SCROLLINFO info{};
            info.cbSize = sizeof(info);
            info.fMask = SIF_ALL;
            GetScrollInfo(window_, SB_VERT, &info);
            switch (LOWORD(w)) {
                case SB_LINEUP: scrollY_ -= rowHeight(); break;
                case SB_LINEDOWN: scrollY_ += rowHeight(); break;
                case SB_PAGEUP: scrollY_ -= int(info.nPage); break;
                case SB_PAGEDOWN: scrollY_ += int(info.nPage); break;
                case SB_THUMBTRACK:
                case SB_THUMBPOSITION: scrollY_ = info.nTrackPos; break;
                default: break;
            }
            updateScrollBar();
            InvalidateRect(window_, nullptr, FALSE);
            return 0;
        }
        case WM_MOUSEWHEEL: {
            UINT lines = 3;
            SystemParametersInfoW(SPI_GETWHEELSCROLLLINES, 0, &lines, 0);
            scrollY_ -= GET_WHEEL_DELTA_WPARAM(w) * int(lines) * rowHeight() / WHEEL_DELTA;
            updateScrollBar();
            InvalidateRect(window_, nullptr, FALSE);
            return 0;
        }
        case WM_LBUTTONDOWN: {
            int y = GET_Y_LPARAM(l);
            if (y < modeHeight()) return 0;
            if (y >= rowsTop()) {
                const int index = (y - rowsTop() + scrollY_) / rowHeight();
                click(index < int(rows_.size()) ? index : -1, (w & MK_CONTROL) != 0,
                      (w & MK_SHIFT) != 0);
                return 0;
            }
            RECT client;
            GetClientRect(window_, &client);
            RECT colour, kind, size, files;
            columns(client.right, &colour, &kind, &size, &files);
            int x = GET_X_LPARAM(l);
            SortKey key = sortKey_;
            if (x >= kind.left && x < kind.right) key = SortKey::Kind;
            else if (x >= size.left && x < size.right) key = SortKey::Size;
            else if (x >= files.left && x < files.right) key = SortKey::Files;
            else return 0;
            // Clicking the column already sorted reverses it; a different column
            // starts at the order that column is usually wanted in.
            if (key == sortKey_) {
                ascending_ = !ascending_;
            } else {
                sortKey_ = key;
                ascending_ = key == SortKey::Kind;
            }
            applySort();
            InvalidateRect(window_, nullptr, FALSE);
            return 0;
        }
        default:
            break;
    }
    return DefWindowProcW(window_, message, w, l);
}

}  // namespace app
