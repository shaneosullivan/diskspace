import AppKit
import Darwin

/// Measures one run of the app as its user would experience it, and writes the
/// figures to a file. Only exists when the app is launched with
/// `--perf-report <path>`; otherwise `shared` is nil and every hook is a no-op.
///
///     DiskSpaceApp ~/some/folder --perf-report /tmp/run.json
///
/// The app scans the folder, waits until it has truly finished, performs a few
/// ordinary actions on the result, writes the JSON and exits. That exit is what
/// `scripts/perf-compare.sh` waits for, running this build and one from main
/// alternately and comparing the two.
///
/// Two kinds of evidence go into the report, on purpose:
///
///  * Milestones the app reports itself, at the moment they happen: the window
///    is up, the first results are on screen, the scan is complete, the final
///    map is drawn, the category totals are in. These are exact.
///  * What can be seen from outside the app's own logic: how late the main
///    thread answers a message sent to it every 10 ms, which is how long the
///    window froze, and when the process has gone idle — next to no CPU and a
///    prompt main thread for 400 ms. A change that adds work without telling
///    this class is still counted, because "finished" is judged by idleness and
///    not by the list of milestones.
final class PerfReport {
    private(set) static var shared: PerfReport?

    /// Takes `--perf-report <path>` out of the launch arguments, starting the
    /// report if it is there, and returns what is left.
    static func configure(arguments: [String]) -> [String] {
        var rest = arguments
        guard let i = rest.firstIndex(of: "--perf-report"), i + 1 < rest.count else {
            return rest
        }
        shared = PerfReport(path: (rest[i + 1] as NSString).expandingTildeInPath)
        rest.removeSubrange(i...(i + 1))
        return rest
    }

    /// The actions to time once the scan has settled, supplied by the window.
    /// Each is run on the main thread and timed until the app is idle again.
    ///
    /// The whole list is run `passes` times and the quickest time for each action
    /// is what is reported. A single timing is at the mercy of whatever else the
    /// process happened to do in that moment — unrelated work only ever adds to
    /// it — and one run in two came out a quarter of a second longer for no
    /// reason the action had anything to do with. The window is handed the pass
    /// number so it can undo the previous pass first; an entry with an empty key
    /// is that kind of setup, run and waited for but not reported.
    var interactions: ((_ pass: Int) -> [(key: String, action: () -> Void)])?
    private static let passes = 3

    private let path: String
    /// When the process began, on the monotonic clock, so launch is counted from
    /// the user's click and not from when this object was made.
    private let start: Double
    private var results: [String: Double] = [:]
    private let activity: NSObjectProtocol

    private enum Phase {
        case scanning, settling, interacting(pass: Int, index: Int), done
    }
    private var phase = Phase.scanning
    private var pending: [(key: String, action: () -> Void)] = []
    private var actionStart = 0.0
    private var actionSyncCost = 0.0
    private var interactionStallMax = Double.infinity
    private var passStallMax = 0.0

    // Shared with the sampler thread, under `lock`.
    private let lock = NSLock()
    private var lastActive = 0.0
    private var quietSamples = 0
    /// CPU used by the run of busy samples in progress.
    private var burstCPU = 0.0
    private var pingOutstanding = false
    private var pingSent = 0.0
    private var stallMax = 0.0
    private var frozen = 0.0
    private var stallsOver100 = 0

    /// 400 ms of nothing happening counts as idle.
    private static let quietNeeded = 40
    /// A run of busy samples counts as work once it has used this much CPU.
    private static let significantBurst = 0.005
    private static let timeout = 1800.0

