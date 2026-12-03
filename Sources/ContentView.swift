import SwiftUI

struct ContentView: View {
    @ObservedObject var model: SpotifyWebViewModel
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.openWindow) private var openWindow
    @State private var showClearSessionAlert = false
    @State private var showVolumePopover = false
    @State private var showQueuePopover = false
    @State private var showDevicePopover = false

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    /// Spotify's page stays mounted (audio, scraping) but is only visible when it is the active surface.
    private var hideWebView: Bool {
        model.isImmersiveOpen || model.isMiniPlayer || model.isCoverflowMode || model.isLyricsMode || !model.showsWebSurface
    }

    private var isLibraryGrid: Bool {
        !model.showsWebSurface && !model.isCoverflowMode && !model.isLyricsMode && !model.isSearchMode && model.activeArtistHref == nil && model.libraryDetail == nil
    }

    var body: some View {
        ZStack {
            // Keep WKWebView mounted at full desktop 1280×800 while hidden so Spotify never collapses its
            // Connect/Play/Lyrics bar in Mini Player, and disable glassBackgroundEffect while hidden so
            // visionOS never composites a competing glass layer behind MiniPlayerView on sleep/wake.
            Color.clear
                .overlay {
                    SpotifyWebView(model: model, isPrimaryHost: true)
                        .frame(
                            width: hideWebView ? SpotifyWebViewModel.fullWindowSize.width : nil,
                            height: hideWebView ? SpotifyWebViewModel.fullWindowSize.height : nil
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
                        .glassBackgroundEffect(
                            in: RoundedRectangle(cornerRadius: 34, style: .continuous),
                            displayMode: (model.isFrameless || hideWebView) ? .never : .always
                        )
                        // Keep hidden WKWebView above WebKit's <0.01 occlusion threshold so React Router,
                        // Search results, and virtualized tracklists stay live without opening Browser View.
                        .opacity(hideWebView ? (model.isFrameless ? 0.002 : 0.015) : 1.0)
                        .allowsHitTesting(!hideWebView)
                }
                .clipped()

            // Keep the active native surface mounted (never replace with EmptyView() during ImmersiveSpace!)
            // so visionOS never culls or freezes the `.plain` window's Liquid Glass backing layer when exiting
            // Immersive back into Mini Player or waking from sleep.
            Group {
                if model.isMiniPlayer {
                    MiniPlayerView(model: model)
                } else if model.isCoverflowMode {
                    CoverflowView(model: model)
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                } else if model.isLyricsMode {
                    LyricsView(model: model)
                        .transition(.opacity)
                } else if model.activeArtistHref != nil && !model.showsWebSurface {
                    ArtistView(model: model)
                        .transition(.opacity)
                } else if model.isSearchMode && !model.showsWebSurface {
                    SearchView(model: model)
                        .transition(.opacity)
                } else if !model.showsWebSurface {
                    LibraryView(model: model)
                        .transition(.opacity)
                }
            }
            .opacity(model.isImmersiveOpen ? 0 : 1)
            .allowsHitTesting(!model.isImmersiveOpen)
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if model.isLoading && !hideWebView {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(spotifyGreen)
                        .padding(.horizontal, 36)
                        .padding(.top, 4)
                }

                // Native Offline / Auth Expiry Banner
                if !model.isImmersiveOpen && (model.isOffline || !model.playback.isLoggedIn) {
                    HStack(spacing: 12) {
                        Image(systemName: model.isOffline ? "wifi.slash" : "person.crop.circle.badge.exclamationmark")
                            .foregroundStyle(model.isOffline ? Color.orange : Color.yellow)
                        Text(model.isOffline ? "No Internet Connection — Waiting for Wi-Fi" : "Spotify Session Signed Out")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Button {
                            if model.isOffline {
                                model.reload()
                            } else {
                                model.showSpotifyWeb = true
                            }
                        } label: {
                            Text(model.isOffline ? "Retry" : "Sign In")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(spotifyGreen))
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .glassBackgroundEffect(in: Capsule())
                    .padding(.horizontal, 28)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
        }
        .persistentSystemOverlays(model.isImmersiveOpen ? .hidden : .automatic)
        // MARK: - Apple Music visionOS Left Floating Capsule Icon Rail (HIG 52pt targets, 62pt spacing)
        .ornament(
            visibility: model.isMiniPlayer || model.isImmersiveOpen ? .hidden : .visible,
            attachmentAnchor: .scene(.leading),
            contentAlignment: .trailing
        ) {
            VStack(spacing: 10) {
                railIconButton(
                    icon: "house.fill",
                    isSelected: isLibraryGrid,
                    help: "Home (⌘1)"
                ) {
                    model.goHome()
                }
                .keyboardShortcut("1", modifiers: .command)

                railIconButton(
                    icon: "heart.fill",
                    isSelected: !model.showsWebSurface && !model.isCoverflowMode && !model.isLyricsMode && !model.isSearchMode
                        && model.libraryDetail?.href == SpotifyWebViewModel.likedSongsItem.href,
                    help: "Liked Songs (⌘3)"
                ) {
                    model.openLikedSongs()
                }
                .keyboardShortcut("3", modifiers: .command)

                railIconButton(
                    icon: "rectangle.stack.fill",
                    isSelected: model.isCoverflowMode,
                    help: "3D Coverflow (⌘4)"
                ) {
                    model.toggleCoverflow()
                }
                .keyboardShortcut("4", modifiers: .command)

                railIconButton(
                    icon: "visionpro",
                    isSelected: model.isImmersiveOpen,
                    help: model.isImmersiveOpen ? "Exit Immersive (⌘I)" : "Immersive (⌘I)"
                ) {
                    model.toggleImmersive(open: openImmersiveSpace, dismiss: dismissImmersiveSpace)
                }
                .keyboardShortcut("i", modifiers: .command)

                railIconButton(
                    icon: "pip.enter",
                    isSelected: false,
                    help: "Mini Player (⌘M)"
                ) {
                    model.toggleMiniPlayer()
                }
                .keyboardShortcut("m", modifiers: .command)

                railIconButton(
                    icon: "magnifyingglass",
                    isSelected: model.isSearchMode && !model.showsWebSurface && !model.isCoverflowMode && !model.isLyricsMode,
                    help: "Search (⌘F)"
                ) {
                    model.openSearch()
                }
                .keyboardShortcut("f", modifiers: .command)

                railIconButton(
                    icon: "globe",
                    isSelected: model.showSpotifyWeb,
                    help: model.showSpotifyWeb ? "Back to Library" : "Open Spotify Web Page"
                ) {
                    model.toggleSpotifyWeb()
                }

                railIconButton(
                    icon: model.isFrameless ? "rectangle.dashed" : "rectangle.inset.filled",
                    isSelected: model.isFrameless,
                    help: model.isFrameless ? "Show Glass Background (⌘B)" : "Remove Background — Elements Only (⌘B)"
                ) {
                    model.toggleFrameless()
                }
                .keyboardShortcut("b", modifiers: .command)
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 10)
            .glassBackgroundEffect(in: Capsule(), displayMode: model.isFrameless ? .never : .always)
            .padding(.trailing, 22)
        }
        // MARK: - Exact Apple Music visionOS Bottom Floating Capsule Bar (HIG 48-52pt targets)
        .ornament(
            visibility: model.isMiniPlayer || model.isImmersiveOpen ? .hidden : .visible,
            attachmentAnchor: .scene(.bottom),
            contentAlignment: .top
        ) {
            HStack(spacing: 16) {
                // Left Transport: Prev / Play-Pause / Next
                HStack(spacing: 8) {
                    Button {
                        model.previousTrack()
                    } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 48, height: 48)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])

                    Button {
                        model.togglePlayPause()
                    } label: {
                        Group {
                            if model.isStartingPlayback && !model.isPlaying {
                                ProgressView()
                                    .tint(.white)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 22, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 52, height: 52)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .keyboardShortcut("p", modifiers: [.command, .shift])

                    Button {
                        model.nextTrack()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 48, height: 48)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                }

                // Center Recessed Now-Playing Capsule (roomy text padding + 40pt controls)
                VStack(spacing: 6) {
                    HStack(spacing: 12) {
                        Button {
                            model.toggleMiniPlayer()
                        } label: {
                            HStack(spacing: 12) {
                                Group {
                                    if let artwork = model.artworkImage {
                                        Image(uiImage: artwork)
                                            .resizable()
                                            .scaledToFill()
                                    } else {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(.white.opacity(0.12))
                                            Image(systemName: "music.note")
                                                .font(.caption)
                                                .foregroundStyle(spotifyGreen)
                                        }
                                    }
                                }
                                .frame(width: 42, height: 42)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(model.playback.title.isEmpty ? "Not Playing" : model.playback.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(model.playback.artist.isEmpty ? "Spotify" : model.playback.artist)
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.70))
                                        .lineLimit(1)
                                }
                                .frame(width: 195, alignment: .leading)
                                .padding(.trailing, 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .help("Open Mini Player")

                        Button {
                            model.toggleShuffle()
                        } label: {
                            Image(systemName: "shuffle")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(model.playback.isShuffled ? spotifyGreen : Color.white.opacity(0.78))
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)

                        Menu {
                            Section("Navigation") {
                                Button {
                                    model.goBack()
                                } label: {
                                    Label("Back", systemImage: "chevron.left")
                                }
                                .disabled(!model.canGoBack)
                                .keyboardShortcut("[", modifiers: .command)

                                Button {
                                    model.goForward()
                                } label: {
                                    Label("Forward", systemImage: "chevron.right")
                                }
                                .disabled(!model.canGoForward)
                                .keyboardShortcut("]", modifiers: .command)

                                Button {
                                    model.reload()
                                } label: {
                                    Label("Reload Spotify", systemImage: "arrow.clockwise")
                                }
                                .keyboardShortcut("r", modifiers: .command)
                            }

                            Section("Playback") {
                                Button {
                                    model.toggleRepeat()
                                } label: {
                                    Label(
                                        "Repeat (\(model.playback.repeatMode.capitalized))",
                                        systemImage: model.playback.repeatMode == "track" ? "repeat.1" : "repeat"
                                    )
                                }

                                Button {
                                    model.toggleLike()
                                } label: {
                                    Label(
                                        model.playback.isLiked ? "Remove from Liked" : "Add to Liked",
                                        systemImage: model.playback.isLiked ? "checkmark.circle.fill" : "plus.circle"
                                    )
                                }

                                Menu {
                                    Button("Off") { model.setSleepTimer(minutes: nil) }
                                    Button("15 Minutes") { model.setSleepTimer(minutes: 15) }
                                    Button("30 Minutes") { model.setSleepTimer(minutes: 30) }
                                    Button("60 Minutes") { model.setSleepTimer(minutes: 60) }
                                } label: {
                                    Label(
                                        model.sleepTimerRemainingMinutes.map { "Sleep Timer (\($0)m)" } ?? "Sleep Timer",
                                        systemImage: "moon.zzz.fill"
                                    )
                                }
                                Button {
                                    model.skipBy(seconds: -15)
                                } label: {
                                    Label("Skip Back 15s", systemImage: "gobackward.15")
                                }

                                Button {
                                    model.skipBy(seconds: 15)
                                } label: {
                                    Label("Skip Forward 15s", systemImage: "goforward.15")
                                }
                            }

                            Section("Spatial Multi-Window") {
                                Button {
                                    openWindow(id: SpotifyWebViewModel.floatingMiniWindowID)
                                } label: {
                                    Label("Pop Out Mini Player", systemImage: "rectangle.on.rectangle")
                                }

                                Button {
                                    openWindow(id: SpotifyWebViewModel.floatingLyricsWindowID)
                                } label: {
                                    Label("Pop Out Floating Lyrics", systemImage: "quote.bubble")
                                }
                            }

                            Section("Eye-Tracking Zoom (\(model.zoomPercentageText))") {
                                Button { model.zoomIn() } label: { Label("Zoom In", systemImage: "plus.magnifyingglass") }
                                    .keyboardShortcut("=", modifiers: .command)
                                Button { model.zoomOut() } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                                    .keyboardShortcut("-", modifiers: .command)
                                Button { model.resetZoom() } label: { Label("Reset Zoom (100%)", systemImage: "1.magnifyingglass") }
                                    .keyboardShortcut("0", modifiers: .command)
                            }

                            Section("Appearance & Account") {
                                Button {
                                    model.toggleGlassMode()
                                } label: {
                                    Label(
                                        model.isGlassMode ? "Disable Liquid Glass" : "Enable Liquid Glass",
                                        systemImage: model.isGlassMode ? "sparkles.rectangle.stack.fill" : "sparkles.rectangle.stack"
                                    )
                                }
                                .keyboardShortcut("g", modifiers: .command)

                                Button(role: .destructive) {
                                    showClearSessionAlert = true
                                } label: {
                                    Label("Sign Out & Clear Cookies", systemImage: "rectangle.portrait.and.arrow.right")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }

                    // Thin Embedded Scrub Progress Bar
                    GeometryReader { geo in
                        let width = max(geo.size.width, 1)
                        let fillWidth = width * CGFloat(model.playback.progress)
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.2)).frame(height: 4)
                            Capsule().fill(.white.opacity(0.92)).frame(width: max(fillWidth, 4), height: 4)
                        }
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onEnded { value in
                                    model.seek(to: Double(value.location.x / width))
                                }
                        )
                    }
                    .frame(height: 14)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background {
                    if !model.isFrameless {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(.black.opacity(0.26))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                            }
                    }
                }

                // Right Controls: Lyrics, Queue, Coverflow, Audio/Connect, Volume (48pt targets)
                HStack(spacing: 6) {
                    Button {
                        model.toggleLyricsMode()
                    } label: {
                        Image(systemName: model.isLyricsMode ? "quote.bubble.fill" : "quote.bubble")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(
                                !model.playback.hasLyrics && !model.isLyricsMode
                                    ? Color.white.opacity(0.28)
                                    : (model.isLyricsMode ? spotifyGreen : Color.white.opacity(0.9))
                            )
                            .frame(width: 48, height: 48)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(!model.playback.hasLyrics && !model.isLyricsMode)
                    .keyboardShortcut("l", modifiers: .command)

                    Button {
                        showQueuePopover.toggle()
                    } label: {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(showQueuePopover ? spotifyGreen : Color.white.opacity(0.9))
                            .frame(width: 48, height: 48)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Playing Next Queue")
                    .popover(isPresented: $showQueuePopover) {
                        QueueView(model: model)
                    }

                    Button {
                        model.toggleCoverflow()
                    } label: {
                        Image(systemName: model.isCoverflowMode ? "rectangle.stack.fill" : "rectangle.stack")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(model.isCoverflowMode ? spotifyGreen : Color.white.opacity(0.9))
                            .frame(width: 48, height: 48)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)

                    Button {
                        showDevicePopover.toggle()
                    } label: {
                        Image(systemName: "hifispeaker.2")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(showDevicePopover ? spotifyGreen : Color.white.opacity(0.9))
                            .frame(width: 48, height: 48)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Spatial Audio & Spotify Connect Devices")
                    .popover(isPresented: $showDevicePopover) {
                        DevicePickerView(model: model)
                    }

                    Button {
                        showVolumePopover.toggle()
                    } label: {
                        Image(systemName: model.playback.volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 48, height: 48)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .popover(isPresented: $showVolumePopover) {
                        HStack(spacing: 14) {
                            Button {
                                model.toggleMute()
                            } label: {
                                Image(systemName: model.playback.volume <= 0.01 ? "speaker.slash.fill" : "speaker.fill")
                                    .frame(width: 40, height: 40)
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)

                            Slider(
                                value: Binding(
                                    get: { model.playback.volume },
                                    set: { model.setVolume(to: $0) }
                                ),
                                in: 0...1
                            )
                            .frame(width: 180)

                            Image(systemName: "speaker.wave.3.fill")
                                .font(.caption)
                        }
                        .padding(18)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .glassBackgroundEffect(in: Capsule(), displayMode: model.isFrameless ? .never : .always)
            .padding(.top, 18)
        }
        .onAppear {
            model.isMainWindowMounted = true
            if model.isMiniPlayer {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    model.reconcileMainWindowVisibilityAndGeometry(force: false)
                }
            }
        }
        .onDisappear {
            model.isMainWindowMounted = false
        }
        .alert("Sign Out & Clear Session?", isPresented: $showClearSessionAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Session", role: .destructive) {
                model.clearSession()
            }
        } message: {
            Text("This clears all Spotify cookies and cached web data, then reloads the sign-in screen.")
        }
    }

    private func railIconButton(icon: String, isSelected: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.78))
                .frame(width: 52, height: 52)
                .background {
                    if isSelected {
                        Circle().fill(.white.opacity(0.24))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .help(help)
    }
}
