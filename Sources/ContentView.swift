import SwiftUI

struct ContentView: View {
    @StateObject private var model = SpotifyWebViewModel()
    @State private var showClearSessionAlert = false

    var body: some View {
        SpotifyWebView(model: model)
            .ignoresSafeArea(.container, edges: .bottom)
            .overlay(alignment: .top) {
                if model.isLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(.green)
                }
            }
            .ornament(attachmentAnchor: .scene(.bottom)) {
                HStack(spacing: 10) {
                    if !model.isCompact {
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
                    }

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
                                .frame(maxWidth: model.isCompact ? 180 : 240, alignment: .leading)
                        }
                        .padding(.horizontal, 4)
                    }

                    Divider()
                        .frame(height: 18)

                    // Ambient Lyrics Mode
                    Button {
                        model.toggleLyricsMode()
                    } label: {
                        Image(systemName: model.isLyricsMode ? "quote.bubble.fill" : "quote.bubble")
                            .foregroundStyle(model.isLyricsMode ? Color.green : Color.primary)
                    }
                    .keyboardShortcut("l", modifiers: .command)
                    .help("Ambient Lyrics Mode (⌘L)")

                    // Compact Mini-Player Toggle
                    Button {
                        model.toggleCompactMode()
                    } label: {
                        Image(
                            systemName: model.isCompact
                                ? "arrow.up.left.and.arrow.down.right"
                                : "arrow.down.right.and.arrow.up.left"
                        )
                    }
                    .keyboardShortcut("m", modifiers: .command)
                    .help(model.isCompact ? "Full Player (⌘M)" : "Compact Mini-Player (⌘M)")

                    // Zoom, Vision Glass, and Session Menu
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
                                    model.isGlassMode ? "Disable Vision Glass" : "Enable Vision Glass",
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
                    .help("Zoom, Glass Mode & Account")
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
