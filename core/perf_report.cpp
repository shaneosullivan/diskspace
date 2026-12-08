#include "perf_report.h"

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <thread>

#ifdef _WIN32
#include <windows.h>

#include <psapi.h>
#if defined(_M_X64) || defined(_M_IX86)
#include <intrin.h>
#endif
#else
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#include <fstream>
#include <sstream>
#endif

namespace diskscan {
namespace {

PerfReport* gShared = nullptr;

/// 400 ms of nothing happening counts as idle.
constexpr int kQuietNeeded = 40;
/// A run of busy samples counts as work once it has used this much CPU. Almost
/// any action is followed, a little later, by a millisecond or two of tidying
/// up somewhere - a timer, a cursor blink, the desktop asking a question. Alone
/// in an otherwise idle stretch, that is not the action still running.
constexpr double kSignificantBurst = 0.005;
/// A sample is busy at a fifth of a core or more.
constexpr double kBusyPerSample = 0.002;
constexpr double kTimeout = 1800.0;
constexpr int kPasses = 3;

int64_t steadyNanos() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

// ---- What is asked of the system ---------------------------------------------

#ifdef _WIN32

double fileTimeSeconds(const FILETIME& t) {
    ULARGE_INTEGER v;
    v.LowPart = t.dwLowDateTime;
    v.HighPart = t.dwHighDateTime;
    return double(v.QuadPart) / 1e7;
}

/// User plus kernel time, as Task Manager adds it up. Coarse - it moves in
/// scheduler ticks - which is fine for a total and useless for a 10 ms sample.
double cpuSeconds() {
    FILETIME created, exited, kernel, user;
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user)) return 0;
    return fileTimeSeconds(kernel) + fileTimeSeconds(user);
}

/// Cycles per second of the counter QueryProcessCycleTime reports in, measured
/// once against the wall clock. Zero where there is no such counter to read.
double gCyclesPerSecond = 0;

void calibrateCycles() {
#if defined(_M_X64) || defined(_M_IX86)
    const int64_t t0 = steadyNanos();
    const unsigned __int64 c0 = __rdtsc();
    Sleep(50);
    const int64_t t1 = steadyNanos();
    const unsigned __int64 c1 = __rdtsc();
    if (t1 > t0 && c1 > c0) gCyclesPerSecond = double(c1 - c0) / (double(t1 - t0) / 1e9);
#endif
}

/// CPU time fine enough to tell 2 ms of work from none inside one sample.
double cpuSecondsFine() {
    ULONG64 cycles = 0;
    if (gCyclesPerSecond > 0 && QueryProcessCycleTime(GetCurrentProcess(), &cycles)) {
        return double(cycles) / gCyclesPerSecond;
    }
    return cpuSeconds();
}

/// Peak of what Task Manager calls the commit size: memory this process alone
/// is charged for. The working set would do too, but it rises and falls with
/// what else the machine is doing, and this does not.
double peakMemoryMB() {
    PROCESS_MEMORY_COUNTERS counters{};
    counters.cb = sizeof(counters);
    if (!K32GetProcessMemoryInfo(GetCurrentProcess(), &counters, sizeof(counters))) return 0;
    return double(counters.PeakPagefileUsage) / 1048576.0;
}

double processAgeSeconds() {
    FILETIME created, exited, kernel, user, nowTime;
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user)) return 0;
    GetSystemTimeAsFileTime(&nowTime);
    return (std::max)(0.0, fileTimeSeconds(nowTime) - fileTimeSeconds(created));
}

/// Sleep's own granularity is the scheduler tick, 15.6 ms unless something has
/// asked for better. A high-resolution timer gives the 10 ms without changing
/// the tick for the rest of the system.
void sleepTenMilliseconds() {
    static HANDLE timer = CreateWaitableTimerExW(nullptr, nullptr, 0x00000002 /* HIGH_RESOLUTION */,
                                                 TIMER_ALL_ACCESS);
    if (timer) {
        LARGE_INTEGER due;
        due.QuadPart = -100000;  // 10 ms, in 100 ns units, relative
        if (SetWaitableTimer(timer, &due, 0, nullptr, nullptr, FALSE)) {
            WaitForSingleObject(timer, 100);
            return;
        }
    }
    Sleep(10);
}

bool writeFile(const NameString& path, const std::string& body) {
    const NameString temporary = path + L".tmp";
    FILE* file = nullptr;
    if (_wfopen_s(&file, temporary.c_str(), L"wb") != 0 || !file) return false;
    const bool wrote = fwrite(body.data(), 1, body.size(), file) == body.size();
    fclose(file);
    // Renamed into place, so whoever is waiting never reads half a file.
    return wrote && MoveFileExW(temporary.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING) != 0;
}

[[noreturn]] void exitNow(int code) { ExitProcess(UINT(code)); }

