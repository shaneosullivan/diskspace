# Measures what a user of the Windows app experiences, on the working tree
# against main. The Windows twin of scripts/perf-compare.sh; see
# docs/categories-and-performance.md for why it works the way it does.
#
# Builds the real app twice - from the base branch, and from the working tree
# with its uncommitted changes - then launches each on a folder three times,
# alternating, and prints where the working tree won, lost or stayed within
# noise. Exits 1 if anything lost.
#
#   scripts\perf-compare.ps1                      # three scans each of C:\, vs main
#   scripts\perf-compare.ps1 -Root C:\Windows -Rounds 1    # quick smoke test
#   scripts\perf-compare.ps1 -Base some-branch
#   scripts\perf-compare.ps1 -BaseDir D:\another\checkout  # a base not in git
#
# It is the app itself that runs, window and all. Launched with --perf-report it
# measures itself (core/perf_report.h) and exits when done. Both sides have to
# be able to do that: there is no way to watch a build from outside here, so a
# base from before the flag existed is refused rather than measured differently.
#
# While it runs, the app's window opens and closes once per scan and takes the
# focus each time. Leave the machine alone: anything else heavy on the disk or
# CPU, and anything you do to the window, lands in the numbers.
#
# Run it from an ordinary prompt to measure the ordinary scan, or from an
# administrator one to measure the file-table scan: the app picks its backend
# from the rights it is given, and both sides get the same ones.
#
# The base's sources come out of git with `git archive` into build\perf, so no
# branch is checked out and the working tree is not touched. Results are kept
# under build\perf\runs.
param(
    [string]$Root = "C:\",
    [int]$Rounds = 3,
    [string]$Base = "main",
    [string]$BaseDir = ""
)

$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path $repo "build\perf"
$run = Join-Path $work ("runs\" + (Get-Date -Format "yyyyMMdd-HHmmss"))
New-Item -ItemType Directory -Force $run | Out-Null

function Fail([string]$message) {
    [Console]::Error.WriteLine($message)
    exit 2
}

# Git and Python write to stderr for ordinary reasons, and Windows PowerShell
# turns any of that into a terminating error while $ErrorActionPreference is
# Stop. So native tools are run with it relaxed, and judged by their exit code.
function Invoke-Native([scriptblock]$command) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { & $command } finally { $ErrorActionPreference = $previous }
}

$python = $null
foreach ($candidate in @("python", "py", "python3")) {
    $found = Get-Command $candidate -ErrorAction SilentlyContinue
    # The Store's placeholder python.exe answers to the name and runs nothing.
    if ($found -and $found.Source -notlike "*\WindowsApps\*") { $python = $found.Source; break }
}
if (-not $python) { Fail "Python 3 is needed to compare the runs (scripts\perf\analyze.py), and none was found." }

Set-Location $repo
$headName = (Invoke-Native { git rev-parse --abbrev-ref HEAD }).Trim()
if (Invoke-Native { git status --porcelain -- diskspace-windows core cli }) { $headName = "$headName + uncommitted" }

if ($BaseDir) {
    $baseSource = (Resolve-Path $BaseDir).Path
    $baseName = Split-Path -Leaf $baseSource
} else {
    Invoke-Native { git rev-parse --verify --quiet $Base | Out-Null }
    if ($LASTEXITCODE -ne 0) { Fail "no such branch: $Base" }
    $baseName = $Base
}
if ($headName -eq $baseName) { $headName = "$baseName (working tree)" }

if (Get-Process -Name DiskSpace -ErrorAction SilentlyContinue) {
    Fail "Disk Space is running. Close it first: a second copy scanning would skew the numbers."
}

# Builds the release app from one source tree and returns the path of the exe.
function Build-App([string]$name, [string]$source) {
    $log = Join-Path $work "build-$name.log"
    $script = Join-Path $source "diskspace-windows\build.cmd"
    Invoke-Native { cmd /c "`"$script`" > `"$log`" 2>&1" }
    $exe = Join-Path $source "diskspace-windows\build\DiskSpace.exe"
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $exe)) {
        Get-Content $log -Tail 30 | ForEach-Object { [Console]::Error.WriteLine($_) }
        Fail "could not build the app for $name"
    }
    return $exe
}

