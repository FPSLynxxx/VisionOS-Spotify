import SwiftUI

struct ContentView: View {
    @StateObject private var model = SpotifyWebViewModel()
    @State private var showClearSessionAlert = false
    @State private var showVolumePopover = false

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    private var hideWebView: Bool {
        model.isMiniPlayer || model.isCoverflowMode
    }

    var body: some View {
        ZStack {
            // Keep WKWebView mounted so audio & MediaBridge stay active seamlessly in Mini Player & Coverflow.
            SpotifyWebView(model: model)
                .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
                .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 34, style: .continuous))
                .opacity(hideWebView ? 0.001 : 1.0)
                .allowsHitTesting(!hideWebView)

            if model.isMiniPlayer {
                MiniPlayerView(model: model)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else if model.isCoverflowMode {
                CoverflowView(model: model)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .overlay(alignment: .top) {
            if model.isLoading && !hideWebView {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(spotifyGreen)
                    .padding(.horizontal, 36)
                    .padding(.top, 4)
            }
        }
        // MARK: - Apple Music visionOS Left Floating Capsule Icon Rail (matches Image 1!)
        .ornament(
            visibility: model.isMiniPlayer ? .hidden : .visible,
            attachmentAnchor: .scene(.leading)
        ) {
            VStack(spacing: 6) {
                railIconButton(
                    icon: "house.fill",
                    isSelected: model.activeTab == .home && !model.isCoverflowMode && !model.isLyricsMode,
                    help: "Home (⌘1)"
                ) {
                    model.goHome()
                }
                .keyboardShortcut("1", modifiers: .command)

                railIconButton(
                    icon: "square.grid.2x2.fill",
                    isSelected: model.activeTab == .library && !model.isCoverflowMode && !model.isLyricsMode,
                    help: "Playlists & Library (⌘2)"
                ) {
                    model.openLibrary()
                }
                .keyboardShortcut("2", modifiers: .command)

                railIconButton(
                    icon: "heart.fill",
                    isSelected: model.activeTab == .liked && !model.isCoverflowMode && !model.isLyricsMode,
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
                    icon: "pip.enter",
                    isSelected: false,
                    help: "Mini Player (⌘M)"
                ) {
                    model.toggleMiniPlayer()
                }
                .keyboardShortcut("m", modifiers: .command)

                railIconButton(
                    icon: "magnifyingglass",
                    isSelected: model.activeTab == .search && !model.isCoverflowMode && !model.isLyricsMode,
                    help: "Search (⌘F)"
                ) {
                    model.openSearch()
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 8)
            .glassBackgroundEffect(in: Capsule())
        }
        // MARK: - Exact Apple Music visionOS Bottom Floating Capsule Bar (matches Image 1 & Image 2!)
        .ornament(
            visibility: model.isMiniPlayer ? .hidden : .visible,
            attachmentAnchor: .scene(.bottom)
        ) {
            HStack(spacing: 12) {
                // Left Transport: Prev / Play-Pause / Next
                HStack(spacing: 4) {
                    Button {
                        model.previousTrack()
                    } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 42, height: 42)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])

                    Button {
                        model.togglePlayPause()
                    } label: {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .keyboardShortcut("p", modifiers: [.command, .shift])

                    Button {
                        model.nextTrack()
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 42, height: 42)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                }

                // Center Recessed Now-Playing Capsule (with embedded progress bar + menu)
                VStack(spacing: 4) {
                    HStack(spacing: 10) {
                        Button {
                            model.toggleMiniPlayer()
                        } label: {
                            HStack(spacing: 10) {
                                Group {
                                    if let artwork = model.artworkImage {
                                        Image(uiImage: artwork)
                                            .resizable()
                                            .scaledToFill()
                                    } else {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .fill(.white.opacity(0.12))
                                            Image(systemName: "music.note")
                                                .font(.caption)
                                                .foregroundStyle(spotifyGreen)
                                        }
                                    }
                                }
                                .frame(width: 36, height: 36)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(model.playback.title.isEmpty ? "Not Playing" : model.playback.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(model.playback.artist.isEmpty ? "Spotify" : model.playback.artist)
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.68))
                                        .lineLimit(1)
                                }
                                .frame(width: 170, alignment: .leading)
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
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(model.playback.isShuffled ? spotifyGreen : Color.white.opacity(0.75))
                                .frame(width: 32, height: 32)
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
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 32, height: 32)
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
                            Capsule().fill(.white.opacity(0.2)).frame(height: 3)
                            Capsule().fill(.white.opacity(0.9)).frame(width: max(fillWidth, 3), height: 3)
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
                    .frame(height: 10)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.black.opacity(0.26))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                        }
                }

                // Right Controls: Lyrics, Coverflow, Volume Popover
                HStack(spacing: 4) {
                    Button {
                        model.toggleLyricsMode()
                    } label: {
                        Image(systemName: model.isLyricsMode ? "quote.bubble.fill" : "quote.bubble")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(
                                !model.playback.hasLyrics && !model.isLyricsMode
                                    ? Color.white.opacity(0.28)
                                    : (model.isLyricsMode ? spotifyGreen : Color.white.opacity(0.88))
                            )
                            .frame(width: 42, height: 42)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(!model.playback.hasLyrics && !model.isLyricsMode)
                    .keyboardShortcut("l", modifiers: .command)

                    Button {
                        model.toggleCoverflow()
                    } label: {
                        Image(systemName: model.isCoverflowMode ? "rectangle.stack.fill" : "rectangle.stack")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(model.isCoverflowMode ? spotifyGreen : Color.white.opacity(0.88))
                            .frame(width: 42, height: 42)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)

                    Button {
                        showVolumePopover.toggle()
                    } label: {
                        Image(systemName: model.playback.volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 42, height: 42)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .popover(isPresented: $showVolumePopover) {
                        HStack(spacing: 12) {
                            Button {
                                model.toggleMute()
                            } label: {
                                Image(systemName: model.playback.volume <= 0.01 ? "speaker.slash.fill" : "speaker.fill")
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)

                            Slider(
                                value: Binding(
                                    get: { model.playback.volume },
                                    set: { model.setVolume(to: $0) }
                                ),
                                in: 0...1
                            )
                            .frame(width: 160)

                            Image(systemName: "speaker.wave.3.fill")
                                .font(.caption)
                        }
                        .padding(16)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .glassBackgroundEffect(in: Capsule())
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
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.75))
                .frame(width: 44, height: 44)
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
