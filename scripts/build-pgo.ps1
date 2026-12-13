# Profile-guided build of vodka.exe (PGO).
#
# The README credits release builds with "Fat LTO + PGO", but build-release.ps1
# has no profile step. This script adds one, in two stages:
#
#   1. .\scripts\build-pgo.ps1 -Stage Instrument
#      Builds an instrumented vodka.exe into target\pgo-gen. Run the game with
#      it over a repeatable route (prologue cutscene, then about two minutes
#      of city driving and walking), then quit from the game's menu so the
#      process exits normally and writes its .profraw files. A crash or a
#      killed process writes nothing.
#
#   2. .\scripts\build-pgo.ps1 -Stage Optimize
#      Merges the profiles and builds the optimized vodka.exe into
#      target\pgo-use\x86_64-pc-windows-msvc\release\vodka.exe.
#
# Needs the llvm-tools component for llvm-profdata:
#   rustup component add llvm-tools
# Re-run stage 1 whenever the layer's code changes much; stale profiles only
# cost speed (rustc warns about functions without data), never correctness.

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Instrument', 'Optimize')]
    [string]$Stage,
    [string]$ProfileDir = (Join-Path $PSScriptRoot '..\target\pgo-profiles')
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$triple = 'x86_64-pc-windows-msvc'
$ProfileDir = [IO.Path]::GetFullPath($ProfileDir)
$baseFlags = '-C target-cpu=x86-64-v3'

function Invoke-Cargo([string]$targetDir, [string]$rustFlags, [string]$features) {
    $saved = @{
        RUSTFLAGS = $env:RUSTFLAGS
        CARGO_ENCODED_RUSTFLAGS = $env:CARGO_ENCODED_RUSTFLAGS
        CARGO_TARGET_DIR = $env:CARGO_TARGET_DIR
    }
    try {
        $env:RUSTFLAGS = $rustFlags
        $env:CARGO_ENCODED_RUSTFLAGS = $null
        $env:CARGO_TARGET_DIR = $targetDir
        Push-Location $repo
        cargo build --release --locked -p larp --features $features --target $triple
        if ($LASTEXITCODE -ne 0) { throw "cargo build failed ($LASTEXITCODE)." }
    } finally {
        Pop-Location
        foreach ($k in $saved.Keys) { Set-Item "env:$k" $saved[$k] }
    }
}

function Find-ProfData {
    $sysroot = (& rustc --print sysroot).Trim()
    $tool = Get-ChildItem -Path (Join-Path $sysroot 'lib\rustlib') -Recurse -Filter 'llvm-profdata.exe' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $tool) { throw 'llvm-profdata.exe not found. Run: rustup component add llvm-tools' }
    $tool.FullName
}

switch ($Stage) {
    'Instrument' {
        if (Test-Path $ProfileDir) { Remove-Item -Recurse -Force -LiteralPath $ProfileDir }
        New-Item -ItemType Directory -Force -Path $ProfileDir | Out-Null
        Invoke-Cargo (Join-Path $repo 'target\pgo-gen') "$baseFlags -Cprofile-generate=$ProfileDir" 'lean,pgo'
        $exe = Join-Path $repo "target\pgo-gen\$triple\release\vodka.exe"
        Write-Host "Instrumented build: $exe"
        Write-Host 'Copy it over vodka.exe in a test install (keep a backup), play the route, quit from the menu,'
        Write-Host "then run: .\scripts\build-pgo.ps1 -Stage Optimize"
    }
    'Optimize' {
        $raw = Get-ChildItem -LiteralPath $ProfileDir -Filter '*.profraw' -ErrorAction SilentlyContinue
        if (-not $raw) { throw "No .profraw files in $ProfileDir. Run the instrumented build and quit the game normally first." }
        $merged = Join-Path $ProfileDir 'merged.profdata'
        & (Find-ProfData) merge -o $merged $raw.FullName
        if ($LASTEXITCODE -ne 0) { throw "llvm-profdata merge failed ($LASTEXITCODE)." }
        Invoke-Cargo (Join-Path $repo 'target\pgo-use') "$baseFlags -Cprofile-use=$merged -Cllvm-args=-pgo-warn-missing-function" 'lean'
        Write-Host "PGO build: $(Join-Path $repo "target\pgo-use\$triple\release\vodka.exe")"
        Write-Host 'Keep shader-replace beside it (build.rs writes target\shader-replace).'
    }
}
