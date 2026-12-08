# Categories, the performance harness, and what both taught us

The Mac app gained three things in one stretch of work: a Categories view in the
left pane with filtering, a harness that measures the real app against `main`,
and a set of performance fixes the harness turned up. This is what was done and
why, written so the same changes can be made to the Windows and Linux front
ends on a machine that can build them. Nothing here has been compiled or run on
either; a Mac cannot build them.

The commits, in the order they are worth reading:

| Commit | Branch | What |
|---|---|---|
| `9b560e9` | `categories-pane` | The Categories pane, classification, filtering, background engine |
| `4c0239e` | `main` | The perf harness and the app's `--perf-report` flag |
| `47fb4b2` | `main` | Redraw the map when a scan ends |
| `1ffa1f1`, `aa6e39e` | `main` | Two harness fixes (noise; a stuck pipe) |
| `bd12036` | `categories-pane` | Running category totals: the 4.5% scan regression, recovered |
| `1200089` | `main` | Update the lists in place: the window freezes, removed |

`main` is merged into `categories-pane`, so that branch has everything.

## The wins

All figures are scans of a home folder of about 11.9 million entries, three
scans of each side, alternating, in the real app. Times from different runs are
not comparable with each other — the same code took 66 s in the morning and 45 s
that night — so each row compares two sides measured in the same run.

| What | Before | After |
|---|---|---|
| Window frozen during a scan (freezes over 100 ms, total) | 9.2 s | 0.14 s |
| Number of freezes over 100 ms during a scan | 82 | 1 |
| Peak memory during a scan | 1,814 MB | 1,654 MB |
| Categories pane, cost to scan time when first written | +4.5% (69.8 s vs 66.8 s) | +0.2% (within noise) |
| Categories pane, CPU added to a scan | +22 s | none measurable |
| One category refresh on the finished tree, first version | 1,775 ms on the main thread | 111 ms, off the main thread |
| Slowest refresh on the main thread with Categories showing, first version | 7,738 ms | 10.8 ms |
| Final treemap redrawn after "Scan complete" | about half of runs | every run |

Where it ended up: `categories-pane`, with the Categories view on by default
and everything above merged, against `main` with the same fixes but no
Categories view. No metric lost.

| | `main` | `categories-pane` |
|---|---|---|
| Status says "Scan complete" | 45.5 s | 45.3 s |
| Everything finished, app idle | 45.6 s | 45.4 s |
| Category totals shown | — | 45.3 s |
| CPU time | 659 s | 664 s |
| Peak memory | 1,657 MB | 1,659 MB |
| Window frozen during the scan | 0.14 s | 0.26 s (one run of three had a second 100 ms freeze) |
| Resize, open a folder, select a row, zoom | | all the same |
| Select a row in the left pane | does nothing | 130 ms to filter the list and the map |

Three bugs were found by measuring rather than by reading:

- **A crash.** Filtering by category during a live scan read the tree's size
  twice; the scan published entries in between and the second pass walked off
  the end of an array. Bounds checks are off in release builds, so it was a
  segfault. The first benchmark run hit it.
- **A double count.** Refreshing a folder orphans its old entries in the arena
  without marking them, and they keep their parent links. A pass over every slot
  counted them as well as their replacements.
- **A stale map.** The end of a scan reached the window through the same
  callback as the ten-a-second tick, and the treemap paces those. Whenever the
  scan finished within the pacing interval of the last draw — up to a second on
  a large tree — the final redraw was dropped.

## The left pane

A dropdown above the list switches it between **File types** (what was there
before) and **Categories** (now the default). Rows in either can be
multi-selected, and the file list and treemap then show only the matching files,
with every folder sized by what it holds of them. Nothing selected is no filter.
Switching the dropdown clears the selection, since the two lists' rows mean
different things. A new scan clears it too.

The last column is titled "File count". The pane opens at exactly the width its
columns need, computed from their *minimum* widths — the table stretches its
last column to fill the pane, so measuring current widths reads back whatever
width the pane already had. The split view gives window resizes to the map
(`setHoldingPriority`), which is what stops the pane being squeezed until its
columns drop out of sight.

