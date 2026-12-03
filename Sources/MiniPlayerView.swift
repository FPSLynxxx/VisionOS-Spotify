import SwiftUI

struct MiniPlayerView: View {
    @ObservedObject var model: SpotifyWebViewModel
    var isDetachedWindow: Bool = false
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var draggingVolume: Double?
    @State private var detachedKaraokeMode = false
    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    private var karaokeActive: Bool {
        isDetachedWindow ? detachedKaraokeMode : model.isKaraokeMode
    }

    private func toggleKaraoke() {
        if isDetachedWindow {
            guard detachedKaraokeMode || model.playback.hasLyrics else { return }
            let next = !detachedKaraokeMode
            withAnimation(.easeOut(duration: 0.2)) {
                detachedKaraokeMode = next
            }
            let onLyricsPage = model.playback.pagePath == "/lyrics" || model.webView?.url?.path == "/lyrics"
            if next && !onLyricsPage {
                model.mediaBridge.openLyricsIfNeeded()
            } else if !next && onLyricsPage {
                model.mediaBridge.clickLyricsButton()
            }
        } else {
            model.toggleKaraokeMode()
        }
    }

    private func closeOrExpand() {
        if isDetachedWindow {
            dismissWindow(id: SpotifyWebViewModel.floatingMiniWindowID)
        } else {
            model.toggleMiniPlayer()
        }
    }

    private var displayedVolume: Double {
        draggingVolume ?? model.playback.volume
    }

    var body: some View {
        VStack(spacing: 14) {
            // Top Row: [Optional 50/50 Karaoke Lyrics Card on Left] + Album Card (Right) + Vertical Volume Pill
            HStack(alignment: .center, spacing: 14) {
                if karaokeActive {
                    karaokeLyricsCard
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }

                albumCard

                verticalVolumePill
            }

            // Bottom Centered Liquid Glass Transport & Scrub Bar
            transportBar
        }
        .id("mini-cards-\(model.glassRefreshGeneration)")
        .padding(10)
        .frame(
            width: isDetachedWindow ? (karaokeActive ? 920 : 540) : nil,
            height: isDetachedWindow ? 640 : nil
        )
        .frame(
            minWidth: karaokeActive ? 920 : 540,
            minHeight: 640
        )
        .background {
            // If the user closed the main window and kept only the detached Mini Player across sleep/wake,
            // seamlessly adopt the shared WKWebView here so playback & Play/Pause stay 100% responsive.
            if isDetachedWindow && !model.isMainWindowMounted {
                Color.clear
                    .overlay {
                        SpotifyWebView(model: model, isPrimaryHost: false)
                            .frame(
                                width: SpotifyWebViewModel.fullWindowSize.width,
                                height: SpotifyWebViewModel.fullWindowSize.height
                            )
                            .opacity(0.001)
                            .allowsHitTesting(false)
                    }
                    .clipped()
            }
        }
        .onChange(of: model.playback.hasLyrics) { _, available in
            // Avoid collapsing Karaoke during transient wake/reload before track metadata hydrates.
            if !available && karaokeActive && !model.isLoading && !model.playback.title.isEmpty {
                toggleKaraoke()
            }
        }
    }

    // MARK: - Karaoke Lyrics Card (Left 50%)

