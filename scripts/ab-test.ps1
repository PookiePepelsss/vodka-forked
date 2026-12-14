# A/B runs of the layer's performance switches, one configuration per run.
#
#   1. Build once:       cargo build --release --locked -p larp --features lean
#   2. Run a config:     .\scripts\ab-test.ps1 -Game 'F:\Games\Title\game_scarlett_master.exe' -Config baseline
#      (add -InstallDir 'C:\path\to\vodka-win64' to run an installed VODKA folder)
#      Play the SAME route each time (load the same save, ~3 minutes: walk, then drive
#      through the city), then quit from the game's menu.
#   3. Repeat step 2 for every config you want (see -List).
#   4. Compare:          .\scripts\ab-test.ps1 -Summary
#
# Logs go to ab-logs\<config>-<time>.log beside this repository. Send the whole ab-logs
# folder (or the -Summary output plus any run that looked wrong) back for analysis.
# Watch for visual problems in every run: flicker, missing objects, black or corrupt
# areas, hangs. Note them per config; a config that shows any is not kept.

[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(ParameterSetName = 'Run', Mandatory)]
    [string]$Game,
    [Parameter(ParameterSetName = 'Run', Mandatory)]
    [string]$Config,
    [Parameter(ParameterSetName = 'Run')]
    [ValidateSet('series-s', 'series-x')]
    [string]$Console = 'series-x',
    [Parameter(ParameterSetName = 'Run')]
    # The VODKA folder to run (its vodka.exe, runtimes and shader-replace);
    # default: this checkout's target\\release.
    [string]$InstallDir = '',
    [Parameter(ParameterSetName = 'Summary', Mandatory)]
    [switch]$Summary,
    [Parameter(ParameterSetName = 'List', Mandatory)]
    [switch]$List
)

$ErrorActionPreference = 'Stop'
$logDir = Join-Path $PSScriptRoot '..\ab-logs'

# Each config is the environment on top of the defaults. Order = suggested test order.
$configs = [ordered]@{
    # The new defaults (submit-ahead, heap/object direct, merged syncs on).
    # play.ps1's tuned defaults (the former 'pack' without closes128).
    'baseline'      = @{}
    # The layer's own defaults, without play.ps1's tuned ones.
    'stock'         = @{}
    # Parked title lists closed after the loop on up to four threads.
    'parallel-close' = @{ LARP_PARALLEL_CLOSE = '1' }
    # Translator: skips around lane-local work kept (re-translates every shader once).
    'keep-skips'    = @{ LARP_KEEP_SKIPS = '1' }
    # Translator: legacy multiplies no float class test reads take the fast path.
    'legacy-relax'  = @{ LARP_LEGACY_MUL_RELAX = '1' }
    # Both translator changes plus parallel close.
    'shader-pack'   = @{ LARP_KEEP_SKIPS = '1'; LARP_LEGACY_MUL_RELAX = '1'; LARP_PARALLEL_CLOSE = '1' }
    # The old behaviour of the switches this round turned on by default.
    'old-defaults'  = @{ LARP_SUBMIT_AHEAD = '0'; LARP_HEAP_DIRECT = '0'; LARP_OBJECT_DIRECT = '0'; LARP_MERGE_SYNCS = '0' }
    # One opt-in each, on top of the new defaults.
    'small-gfx'     = @{ LARP_SMALL_ON_GRAPHICS = '1' }
    'latency-wait'  = @{ LARP_LATENCY_WAIT = '1'; LARP_MAX_FRAME_LATENCY = '2' }
    'fence-early'   = @{ LARP_FENCE_WAIT_EARLY = '1' }
    'swap3'         = @{ LARP_SWAP_BUFFERS = '3' }
    # Fast-trace BLASes the game never compacts nor updates (watch RT shadows for holes).
    'rt-safe'       = @{ LARP_RT_FAST_TRACE = 'safe' }
    # Game's async compute (the layer turns it off above 5 recording threads).
    'async5'        = @{ LARP_SUBRENDER_WORKERS = '5' }
    # Table rewrite: host slots made after its locks (aims at the 7-11 ms list waits).
    'defer-mirrors' = @{ LARP_DEFER_TABLE_MIRRORS = '1' }
    # The remaining heap copies through the graphics-queue scatter.
    'scatter'       = @{ LARP_HEAP_SCATTER = '1'; LARP_HEAP_SCATTER_MIN = '16' }
    # All buffer uploads and heap copies on the graphics queue: it never waits on the copy queue.
    'no-copy-queue' = @{ LARP_SMALL_ON_GRAPHICS = '16384'; LARP_HEAP_SCATTER = '1'; LARP_HEAP_SCATTER_MIN = '1' }
    # Risky (aliasing hazard): watch for corruption.
    # Up to 128 title lists kept open so the barriers and upkeep after them join them instead of a list of their own (default 64).
    'closes128'     = @{ LARP_PENDING_CLOSES = '128' }
    # The safe ones together: no-copy-queue + closes128 + defer-mirrors + rt-safe.
    'pack'          = @{ LARP_SMALL_ON_GRAPHICS = '16384'; LARP_HEAP_SCATTER = '1'; LARP_HEAP_SCATTER_MIN = '1'; LARP_PENDING_CLOSES = '128'; LARP_DEFER_TABLE_MIRRORS = '1'; LARP_RT_FAST_TRACE = 'safe' }
    # The pack plus async5 (5 recording threads, the title's async compute left on).
    'pack-async5'   = @{ LARP_SMALL_ON_GRAPHICS = '16384'; LARP_HEAP_SCATTER = '1'; LARP_HEAP_SCATTER_MIN = '1'; LARP_PENDING_CLOSES = '128'; LARP_DEFER_TABLE_MIRRORS = '1'; LARP_RT_FAST_TRACE = 'safe'; LARP_SUBRENDER_WORKERS = '5' }
    'no-setup-xq'   = @{ LARP_SETUP_CROSS_QUEUE = '0' }
    # Everything that looked good together (edit after the single runs).
    'combined'      = @{ LARP_SMALL_ON_GRAPHICS = '1'; LARP_FENCE_WAIT_EARLY = '1'; LARP_SWAP_BUFFERS = '3' }
}

