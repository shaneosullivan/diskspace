// A probe loaded into the real Disk Space app while the perf harness runs it.
//
// scripts/perf-compare.sh builds the app itself from main and from the working
// tree, and launches each with this library inserted (DYLD_INSERT_LIBRARIES), so
// neither side's code is changed to be measured. What it records is what
// someone sitting at the app would see and feel:
//
//   - how long until the window is up, until the first results are on screen,
//     until the status line says "Scan complete", and until the app has
//     actually finished — nothing still drawing or computing behind that line;
//   - how long the window stopped responding, by timing how late the main
//     thread gets to a message sent to it every 10 ms;
//   - memory and CPU for the whole job;
//   - then a few things a user does to a finished scan — resize the window,
//     open the biggest folder, select a row, pick a row in the left pane — each
//     timed from the action until the app is idle again.
//
// "Finished" and "idle" are judged from outside the app's own logic: the
// process has used next to no CPU, and the main thread has answered promptly,
// for 400 ms. So work a change adds is counted without the probe having to know
// it exists.
//
// It finds the views by what they are (the outline view, the table with a
// "kind" column, the label whose text starts "Scan complete"), which is the
// same on both sides. Results are written as JSON to $PERFPROBE_OUT and the app
// exits.
#import <AppKit/AppKit.h>
#import <mach/mach.h>
#import <os/lock.h>
#import <sys/resource.h>
#import <sys/sysctl.h>

static double monoNow(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static double cpuSeconds(void) {
    struct rusage u;
    getrusage(RUSAGE_SELF, &u);
    return u.ru_utime.tv_sec + u.ru_utime.tv_usec / 1e6 + u.ru_stime.tv_sec + u.ru_stime.tv_usec / 1e6;
}

/// Peak of the figure Activity Monitor shows as Memory.
static double peakFootprintMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return (double)info.ledger_phys_footprint_peak / 1048576.0;
}

// Shared between the sampler thread and the main thread.
static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static double gLastActive = 0;   // last moment the app was doing something
static int gQuietSamples = 0;    // consecutive 10 ms samples with nothing going on
static BOOL gPingOutstanding = NO;
static double gPingSent = 0;
static double gStallMax = 0;     // longest the main thread kept a message waiting
static double gFrozen = 0;       // total of the waits longer than 100 ms
static int gStallsOver100 = 0;

static const int kQuietNeeded = 40;  // 400 ms

static double gStart = 0;  // process start, on the monotonic clock
static NSMutableDictionary<NSString *, NSNumber *> *gResults;
static id gActivity;

typedef NS_ENUM(int, Phase) {
    PhaseWindow, PhaseFirstResults, PhaseComplete, PhaseSettle,
    PhaseResize, PhaseExpand, PhaseSelectRow, PhaseSelectLeft, PhaseDone,
};
static Phase gPhase = PhaseWindow;
static double gPhaseStart = 0;   // when the current interaction began
static double gSyncCost = 0;     // how long the action itself held the main thread
static NSTextField *gStatus;
static NSOutlineView *gOutline;
static NSTableView *gLeftTable;
static int gTick = 0;
static double gInteractionStallMax = 0;

static void resetStalls(void) {
    os_unfair_lock_lock(&gLock);
    gStallMax = 0; gFrozen = 0; gStallsOver100 = 0;
    os_unfair_lock_unlock(&gLock);
}

static void markActive(void) {
    os_unfair_lock_lock(&gLock);
    gLastActive = monoNow();
    gQuietSamples = 0;
    os_unfair_lock_unlock(&gLock);
}

static void findViews(NSView *view) {
    // The chooser stays in the window, hidden, once a scan starts, and one of its
    // labels begins "Scanning is incremental".
    if (view.isHidden) return;
    if ([view isKindOfClass:[NSOutlineView class]]) {
        gOutline = (NSOutlineView *)view;
    } else if ([view isKindOfClass:[NSTableView class]]) {
        NSTableView *table = (NSTableView *)view;
        if ([table tableColumnWithIdentifier:@"kind"]) gLeftTable = table;
    } else if ([view isKindOfClass:[NSTextField class]]) {
        NSString *text = [(NSTextField *)view stringValue];
        // Only the finished states: the label is looked for until it says one
        // of these, so nothing else that merely starts "Scan" can be mistaken
        // for it.
        if ([text hasPrefix:@"Scan complete \u00b7"] || [text hasPrefix:@"Scan stopped \u00b7"]) {
            gStatus = (NSTextField *)view;
        }
    }
    for (NSView *sub in view.subviews) findViews(sub);
}

