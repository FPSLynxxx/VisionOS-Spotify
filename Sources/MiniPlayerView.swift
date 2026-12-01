import SwiftUI

struct MiniPlayerView: View {
    @ObservedObject var model: SpotifyWebViewModel

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    var body: some View {
        VStack(spacing: 14) {
            // Top Floating Album Card (matches mockup: context header, square artwork, title/artist + actions)
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(contextHeading)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)

                    Spacer()

                    Button {
                        model.toggleMiniPlayer()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .help("Return to Full Player (⌘M)")
                }

                // Large Rounded Album Cover
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.white.opacity(0.08))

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
                                .foregroundStyle(.white.opacity(0.6))
                        }
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.35), radius: 18, y: 10)

                // Track Title, Artist, and Action Buttons (Close/Expand & Add/Like)
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.playback.title.isEmpty ? "Not Playing" : model.playback.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(model.playback.artist.isEmpty ? "Spotify" : model.playback.artist)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 14) {
                        Button {
                            model.toggleMiniPlayer()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 18, weight: .regular))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        .buttonStyle(.plain)
                        .help("Exit Mini Player")

                        Button {
                            model.toggleLike()
                        } label: {
                            Image(systemName: model.playback.isLiked ? "checkmark.circle.fill" : "plus.circle")
                                .font(.system(size: 22, weight: .regular))
                                .foregroundStyle(model.playback.isLiked ? spotifyGreen : Color.white.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                        .help(model.playback.isLiked ? "Remove from Liked Songs" : "Add to Liked Songs")
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 360)
            .background {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [.white.opacity(0.16), .white.opacity(0.03), .black.opacity(0.25)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [.white.opacity(0.35), .white.opacity(0.08)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1
                            )
                    }
            }
            .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 26, style: .continuous))

            // Bottom Wider Liquid Glass Transport & Scrub Bar (matches mockup)
            VStack(spacing: 12) {
                HStack(spacing: 26) {
                    // Shuffle
                    Button {
                        model.toggleShuffle()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "shuffle")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(model.playback.isShuffled ? spotifyGreen : Color.white.opacity(0.75))
                            Circle()
                                .fill(model.playback.isShuffled ? spotifyGreen : Color.clear)
                                .frame(width: 4, height: 4)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Shuffle")

                    // Previous
                    Button {
                        model.previousTrack()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .buttonStyle(.plain)
                    .help("Previous Track")

                    // Primary White Circular Play / Pause
                    Button {
                        model.togglePlayPause()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(.white)
                                .frame(width: 44, height: 44)
                                .shadow(color: .white.opacity(0.25), radius: 8)
                            Image(systemName: model.playback.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.black)
                                .offset(x: model.playback.isPlaying ? 0 : 1.5)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Play / Pause")

                    // Next
                    Button {
                        model.nextTrack()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .buttonStyle(.plain)
                    .help("Next Track")

                    // Repeat
                    Button {
                        model.toggleRepeat()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: model.playback.repeatMode == "track" ? "repeat.1" : "repeat")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(model.playback.repeatMode != "off" ? spotifyGreen : Color.white.opacity(0.75))
                            Circle()
                                .fill(model.playback.repeatMode != "off" ? spotifyGreen : Color.clear)
                                .frame(width: 4, height: 4)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Repeat")
                }

                // Timestamps + Interactive Liquid Glass Progress Bar
                HStack(spacing: 12) {
                    Text(model.playback.positionText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.72))
                        .frame(minWidth: 34, alignment: .trailing)

                    GeometryReader { geo in
                        let width = max(geo.size.width, 1)
                        let fillWidth = width * CGFloat(model.playback.progress)

                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.white.opacity(0.22))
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
                        .foregroundStyle(.white.opacity(0.72))
                        .frame(minWidth: 34, alignment: .leading)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .frame(maxWidth: 470)
            .background {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [.white.opacity(0.14), .black.opacity(0.32)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .strokeBorder(.white.opacity(0.24), lineWidth: 1)
                    }
            }
            .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // Subtle ambient blurred artwork glow behind the Liquid Glass layers
            if let artwork = model.artworkImage {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 65)
                    .opacity(0.32)
                    .ignoresSafeArea()
            }
        }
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
}