if ($List) {
    foreach ($k in $configs.Keys) {
        $vars = ($configs[$k].GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '
        if (-not $vars) { $vars = '(defaults)' }
        '{0,-14} {1}' -f $k, $vars
    }
    return
}

if ($Summary) {
    $logs = Get-ChildItem -LiteralPath $logDir -Filter '*.log' -ErrorAction SilentlyContinue | Sort-Object Name
    if (-not $logs) { throw "No logs in $logDir yet." }
    $pattern = 'times between presents over (\d+) frames: shortest ([\d.]+) ms, median ([\d.]+), 95th percentile ([\d.]+), 99th\s+(?:percentile\s+)?([\d.]+)'
    $rows = foreach ($log in $logs) {
        $text = Get-Content -LiteralPath $log.FullName -Raw
        $hits = [regex]::Matches($text, $pattern)
        # Skip the first two reports (loading, settling).
        $use = @($hits | Select-Object -Skip 2)
        if ($use.Count -eq 0) { $use = @($hits) }
        $median = @($use | ForEach-Object { [double]$_.Groups[3].Value })
        $p99 = @($use | ForEach-Object { [double]$_.Groups[5].Value })
        $mid = if ($median.Count) { ($median | Sort-Object)[[int][math]::Floor($median.Count / 2)] } else { 0 }
        $low = if ($p99.Count) { ($p99 | Sort-Object)[[int][math]::Floor($p99.Count / 2)] } else { 0 }
        $hitches = ([regex]::Matches($text, 'hitch: frame interval')).Count
        $crash = $text -match '(?i)device removed|panicked|0xc0000005'
        [pscustomobject]@{
            Run       = $log.BaseName
            Reports   = $use.Count
            'Median ms' = [math]::Round($mid, 1)
            'Median fps' = if ($mid) { [math]::Round(1000 / $mid, 1) } else { 0 }
            '1% low fps' = if ($low) { [math]::Round(1000 / $low, 1) } else { 0 }
            Hitches   = $hitches
            Problem   = if ($crash) { 'CRASH/REMOVED' } else { '' }
        }
    }
    $rows | Format-Table -AutoSize
    'perf lines of the last run of each config:'
    foreach ($log in $logs) {
        $perf = Select-String -LiteralPath $log.FullName -Pattern 'perf:' | Select-Object -Last 2
        if ($perf) { "  $($log.BaseName):"; $perf | ForEach-Object { '    ' + $_.Line.Trim() } }
    }
    return
}

if (-not $configs.Contains($Config)) { throw "Unknown config '$Config'. Use -List." }
if (-not (Test-Path -LiteralPath $Game)) { throw "No game executable at $Game." }
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$out = Join-Path $logDir "$Config-$stamp.log"

# The config's switches plus the same reporting in every run, as NAME=value.
$set = @{ LARP_HITCH_MS = '50'; LARP_FRAME_RATE = '60' } + $configs[$Config]
$pairs = @($set.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })
Write-Host "Config '$Config': $($pairs -join ' ')"
Write-Host "Play the route, then quit from the game's menu. Log: $out"
# Through play.ps1: it points the game at the launcher's saves and shader
# cache (a run without them starts from an empty save folder).
$play = @{ Game = $Game; Console = $Console; Set = $pairs }
if ($Config -eq 'stock') { $play.Stock = $true }
if ($InstallDir) { $play.InstallDir = $InstallDir }
$before = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '..\logs') -Filter 'play-*.log' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime | Select-Object -Last 1
& (Join-Path $PSScriptRoot 'play.ps1') @play
$after = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '..\logs') -Filter 'play-*.log' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime | Select-Object -Last 1
if ($after -and (-not $before -or $after.FullName -ne $before.FullName)) {
    Copy-Item -LiteralPath $after.FullName -Destination $out
    Write-Host "Saved $out"
} else {
    Write-Warning 'No new play log was written.'
}
