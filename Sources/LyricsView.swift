import SwiftUI

/// Native Apple Music–style full-window synced lyrics view.
/// Spotify's `/lyrics` page stays mounted and hidden underneath so lyrics stay synced without
/// rendering any web UI.
struct LyricsView: View {
    @ObservedObject var model: SpotifyWebViewModel

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    var body: some View {
        HStack(alignment: .center, spacing: 36) {
            // Left: Album Artwork + Track Info + Mode Actions
            VStack(alignment: .leading, spacing: 18) {
                ZStack {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.white.opacity(0.08))

                    if let artwork = model.artworkImage {
                        Image(uiImage: artwork)
                            .resizable()
                            .aspectRatio(1, contentMode: .fill)
                    } else {
                        Image(systemName: "music.note")
                            .font(.system(size: 64, weight: .light))
                            .foregroundStyle(spotifyGreen.opacity(0.85))
                    }
                }
                .frame(width: 310, height: 310)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.32), radius: 22, y: 10)

                VStack(alignment: .leading, spacing: 4) {
                    Text(model.playback.title.isEmpty ? "Not Playing" : model.playback.title)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    Text(model.playback.artist.isEmpty ? "Spotify" : model.playback.artist)
                        .font(.headline)
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)

                    if !model.playback.contextName.isEmpty {
                        Text(model.playback.contextName)
                            .font(.subheadline)
                            .foregroundStyle(Color.white.opacity(0.55))
                            .lineLimit(1)
                            .padding(.top, 2)
                    }
                }
                .frame(width: 310, alignment: .leading)

                HStack(spacing: 10) {
                    Button {
                        model.openKaraokeFromLyrics()
                    } label: {
                        Label("50/50 Karaoke", systemImage: "pip.enter")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 44)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(!model.playback.hasLyrics)

                    Button {
                        model.toggleLyricsMode()
                    } label: {
                        Label("Close", systemImage: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 44)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }
            }
            .padding(.leading, 40)

            // Right: Large Tap-to-Seek Synced Lyrics Column
            Group {
                if !model.playback.hasLyrics {
                    VStack(spacing: 12) {
                        Image(systemName: "quote.bubble")
                            .font(.system(size: 44))
                            .foregroundStyle(Color.white.opacity(0.45))
                        Text("No synced lyrics available for this song")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.72))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.playback.lyricsLines.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.2)
                        Text("Loading synced lyrics…")
                            .font(.headline)
                            .foregroundStyle(Color.white.opacity(0.68))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 20) {
                                ForEach(Array(model.playback.lyricsLines.enumerated()), id: \.offset) { idx, line in
                                    let isActive = idx == model.playback.activeLyricIndex
                                    let isPast = model.playback.activeLyricIndex >= 0 && idx < model.playback.activeLyricIndex

                                    Button {
                                        model.seekToLyric(index: idx)
                                    } label: {
                                        Text(line.isEmpty ? "♪" : line)
                                            .font(isActive ? .largeTitle.weight(.bold) : .title2.weight(.bold))
                                            .foregroundStyle(
                                                isActive
                                                    ? Color.white
                                                    : (isPast ? Color.white.opacity(0.38) : Color.white.opacity(0.70))
                                            )
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.vertical, 6)
                                            .padding(.horizontal, 12)
                                            .background {
                                                if isActive {
                                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                        .fill(Color.white.opacity(0.08))
                                                }
                                            }
                                            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .hoverEffect(.highlight)
                                    .id(idx)
                                }
                            }
                            .padding(.vertical, 48)
                            .padding(.trailing, 36)
                        }
                        .onChange(of: model.playback.activeLyricIndex) { _, newIndex in
                            guard newIndex >= 0 else { return }
                            withAnimation(.easeInOut(duration: 0.35)) {
                                proxy.scrollTo(newIndex, anchor: .center)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .glassBackgroundEffect(
            in: RoundedRectangle(cornerRadius: 34, style: .continuous),
            displayMode: model.isFrameless ? .never : .always
        )
    }
}

/// Detached Multi-Window transparent floating lyrics strip that can be pinned anywhere in your room.
struct FloatingLyricsWindowView: View {
    @ObservedObject var model: SpotifyWebViewModel

    private var lines: [String] { model.playback.lyricsLines }
    private var activeIndex: Int { model.playback.activeLyricIndex }

    private func line(at idx: Int) -> String? {
        guard idx >= 0, idx < lines.count else { return nil }
        let trimmed = lines[idx].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "♪" : trimmed
    }

    var body: some View {
        VStack(spacing: 12) {
            if !model.playback.title.isEmpty {
                Text("\(model.playback.title) — \(model.playback.artist)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.65), radius: 8, y: 2)
            }

            if !model.playback.hasLyrics {
                Text("No synced lyrics for this track")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.62))
            } else if lines.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Loading synced lyrics…")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.7))
                }
            } else {
                let idx = activeIndex >= 0 ? activeIndex : 0
                if let prev = line(at: idx - 1) {
                    Text(prev)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.38))
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
                }
                if let current = line(at: idx) {
                    Text(current)
                        .font(.system(size: 38, weight: .bold))
                        .foregroundStyle(Color.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                        .shadow(color: .black.opacity(0.75), radius: 14, y: 4)
                        .id("float-\(idx)")
                }
                if let next = line(at: idx + 1) {
                    Button {
                        model.seekToLyric(index: idx + 1)
                    } label: {
                        Text(next)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.58))
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                            .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
        .animation(.easeInOut(duration: 0.3), value: activeIndex)
        .onAppear {
            model.isFloatingLyricsOpen = true
            if model.playback.pagePath != "/lyrics" {
                model.mediaBridge.openLyricsIfNeeded()
            }
        }
        .onDisappear {
            model.isFloatingLyricsOpen = false
        }
    }
}
