import SwiftUI

/// Native Apple Music–style Up Next / Queue popover driven by Spotify's hidden `/queue` page.
struct QueueView: View {
    @ObservedObject var model: SpotifyWebViewModel
    @State private var scanTimedOut = false
    @State private var scanEpoch = 0

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Playing Next", systemImage: "list.bullet")
                    .font(.headline.weight(.bold))
                Spacer()
                Button {
                    scanTimedOut = false
                    scanEpoch &+= 1
                    model.refreshQueue()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Refresh Queue")
            }

            if !model.playback.title.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("NOW PLAYING")
                        .font(.caption2.weight(.bold))
                        .tracking(1.0)
                        .foregroundStyle(Color.white.opacity(0.55))

                    HStack(spacing: 12) {
                        if let art = model.artworkImage {
                            Image(uiImage: art)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.playback.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(spotifyGreen)
                                .lineLimit(1)
                            Text(model.playback.artist)
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.68))
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(spotifyGreen.opacity(0.14)))
                }
            }

            Divider().overlay(Color.white.opacity(0.12))

            if model.playback.queueTracks.isEmpty {
                VStack(spacing: 10) {
                    if scanTimedOut {
                        Image(systemName: "music.note.list")
                            .font(.title2)
                            .foregroundStyle(Color.white.opacity(0.45))
                        Text("Queue is empty")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.68))
                        Button("Refresh") {
                            scanTimedOut = false
                            scanEpoch &+= 1
                            model.refreshQueue()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        ProgressView().tint(.white)
                        Text("Loading Up Next from Spotify…")
                            .font(.subheadline)
                            .foregroundStyle(Color.white.opacity(0.62))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 4) {
                        ForEach(model.playback.queueTracks) { track in
                            Button {
                                model.playQueueTrack(track)
                            } label: {
                                HStack(spacing: 12) {
                                    CachedAsyncImage(urlString: track.artworkURL) {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(Color.white.opacity(0.1))
                                    }
                                    .frame(width: 40, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color.white)
                                            .lineLimit(1)
                                        Text(track.artist)
                                            .font(.caption)
                                            .foregroundStyle(Color.white.opacity(0.64))
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                    Text(track.duration)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Color.white.opacity(0.55))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 390, height: 500)
        .onAppear {
            scanTimedOut = false
            scanEpoch &+= 1
            model.refreshQueue()
        }
        .task(id: scanEpoch) {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            if model.playback.queueTracks.isEmpty {
                scanTimedOut = true
            }
        }
    }
}
