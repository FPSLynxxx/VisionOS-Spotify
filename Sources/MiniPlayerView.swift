import SwiftUI

struct MiniPlayerView: View {
    @ObservedObject var model: SpotifyWebViewModel

    @State private var draggingVolume: Double?
    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    private var displayedVolume: Double {
        draggingVolume ?? model.playback.volume
    }

    var body: some View {
        VStack(spacing: 14) {
            // Top Row: Floating Album Card + Right-Side Vertical Liquid Glass Volume Slider
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(contextHeading)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)

                        Spacer()

                        Button {
                            model.toggleMiniPlayer()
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
                            .fill(.white.opacity(0.06))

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
                                model.toggleMiniPlayer()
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
                .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 26, style: .continuous))

                verticalVolumePill
            }

            // Bottom Wider Liquid Glass Transport & Scrub Bar (44pt+ visionOS hit targets)
            VStack(spacing: 10) {
                HStack(spacing: 14) {
                    Button {
                        model.toggleShuffle()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "shuffle")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(model.playback.isShuffled ? spotifyGreen : Color.white.opacity(0.82))
                            Circle()
                                .fill(model.playback.isShuffled ? spotifyGreen : Color.clear)
                                .frame(width: 4, height: 4)
                        }
                        .frame(width: 48, height: 48)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Shuffle")

                    Button {
                        model.previousTrack()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .frame(width: 48, height: 48)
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
                                .frame(width: 48, height: 48)
                                .shadow(color: .white.opacity(0.25), radius: 8)
                            Image(systemName: model.playback.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(.black)
                                .offset(x: model.playback.isPlaying ? 0 : 1.5)
                        }
                        .frame(width: 54, height: 54)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                    .help("Play / Pause")

                    Button {
                        model.nextTrack()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .frame(width: 48, height: 48)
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
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(model.playback.repeatMode != "off" ? spotifyGreen : Color.white.opacity(0.82))
                            Circle()
                                .fill(model.playback.repeatMode != "off" ? spotifyGreen : Color.clear)
                                .frame(width: 4, height: 4)
                        }
                        .frame(width: 48, height: 48)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Repeat")
                }

                // Timestamps + Generous 28pt-tall Interactive Scrub Bar
                HStack(spacing: 12) {
                    Text(model.playback.positionText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(minWidth: 34, alignment: .trailing)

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
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(minWidth: 34, alignment: .leading)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .frame(width: 470)
            .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .padding(10)
        .frame(minWidth: 500, minHeight: 620)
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
        .glassBackgroundEffect(in: Capsule())
    }
}