static NSWindow *mainWindow(void) {
    for (NSWindow *w in NSApp.windows) {
        if (w.isVisible && [w.title hasPrefix:@"Disk Space"]) return w;
    }
    return nil;
}

static void finish(void) {
    gResults[@"interaction_stall_max_ms"] = @(gInteractionStallMax * 1000);
    NSString *out = NSProcessInfo.processInfo.environment[@"PERFPROBE_OUT"];
    NSData *json = [NSJSONSerialization dataWithJSONObject:gResults
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:nil];
    if (out) [json writeToFile:out atomically:YES];
    exit(0);
}

/// Starts one timed interaction: runs it on the main thread, and leaves the
/// state machine waiting for the app to go idle again.
static void begin(Phase phase, void (^action)(void)) {
    gPhase = phase;
    resetStalls();
    gPhaseStart = monoNow();
    action();
    gSyncCost = monoNow() - gPhaseStart;
    markActive();
}

/// Called when the app has gone idle after an interaction. The time it took is
/// from the action to the last moment anything was happening.
static void record(NSString *key) {
    os_unfair_lock_lock(&gLock);
    double lastActive = gLastActive, stall = gStallMax;
    os_unfair_lock_unlock(&gLock);
    double took = MAX(lastActive - gPhaseStart, gSyncCost);
    gResults[key] = @(took * 1000);
    gInteractionStallMax = MAX(gInteractionStallMax, MAX(stall, gSyncCost));
}

static BOOL isQuiet(void) {
    os_unfair_lock_lock(&gLock);
    BOOL quiet = gQuietSamples >= kQuietNeeded;
    os_unfair_lock_unlock(&gLock);
    return quiet;
}

