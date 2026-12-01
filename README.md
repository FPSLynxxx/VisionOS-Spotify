# VisionSpotify

A lightweight native **visionOS** SwiftUI `WKWebView` wrapper for `open.spotify.com`, designed to be built for free via GitHub Actions and pushed locally from Windows over Wi-Fi without a Mac, $99 Apple Developer account, or $299 Developer Strap.

## Features
- **Desktop Spotify Web Player:** Forces `WKWebpagePreferences.ContentMode.desktop` and a macOS Safari User-Agent so Spotify serves the full web player.
- **Native visionOS Glass Ornament:** Floating bottom navigation bar (Back, Forward, Reload/Stop, Home).
- **OAuth Popup Support:** Redirects `target="_blank"` login flows (Google/Apple/Facebook) inside the same window.
- **Persistent Login & Background Audio:** Uses `WKWebsiteDataStore.default()`, `UIBackgroundModes = audio`, and `AVAudioSession(.playback)`.

---

## End-to-End Workflow (Windows, Free Apple ID)

### 1. Build the Unsigned `.ipa` (Free GitHub Actions)
1. Push this folder to a GitHub repository.
2. Open the **Actions** tab and wait for **Build Unsigned visionOS IPA** to finish.
3. Download the **`VisionSpotify-unsigned-ipa`** artifact and unzip `VisionSpotify-unsigned.ipa`.

### 2. Sign with a Free Burner Apple ID (Sideloadly)
1. Install classic (non-Microsoft Store) **iTunes** & **iCloud** for Windows, plus **Sideloadly**.
2. Drag `VisionSpotify-unsigned.ipa` into Sideloadly.
3. Enter your **burner free Apple ID** and export the signed `.ipa` *(or push directly if Sideloadly detects your headset)*.

### 3. Push Locally Over Wi-Fi (`pymobiledevice3`)
Run these in **Administrator PowerShell** from this project folder:

```powershell
# One-time tool install
.\scripts\push-to-vision.ps1 -Action setup

# One-time Wi-Fi PIN pairing (keep Vision Pro on Settings > General > Remote Devices)
.\scripts\push-to-vision.ps1 -Action pair

# Enable Settings > Privacy & Security > Developer Mode on Vision Pro and reboot

# Terminal 1 (keep open): start the wireless tunnel
.\scripts\push-to-vision.ps1 -Action tunnel

# Terminal 2: push the signed .ipa
.\scripts\push-to-vision.ps1 -Action install -IpaPath .\VisionSpotify-signed.ipa
```

### 4. Trust on Vision Pro
Open **Settings > General > VPN & Device Management**, tap your burner Apple ID, and tap **Trust**.

> **Note:** Free Apple ID signatures expire every **7 days**—just re-sign in Sideloadly and re-run the `install` command to refresh.
