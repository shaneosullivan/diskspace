#pragma once

#include <chrono>
#include <memory>
#include <string>
#include <vector>

#include "folder_chooser.h"
#include "facet_engine.h"
#include "icon.h"
#include "pending_deletes.h"
#include "pending_pane.h"
#include "perf_report.h"
#include "kind_pane.h"
#include "platform.h"
#include "preferences_window.h"
#include "scan_controller.h"
#include "tree_pane.h"
#include "treemap.h"
#include "treemap_area.h"
#include "widgets.h"
#include "x11.h"

namespace app {

/// The window: a chooser until something is scanned, then the results.
///
/// One X window, and everything in it drawn. Menus, dialogs and the settings are
/// overlays rather than top-levels, which is what makes that practical: there is
/// one place that lays out, one place that paints and one place that decides who
/// gets a click.
class MainWindow {
public:
    explicit MainWindow(ui::Display* display);
    ~MainWindow();

    bool create();
    void run();

    /// Begin scanning `path` immediately, as a command line argument asks.
    void scanPath(const diskscan::NameString& path);

    /// Draw one frame to a PPM file and exit, once the scan has settled.
    ///
    /// How this build gets looked at without a person at a screen, and the only
    /// way that works under a compositor that will not hand over a window's
    /// pixels. Used by the screenshot script and worth keeping for a UI change
    /// that needs checking against the last one.
    void captureAndExit(const std::string& path, double afterSeconds);

    ui::Window& window() { return window_; }

private:
    /// A piece of text that opens a URL when clicked.
    ///
    /// Not a widget: just a rectangle remembered at draw time and matched against
    /// the pointer afterwards, which is how everything else here works too.
    struct Link {
        ui::Rect bounds;
        std::string url;
    };

    /// A question with two or three answers, drawn over everything else.
    ///
    /// Two covers "could not delete it, here is why". Three covers the one that
    /// has to be asked before a scan is thrown away: delete them all now, put
    /// them all back, or stay here. There is no fourth shape, and one struct
    /// that does both beats two that nearly do.
    struct Question {
        struct Option {
            std::string label;
            /// Colours the button, for something that cannot be undone.
            bool destructive = false;
            std::function<void()> action;
        };

        bool open = false;
        std::string title;
        std::string detail;
        /// Laid out right to left, so the first is the rightmost and the one
        /// Return chooses.
        std::vector<Option> options;
        ui::Rect panel;
        std::vector<ui::Rect> buttons;
    };

    // Painting.
    void draw(ui::Canvas& canvas);
    void drawHeader(ui::Canvas& canvas, const ui::Rect& bounds);
    void drawWelcome(ui::Canvas& canvas, const ui::Rect& bounds);
    void drawStatus(ui::Canvas& canvas, const ui::Rect& bounds);
    void drawBanner(ui::Canvas& canvas, const ui::Rect& bounds);
    void drawQuestion(ui::Canvas& canvas);
    void drawAbout(ui::Canvas& canvas);
    void drawFooter(ui::Canvas& canvas, const ui::Rect& bounds);
    void layoutResults(const ui::Rect& bounds);
    /// Draw one link and remember where it landed. Returns its width.
    int drawLink(ui::Canvas& canvas, int x, int y, int height, const std::string& text,
                 const std::string& url, const ui::Font& font);
    /// The window title: the path when there is one, then the name and version.
    void applyTitle();

    // Events.
    void onMousePress(const ui::MouseEvent& event);
    void onMouseRelease(const ui::MouseEvent& event);
    void onMouseMove(const ui::MouseEvent& event);
    void onScroll(const ui::MouseEvent& event, int dx, int dy);
    void onKey(const ui::KeyEvent& event);
    void tick();

    // Scanning.
    void showWelcome();
    void onScanProgress();
    void onScanFinished();
    void onPreferencesChanged();
    /// `live` is the scan's own tick, which paces what it asks of the engine.
    void refreshViews(bool live = false);
    /// Asks the engine for whatever the left pane needs now - category totals,
    /// filtered sizes - unless exactly that has been asked for already.
    void requestFacets(bool live);
    void applyFacets(diskscan::FacetEngine::Result& result);
    /// Puts a filter on the list and the map, or takes it off for null.
    void applyFilter(std::shared_ptr<const std::vector<int64_t>> sizes);
    /// The figure on show for a node: of the matching files alone under a filter.
    int64_t displaySize(size_t node) const;
    void applyOptions();
    void setMetric(diskscan::SizeMetric metric);

    void zoomTo(int32_t node);
    void zoomOut();
    void chooseFolder();
    void rescan();
    void rescanFolder();
    void checkForUpdates();