    private var karaokeLyricsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Lyrics", systemImage: "quote.bubble.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white.opacity(0.92))

                Spacer()

                Button {
                    toggleKaraoke()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Close Karaoke Mode")
            }

            if model.playback.lyricsLines.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView()
                        .tint(.white)
                    Text("Loading synced lyrics...")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.65))
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(Array(model.playback.lyricsLines.enumerated()), id: \.offset) { idx, line in
                                let isActive = idx == model.playback.activeLyricIndex
                                let isPast = model.playback.activeLyricIndex >= 0 && idx < model.playback.activeLyricIndex

                                Button {
                                    model.seekToLyric(index: idx)
                                } label: {
                                    Text(line.isEmpty ? "♪" : line)
                                        .font(isActive ? .title3.weight(.bold) : .body.weight(.semibold))
                                        .foregroundStyle(
                                            isActive
                                                ? Color.white
                                                : (isPast ? Color.white.opacity(0.42) : Color.white.opacity(0.70))
                                        )
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, 2)
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                                .id(idx)
                            }
                        }
                        .padding(.vertical, 12)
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
        .padding(20)
        .frame(width: 360, height: 458)
        .glassBackgroundEffect(
            in: RoundedRectangle(cornerRadius: 26, style: .continuous),
            displayMode: model.isFrameless ? .never : .always
        )
    }

    // MARK: - Album Card (Centered normally, Right 50% in Karaoke Mode)

    private var albumCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(contextHeading)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)

                Spacer()

                Button {
                    model.toggleFrameless()
                } label: {
                    Image(systemName: model.isFrameless ? "rectangle.dashed" : "rectangle.inset.filled")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(model.isFrameless ? spotifyGreen : Color.white.opacity(0.85))
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help(model.isFrameless ? "Show Glass Background (⌘B)" : "Remove Background — Elements Only (⌘B)")

                Button {
                    closeOrExpand()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Return to Full Player (⌘M)")
            }

            // Large Rounded Album Cover
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(model.isFrameless ? Color.black.opacity(0.32) : Color.white.opacity(0.06))

                if let artwork = model.artworkImage {
                    Image(uiImage: artwork)
                        .resizable()
                        .aspectRatio(1, contentMode: .fill)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "music.note")
                            .font(.system(size: 56, weight: .light))
                            .foregroundStyle(spotifyGreen.opacity(0.85))
                        Text("Play a track in Spotify")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.28), radius: 16, y: 8)

            // Track Title, Artist, and 44pt Eye-Tracking Action Buttons
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.playback.title.isEmpty ? "Not Playing" : model.playback.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text(model.playback.artist.isEmpty ? "Spotify" : model.playback.artist)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Button {
                        closeOrExpand()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Exit Mini Player")

                    Button {
                        model.toggleLike()
                    } label: {
                        Image(systemName: model.playback.isLiked ? "checkmark.circle.fill" : "plus.circle")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(model.playback.isLiked ? spotifyGreen : Color.white.opacity(0.9))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help(model.playback.isLiked ? "Remove from Liked Songs" : "Add to Liked Songs")
                }
            }
        }
        .padding(20)
        .frame(width: 360)
        .glassBackgroundEffect(
            in: RoundedRectangle(cornerRadius: 26, style: .continuous),
            displayMode: model.isFrameless ? .never : .always
        )
    }

    // MARK: - Bottom Transport & Scrub Bar (with Karaoke Lyrics Button)

    private var transportBar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    model.toggleShuffle()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "shuffle")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(model.playback.isShuffled ? spotifyGreen : Color.white.opacity(0.84))
                        Circle()
                            .fill(model.playback.isShuffled ? spotifyGreen : Color.clear)
                            .frame(width: 4, height: 4)
                    }
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Shuffle")

                Button {
                    model.previousTrack()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .frame(width: 50, height: 50)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Previous Track")

                Button {
                    model.togglePlayPause()
                } label: {
                    ZStack {
                        Circle()
                            .fill(.white)
                            .frame(width: 50, height: 50)
                            .shadow(color: .white.opacity(0.25), radius: 8)
                        if model.isStartingPlayback && !model.playback.isPlaying {
                            ProgressView()
                                .tint(.black)
                                .controlSize(.small)
                        } else {
                            Image(systemName: model.playback.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(.black)
                                .offset(x: model.playback.isPlaying ? 0 : 1.5)
                        }
                    }
                    .frame(width: 56, height: 56)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.lift)
                .help("Play / Pause")

                Button {
                    model.nextTrack()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .frame(width: 50, height: 50)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Next Track")

                Button {
                    model.toggleRepeat()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: model.playback.repeatMode == "track" ? "repeat.1" : "repeat")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(model.playback.repeatMode != "off" ? spotifyGreen : Color.white.opacity(0.84))
                        Circle()
                            .fill(model.playback.repeatMode != "off" ? spotifyGreen : Color.clear)
                            .frame(width: 4, height: 4)
                    }
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Repeat")

                // Karaoke Lyrics Toggle (grayed out & disabled if unavailable for current song)
                Button {
                    toggleKaraoke()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: karaokeActive ? "quote.bubble.fill" : "quote.bubble")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(
                                !model.playback.hasLyrics && !karaokeActive
                                    ? Color.white.opacity(0.28)
                                    : (karaokeActive ? spotifyGreen : Color.white.opacity(0.86))
                            )
                        Circle()
                            .fill(karaokeActive ? spotifyGreen : Color.clear)
                            .frame(width: 4, height: 4)
                    }
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .disabled(!model.playback.hasLyrics && !karaokeActive)
                .help(model.playback.hasLyrics ? "Karaoke Lyrics Mode" : "Lyrics unavailable for this song")

                Button {
                    model.toggleImmersive(open: openImmersiveSpace, dismiss: dismissImmersiveSpace)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "visionpro")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(model.isImmersiveOpen ? spotifyGreen : Color.white.opacity(0.86))
                        Circle()
                            .fill(model.isImmersiveOpen ? spotifyGreen : Color.clear)
                            .frame(width: 4, height: 4)
                    }
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help(model.isImmersiveOpen ? "Exit Immersive" : "Immersive")
            }

            // Timestamps + Generous 28pt-tall Interactive Scrub Bar
            HStack(spacing: 14) {
                Text(model.playback.positionText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.78))
                    .frame(minWidth: 40, alignment: .trailing)

                GeometryReader { geo in
                    let width = max(geo.size.width, 1)
                    let fillWidth = width * CGFloat(model.playback.progress)

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(.white.opacity(0.22))
                            .frame(height: 6)

                        Capsule()
                            .fill(.white)
                            .frame(width: max(fillWidth, 6), height: 6)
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
                .frame(height: 28)

                Text(model.playback.durationText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.78))
                    .frame(minWidth: 40, alignment: .leading)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(width: 520)
        .glassBackgroundEffect(
            in: RoundedRectangle(cornerRadius: 26, style: .continuous),
            displayMode: model.isFrameless ? .never : .always
        )
    }

    private var contextHeading: String {
        if !model.playback.contextName.isEmpty {
            return model.playback.contextName
        }
        if !model.playback.album.isEmpty {
            return model.playback.album
        }
        return "Now Playing"
    }

    // MARK: - Right-Side Vertical Liquid Glass Volume Pill

    private var verticalVolumePill: some View {
        VStack(spacing: 8) {
            Image(systemName: "speaker.wave.3.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 36, height: 28)

            GeometryReader { geo in
                let height = max(geo.size.height, 1)
                let fillHeight = height * CGFloat(displayedVolume)

                ZStack(alignment: .bottom) {
                    Capsule()
                        .fill(.white.opacity(0.22))
                        .frame(width: 10)

                    Capsule()
                        .fill(.white)
                        .frame(width: 10, height: max(fillHeight, 8))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let fraction = 1.0 - Double(value.location.y / height)
                            draggingVolume = max(0.0, min(1.0, fraction))
                        }
                        .onEnded { value in
                            let fraction = max(0.0, min(1.0, 1.0 - Double(value.location.y / height)))
                            draggingVolume = nil
                            model.setVolume(to: fraction)
                        }
                )
            }
            .frame(width: 38, height: 230)

            Button {
                model.toggleMute()
            } label: {
                Image(systemName: displayedVolume <= 0.01 ? "speaker.slash.fill" : "speaker.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(displayedVolume <= 0.01 ? Color.red.opacity(0.9) : Color.white.opacity(0.85))
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .help(displayedVolume <= 0.01 ? "Unmute" : "Mute")
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .glassBackgroundEffect(
            in: Capsule(),
            displayMode: model.isFrameless ? .never : .always
        )
    }
}
