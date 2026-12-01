import SwiftUI

struct ContentView: View {
    @StateObject private var model = SpotifyWebViewModel()
    @State private var showClearSessionAlert = false

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    var body: some View {
        ZStack {
            // Keep WKWebView mounted so audio & MediaBridge stay active seamlessly in Mini Player mode.
            SpotifyWebView(model: model)
                .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
                .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 32, style: .continuous))
                .opacity(model.isMiniPlayer ? 0.001 : 1.0)
                .allowsHitTesting(!model.isMiniPlayer)

            if model.isMiniPlayer {
                MiniPlayerView(model: model)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .overlay(alignment: .top) {
            if model.isLoading && !model.isMiniPlayer {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(spotifyGreen)
                    .padding(.horizontal, 36)
                    .padding(.top, 4)
            }
        }
        // MARK: - Native visionOS Left Floating Tab Rail (Apple Music style)
        .ornament(
            visibility: model.isMiniPlayer ? .hidden : .visible,
            attachmentAnchor: .scene(.leading)
        ) {
            VStack(spacing: 8) {
                tabButton(
                    title: "Home",
                    icon: "house.fill",
                    isSelected: model.activeTab == .home && !model.isLyricsMode
                ) {
                    model.goHome()
                }
                .keyboardShortcut("1", modifiers: .command)

                tabButton(
                    title: "Search",
                    icon: "magnifyingglass",
                    isSelected: model.activeTab == .search && !model.isLyricsMode
                ) {
                    model.openSearch()
                }
                .keyboardShortcut("f", modifiers: .command)

                tabButton(
                    title: "Library",
                    icon: "square.stack.fill",
                    isSelected: model.activeTab == .library && !model.isLyricsMode
                ) {
                    model.openLibrary()
                }
                .keyboardShortcut("2", modifiers: .command)

                tabButton(
                    title: "Liked",
                    icon: "heart.fill",
                    isSelected: model.activeTab == .liked && !model.isLyricsMode
                ) {
                    model.openLikedSongs()
                }
                .keyboardShortcut("3", modifiers: .command)

                Divider()
                    .frame(width: 34)
                    .padding(.vertical, 4)

                tabButton(
                    title: "Lyrics",
                    icon: model.isLyricsMode ? "quote.bubble.fill" : "quote.bubble",
                    isSelected: model.isLyricsMode
                ) {
                    model.toggleLyricsMode()
                }
                .disabled(!model.playback.hasLyrics && !model.isLyricsMode)
                .opacity(!model.playback.hasLyrics && !model.isLyricsMode ? 0.35 : 1.0)
                .keyboardShortcut("l", modifiers: .command)

                tabButton(
                    title: "Mini",
                    icon: "pip.enter",
                    isSelected: false
                ) {
                    model.toggleMiniPlayer()
                }
                .keyboardShortcut("m", modifiers: .command)

                Divider()
                    .frame(width: 34)
                    .padding(.vertical, 4)

                HStack(spacing: 4) {
                    Button {
                        model.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(!model.canGoBack)
                    .keyboardShortcut("[", modifiers: .command)

                    Button {
                        model.goForward()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(!model.canGoForward)
                    .keyboardShortcut("]", modifiers: .command)
                }
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 10)
            .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        }
        // MARK: - Native visionOS Bottom Floating Now-Playing Dock
        .ornament(
            visibility: model.isMiniPlayer ? .hidden : .visible,
            attachmentAnchor: .scene(.bottom)
        ) {
            VStack(spacing: 8) {
                HStack(spacing: 14) {
                    // Album Art + Track Info (tapping opens Mini Player)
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
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(.white.opacity(0.1))
                                        Image(systemName: "music.note")
                                            .foregroundStyle(spotifyGreen)
                                    }
                                }
                            }
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.playback.title.isEmpty ? "Not Playing" : model.playback.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(model.playback.artist.isEmpty ? "Spotify" : model.playback.artist)
                                    .font(.caption)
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

                    Divider()
                        .frame(height: 24)

                    // Native 44pt Transport Controls
                    HStack(spacing: 4) {
                        Button {
                            model.toggleShuffle()
                        } label: {
                            Image(systemName: "shuffle")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(model.playback.isShuffled ? spotifyGreen : Color.white.opacity(0.8))
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)

                        Button {
                            model.previousTrack()
                        } label: {
                            Image(systemName: "backward.end.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 42, height: 42)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .keyboardShortcut(.leftArrow, modifiers: [.command, .option])

                        Button {
                            model.togglePlayPause()
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(.white)
                                    .frame(width: 38, height: 38)
                                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.black)
                                    .offset(x: model.isPlaying ? 0 : 1)
                            }
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.lift)
                        .keyboardShortcut("p", modifiers: [.command, .shift])

                        Button {
                            model.nextTrack()
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 42, height: 42)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .keyboardShortcut(.rightArrow, modifiers: [.command, .option])

                        Button {
                            model.toggleRepeat()
                        } label: {
                            Image(systemName: model.playback.repeatMode == "track" ? "repeat.1" : "repeat")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(model.playback.repeatMode != "off" ? spotifyGreen : Color.white.opacity(0.8))
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }

                    Divider()
                        .frame(height: 24)

                    // Like, Reload, and Settings Menu
                    HStack(spacing: 4) {
                        Button {
                            model.toggleLike()
                        } label: {
                            Image(systemName: model.playback.isLiked ? "checkmark.circle.fill" : "plus.circle")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(model.playback.isLiked ? spotifyGreen : Color.white.opacity(0.85))
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)

                        Menu {
                            Section("Eye-Tracking Zoom (\(model.zoomPercentageText))") {
                                Button {
                                    model.zoomIn()
                                } label: {
                                    Label("Zoom In", systemImage: "plus.magnifyingglass")
                                }
                                .keyboardShortcut("=", modifiers: .command)

                                Button {
                                    model.zoomOut()
                                } label: {
                                    Label("Zoom Out", systemImage: "minus.magnifyingglass")
                                }
                                .keyboardShortcut("-", modifiers: .command)

                                Button {
                                    model.resetZoom()
                                } label: {
                                    Label("Reset Zoom (100%)", systemImage: "1.magnifyingglass")
                                }
                                .keyboardShortcut("0", modifiers: .command)
                            }

                            Section("Appearance & Page") {
                                Button {
                                    model.toggleGlassMode()
                                } label: {
                                    Label(
                                        model.isGlassMode ? "Disable Liquid Glass" : "Enable Liquid Glass",
                                        systemImage: model.isGlassMode ? "sparkles.rectangle.stack.fill" : "sparkles.rectangle.stack"
                                    )
                                }
                                .keyboardShortcut("g", modifiers: .command)

                                Button {
                                    model.reload()
                                } label: {
                                    Label("Reload Spotify", systemImage: "arrow.clockwise")
                                }
                                .keyboardShortcut("r", modifiers: .command)
                            }

                            Section("Account") {
                                Button(role: .destructive) {
                                    showClearSessionAlert = true
                                } label: {
                                    Label("Sign Out & Clear Cookies", systemImage: "rectangle.portrait.and.arrow.right")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                    }
                }

                // Compact Interactive Scrub Bar across bottom of dock
                HStack(spacing: 10) {
                    Text(model.playback.positionText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(minWidth: 32, alignment: .trailing)

                    GeometryReader { geo in
                        let width = max(geo.size.width, 1)
                        let fillWidth = width * CGFloat(model.playback.progress)

                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.white.opacity(0.2))
                                .frame(height: 5)
                            Capsule()
                                .fill(.white)
                                .frame(width: max(fillWidth, 4), height: 5)
                        }
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onEnded { value in
                                    let fraction = Double(value.location.x / width)
                                    model.seek(to: fraction)
                                }
                        )
                    }
                    .frame(height: 18)

                    Text(model.playback.durationText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(minWidth: 32, alignment: .leading)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .frame(width: 660)
            .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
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

    private func tabButton(title: String, icon: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.72))
            .frame(width: 60, height: 52)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.white.opacity(0.18))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}