### The categories and how a file gets one

`DiskScanCore/Facets.swift` is the source of truth; port from it, not from this
summary. Sixteen categories: Images, Video, Audio, Documents, Archives, Source
Code, Applications, Dependencies, Build Outputs, Caches, Logs, Disk Images,
Virtual Machines, AI Models, Databases, Other. Fifteen are the Headroom
analyzer's, with its extension and folder-name tables; Build Outputs is ours.

A file's category is decided in this order:

1. **A folder above it that forces one.** `node_modules`, `Pods`, `vendor`,
   `.venv` and friends force Dependencies; `Caches`, `.cache`, `tmp` force
   Caches; `Logs` forces Logs; a package bundle (`.app`, `.framework`, by
   `FileKind.isPackage`) forces Applications; and so on. The **nearest** forcing
   folder wins: `Caches` inside `node_modules` is Caches.
2. **Otherwise its extension**, matched case-insensitively against Headroom's
   table. Where an extension is in two of Headroom's lists the later wins (`ts`
   is Source Code, not Video), because that is what its dictionary build does.
3. **Otherwise Other.**

Build Outputs has two extra rules, both there to keep it apart from
Dependencies. The principle: *what the user's own build wrote is Build Outputs;
the same folder inside a dependency is that dependency.*

- A build-output folder name (`build`, `dist`, `target`, `.build`, `.next`,
  `__pycache__`, `DerivedData`, `cmake-build-*`, `*.egg-info`, …) **yields to
  anything already decided above it**. `node_modules/react/dist` stays
  Dependencies.
- **Under** a build-output folder, **only a Dependencies folder takes over**. A
  build folder's own `cache`, `Logs` and the `.app` it produced are all things
  the build made: `.next/dev/cache` is Build Outputs, not Caches.
- SwiftPM fetches packages into its build folder: `checkouts`, `repositories`
  and `artifacts` directly under `.build` are Dependencies. Recognised only
  there; the names are ordinary words elsewhere.

Departures from Headroom, all deliberate: `target` and `.build` are Build
Outputs here (Headroom: Dependencies); `DerivedData` is Build Outputs (Headroom:
Caches). Names too common to claim were left out: `bin`, `obj`, `out`, `public`,
`lib`, `coverage`; and extensions with another common meaning: `.obj`, `.d`,
`.pdb`, `.map`.

`FacetTests.swift` pins all of this down, including the nesting in both
directions. Port the tests with the code.

## How it was made fast

The first version was correct and unusable: every refresh re-classified and
re-added all twelve million entries on the main thread. What follows is each
thing that fixed it, roughly in order of how much it bought.

### 1. Classify each entry once

A scan only ever appends. An entry keeps its name, its parent and whether it is
a folder from the moment it is published, and a folder refresh writes *new*
entries rather than reusing old ones. So a category, once decided, stays right.

`CategoryIndex` holds one byte per entry — its category — and one more for the
category forced on it from above. `update()` classifies only the entries
published since it last ran. Parents always sit at a lower index than their
children, so one ascending pass has every parent's answer before its children
ask for it. Rule 1 above becomes a single array read: `forced[parent[i]]`.

The same property exists in `core/node_arena.h`. This ports directly.

### 2. Classify from bytes, not strings

The first version made a `String` of every file name to take its extension.
`ByteTable` is a small read-only map keyed by bytes: FNV-1a over the name's tail
picks a bucket, and the bytes are compared to confirm, so a collision cannot
give a wrong answer. Lookups allocate nothing. Extensions fold ASCII case;
folder names do not.

`FileKind` could not be reused for this: it packs an extension into a `UInt64`,
and several of Headroom's are longer than eight bytes (`safetensors`,
`sparsebundle`, `sqlite-wal`).

### 3. Keep running totals

This was the 4.5%. The category pass ran every half second of a scan and walked
the whole tree each time to add the totals up again — 127 walks, 22 seconds of
CPU on a machine whose every core the scan was already using.