#else  // Linux

double cpuSeconds() {
    timespec t{};
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &t);
    return double(t.tv_sec) + double(t.tv_nsec) / 1e9;
}

void calibrateCycles() {}
double cpuSecondsFine() { return cpuSeconds(); }

/// Peak resident memory, which is the figure a system monitor shows.
double peakMemoryMB() {
    std::ifstream status("/proc/self/status");
    std::string line;
    while (std::getline(status, line)) {
        if (line.rfind("VmHWM:", 0) == 0) return std::atof(line.c_str() + 6) / 1024.0;
    }
    rusage usage{};
    getrusage(RUSAGE_SELF, &usage);
    return double(usage.ru_maxrss) / 1024.0;
}

double processAgeSeconds() {
    // Field 22 of /proc/self/stat is when the process started, in clock ticks
    // since boot. The command name before it may contain spaces and brackets,
    // so the fields are counted from the last closing one.
    std::ifstream stat("/proc/self/stat");
    std::string text((std::istreambuf_iterator<char>(stat)), std::istreambuf_iterator<char>());
    const size_t close = text.rfind(')');
    if (close == std::string::npos) return 0;
    std::istringstream rest(text.substr(close + 1));
    std::string field;
    double startTicks = 0;
    for (int i = 3; i <= 22 && (rest >> field); ++i) {
        if (i == 22) startTicks = std::atof(field.c_str());
    }
    timespec boot{};
    clock_gettime(CLOCK_BOOTTIME, &boot);
    const double uptime = double(boot.tv_sec) + double(boot.tv_nsec) / 1e9;
    const double ticksPerSecond = double(sysconf(_SC_CLK_TCK));
    if (startTicks <= 0 || ticksPerSecond <= 0) return 0;
    return std::max(0.0, uptime - startTicks / ticksPerSecond);
}

void sleepTenMilliseconds() { usleep(10000); }

bool writeFile(const NameString& path, const std::string& body) {
    const NameString temporary = path + ".tmp";
    FILE* file = fopen(temporary.c_str(), "wb");
    if (!file) return false;
    const bool wrote = fwrite(body.data(), 1, body.size(), file) == body.size();
    fclose(file);
    return wrote && rename(temporary.c_str(), path.c_str()) == 0;
}

[[noreturn]] void exitNow(int code) { _exit(code); }

#endif

}  // namespace

PerfReport* PerfReport::shared() { return gShared; }

void PerfReport::configure(const NameString& path) {
    if (!gShared && !path.empty()) gShared = new PerfReport(path);
}

PerfReport::PerfReport(const NameString& path)
    : path_(path), ageAtConstruction_(processAgeSeconds()), constructedTicks_(steadyNanos()) {}

/// Seconds since the process began.
double PerfReport::now() const {
    return ageAtConstruction_ + double(steadyNanos() - constructedTicks_) / 1e9;
}

void PerfReport::start(Post post) {
    if (post_) return;
    post_ = std::move(post);
    std::thread([this] { sample(); }).detach();
}

// ---- Milestones ---------------------------------------------------------------

void PerfReport::markOnce(const char* key, double scale) {
    if (results_.count(key)) return;
    results_[key] = now() * scale;
}

void PerfReport::windowShown() {
    if (results_.count("window_shown_ms")) return;
    markOnce("window_shown_ms", 1000);
    resetStalls();  // the launch itself is not a freeze
}

void PerfReport::firstResults() { markOnce("first_results_s"); }

void PerfReport::scanCompleted(int64_t entries) {
    if (results_.count("scan_complete_s")) return;
    firstResults();
    markOnce("scan_complete_s");
    results_["entries"] = double(entries);
    markActive();
    phase_ = Phase::Settling;
}

void PerfReport::treemapDrawn() {
    if (!results_.count("scan_complete_s") || phase_ != Phase::Settling) return;
    results_["final_treemap_s"] = now();
}

void PerfReport::categoryTotalsShown() {
    if (!results_.count("scan_complete_s") || phase_ != Phase::Settling) return;
    results_["category_totals_s"] = now();
}

// ---- Idleness and freezes, seen from outside ----------------------------------

void PerfReport::resetStalls() {
    std::lock_guard<std::mutex> guard(lock_);
    stallMax_ = 0;
    frozen_ = 0;
    stallsOver100_ = 0;
}

void PerfReport::markActive() {
    std::lock_guard<std::mutex> guard(lock_);
    lastActive_ = now();
    quietSamples_ = 0;
}

bool PerfReport::isQuiet() {
    std::lock_guard<std::mutex> guard(lock_);
    return quietSamples_ >= kQuietNeeded;
}

