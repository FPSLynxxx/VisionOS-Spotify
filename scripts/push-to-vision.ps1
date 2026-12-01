<#
.SYNOPSIS
    Pairs with Apple Vision Pro over local Wi-Fi and pushes a signed .ipa using pymobiledevice3.

.EXAMPLE
    .\scripts\push-to-vision.ps1 -Action setup
    .\scripts\push-to-vision.ps1 -Action pair
    .\scripts\push-to-vision.ps1 -Action tunnel
    .\scripts\push-to-vision.ps1 -Action install -IpaPath .\VisionSpotify-signed.ipa
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("setup", "pair", "tunnel", "install", "logs")]
    [string]$Action,

    [Parameter(Mandatory = $false)]
    [string]$IpaPath
)

$ErrorActionPreference = "Stop"

function Ensure-PyMobileDevice3 {
    if (-not (Get-Command pymobiledevice3 -ErrorAction SilentlyContinue)) {
        Write-Host "pymobiledevice3 not found in PATH. Run '.\scripts\push-to-vision.ps1 -Action setup' first." -ForegroundColor Yellow
        exit 1
    }
}

switch ($Action) {
    "setup" {
        if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
            Write-Host "Installing uv..." -ForegroundColor Cyan
            irm https://astral.sh/uv/install.ps1 | iex
            $env:Path = "$env:USERPROFILE\.local\bin;$env:Path"
        }
        Write-Host "Installing / upgrading pymobiledevice3..." -ForegroundColor Cyan
        uv tool install --managed-python --upgrade pymobiledevice3
        Write-Host "Done! Open a new Administrator PowerShell if 'pymobiledevice3' is not yet in PATH." -ForegroundColor Green
    }

    "pair" {
        Ensure-PyMobileDevice3
        Write-Host "On your Vision Pro: open Settings > General > Remote Devices and leave it open." -ForegroundColor Cyan
        Write-Host "Make sure this PC and the Vision Pro are on the same Wi-Fi network (VPNs off)." -ForegroundColor Cyan
        pymobiledevice3 remote pair
    }

    "tunnel" {
        Ensure-PyMobileDevice3
        Write-Host "Starting pymobiledevice3 remote tunneld (requires Administrator PowerShell)..." -ForegroundColor Cyan
        Write-Host "Keep this window open while pushing apps." -ForegroundColor Yellow
        pymobiledevice3 remote tunneld
    }

    "install" {
        Ensure-PyMobileDevice3
        if (-not $IpaPath -or -not (Test-Path $IpaPath)) {
            Write-Error "Provide a valid -IpaPath to your signed .ipa (e.g. -IpaPath .\VisionSpotify-signed.ipa)."
            exit 1
        }
        Write-Host "Installing $IpaPath onto Vision Pro..." -ForegroundColor Cyan
        pymobiledevice3 apps install $IpaPath
        Write-Host "Installed! On Vision Pro: Settings > General > VPN & Device Management -> Trust your Apple ID." -ForegroundColor Green
    }

    "logs" {
        Ensure-PyMobileDevice3
        pymobiledevice3 syslog live
    }
}