    /// The node every action applies to: whatever is selected, or the root.
    int32_t actionTarget() const;
    diskscan::NameString pathOf(int32_t node) const;
    void copyPath();
    void openSelected();
    void revealSelected();
    void moveToTrash();
    void showContextMenu(int32_t node, int x, int y);
    void showApplicationMenu(int x, int y);
    void showMetricMenu(int x, int y);
    void ask(const std::string& title, const std::string& detail,
             std::vector<Question::Option> options);
    /// Ask what to do about the pending deletes before `proceed` throws the scan
    /// away. Returns false when the question was asked and the caller should
    /// stop; true when there was nothing to ask and it may carry on.
    bool settlePendingBefore(std::function<void()> proceed);

    /// Free space, and everything else in use on the volume, as blocks alongside
    /// what was scanned.
    std::vector<ExtraBlock> extraBlocks() const;
    std::string statusText() const;
    void redraw() { window_.invalidate(); }
    /// The actions the performance report times on a finished scan.
    std::vector<diskscan::PerfReport::Action> perfInteractions(int pass);

    ui::Display* display_ = nullptr;
    ui::Window window_;
    Context context_;

    TreePane tree_;
    TreemapArea map_;
    KindPane kinds_;
    FolderChooser chooser_;
    PreferencesPanel settings_;
    Icon icon_;
    Menu menu_;
    Question question_;
    PendingPane pending_;
    diskscan::PendingDeletes pendingDeletes_;

    ScanController scan_;
    KindPalette palette_;
    TreemapOptions options_;

    // The header's controls, laid out on every paint and hit-tested in place.
    Button openButton_;
    Button rescanButton_;
    Button stopButton_;
    Button zoomOutButton_;
    Button metricButton_;
    Button menuButton_;
    std::vector<std::pair<ui::Rect, int32_t>> crumbs_;

    Button chooseFolderButton_;
    /// Every link drawn this frame, in whichever screen or panel drew it.
    std::vector<Link> links_;
    bool aboutOpen_ = false;
    Button aboutCloseButton_;
    ui::Rect aboutPanel_;
    std::vector<std::pair<ui::Rect, diskscan::NameString>> volumeCards_;
    std::vector<diskscan::VolumeInfo> volumes_;

    diskscan::VolumeInfo volume_;
    bool haveVolume_ = false;
    bool showingResults_ = false;

    /// The scan that is showing, which is not always the one that is running.
    diskscan::NameString shownRoot_;
    /// Where the map is zoomed to, which is the root until something is opened.
    int32_t mapRoot_ = 0;
    /// Where the last context menu was opened, for the actions it offers.
    int32_t menuTarget_ = -1;
    /// What the pointer is over on the map, shown beside the status.
    std::string hoverText_;

    std::string capturePath_;
    double captureAfter_ = 0;
    int captureTicks_ = 0;

    // The update banner.
    bool bannerVisible_ = false;
    std::string bannerText_;
    std::string bannerUrl_;
    Button bannerButton_;
    Button bannerDismiss_;

    /// Splitter positions, in pixels from the top or left of the content area.
    int outerSplit_ = 0;
    int innerSplit_ = 0;
    /// Which splitter is being dragged: 0 none, 1 outer, 2 inner.
    int draggingSplit_ = 0;
    ui::Rect outerSplitBounds_;
    ui::Rect innerSplitBounds_;

    /// Everything a pass depends on. A request is only sent when this differs
    /// from the last one sent, so a refresh that changes nothing costs nothing.
    struct FacetStamp {
        uint64_t scan = 0;
        size_t nodes = 0;
        int64_t liveNodes = 0;
        bool appendOnly = true;
        bool wantTotals = false;
        diskscan::SizeMetric metric = diskscan::SizeMetric::Total;
        bool useLogical = false;
        diskscan::FacetSelection selection;
        bool operator==(const FacetStamp& o) const {
            return scan == o.scan && nodes == o.nodes && liveNodes == o.liveNodes &&
                   appendOnly == o.appendOnly && wantTotals == o.wantTotals &&
                   metric == o.metric && useLogical == o.useLogical && selection == o.selection;
        }
    };
    /// Which scan this is, so a pass that outlives its scan can be told apart.
    uint64_t scanSerial_ = 0;
    FacetStamp facetStamp_;
    bool facetStampValid_ = false;
    std::chrono::steady_clock::time_point lastFacetRequest_{};
    /// The filtered sizes on show, or null. Shared with the list and the map.
    std::shared_ptr<const std::vector<int64_t>> filter_;
    /// Last, so it is destroyed first: its thread reads the scan's arena.
    std::unique_ptr<diskscan::FacetEngine> facets_;
};

}  // namespace app