/// The sampler thread: every 10 ms, notes whether the process is busy and sends
/// the UI thread a message to see how long it takes to answer.
void PerfReport::sample() {
    calibrateCycles();
    double lastCpu = cpuSecondsFine();
    const double deadline = now() + kTimeout;
    for (;;) {
        sleepTenMilliseconds();
        const double t = now();
        const double cpu = cpuSecondsFine();
        bool send = false;
        {
            std::lock_guard<std::mutex> guard(lock_);
            // Busy: a fifth of a core or more in the last 10 ms, or a UI thread
            // that has kept the last message waiting over 20 ms.
            const bool waiting = pingOutstanding_ && t - pingSent_ > 0.02;
            if (cpu - lastCpu >= kBusyPerSample || waiting) {
                // Only a burst that adds up to something moves the moment the
                // app was last doing real work.
                burstCpu_ += cpu - lastCpu;
                if (burstCpu_ >= kSignificantBurst || waiting) lastActive_ = t;
                quietSamples_ = 0;
            } else {
                burstCpu_ = 0;
                ++quietSamples_;
            }
            send = !pingOutstanding_;
            if (send) {
                pingOutstanding_ = true;
                pingSent_ = t;
            }
        }
        lastCpu = cpu;

        if (send) post_([this] { answered(); });

        if (t > deadline) {
            post_([this] {
                results_["timed_out"] = 1;
                finish();
            });
            std::this_thread::sleep_for(std::chrono::seconds(5));
            exitNow(3);  // the UI thread never came back to write the report
        }
    }
}

/// On the UI thread, each time it gets round to the sampler's message.
void PerfReport::answered() {
    const double t = now();
    {
        std::lock_guard<std::mutex> guard(lock_);
        const double late = t - pingSent_;
        pingOutstanding_ = false;
        if (late > stallMax_) stallMax_ = late;
        if (late > 0.1) {
            frozen_ += late;
            ++stallsOver100_;
        }
    }
    step();
}

// ---- After the scan: settle, then the timed actions ---------------------------

void PerfReport::step() {
    if (phase_ == Phase::Scanning || phase_ == Phase::Done) return;
    if (!isQuiet()) return;

    double active, stall, frozenFor;
    int stalls;
    {
        std::lock_guard<std::mutex> guard(lock_);
        active = lastActive_;
        stall = stallMax_;
        frozenFor = frozen_;
        stalls = stallsOver100_;
    }

    if (phase_ == Phase::Settling) {
        const double complete = results_["scan_complete_s"];
        const double ready = (std::max)(active, complete);
        results_["results_ready_s"] = ready;
        results_["finish_after_complete_ms"] = (ready - complete) * 1000;
        results_["scan_stall_max_ms"] = stall * 1000;
        results_["scan_frozen_ms"] = frozenFor * 1000;
        results_["scan_stalls_over_100ms"] = double(stalls);
        results_["cpu_total_s"] = cpuSeconds();
        results_["peak_memory_mb"] = peakMemoryMB();
        begin(0, 0);
        return;
    }

    // Interacting: from the action to the last moment anything was still
    // happening.
    const std::string& key = pending_[index_].first;
    if (!key.empty()) {
        const double took = (std::max)(active - actionStart_, actionSyncCost_) * 1000;
        const auto found = results_.find(key);
        if (found == results_.end() || took < found->second) results_[key] = took;
        passStallMax_ = (std::max)({passStallMax_, stall, actionSyncCost_});
    }
    begin(pass_, index_ + 1);
}

void PerfReport::begin(int pass, size_t index) {
    for (;;) {
        if (index == 0) {
            pending_.clear();
            if (pass < kPasses && interactions) pending_ = interactions(pass);
            passStallMax_ = 0;
        }
        if (index < pending_.size()) break;
        if (pending_.empty()) {
            if (interactionStallMax_ >= 0) {
                results_["interaction_stall_max_ms"] = interactionStallMax_ * 1000;
            }
            finish();
        }
        // The worst freeze of a pass, and the best pass of the three.
        if (interactionStallMax_ < 0 || passStallMax_ < interactionStallMax_) {
            interactionStallMax_ = passStallMax_;
        }
        ++pass;
        index = 0;
    }
    phase_ = Phase::Interacting;
    pass_ = pass;
    index_ = index;
    resetStalls();
    actionStart_ = now();
    pending_[index].second();
    actionSyncCost_ = now() - actionStart_;
    markActive();
}

void PerfReport::finish() {
    phase_ = Phase::Done;
    // std::map keeps the keys sorted, which is what the Mac report does too.
    std::string json = "{\n";
    bool first = true;
    for (const auto& entry : results_) {
        char number[64];
        snprintf(number, sizeof(number), "%.6f", entry.second);
        if (!first) json += ",\n";
        first = false;
        json += "  \"" + entry.first + "\" : " + number;
    }
    json += "\n}\n";
    writeFile(path_, json);
    exitNow(0);
}

}  // namespace diskscan
