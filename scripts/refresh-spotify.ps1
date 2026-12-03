<#
.SYNOPSIS
    Automatically re-signs VisionSpotify-unsigned.ipa and pushes it to Apple Vision Pro over Wi-Fi.
    Designed to run silently via Windows Task Scheduler every 2 hours:
      - Does nothing until 5 days have elapsed since the last refresh (unless -Force is passed).
      - Checks if the Vision Pro is awake on Wi-Fi before signing/pushing.

.EXAMPLE
    .\scripts\refresh-spotify.ps1         # Smart auto-refresh (only if >= 5 days old & headset awake)
    .\scripts\refresh-spotify.ps1 -Force  # Force immediate re-sign & Wi-Fi push
#>

[CmdletBinding()]
param(
    [switch]$Force,
    [int]$MinDaysBetweenRefreshes = 5,
    [string]$UnsignedIpa = "$env:USERPROFILE\Music\VisionSpotify-unsigned.ipa",
    [string]$SignedIpa = "$env:USERPROFILE\Music\VisionSpotify-signed.ipa",
    [string]$PlumesignExe = "$env:USERPROFILE\projects\impactor-udid\target\debug\plumesign.exe"
)

$ErrorActionPreference = "Stop"

$ProjectDir = Split-Path -Parent $PSScriptRoot
$StampFile = Join-Path $ProjectDir ".last-refresh.txt"
$LogFile = Join-Path $ProjectDir "refresh.log"

# Ensure uv tools (pymobiledevice3) are on PATH when run from Task Scheduler.
$uvBin = Join-Path $env:USERPROFILE ".local\bin"
if (Test-Path $uvBin) {
    $env:Path = "$uvBin;$env:Path"
}

function Write-Log([string]$Message) {
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$ts] $Message"
    Write-Host $line
    Add-Content -Path $LogFile -Value $line
}

if (-not (Test-Path $UnsignedIpa)) {
    Write-Log "ERROR: Unsigned IPA not found at $UnsignedIpa"
    exit 1
}

if (-not (Test-Path $PlumesignExe)) {
    Write-Log "ERROR: plumesign.exe not found at $PlumesignExe"
    exit 1
}

if (-not $Force -and (Test-Path $StampFile)) {
    $raw = (Get-Content $StampFile -Raw).Trim()
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParse($raw, [ref]$parsed)) {
        $ageDays = ((Get-Date) - $parsed).TotalDays
        if ($ageDays -lt $MinDaysBetweenRefreshes) {
            # Quietly skip until refresh window opens.
            exit 0
        }
    }
}

Write-Log "Refresh due (Force=$Force). Checking if Apple Vision Pro is awake on Wi-Fi..."

$ErrorActionPreference = "Continue"

$null = & pymobiledevice3 lockdown info --remotepairing 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Log "Vision Pro not reachable on Wi-Fi right now (probably asleep). Will retry next check."
    exit 0
}

Write-Log "Vision Pro reachable! Re-signing $UnsignedIpa with plumesign..."
$null = & $PlumesignExe sign --apple-id -p $UnsignedIpa -o $SignedIpa 2>&1
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $SignedIpa)) {
    Write-Log "ERROR: plumesign failed with exit code $LASTEXITCODE."
    exit 1
}

Write-Log "Closing running VisionSpotify process on Vision Pro (keeps login & data)..."
$null = & pymobiledevice3 developer dvt pkill VisionSpotify --remotepairing 2>&1
Start-Sleep -Seconds 1

Write-Log "Pushing $SignedIpa to Vision Pro over Wi-Fi..."
$installOut = & pymobiledevice3 apps install --remotepairing $SignedIpa 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Log "ERROR: pymobiledevice3 install failed (exit $LASTEXITCODE): $($installOut | Select-Object -Last 3)"
    exit 1
}

(Get-Date).ToString("o") | Set-Content -Path $StampFile -NoNewline
Write-Log "SUCCESS: VisionSpotify re-signed and refreshed on Apple Vision Pro!"