A file's figures are written once, before it is published, and never change. So
`CategoryIndex.update()` now adds each file's figures to its category as it
classifies it — all five the window can show (allocated, logical, and the three
"added recently" ones), so a change of metric needs no recount. A pass during a
scan costs only the new entries. This is the same idea as the scanner's own
per-kind totals (`kindBytesStore`), done off the scan threads.

It is exact only while the tree has **only been added to**. A folder refresh or
a delete takes entries out without the index hearing of it. So `ScanSession`
keeps `treeIsAppendOnly` — true from `start()`, false after `refresh(node:)` or
`remove(node:)` — and passes it down. When it is false the totals come from a
walk, once per such action rather than ten times a second.
`testRunningTotalsEqualAWalk` checks the two agree for every figure, on a tree
with a hard link in it.

### 4. When a walk is needed, walk down from the root

Filtered sizes are a figure per folder, so they need a walk: depth-first from
the root through each folder's `childStart`/`childCount`, folding a folder into
its parent when it is popped. *Not* a flat pass over every slot — that is the
double-count bug above, since orphaned entries are still in the arena pointing
at live parents. Removed subtrees are skipped by their flag.

The result is one `[Int64]` indexed by entry: the bytes of the matching files
beneath it. The treemap and the file list both read sizes through one function
each, so handing them this array is the whole of the filter — an entry whose
figure is zero drops out of the layout and the list by itself.

### 5. One count per pass

Every array a pass indexes is sized by one read of `arena.count`, taken once.
Child ranges are clipped to that count, not to whatever has been published by
the time they are reached. This is the crash above. Any port reading the arena
during a live scan has to hold to it.

### 6. Off the main thread, and never queued behind itself

`FacetEngine` runs passes on one background queue, one at a time. A new request
replaces any still waiting, so work never piles up. The refresh tick's requests
are paced to one per half second while a scan runs; a click goes at once. Each
result comes back with the request that asked for it, and the window drops it if
the scan, the metric or the selection has changed since. Clearing the selection
needs no pass at all, so the filter comes off immediately.

### 7. Stop rebuilding the lists

This one is not about categories, and it was the biggest single win. A sample of
the main thread during a scan showed it doing almost nothing but AppKit laying
out table rows: ten times a second the window called `reloadData()` on the file
list, the size column beside it and the kind list, each of which throws away
every visible row and builds it again.

Now the kind list and the size column rewrite the text of the cells on screen
while their row count stands, setting a string only when it has changed. The
file list checks first whether its rows are still the ones the tree calls for —
the same entry on every row, the same disclosure triangle, the same children
under whatever is open (`rowsMatchModel`) — and reloads only when they are not.
During a scan they almost always are; only the sizes move.

The menu-bar icon's pulse showed up heavily in the same sample. It was measured
at 15, 3 and 0 redraws a second and made no difference to freezes or scan time,
so it was left alone. Worth knowing before anyone "fixes" it.

## The harness

```bash
scripts/perf-compare.sh
```

It builds the real app from `main` and from the working tree (uncommitted
changes included), launches each on the home folder — one warm-up, then three
scans of each, alternating which side goes first — and prints where the working
tree won, lost or stayed within noise. It exits 1 on a loss. About twelve
minutes for a home folder. The app's window opens and takes the focus on every
launch, so leave the machine alone while it runs.

```bash
scripts/perf-compare.sh --root /Applications --rounds 2   # smoke test only
scripts/perf-compare.sh --base some-branch                # against another base
scripts/perf-compare.sh --base "$(git branch --show-current)"   # same code both sides
```

The last form compares a branch's committed code with itself. It should report
no wins and no losses; run it after changing the harness, to see the noise.

### How the app is measured

Launched as `DiskSpaceApp <folder> --perf-report <file>`, the app scans the
folder, waits until it has truly finished, does a few ordinary things to the
result, writes the figures to that file as JSON and exits. The script waits for
the exit. `PerfReport.swift` is the whole of it; without the flag it is never
created and each hook is a nil check.

The report holds two kinds of evidence, on purpose:

- **Milestones the app marks itself**, exact: window up, first results on
  screen, scan complete, final map drawn, category totals shown.
