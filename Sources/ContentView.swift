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
                HStack(spacing: 12) {
                    if !model.isCompact {
                        Button {
                            model.goBack()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(!model.canGoBack)
                        .help("Back")

                        Button {
                            model.goForward()
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .disabled(!model.canGoForward)
                        .help("Forward")

                        Button {
                            model.reload()
                        } label: {
                            Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                        }
                        .help(model.isLoading ? "Stop" : "Reload")

                        Button {
                            model.goHome()
                        } label: {
                            Image(systemName: "house")
                        }
                        .help("Spotify Home")
                    }

                    if let track = model.nowPlaying {
                        Divider()
                            .frame(height: 18)

                        HStack(spacing: 6) {
                            Image(systemName: "music.note")
                                .foregroundStyle(.green)
                            Text(track)
                                .font(.caption)
                                .lineLimit(1)
                                .frame(maxWidth: model.isCompact ? 220 : 280, alignment: .leading)
                        }
                        .padding(.horizontal, 4)
                    }

                    Divider()
                        .frame(height: 18)

                    Button {
                        model.toggleCompactMode()
                    } label: {
                        Image(
                            systemName: model.isCompact
                                ? "arrow.up.left.and.arrow.down.right"
                                : "arrow.down.right.and.arrow.up.left"
                        )
                    }
                    .help(model.isCompact ? "Full Player" : "Compact Mini-Player")

                    if !model.isCompact {
                        Button(role: .destructive) {
                            showClearSessionAlert = true
                        } label: {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                        }
                        .help("Sign Out & Clear Cookies")
                    }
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