    private static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// Peak of the figure Activity Monitor shows as Memory.
    private static func peakFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.ledger_phys_footprint_peak) / 1_048_576 : 0
    }

    private init(path: String) {
        self.path = path
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var sinceStart = 0.0
        if sysctl(&mib, 4, &info, &size, nil, 0) == 0 {
            var wall = timeval()
            gettimeofday(&wall, nil)
            let began = info.kp_proc.p_starttime
            sinceStart =
                Double(wall.tv_sec - began.tv_sec) + Double(wall.tv_usec - began.tv_usec) / 1e6
        }
        start = Self.now() - sinceStart
        // A window nobody is looking at has its timers throttled by App Nap,
        // which would be measuring macOS rather than the app.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated, reason: "performance measurement")
        let thread = Thread { [unowned self] in self.sample() }
        thread.name = "perf-report"
        thread.start()
    }

    // MARK: - Milestones, reported by the app on the main thread

    private func markOnce(_ key: String, scale: Double = 1) {
        guard results[key] == nil else { return }
        results[key] = (Self.now() - start) * scale
    }

    func windowShown() {
        guard results["window_shown_ms"] == nil else { return }
        markOnce("window_shown_ms", scale: 1000)
        resetStalls()  // the launch itself is not a freeze
    }

    func firstResults() { markOnce("first_results_s") }

    func scanCompleted(entries: Int) {
        guard results["scan_complete_s"] == nil else { return }
        firstResults()
        markOnce("scan_complete_s")
        results["entries"] = Double(entries)
        markActive()
        phase = .settling
    }

    /// Every finished render; the last one before the app settles is the map the
    /// user is left looking at.
    func treemapDrawn() {
        guard results["scan_complete_s"] != nil, case .settling = phase else { return }
        results["final_treemap_s"] = Self.now() - start
    }

    func categoryTotalsShown() {
        guard results["scan_complete_s"] != nil, case .settling = phase else { return }
        results["category_totals_s"] = Self.now() - start
    }

    // MARK: - Idleness and freezes, seen from outside

    private func resetStalls() {
        lock.lock()
        stallMax = 0
        frozen = 0
        stallsOver100 = 0
        lock.unlock()
    }

    private func markActive() {
        lock.lock()
        lastActive = Self.now()
        quietSamples = 0
        lock.unlock()
    }

    private func isQuiet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return quietSamples >= Self.quietNeeded
    }

    /// The sampler thread: every 10 ms, notes whether the process is busy and
    /// sends the main thread a message to see how long it takes to answer.
    private func sample() {
        var lastCPU = Self.cpuSeconds()
        let deadline = Self.now() + Self.timeout
        while true {
            usleep(10_000)
            let now = Self.now()
            let cpu = Self.cpuSeconds()
            lock.lock()
            // Busy: a fifth of a core or more in the last 10 ms, or a main
            // thread that has kept the last message waiting over 20 ms.
            let waiting = pingOutstanding && now - pingSent > 0.02
            if cpu - lastCPU >= 0.002 || waiting {
                // Only a burst that adds up to something moves the moment the
                // app was last doing real work. A quarter of a second after
                // almost any action AppKit spends 2-4 ms tidying up an animation,
                // alone in an otherwise idle stretch; counted, it made a 37 ms
                // action read as 265 ms whenever it happened to cross the line.
                burstCPU += cpu - lastCPU
                if burstCPU >= Self.significantBurst || waiting { lastActive = now }
                quietSamples = 0
            } else {
                burstCPU = 0
                quietSamples += 1
            }
            let send = !pingOutstanding
            if send {
                pingOutstanding = true
                pingSent = now
            }
            lock.unlock()
            lastCPU = cpu

            if send {
                // In the common modes, so it is answered during a window resize
                // or menu tracking exactly as the app's own timers are.
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    [unowned self] in
                    let answered = Self.now()
                    self.lock.lock()
                    let late = answered - self.pingSent
                    self.pingOutstanding = false
                    if late > self.stallMax { self.stallMax = late }
                    if late > 0.1 {
                        self.frozen += late
                        self.stallsOver100 += 1
                    }
                    self.lock.unlock()
                    self.step()
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            if now > deadline {
                DispatchQueue.main.async { [unowned self] in
                    self.results["timed_out"] = 1
                    self.finish()
                }
                sleep(5)
                exit(3)  // the main thread never came back to write the report
            }
        }
    }

    // MARK: - After the scan: settle, then the timed actions

    /// Runs on the main thread each time it answers the sampler.
    private func step() {
        switch phase {
        case .scanning, .done:
            return
        case .settling:
            guard isQuiet() else { return }
            lock.lock()
            let (active, stall, frozenFor, stalls) = (lastActive, stallMax, frozen, stallsOver100)
            lock.unlock()
            let complete = results["scan_complete_s"] ?? 0
            let ready = max(active - start, complete)
            results["results_ready_s"] = ready
            results["finish_after_complete_ms"] = (ready - complete) * 1000
            results["scan_stall_max_ms"] = stall * 1000
            results["scan_frozen_ms"] = frozenFor * 1000
            results["scan_stalls_over_100ms"] = Double(stalls)
            results["cpu_total_s"] = Self.cpuSeconds()
            results["peak_memory_mb"] = Self.peakFootprintMB()
            begin(pass: 0, index: 0)
        case .interacting(let pass, let index):
            guard isQuiet() else { return }
            lock.lock()
            let (active, stall) = (lastActive, stallMax)
            lock.unlock()
            // From the action to the last moment anything was still happening.
            let key = pending[index].key
            if !key.isEmpty {
                let took = max(active - actionStart, actionSyncCost) * 1000
                results[key] = min(results[key] ?? .infinity, took)
                passStallMax = max(passStallMax, stall, actionSyncCost)
            }
            begin(pass: pass, index: index + 1)
        }
    }

    private func begin(pass: Int, index: Int) {
        if index == 0 {
            pending = pass < Self.passes ? (interactions?(pass) ?? []) : []
            passStallMax = 0
        }
        guard index < pending.count else {
            if !pending.isEmpty {
                // The worst freeze of a pass, and the best pass of the three.
                interactionStallMax = min(interactionStallMax, passStallMax)
                begin(pass: pass + 1, index: 0)
                return
            }
            if interactionStallMax.isFinite {
                results["interaction_stall_max_ms"] = interactionStallMax * 1000
            }
            finish()
            return
        }
        phase = .interacting(pass: pass, index: index)
        resetStalls()
        actionStart = Self.now()
        pending[index].action()
        actionSyncCost = Self.now() - actionStart
        markActive()
    }

    private func finish() {
        phase = .done
        if let json = try? JSONSerialization.data(
            withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
        {
            // Atomically, so whoever is waiting never reads half a file.
            try? json.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        exit(0)
    }
}
