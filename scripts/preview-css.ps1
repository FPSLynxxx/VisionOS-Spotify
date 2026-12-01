<#
.SYNOPSIS
    Local live-reload HTTP server for testing VisionSpotify's Resources\liquid-glass.css
    directly inside Chrome/Edge on https://open.spotify.com at 1280x800 before building for Vision Pro.

.EXAMPLE
    .\scripts\preview-css.ps1
#>

param(
    [int]$Port = 8765
)

$ErrorActionPreference = "Stop"
$ProjectDir = Split-Path -Parent $PSScriptRoot
$CssPath = Join-Path $ProjectDir "Resources\liquid-glass.css"
$PreviewHtmlPath = Join-Path $PSScriptRoot "preview.html"

if (-not (Test-Path $CssPath)) {
    Write-Error "Could not find $CssPath"
    exit 1
}

$listener = New-Object System.Net.HttpListener
$prefix = "http://127.0.0.1:$Port/"
$listener.Prefixes.Add($prefix)
$listener.Start()

Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host " VisionSpotify Live CSS Preview Server running on $prefix" -ForegroundColor Green
Write-Host " Watching: $CssPath" -ForegroundColor Gray
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "1. Interactive 4-mode visionOS UI Preview: http://127.0.0.1:$Port/preview" -ForegroundColor Green
Write-Host "2. Live CSS on real open.spotify.com -> F12 Console:" -ForegroundColor Yellow
Write-Host "   fetch('http://127.0.0.1:$Port/inject.js').then(r=>r.text()).then(eval)" -ForegroundColor White
Write-Host ""
Write-Host "Press Ctrl+C to stop." -ForegroundColor DarkGray

$injectJs = @"
(function() {
    if (window.__visionPreviewTimer) clearInterval(window.__visionPreviewTimer);

    document.documentElement.setAttribute('data-vision-glass', 'true');

    // Simulated visionOS pass-through backdrop behind the glass (preview only)
    let bg = document.getElementById('vision-preview-bg');
    if (!bg) {
        bg = document.createElement('style');
        bg.id = 'vision-preview-bg';
        bg.textContent = 'html[data-vision-glass="true"] { background: radial-gradient(circle at 25% 20%, #2b3a4a 0%, #161d26 55%, #0c1016 100%) !important; }';
        document.head.appendChild(bg);
    }

    let lastCss = '';
    async function refreshCss() {
        try {
            const res = await fetch('http://127.0.0.1:$Port/liquid-glass.css?t=' + Date.now(), { cache: 'no-store' });
            const css = await res.text();
            if (css === lastCss) return;
            lastCss = css;
            let style = document.getElementById('vision-spotify-style');
            if (!style) {
                style = document.createElement('style');
                style.id = 'vision-spotify-style';
                document.head.appendChild(style);
            }
            style.textContent = css;
            console.log('[VisionSpotify Preview] Reloaded liquid-glass.css (' + css.length + ' bytes)');
        } catch (e) {
            // Server stopped
        }
    }

    refreshCss();
    window.__visionPreviewTimer = setInterval(refreshCss, 1500);
    console.log('[VisionSpotify Preview] Live CSS reload active!');
})();
"@

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $req = $ctx.Request
        $res = $ctx.Response

        $res.Headers.Add("Access-Control-Allow-Origin", "*")
        $res.Headers.Add("Access-Control-Allow-Methods", "GET, OPTIONS")
        $res.Headers.Add("Cache-Control", "no-store, no-cache, must-revalidate")

        if ($req.HttpMethod -eq "OPTIONS") {
            $res.StatusCode = 204
            $res.Close()
            continue
        }

        switch ($req.Url.AbsolutePath) {
            "/" {
                $content = Get-Content -Path $PreviewHtmlPath -Raw -Encoding UTF8
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($content)
                $res.ContentType = "text/html; charset=utf-8"
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "/preview" {
                $content = Get-Content -Path $PreviewHtmlPath -Raw -Encoding UTF8
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($content)
                $res.ContentType = "text/html; charset=utf-8"
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "/liquid-glass.css" {
                $content = Get-Content -Path $CssPath -Raw -Encoding UTF8
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($content)
                $res.ContentType = "text/css; charset=utf-8"
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            "/inject.js" {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($injectJs)
                $res.ContentType = "application/javascript; charset=utf-8"
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
            }
            default {
                $msg = [System.Text.Encoding]::UTF8.GetBytes("VisionSpotify Preview Server: use /liquid-glass.css or /inject.js")
                $res.ContentType = "text/plain"
                $res.ContentLength64 = $msg.Length
                $res.OutputStream.Write($msg, 0, $msg.Length)
            }
        }
        $res.Close()
    }
} finally {
    $listener.Stop()
}
