#!/usr/bin/env bash
# Measures what a user of the app experiences, on the working tree against main.
#
# Builds the real app twice — from main, and from the working tree with its
# uncommitted changes — then launches each on the home folder three times,
# alternating, and prints where the working tree won, lost or stayed within
# noise. Exits 1 if anything lost.
#
#   scripts/perf-compare.sh                 # three scans each of ~, vs main
#   scripts/perf-compare.sh --root /Applications --rounds 1   # quick smoke test
#   scripts/perf-compare.sh --base some-branch
#   scripts/perf-compare.sh --base-dir /path/to/another/checkout   (Linux)
#
# On a Mac this measures the Mac app; on Linux, the Linux one (diskspace-linux,
# built with CMake), the same way and with the same analysis. Windows has its
# own script, scripts/perf-compare.ps1, because it has its own shell.
#
# It is the app itself that runs, window and all. Launched with --perf-report it
# measures itself (see PerfReport.swift) and exits when done. For a base branch
# from before that flag existed, scripts/perf/probe.m is loaded into both sides
# instead and watches from inside — when results appear, when the
# status line says the scan is complete, when the app has really finished, how
# long the window froze, and how long a few ordinary actions on the finished
# scan take. Neither side's code is altered to be measured.
#
# While it runs, the app's window opens and closes once per scan and takes the
# focus each time. Leave the machine alone: anything else heavy on the disk or
# CPU, and anything you do to the window, lands in the numbers. A home-folder
# run is one warm-up plus two scans per round, at a minute or more each.
#
# The app is started from this shell rather than with `open`, so it reads the
# disk with the terminal's permissions on both sides. main's sources come out of
# git with `git archive` into build/perf/, so no branch is checked out and the
# working tree is not touched. Results are kept under build/perf/runs/.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCAN_ROOT="$HOME"
ROUNDS=3
BASE="main"
BASE_DIR=""
PLATFORM="$(uname -s)"
while [ $# -gt 0 ]; do
  case "$1" in
    --root) SCAN_ROOT="$2"; shift 2 ;;
    --rounds) ROUNDS="$2"; shift 2 ;;
    --base) BASE="$2"; shift 2 ;;
    # A source tree to use as the base instead of a branch: for comparing with
    # work that is not committed anywhere.
    --base-dir) BASE_DIR="$(cd "$2" && pwd)"; BASE="$(basename "$2")"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

WORK="$REPO/build/perf"
RUN="$WORK/runs/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN"

cd "$REPO"
[ -n "$BASE_DIR" ] || git rev-parse --verify --quiet "$BASE" >/dev/null   || { echo "no such branch: $BASE" >&2; exit 2; }
HEAD_NAME="$(git rev-parse --abbrev-ref HEAD)"
if [ "$PLATFORM" = Linux ]; then
  SOURCES="diskspace-linux core cli"
  APP_PROCESS=diskspace
else
  SOURCES="diskspace-macos"
  APP_PROCESS=DiskSpaceApp
fi
# shellcheck disable=SC2086
[ -n "$(git status --porcelain -- $SOURCES)" ] && HEAD_NAME="$HEAD_NAME + uncommitted"
[ "$HEAD_NAME" = "$BASE" ] && HEAD_NAME="$BASE (working tree)"

if pgrep -x "$APP_PROCESS" >/dev/null; then
  echo "Disk Space is running. Quit it first: a second copy scanning would skew the numbers." >&2
  exit 2
fi

if [ "$PLATFORM" = Linux ]; then
  # ---- Linux: the X11 app, built with CMake -----------------------------------
  [ -n "${DISPLAY:-}" ] || { echo "DISPLAY is not set: the app needs an X display to open its window on." >&2; exit 2; }

  # Configures and builds one source tree and prints the path of its binary.
  build_linux() {  # $1 name  $2 repository root to build from
    cmake -S "$2/diskspace-linux" -B "$WORK/build-$1" -DCMAKE_BUILD_TYPE=Release > "$WORK/build-$1.log" 2>&1       && cmake --build "$WORK/build-$1" --target diskspace -j >> "$WORK/build-$1.log" 2>&1       || { tail -30 "$WORK/build-$1.log" >&2; echo "could not build the app for $1" >&2; exit 2; }
    echo "$WORK/build-$1/diskspace"
  }

  echo "Building the app from ${BASE} and from ${HEAD_NAME}..."
  if [ -n "$BASE_DIR" ]; then
    BASE_SRC="$BASE_DIR"
  else
    # The base's sources out of git, without checking anything out. The icon
    # comes too: the build compiles it in.
    BASE_SRC="$WORK/src-base"
    rm -rf "$BASE_SRC"; mkdir -p "$BASE_SRC"
    # -m: each file is as new as this extraction, not as old as its commit. The
    # build directory is kept between runs, and with commit times a base older
    # than the last one built looks unchanged to the build, which then hands
    # back the previous base's binary to be measured as this one.
    git archive "$BASE" diskspace-linux core cli assets/images | tar -xm -C "$BASE_SRC"
  fi
  # A base from a directory builds apart from one out of git: a build directory
  # belongs to the sources it was configured for.
  BASE_BIN="$(build_linux "${BASE_DIR:+dir-}base" "$BASE_SRC")"
  HEAD_BIN="$(build_linux head "$REPO")"

  # Both sides are measured the same way or the comparison means nothing, and
  # here the only way is the app's own report: there is no probe to fall back on.
  for tree in "$BASE_SRC" "$REPO"; do
    grep -qs -- '--perf-report' "$tree/diskspace-linux/src/app/main.cpp"       || { echo "$tree has no --perf-report: it is from before the Linux app could measure itself, and cannot be a side of this comparison." >&2; exit 2; }
  done
  MODE=flag
  echo "Measuring with the app's own --perf-report on both sides."
