# Syncs VisionSpotify live profiling logs (`Documents/PerfLogs/`) from Apple Vision Pro
# over Wi-Fi RemotePairing to `.perf/` and prints a live CPU/GPU/Hitch forensic dashboard.
#
# Usage:
#   .\scripts\sync-perf.ps1              # Pull once & print summary + recent hitches
#   .\scripts\sync-perf.ps1 -Watch       # Live sync every 2 seconds while testing in-headset
#   .\scripts\sync-perf.ps1 -Interval 3  # Custom live poll interval (seconds)

param(
    [switch]$Watch,
    [int]$Interval = 2,
    [string]$BundleId = ""
)

$ErrorActionPreference = "Continue"
$repoRoot = Split-Path -Parent $PSScriptRoot
$perfDir = Join-Path $repoRoot ".perf"
if (-not (Test-Path $perfDir)) {
    New-Item -ItemType Directory -Path $perfDir | Out-Null
}

function Resolve-VisionSpotifyBundleId {
    param([string]$ExplicitId)
    if ($ExplicitId) { return $ExplicitId }
    $raw = pymobiledevice3 apps list --remotepairing --type User 2>&1 | Out-String
    if ($raw -match '"(com\.local\.visionspotify\.app[^"]*)"') {
        return $Matches[1]
    }
    Write-Error "Could not find VisionSpotify bundle ID on Vision Pro. Ensure headset is awake on the same Wi-Fi."
    return $null
}

function Pull-And-Render {
    param([string]$AppBundleId)

    $pullOut = pymobiledevice3 apps pull --remotepairing $AppBundleId /Documents/PerfLogs $perfDir 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Pull failed (is Vision Pro awake and has Immersive mode been opened at least once?): $pullOut"
        return
    }

    $latestPath = Join-Path $perfDir "PerfLogs\perf-latest.json"
    if (-not (Test-Path $latestPath)) {
        $latestPath = Join-Path $perfDir "perf-latest.json"
    }
    $hitchesPath = Join-Path $perfDir "PerfLogs\perf-hitches.jsonl"
    if (-not (Test-Path $hitchesPath)) {
        $hitchesPath = Join-Path $perfDir "perf-hitches.jsonl"
    }

    if (-not (Test-Path $latestPath)) {
        Write-Warning "No perf-latest.json found yet. Open Immersive mode in VisionSpotify for ~2 seconds first."
        return
    }

    $snap = (Get-Content -Raw $latestPath) | ConvertFrom-Json
    $ts = Get-Date -Format "HH:mm:ss"

    if ($Watch) { Clear-Host }
    Write-Host "========================================================================" -ForegroundColor DarkCyan
    Write-Host (" VisionSpotify Live Profiler Sync  |  Synced @ {0}  |  Session {1}" -f $ts, $snap.session) -ForegroundColor Cyan
    Write-Host "========================================================================" -ForegroundColor DarkCyan
    Write-Host (" Frame Pacing : {0,5:N1} fps | avg {1,5:N2} ms | p95 {2,5:N2} ms | worst {3,5:N1} ms | hitches/min: {4}" -f `
        $snap.fps, $snap.avgFrameMs, $snap.p95FrameMs, $snap.worstFrameMs, $snap.hitchesLastMinute) -ForegroundColor $(if ($snap.hitchesLastMinute -gt 0) { "Yellow" } else { "Green" })

    if ($snap.system) {
        Write-Host (" System       : RAM {0,5:N1} MB | CPU {1,5:N1}% | Thermal: {2}" -f `
            $snap.system.memoryMB, $snap.system.cpuUsagePct, $snap.system.thermal) -ForegroundColor Gray
    }

    if ($snap.metal -and $snap.metal.active) {
        $m = $snap.metal
        Write-Host (" Metal GPU    : {0} ({1}) | {2} pts ({3}k tris) | {4} disp/s | {5} skips" -f `
            $m.device, $m.mode, $m.particles, [int]($m.triangles / 1000), $m.dispatchesPerSec, $m.skippedFrames) -ForegroundColor Cyan
        Write-Host ("   Mesh.replace: avg {0,5:N2} ms | max {1,5:N2} ms" -f $m.replaceAvgMs, $m.replaceMaxMs)
        Write-Host ("   Metal encode: avg {0,5:N2} ms | max {1,5:N2} ms" -f $m.encodeAvgMs, $m.encodeMaxMs)
        Write-Host ("   GPU shader  : avg {0,5:N2} ms | max {1,5:N2} ms" -f $m.gpuAvgMs, $m.gpuMaxMs)
    }

    if ($snap.sections -and $snap.sections.Count -gt 0) {
        Write-Host ""
        Write-Host " Main-Thread Sections (last second, sorted by max ms):" -ForegroundColor White
        foreach ($sec in ($snap.sections | Select-Object -First 10)) {
            $color = if ($sec.maxMs -ge 12) { "Red" } elseif ($sec.maxMs -ge 4) { "Yellow" } else { "Gray" }
            Write-Host ("   {0,-38} x{1,-4} avg {2,6:N2} ms  max {3,6:N2} ms" -f $sec.name, $sec.calls, $sec.avgMs, $sec.maxMs) -ForegroundColor $color
        }
    }

    if (Test-Path $hitchesPath) {
        $hitchLines = Get-Content $hitchesPath | Where-Object { $_ -match '"type":"hitch"' } | Select-Object -Last 8
        if ($hitchLines) {
            Write-Host ""
            Write-Host " Recent Hitch Forensics (saved to .perf/PerfLogs/perf-hitches.jsonl):" -ForegroundColor Yellow
            foreach ($line in $hitchLines) {
                $h = $line | ConvertFrom-Json
                Write-Host ("   t={0,6:N1}s | frame {1,5:N1}ms | mainBlocked {2,5:N1}ms in [{3}] | last: {4} ({5}ms) {6}" -f `
                    $h.tSec, $h.frameMs, $h.mainBlockedMs, $h.blockedIn, $h.lastSection, $h.lastSectionMs, $h.recentMark) -ForegroundColor $(if ($h.mainBlockedMs -gt 0) { "Red" } else { "DarkYellow" })
            }
        }
    }
    Write-Host ""
    Write-Host (" Local files  : {0}" -f $perfDir) -ForegroundColor DarkGray
}

$resolvedBundleId = Resolve-VisionSpotifyBundleId -ExplicitId $BundleId
if (-not $resolvedBundleId) { exit 1 }
Write-Host "Resolved VisionSpotify bundle ID: $resolvedBundleId" -ForegroundColor DarkGray

if ($Watch) {
    while ($true) {
        Pull-And-Render -AppBundleId $resolvedBundleId
        Start-Sleep -Seconds $Interval
    }
} else {
    Pull-And-Render -AppBundleId $resolvedBundleId
}
