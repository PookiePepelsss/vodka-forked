# Launches the game with this checkout's own build (target\release\vodka.exe).
#
# One-time: download the runtimes beside the build (verified SHA-256, from the repo's
# own pinned list):
#   .\scripts\get-runtimes.ps1 -Destination .\target\release -Components D3D12,DLSS,Streamline,FSR,SDL3
#
# Then:
#   .\scripts\play.ps1 -Game 'F:\Games\Title\game_scarlett_master.exe'
#   .\scripts\play.ps1 -Game '...' -Console series-s -Set LARP_SWAP_BUFFERS=3,LARP_FRAME_RATE=60
#
# Output goes to the console and to logs\play-<time>.log in this checkout.

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Game,
    [ValidateSet('series-s', 'series-x')]
    [string]$Console = 'series-x',
    [string]$Resolution = '1920x1080',
    # Extra switches for this run: NAME=value pairs.
    [string[]]$Set = @(),
    # Saves and shader cache. Default: the VODKA launcher's own folders (from its
    # launcher-config.json), so this build sees the same progress and cache.
    [string]$DataDir = '',
    [string]$CacheDir = '',
    # Run the vodka.exe in this folder (with its own runtimes and shader-replace)
    # instead of this checkout's target\release.
    [string]$InstallDir = '',
    # Leave out the tuned defaults below (the layer's own defaults only).
    [switch]$Stock
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$bin = if ($InstallDir) { (Resolve-Path $InstallDir).Path } else { Join-Path $repo 'target\release' }
$exe = Join-Path $bin 'vodka.exe'
$shaders = if ($InstallDir) { Join-Path $bin 'shader-replace' } else { Join-Path $repo 'target\shader-replace' }
if (-not (Test-Path -LiteralPath $exe)) {
    throw "No build at $exe. Build it: cargo build --release --locked -p larp --features lean"
}
if (-not (Test-Path -LiteralPath $Game)) { throw "No game executable at $Game." }
if (-not (Test-Path -LiteralPath (Join-Path $bin 'D3D12'))) {
    throw "No Direct3D 12 runtime beside the build. Run once:`n  .\scripts\get-runtimes.ps1 -Destination .\target\release -Components D3D12,DLSS,Streamline,FSR,SDL3"
}

# The launcher's data and cache folders, where its saves and shaders already are.
# VODKA Forked's launcher first, else the official one's.
$launcherConfig = @('app.vodkaforked.launcher', 'app.skuza.vodka') |
    ForEach-Object { Join-Path $env:APPDATA "$_\launcher-config.json" } |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if ((-not $DataDir -or -not $CacheDir) -and $launcherConfig) {
    $paths = (Get-Content -LiteralPath $launcherConfig -Raw | ConvertFrom-Json).paths
    if (-not $DataDir -and $paths.dataDir) { $DataDir = $paths.dataDir }
    if (-not $CacheDir -and $paths.cacheDir) { $CacheDir = $paths.cacheDir }
}
if (-not $DataDir) {
    throw "No data folder: pass -DataDir (the folder that holds your saves, with 7952987A inside)."
}

$envs = @{
    LARP_SHADER_REPLACE = $shaders
    LARP_RESOLUTION     = $Resolution
    LARP_DATA_DIR       = $DataDir
}
if ($CacheDir) { $envs['LARP_CACHE_DIR'] = $CacheDir }
# Optional runtimes, where they were downloaded.
foreach ($pair in @(@('LARP_DLSS_PATH', 'dlss'), @('LARP_STREAMLINE_DIR', 'streamline'), @('LARP_FSR_PATH', 'fsr'))) {
    $dir = Join-Path $bin $pair[1]
    if (Test-Path -LiteralPath $dir) { $envs[$pair[0]] = $dir }
}
# Tuned defaults, from the A/B runs of 2026-12-14 (pack beat baseline: copy
# queue waits 8.6 -> 0 per frame, prep -0.6 ms, fps +1%, 1% low +2%).
# -Set overrides any of them; -Stock leaves them all out.
# A value already set in this shell is left as it is.
if (-not $Stock) {
    $tuned = [ordered]@{
        LARP_SMALL_ON_GRAPHICS   = '16384'
        LARP_HEAP_SCATTER        = '1'
        LARP_HEAP_SCATTER_MIN    = '1'
        LARP_DEFER_TABLE_MIRRORS = '1'
        LARP_RT_FAST_TRACE       = 'safe'
    }
    foreach ($k in $tuned.Keys) {
        if ($null -eq [Environment]::GetEnvironmentVariable($k, 'Process')) { $envs[$k] = $tuned[$k] }
    }
}
foreach ($item in $Set) {
    $name, $value = $item -split '=', 2
    if (-not $name -or $null -eq $value) { throw "Bad -Set entry '$item' (use NAME=value)." }
    $envs[$name.Trim()] = $value.Trim()
}

$logs = Join-Path $repo 'logs'
New-Item -ItemType Directory -Force -Path $logs | Out-Null
$log = Join-Path $logs ("play-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

$saved = @{}
foreach ($k in $envs.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process') }
try {
    foreach ($k in $envs.Keys) { [Environment]::SetEnvironmentVariable($k, $envs[$k], 'Process') }
    Write-Host "Running $exe ($Console, $Resolution). Log: $log"
    foreach ($k in ($envs.Keys | Sort-Object)) { Write-Host "  $k=$($envs[$k])" }
    # The error stream carries the log lines; keep both, in order, on screen and in the file.
    $ErrorActionPreference = 'Continue'
    & $exe run $Game --execute --console $Console 2>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath $log
    Write-Host "Exit code $LASTEXITCODE. Log: $log"
} finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') }
}
