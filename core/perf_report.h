#pragma once

#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "name_string.h"

namespace diskscan {

/// Measures one run of the app as its user would experience it, and writes the
/// figures to a file. Only exists when the app is launched with
/// `--perf-report <path>`; otherwise `shared()` is null and every hook is a
/// null check.
///
///     DiskSpace.exe C:\some\folder --perf-report C:\temp\run.json
///     diskspace /some/folder --perf-report /tmp/run.json
///
/// The app scans the folder, waits until it has truly finished, performs a few
/// ordinary actions on the result, writes the JSON and exits. That exit is what
/// the perf-compare scripts wait for, running this build and a base build
/// alternately and comparing the two with scripts/perf/analyze.py.
///
/// This is the Windows and Linux twin of the Mac app's PerfReport.swift: the
/// same milestones, the same way of judging idleness, the same JSON keys, so
/// the one analysis script reads all three. Two kinds of evidence go into the
/// report, on purpose:
///
///  * Milestones the app reports itself, at the moment they happen: the window
///    is up, the first results are on screen, the scan is complete, the final
///    map is drawn, the category totals are in. These are exact.
///  * What can be seen from outside the app's own logic: how late the UI thread
///    answers a message sent to it every 10 ms, which is how long the window
///    froze, and when the process has gone idle - next to no CPU and a prompt
///    UI thread for 400 ms. A change that adds work without telling this class
///    is still counted, because "finished" is judged by idleness and not by the
///    list of milestones.
///
/// Platform-neutral but for four small questions asked of the system (CPU time,
/// peak memory, the process's age, a 10 ms sleep), which live in the .cpp.
class PerfReport {
public:
    /// Null unless `configure` was called.
    static PerfReport* shared();

    /// Takes the report's output path. Call as early in main as the arguments
    /// can be read; nothing is measured until `start`.
    static void configure(const NameString& path);

    /// Runs `work` on the UI thread, from any thread.
    using Post = std::function<void(std::function<void()>)>;
    /// Begins sampling. Call once the window exists and `post` can reach it.
    void start(Post post);

    /// One timed action: the JSON key to report it under, and what to do. An
    /// empty key is setup - run and waited for, but not reported.
    using Action = std::pair<std::string, std::function<void()>>;
    /// The actions to time once the scan has settled, supplied by the window.
    /// Each is run on the UI thread and timed until the app is idle again.
    ///
    /// The whole list is run three times and the quickest time for each action
    /// is what is reported: a single timing is at the mercy of whatever else the
    /// process happened to do in that moment, and unrelated work only ever adds
    /// to it. The window is handed the pass number so it can undo the previous
    /// pass first.
    ///
    /// A change that adds something a user can do to a scan should add it to
    /// the window's list, or it goes unmeasured.
    std::function<std::vector<Action>(int pass)> interactions;

    // Milestones, reported by the app on the UI thread.
    void windowShown();
    void firstResults();
    void scanCompleted(int64_t entries);
    /// Every finished render; the last one before the app settles is the map the
    /// user is left looking at.
    void treemapDrawn();
    void categoryTotalsShown();

private:
    explicit PerfReport(const NameString& path);

    enum class Phase { Scanning, Settling, Interacting, Done };

    double now() const;
    void markOnce(const char* key, double scale = 1);
    void resetStalls();
    void markActive();
    bool isQuiet();
    void sample();
    void answered();
    void step();
    void begin(int pass, size_t index);
    [[noreturn]] void finish();

    NameString path_;
    /// Seconds between the process starting and this object being made, so
    /// launch is counted from the user's click.
    double ageAtConstruction_ = 0;
    int64_t constructedTicks_ = 0;
    Post post_;
    std::map<std::string, double> results_;

    Phase phase_ = Phase::Scanning;
    int pass_ = 0;
    size_t index_ = 0;
    std::vector<Action> pending_;
    double actionStart_ = 0;
    double actionSyncCost_ = 0;
    double interactionStallMax_ = -1;
    double passStallMax_ = 0;

    // Shared with the sampler thread, under `lock_`.
    std::mutex lock_;
    double lastActive_ = 0;
    int quietSamples_ = 0;
    /// CPU used by the run of busy samples in progress.
    double burstCpu_ = 0;
    bool pingOutstanding_ = false;
    double pingSent_ = 0;
    double stallMax_ = 0;
    double frozen_ = 0;
    int stallsOver100_ = 0;
};

}  // namespace diskscan