else
# ---- macOS: the Swift app ------------------------------------------------------
[ -z "$BASE_DIR" ] || { echo "--base-dir is not supported on macOS; use --base with a branch." >&2; exit 2; }

# Builds the release app in a package folder and prints the path of its binary.
build_app() {  # $1 name  $2 package folder
  ( cd "$2" && swift build -c release --product DiskSpaceApp > "$WORK/build-$1.log" 2>&1 ) \
    || { tail -30 "$WORK/build-$1.log" >&2; echo "could not build the app for $1" >&2; exit 2; }
  echo "$(cd "$2" && swift build -c release --show-bin-path)/DiskSpaceApp"
}

echo "Building the app from ${BASE} and from ${HEAD_NAME}..."
# main's sources, refreshed in place so its build folder is reused between runs.
rm -rf "$WORK/src-base.new"; mkdir -p "$WORK/src-base.new" "$WORK/src-base/diskspace-macos"
git archive "$BASE" diskspace-macos | tar -x -C "$WORK/src-base.new"
rsync -a --delete --exclude .build "$WORK/src-base.new/diskspace-macos/" "$WORK/src-base/diskspace-macos/"
rm -rf "$WORK/src-base.new"
BASE_BIN="$(build_app base "$WORK/src-base/diskspace-macos")"
HEAD_BIN="$(build_app head "$REPO/diskspace-macos")"

# Both sides are measured the same way or the comparison means nothing. The app
# reports on itself when launched with --perf-report; where the base is too old
# to have that flag, both sides are watched by the probe instead.
if grep -qs -- '--perf-report' "$WORK/src-base/diskspace-macos/Sources/DiskSpaceApp/"*.swift \
    && grep -qs -- '--perf-report' "$REPO/diskspace-macos/Sources/DiskSpaceApp/"*.swift; then
  MODE=flag
  echo "Measuring with the app's own --perf-report on both sides."
else
  MODE=probe
  echo "Measuring with the probe on both sides: ${BASE} has no --perf-report yet."
  clang -dynamiclib -fobjc-arc -O2 -framework AppKit "$REPO/scripts/perf/probe.m" \
    -o "$WORK/perfprobe.dylib"
fi
fi  # platform

run_one() {  # $1 side  $2 label for the file
  local bin="$BASE_BIN"
  [ "$1" = head ] && bin="$HEAD_BIN"
  # The app writes its report and exits; that exit is what is waited for. The
  # app gives up by itself after 30 minutes, and the guard below is for an app
  # too stuck to do even that.
  if [ "$MODE" = flag ]; then
    "$bin" "$SCAN_ROOT" --perf-report "$RUN/$2.json" > "$RUN/$2.log" 2>&1 &
  else
    PERFPROBE_OUT="$RUN/$2.json" PERFPROBE_TIMEOUT=1800 \
      DYLD_INSERT_LIBRARIES="$WORK/perfprobe.dylib" "$bin" "$SCAN_ROOT" > "$RUN/$2.log" 2>&1 &
  fi
  local app=$!
  # Its output goes nowhere, or the sleep would hold this script's own output
  # open for half an hour after the script had finished, and anything reading
  # it through a pipe would wait that long.
  ( sleep 2100; kill -9 "$app" 2>/dev/null ) > /dev/null 2>&1 &
  local guard=$!
  wait "$app" || true
  pkill -P "$guard" 2>/dev/null || true
  kill "$guard" 2>/dev/null || true
  wait "$guard" 2>/dev/null || true
  [ -s "$RUN/$2.json" ] || { echo "the app produced no results for $2 (see $RUN/$2.log)" >&2; exit 2; }
  python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("  %-12s finished in %.2fs, %s entries%s" % (sys.argv[2], r.get("results_ready_s", 0), format(int(r.get("entries", 0)), ","), "  TIMED OUT" if r.get("timed_out") else ""))' \
    "$RUN/$2.json" "$2"
}

echo "Scanning $SCAN_ROOT in the app: one warm-up, then $ROUNDS of each."
run_one base warmup
round=1
while [ "$round" -le "$ROUNDS" ]; do
  # Alternate which side goes first, so drift over the run does not favour one.
  if [ $((round % 2)) -eq 1 ]; then
    run_one base "base-$round"; run_one head "head-$round"
  else
    run_one head "head-$round"; run_one base "base-$round"
  fi
  round=$((round + 1))
done

echo
python3 "$REPO/scripts/perf/analyze.py" "$RUN" "$BASE" "$HEAD_NAME" | tee "$RUN/report.txt"
status=${PIPESTATUS[0]}
echo
echo "Results kept in $RUN"
exit "$status"
