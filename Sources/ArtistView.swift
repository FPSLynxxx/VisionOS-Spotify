import SwiftUI

/// Native Apple Music–style Artist profile view (Top Tracks + Discography) driven by Spotify's
/// hidden `/artist/<id>` page.
struct ArtistView: View {
    @ObservedObject var model: SpotifyWebViewModel
    @State private var loadTimedOut = false
    @State private var loadEpoch = 0

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    private var artist: SpotifyArtistPage? {
        model.playback.artistPage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Header bar
            HStack(spacing: 12) {
                Button {
                    model.closeArtist()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)

                Spacer()

                if let href = model.activeArtistHref {
                    Button {
                        model.playContext(path: href, shuffle: false)
                    } label: {
                        Label("Play", systemImage: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 18)
                            .frame(height: 44)
                            .background(Capsule().fill(spotifyGreen))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)

                    Button {
                        model.playContext(path: href, shuffle: true)
                    } label: {
                        Label("Shuffle", systemImage: "shuffle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .frame(height: 44)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }
            }

            if let artist, artist.href == model.activeArtistHref {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 26) {
                        // Hero Artist Header
                        HStack(spacing: 22) {
                            CachedAsyncImage(urlString: artist.artworkURL) {
                                Circle().fill(Color.white.opacity(0.1))
                            }
                            .frame(width: 156, height: 156)
                            .clipShape(Circle())
                            .shadow(color: .black.opacity(0.35), radius: 18, y: 8)

                            VStack(alignment: .leading, spacing: 6) {
                                Text("ARTIST")
                                    .font(.caption.weight(.bold))
                                    .tracking(1.2)
                                    .foregroundStyle(spotifyGreen)
                                Text(artist.name)
                                    .font(.largeTitle.weight(.bold))
                                    .lineLimit(2)
                                Text(artist.subtitle)
                                    .font(.headline)
                                    .foregroundStyle(Color.white.opacity(0.68))
                            }
                        }

                        // Popular / Top Tracks
                        if !artist.topTracks.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Top Songs")
                                    .font(.title3.weight(.bold))

                                LazyVStack(spacing: 2) {
                                    ForEach(Array(artist.topTracks.enumerated()), id: \.element.id) { idx, track in
                                        trackRow(track, number: idx + 1)
                                    }
                                }
                            }
                        }

                        // Discography
                        if !artist.releases.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Albums & Releases")
                                    .font(.title3.weight(.bold))

                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 224), spacing: 20)], spacing: 22) {
                                    ForEach(artist.releases) { item in
                                        releaseTile(item)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.bottom, 28)
                }
            } else {
                VStack(spacing: 14) {
                    if loadTimedOut {
                        Image(systemName: "person.crop.circle.badge.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(Color.white.opacity(0.45))
                        Text("Couldn't load artist page")
                            .font(.headline)
                            .foregroundStyle(Color.white.opacity(0.72))
                        if let href = model.activeArtistHref {
                            Button("Retry") {
                                loadTimedOut = false
                                loadEpoch &+= 1
                                model.openArtist(href: href)
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        ProgressView().tint(.white)
                        Text("Loading artist from Spotify…")
                            .font(.headline)
                            .foregroundStyle(Color.white.opacity(0.65))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(model.activeArtistHref ?? "")-\(loadEpoch)") {
            loadTimedOut = false
            try? await Task.sleep(for: .seconds(7))
            guard !Task.isCancelled else { return }
            if artist?.href != model.activeArtistHref {
                loadTimedOut = true
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .glassBackgroundEffect(
            in: RoundedRectangle(cornerRadius: 34, style: .continuous),
            displayMode: model.isFrameless ? .never : .always
        )
    }

    private func trackRow(_ track: SpotifyTrack, number: Int) -> some View {
        let isCurrent = !model.playback.title.isEmpty && model.playback.title == track.title
        return HStack(spacing: 14) {
            Button {
                model.playArtistTrack(track)
            } label: {
                HStack(spacing: 14) {
                    Group {
                        if isCurrent {
                            Image(systemName: model.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                                .foregroundStyle(spotifyGreen)
                        } else {
                            Text("\(number)")
                                .foregroundStyle(Color.white.opacity(0.55))
                        }
                    }
                    .font(.subheadline.monospacedDigit())
                    .frame(width: 28)

                    if !track.artworkURL.isEmpty {
                        CachedAsyncImage(urlString: track.artworkURL) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.1))
                        }
                        .frame(width: 42, height: 42)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }

                    Text(track.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isCurrent ? spotifyGreen : Color.white)
                        .lineLimit(1)

                    Spacer(minLength: 12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                model.toggleRowLike(track)
            } label: {
                Image(systemName: track.isLiked ? "heart.fill" : "heart")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(track.isLiked ? spotifyGreen : Color.white.opacity(0.55))
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)

            Text(track.duration)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.55))
                .frame(minWidth: 40, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 58)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isCurrent ? spotifyGreen.opacity(0.16) : Color.clear)
        }
    }

    private func releaseTile(_ item: CoverflowItem) -> some View {
        VStack(alignment: .center, spacing: 8) {
            CachedAsyncImage(urlString: item.artworkURL) {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.1))
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            Text(item.title)
                .font(.headline)
                .lineLimit(1)
            Text(item.subtitle)
                .font(.subheadline)
                .foregroundStyle(Color.white.opacity(0.66))
                .lineLimit(1)
        }
        .multilineTextAlignment(.center)
        .padding(8)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .hoverEffect(.highlight)
        .onTapGesture {
            model.openDetail(item)
        }
    }
}
