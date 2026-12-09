#pragma once

#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <thread>

#include "facets.h"
#include "tree_scanner.h"

namespace diskscan {

/// Runs the left pane's passes - category totals, filtered sizes - off the UI
/// thread. The Windows and Linux twin of the Mac app's FacetEngine.
///
/// Three rules, and they are the whole of it:
///
///  * One pass at a time, on one background thread.
///  * A new request replaces any still waiting, so work never piles up behind
///    itself: however often the window asks, at most one pass is running and at
///    most one is queued, and the queued one is always the newest.
///  * Each result comes back with the request that asked for it. The window
///    compares that with what it wants *now* - the scan, the measure, the
///    selection - and drops a result that has gone stale on the way.
///
/// The engine owns the CategoryIndex for the scan it is pointed at, which is
/// what makes a pass during a scan cost only the entries published since the
/// last one.
class FacetEngine {
public:
    struct Request {
        /// Which scan asked, as the window numbers them. Not used here; it comes
        /// back in the result so a pass that finished after the window moved on
        /// to another scan can be told apart.
        uint64_t scan = 0;
        bool wantTotals = false;
        FacetSelection selection;
        SizeMetric metric = SizeMetric::Total;
        bool useLogical = false;
    };

    struct Result {
        Request request;
        Facets::Pass pass;
        /// How long the pass took, for anyone measuring.
        double seconds = 0;
    };

    /// Called on the engine's thread with each finished pass. It has to hand the
    /// result to the UI thread itself - post a message, queue a callback - and
    /// return; nothing here touches a window.
    using Deliver = std::function<void(std::shared_ptr<Result>)>;

    explicit FacetEngine(Deliver deliver);
    ~FacetEngine();

    FacetEngine(const FacetEngine&) = delete;
    FacetEngine& operator=(const FacetEngine&) = delete;

    /// Points the engine at a scan, or at nothing. Any request still waiting is
    /// dropped, and this does not return until a pass in flight has finished -
    /// so once it returns, the previous scanner can be destroyed. Call it with
    /// null *before* throwing a scan away.
    void setScanner(const TreeScanner* scanner);

    /// Asks for a pass. Returns at once; replaces a request still waiting.
    void request(const Request& request);

private:
    void run();

    Deliver deliver_;
    std::mutex lock_;
    std::condition_variable wake_;
    std::condition_variable idle_;
    std::thread thread_;
    bool stopping_ = false;
    bool busy_ = false;
    bool hasPending_ = false;
    Request pending_;
    const TreeScanner* scanner_ = nullptr;
    std::unique_ptr<CategoryIndex> index_;
};

}  // namespace diskscan