- **What can be seen from outside its own logic.** A thread sends the main
  thread a message every 10 ms and times the answer: that is how long the window
  froze. The same thread watches CPU. The app counts as finished when it has
  used next to no CPU and answered promptly for 400 ms. So work a change adds
  *without telling the report* is still counted.

Then the timed actions, each from the action until the app is idle again: resize
the window, open the biggest folder, select a row, zoom the map in and out,
select a row in the left pane. The list is run three times and the quickest of
each kept. **A change that adds something a user can do to a scan should add it
to `perfInteractions`, or it goes unmeasured.**

### How a verdict is reached

Every metric is lower-is-better. A difference is a win or a loss only when the
medians differ by the metric's relative *and* absolute thresholds, the two
sides' runs do not overlap at all, the gap is bigger than either side's own
spread, and there are at least two runs of each. Anything short of that is
"within noise", with the numbers shown. A click that does nothing on the base
side is shown but not judged: that is a new feature, not a slower one.

### Things learned making it trustworthy

- **Measure the app, not a convenient subset.** The first harness benchmarked
  the scanner library in a test program. It missed every freeze, because the
  freezes were AppKit. It was thrown away.
- **Both sides must be measured the same way.** For a base from before
  `--perf-report` existed, the script loads `scripts/perf/probe.m` into both
  sides instead (`DYLD_INSERT_LIBRARIES`), which watches the same things from
  outside. It is a fallback; it cannot work on a signed release build.
- **Idle detection needs a floor.** About a quarter of a second after almost any
  action AppKit spends 2–4 ms tidying an animation. Counted as work, it made a
  37 ms action read as 265 ms on some launches and not others. A burst now has
  to total 5 ms of CPU, or hold the main thread, to count.
- **Do not edit the script while it runs.** The shell reads it as it goes.
- **The app is started from the shell**, not with `open`, so it reads the disk
  with the terminal's permissions on both sides.
- **Three runs is few.** The rule is strict to compensate, and a borderline
  result deserves a second run before it is believed or dismissed.

## Bringing this to Windows and Linux

`core/` is shared C++, and the arena has the same shape as the Mac one
(`core/node_arena.h`: parents at lower indexes, children as a contiguous run,
append-only during a scan). So the data side is one port:

1. **`core/facets.{h,cpp}`** from `Facets.swift`: the category enum and tables,
   the byte table, `CategoryIndex` with running totals, and the walk that
   produces totals and filtered sizes. Port `FacetTests.swift` alongside; the
   tests are the specification for the nesting rules.
2. **An append-only flag** on each front end's scan session, cleared by a folder
   refresh or a delete.
3. **Filtered sizes into the treemap and tree.** `core/treemap.cpp` and each
   `tree_pane.cpp` read an entry's size in few places; give them the optional
   array as the Mac `Treemap.size` and `TreeController.children` take it.
4. **A background worker** per front end with the engine's three rules: one pass
   at a time, newest request replaces a waiting one, results checked against
   current state before use.
5. **The pane**: the dropdown and multi-selection in each `kind_pane.cpp`.

What probably does *not* carry over, and should be checked rather than assumed:

- **The list rebuild.** Both front ends draw their panes themselves from row
  arrays (`KindPane::refresh` invalidates a rectangle; it does not rebuild
  controls), so the AppKit cost has no obvious twin. But `TreePane::refresh`
  re-sorts on every tick, and nobody has measured a Windows or Linux main thread
  during a scan. Measure before optimising, and before concluding there is
  nothing to find.
- **The stale final map.** On Windows the end of a scan arrives as
  `ScanSession::kRefreshMessage` and calls `refresh(false)`, an unpaced redraw,
  so the bug appears not to exist there. Linux was not checked.

And the harness. The script is bash plus Python and the idea is portable; the
measuring is per-platform. Each front end would need the same flag — take a
folder and an output file, mark the same milestones, time a main-thread
round-trip every 10 ms, judge "finished" by idleness, run the same actions,
write the same JSON keys, exit — and then `scripts/perf/analyze.py` works on it
unchanged. Build that first. Every fix in this document was found, or proved, by
it.
