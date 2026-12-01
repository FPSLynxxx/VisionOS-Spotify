import SwiftUI

struct ContentView: View {
    @StateObject private var model = SpotifyWebViewModel()
    @State private var showClearSessionAlert = false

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
                    .tint(.green)
            }
        }
        .ornament(
            visibility: model.isMiniPlayer ? .hidden : .visible,
            attachmentAnchor: .scene(.bottom)
        ) {
            HStack(spacing: 10) {
                // Browser Navigation
                Button {
                    model.goBack()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!model.canGoBack)
                .keyboardShortcut("[", modifiers: .command)
                .help("Back (⌘[)")

                Button {
                    model.goForward()
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!model.canGoForward)
                .keyboardShortcut("]", modifiers: .command)
                .help("Forward (⌘])")

                Button {
                    model.reload()
                } label: {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .help(model.isLoading ? "Stop" : "Reload (⌘R)")

                Button {
                    model.goHome()
                } label: {
                    Image(systemName: "house")
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .help("Spotify Home (⇧⌘H)")

                Divider()
                    .frame(height: 18)

                // Native Eye-Tracking Playback Controls
                Button {
                    model.previousTrack()
                } label: {
                    Image(systemName: "backward.fill")
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .help("Previous Track (⌥⌘←)")

                Button {
                    model.togglePlayPause()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .help("Play / Pause (⇧⌘P)")

                Button {
                    model.nextTrack()
                } label: {
                    Image(systemName: "forward.fill")
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .help("Next Track (⌥⌘→)")

                if let track = model.nowPlaying {
                    Divider()
                        .frame(height: 18)

                    HStack(spacing: 6) {
                        Image(systemName: "music.note")
                            .foregroundStyle(.green)
                        Text(track)
                            .font(.caption)
                            .lineLimit(1)
                            .frame(maxWidth: 220, alignment: .leading)
                    }
                    .padding(.horizontal, 4)
                }

                Divider()
                    .frame(height: 18)

                // Dedicated Mini Player Button
                Button {
                    model.toggleMiniPlayer()
                } label: {
                    Label("Mini Player", systemImage: "pip.enter")
                        .labelStyle(.titleAndIcon)
                        .font(.caption.weight(.semibold))
                }
                .keyboardShortcut("m", modifiers: .command)
                .help("Open Liquid Glass Mini Player (⌘M)")

                // Ambient Lyrics Mode
                Button {
                    model.toggleLyricsMode()
                } label: {
                    Image(systemName: model.isLyricsMode ? "quote.bubble.fill" : "quote.bubble")
                        .foregroundStyle(model.isLyricsMode ? Color.green : Color.primary)
                }
                .keyboardShortcut("l", modifiers: .command)
                .help("Ambient Lyrics Mode (⌘L)")

                // Zoom, Liquid Glass, and Session Menu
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
                            Label("Reset Zoom (110%)", systemImage: "1.magnifyingglass")
                        }
                        .keyboardShortcut("0", modifiers: .command)
                    }

                    Section("Appearance") {
                        Button {
                            model.toggleGlassMode()
                        } label: {
                            Label(
                                model.isGlassMode ? "Disable Liquid Glass" : "Enable Liquid Glass",
                                systemImage: model.isGlassMode ? "sparkles.rectangle.stack.fill" : "sparkles.rectangle.stack"
                            )
                        }
                        .keyboardShortcut("g", modifiers: .command)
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
                }
                .help("Zoom, Liquid Glass & Account")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassBackgroundEffect()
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
}