Write-Host "Building the app from $baseName and from $headName..."
if (-not $BaseDir) {
    # The base's sources, refreshed in place so only its build folder is left
    # over from the last run. Through a file, not a pipe: this shell would treat
    # the archive as text on its way through and ruin it.
    $baseSource = Join-Path $work "src-base"
    foreach ($stale in @("core", "cli", "diskspace-windows\src", "diskspace-windows\build.cmd")) {
        $path = Join-Path $baseSource $stale
        if (Test-Path $path) { Remove-Item -Recurse -Force $path }
    }
    New-Item -ItemType Directory -Force $baseSource | Out-Null
    $archive = Join-Path $work "src-base.tar"
    Invoke-Native { git archive --format=tar -o $archive $Base core cli diskspace-windows }
    if ($LASTEXITCODE -ne 0) { Fail "could not read the sources of $Base out of git" }
    Invoke-Native { tar -xf $archive -C $baseSource }
    if ($LASTEXITCODE -ne 0) { Fail "could not unpack the sources of $Base" }
    Remove-Item $archive
}

# Both sides are measured the same way or the comparison means nothing.
foreach ($tree in @($baseSource, $repo)) {
    $main = Join-Path $tree "diskspace-windows\src\app\main.cpp"
    if (-not (Select-String -Path $main -SimpleMatch -Quiet -- "--perf-report")) {
        Fail "$tree has no --perf-report: it is from before the Windows app could measure itself, and cannot be a side of this comparison."
    }
}

$baseExe = Build-App "base" $baseSource
# A copy of the working tree's build, so that building again while this runs -
# or after it - does not swap the program out from under the measurement.
$headBuilt = Build-App "head" $repo
$headExe = Join-Path $work "DiskSpace-head.exe"
Copy-Item $headBuilt $headExe -Force

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Running as administrator: a whole NTFS drive is read from its file table."
} else {
    Write-Host "Not running as administrator: folders are walked, the way most people's scans go."
}

# A path ending in a backslash, quoted, would have that backslash escape the
# closing quote on its way to the program.
$rootArgument = $Root
if ($rootArgument.EndsWith("\")) { $rootArgument += "\" }

function Run-One([string]$side, [string]$label) {
    $exe = $baseExe
    if ($side -eq "head") { $exe = $headExe }
    $json = Join-Path $run "$label.json"
    # The app writes its report and exits; that exit is what is waited for. The
    # app gives up by itself after 30 minutes, and the limit here is for an app
    # too stuck to do even that.
    $process = Start-Process -FilePath $exe -PassThru `
        -ArgumentList "`"$rootArgument`"", "--perf-report", "`"$json`""
    if (-not $process.WaitForExit(2100 * 1000)) {
        try { $process.Kill() } catch {}
    }
    if (-not (Test-Path $json) -or (Get-Item $json).Length -eq 0) {
        Fail "the app produced no results for $label"
    }
    Invoke-Native {
        & $python -c "import json,sys; r=json.load(open(sys.argv[1])); print('  %-12s finished in %.2fs, %s entries%s' % (sys.argv[2], r.get('results_ready_s', 0), format(int(r.get('entries', 0)), ','), '  TIMED OUT' if r.get('timed_out') else ''))" $json $label
    }
}

Write-Host "Scanning $Root in the app: one warm-up, then $Rounds of each."
Run-One "base" "warmup"
for ($round = 1; $round -le $Rounds; $round++) {
    # Alternate which side goes first, so drift over the run does not favour one.
    if ($round % 2 -eq 1) {
        Run-One "base" "base-$round"; Run-One "head" "head-$round"
    } else {
        Run-One "head" "head-$round"; Run-One "base" "base-$round"
    }
}

Write-Host ""
$report = Join-Path $run "report.txt"
$env:PYTHONIOENCODING = "utf-8"
Invoke-Native { & $python (Join-Path $repo "scripts\perf\analyze.py") $run $baseName $headName | Tee-Object -FilePath $report }
$status = $LASTEXITCODE
Write-Host ""
Write-Host "Results kept in $run"
exit $status