/// Runs on the main thread each time it answers the sampler's message.
static void step(void) {
    double now = monoNow();
    gTick++;
    NSWindow *window = mainWindow();
    switch (gPhase) {
    case PhaseWindow:
        if (!window) return;
        gResults[@"window_shown_ms"] = @((now - gStart) * 1000);
        resetStalls();  // the launch itself is not a stall
        gPhase = PhaseFirstResults;
        return;

    case PhaseFirstResults:
    case PhaseComplete: {
        if (!window) return;
        if ((!gStatus || !gOutline || !gLeftTable) && gTick % 3 == 0) findViews(window.contentView);
        if (gPhase == PhaseFirstResults && gOutline && gOutline.numberOfRows > 1) {
            gResults[@"first_results_s"] = @(now - gStart);
            gPhase = PhaseComplete;
        }
        NSString *text = gStatus.stringValue ?: @"";
        if ([text hasPrefix:@"Scan complete"] || [text hasPrefix:@"Scan stopped"]) {
            if (!gResults[@"first_results_s"]) gResults[@"first_results_s"] = @(now - gStart);
            gResults[@"scan_complete_s"] = @(now - gStart);
            // "655,573 files · 80,719 folders · …": how much was scanned, so the
            // two sides can be checked to have scanned the same tree.
            NSScanner *scanner = [NSScanner scannerWithString:[text stringByReplacingOccurrencesOfString:@"," withString:@""]];
            NSCharacterSet *digits = NSCharacterSet.decimalDigitCharacterSet;
            long long files = 0, folders = 0;
            [scanner scanUpToCharactersFromSet:digits intoString:nil];
            [scanner scanLongLong:&files];
            [scanner scanUpToCharactersFromSet:digits intoString:nil];
            [scanner scanLongLong:&folders];
            gResults[@"entries"] = @(files + folders);
            markActive();
            gPhase = PhaseSettle;
        }
        return;
    }

    case PhaseSettle: {
        if (!isQuiet()) return;
        os_unfair_lock_lock(&gLock);
        double lastActive = gLastActive, stallMax = gStallMax, frozen = gFrozen;
        int stalls = gStallsOver100;
        os_unfair_lock_unlock(&gLock);
        gResults[@"results_ready_s"] = @(MAX(lastActive, gStart + gResults[@"scan_complete_s"].doubleValue) - gStart);
        gResults[@"finish_after_complete_ms"] =
            @((gResults[@"results_ready_s"].doubleValue - gResults[@"scan_complete_s"].doubleValue) * 1000);
        gResults[@"scan_stall_max_ms"] = @(stallMax * 1000);
        gResults[@"scan_frozen_ms"] = @(frozen * 1000);
        gResults[@"scan_stalls_over_100ms"] = @(stalls);
        gResults[@"cpu_total_s"] = @(cpuSeconds());
        gResults[@"peak_memory_mb"] = @(peakFootprintMB());
        if (!window) { finish(); return; }
        begin(PhaseResize, ^{
            NSRect frame = window.frame;
            frame.size.width -= 160;
            frame.size.height -= 100;
            [window setFrame:frame display:YES];
        });
        return;
    }

    case PhaseResize:
        if (!isQuiet()) return;
        record(@"resize_redraw_ms");
        if (!gOutline || gOutline.numberOfRows < 2) { finish(); return; }
        begin(PhaseExpand, ^{
            // Row 0 is the scanned folder; row 1 is the biggest thing in it.
            [gOutline expandItem:[gOutline itemAtRow:1]];
        });
        return;

    case PhaseExpand:
        if (!isQuiet()) return;
        record(@"expand_folder_ms");
        begin(PhaseSelectRow, ^{
            NSInteger row = MIN(2, gOutline.numberOfRows - 1);
            [gOutline selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
        });
        return;

    case PhaseSelectRow:
        if (!isQuiet()) return;
        record(@"select_row_ms");
        if (!gLeftTable || gLeftTable.numberOfRows < 1) { finish(); return; }
        begin(PhaseSelectLeft, ^{
            [gLeftTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        });
        return;

    case PhaseSelectLeft:
        if (!isQuiet()) return;
        record(@"select_left_row_ms");
        gPhase = PhaseDone;
        finish();
        return;

    case PhaseDone:
        return;
    }
}

static void sampler(void) {
    double lastCPU = cpuSeconds();
    double burstCPU = 0;
    double deadline = monoNow() + [NSProcessInfo.processInfo.environment[@"PERFPROBE_TIMEOUT"] doubleValue];
    for (;;) {
        usleep(10000);
        double now = monoNow();
        double cpu = cpuSeconds();
        // Busy: a fifth of a core or more in the last 10 ms, or a main thread
        // that has kept the last message waiting more than 20 ms.
        os_unfair_lock_lock(&gLock);
        BOOL waiting = gPingOutstanding && now - gPingSent > 0.02;
        if (cpu - lastCPU >= 0.002 || waiting) {
            // As PerfReport.swift: a lone few-millisecond blip is AppKit tidying
            // up an animation, not the app working.
            burstCPU += cpu - lastCPU;
            if (burstCPU >= 0.005 || waiting) gLastActive = now;
            gQuietSamples = 0;
        } else {
            burstCPU = 0;
            gQuietSamples++;
        }
        BOOL send = !gPingOutstanding;
        if (send) { gPingOutstanding = YES; gPingSent = now; }
        os_unfair_lock_unlock(&gLock);
        lastCPU = cpu;

        if (send) {
            // In the common modes, so it is answered while a window is being
            // resized or a menu tracked, just as the app's own timers are.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                double answered = monoNow();
                os_unfair_lock_lock(&gLock);
                double late = answered - gPingSent;
                gPingOutstanding = NO;
                if (late > gStallMax) gStallMax = late;
                if (late > 0.1) { gFrozen += late; gStallsOver100++; }
                os_unfair_lock_unlock(&gLock);
                step();
            });
            CFRunLoopWakeUp(CFRunLoopGetMain());
        }
        if (now > deadline) {
            dispatch_async(dispatch_get_main_queue(), ^{
                gResults[@"timed_out"] = @1;
                finish();
            });
            sleep(5);
            exit(3);
        }
    }
}

__attribute__((constructor)) static void perfProbeStart(void) {
    if (!NSProcessInfo.processInfo.environment[@"PERFPROBE_OUT"]) return;
    // When the process began, so the launch is counted from the user's click
    // rather than from when this library happened to load.
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    double sinceStart = 0;
    if (sysctl(mib, 4, &info, &size, NULL, 0) == 0) {
        struct timeval nowWall;
        gettimeofday(&nowWall, NULL);
        struct timeval began = info.kp_proc.p_starttime;
        sinceStart = (nowWall.tv_sec - began.tv_sec) + (nowWall.tv_usec - began.tv_usec) / 1e6;
    }
    gStart = monoNow() - sinceStart;
    gResults = [NSMutableDictionary dictionary];
    // A window nobody is looking at gets its timers throttled by App Nap, which
    // would be measuring macOS rather than the app.
    gActivity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated
                                                             reason:@"performance measurement"];
    [NSThread detachNewThreadWithBlock:^{ sampler(); }];
}
