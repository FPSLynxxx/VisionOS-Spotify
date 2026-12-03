import SwiftUI

/// Native Apple Music–style Search view. Drives Spotify's `/search/<query>` route on the hidden
/// WKWebView and renders scraped Top Result, Songs, and Playlists/Albums/Artists natively in SwiftUI.
struct SearchView: View {
    @ObservedObject var model: SpotifyWebViewModel
    @FocusState private var isFieldFocused: Bool
    @State private var searchTimedOut = false
    @State private var searchEpoch = 0

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    private var trimmedQuery: String {
        model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var results: SpotifySearchResults {
        model.playback.searchResults
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Header
            HStack(spacing: 12) {
                Text("Search")
                    .font(.largeTitle.weight(.bold))
                Spacer()
                Button {
                    model.goHome()
                } label: {
                    Label("Library", systemImage: "house.fill")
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

            // Native Search Input
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.headline)
                    .foregroundStyle(Color.white.opacity(0.65))

                TextField("Search songs, artists, albums, playlists…", text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($isFieldFocused)
                    .submitLabel(.search)
                    .onSubmit {
                        model.submitSearch()
                    }

                if !model.searchQuery.isEmpty {
                    Button {
                        model.clearSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.white.opacity(0.65))
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 54)
            .background {
                if !model.isFrameless {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.black.opacity(0.24))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.white.opacity(isFieldFocused ? 0.36 : 0.14), lineWidth: 1)
                        }
                }
            }

            // Body: Quick Suggestions or Live Results
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    if trimmedQuery.isEmpty {
                        suggestionsBody
                    } else if results.songs.isEmpty && results.items.isEmpty && results.topResult == nil {
                        VStack(spacing: 14) {
                            if searchTimedOut {
                                Image(systemName: "magnifyingglass")
                                    .font(.title)
                                    .foregroundStyle(Color.white.opacity(0.45))
                                Text("No results for “\(trimmedQuery)”")
                                    .font(.headline)
                                    .foregroundStyle(Color.white.opacity(0.72))
                                Button("Try Again") {
                                    searchTimedOut = false
                                    searchEpoch &+= 1
                                    model.submitSearch()
                                }
                                .buttonStyle(.bordered)
                            } else {
                                ProgressView()
                                    .tint(.white)
                                Text("Searching Spotify for “\(trimmedQuery)”…")
                                    .font(.headline)
                                    .foregroundStyle(Color.white.opacity(0.68))
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 240)
                    } else {
                        resultsBody
                    }
                }
                .padding(.bottom, 28)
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
        .onAppear {
            isFieldFocused = true
        }
        .task(id: "\(model.searchQuery)-\(searchEpoch)") {
            searchTimedOut = false
            let query = trimmedQuery
            guard !query.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(380))
            guard !Task.isCancelled else { return }
            model.submitSearch()
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            if results.songs.isEmpty && results.items.isEmpty && results.topResult == nil {
                searchTimedOut = true
            }
        }
    }

    // MARK: - Empty Query Suggestions

    @ViewBuilder
    private var suggestionsBody: some View {
        let picks = model.cachedCoverflowItems.prefix(12)
        if picks.isEmpty {
            Text("Type above to search Spotify's full catalog.")
                .font(.body)
                .foregroundStyle(Color.white.opacity(0.62))
                .frame(maxWidth: .infinity, minHeight: 200)
        } else {
            Text("Jump Back In")
                .font(.title3.weight(.bold))

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 224), spacing: 20)], spacing: 22) {
                ForEach(Array(picks)) { item in
                    cardTile(item)
                }
            }
        }
    }

    // MARK: - Live Search Results

    @ViewBuilder
    private var resultsBody: some View {
        if let top = results.topResult {
            VStack(alignment: .leading, spacing: 12) {
                Text("Top Result")
                    .font(.title3.weight(.bold))

                HStack(spacing: 18) {
                    artwork(url: top.artworkURL, cornerRadius: 16)
                        .frame(width: 96, height: 96)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(top.title)
                            .font(.title2.weight(.bold))
                            .lineLimit(1)
                        Text(top.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(Color.white.opacity(0.68))
                    }

                    Spacer()

                    Button {
                        if top.href.hasPrefix("/track/"), let firstSong = results.songs.first {
                            model.playSearchTrack(firstSong)
                        } else {
                            model.play(top)
                        }
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 52, height: 52)
                            .background(Circle().fill(spotifyGreen))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.lift)
                }
                .padding(16)
                .background {
                    if !model.isFrameless {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .overlay {
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                            }
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .onTapGesture {
                    if top.href.hasPrefix("/artist/") {
                        model.openArtist(href: top.href)
                    } else if top.href.hasPrefix("/playlist/") || top.href.hasPrefix("/album/") {
                        model.openDetail(top)
                    } else if let firstSong = results.songs.first {
                        model.playSearchTrack(firstSong)
                    }
                }
            }
        }

        if !results.songs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Songs")
                    .font(.title3.weight(.bold))

                LazyVStack(spacing: 2) {
                    ForEach(Array(results.songs.enumerated()), id: \.element.id) { offset, track in
                        songRow(track, number: offset + 1)
                    }
                }
            }
        }

        if !results.items.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Albums, Playlists & Artists")
                    .font(.title3.weight(.bold))

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 224), spacing: 20)], spacing: 22) {
                    ForEach(results.items) { item in
                        cardTile(item)
                    }
                }
            }
        }
    }

    private func songRow(_ track: SpotifyTrack, number: Int) -> some View {
        let isCurrent = !model.playback.title.isEmpty && model.playback.title == track.title
        return Button {
            model.playSearchTrack(track)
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
                    artwork(url: track.artworkURL, cornerRadius: 8)
                        .frame(width: 42, height: 42)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isCurrent ? spotifyGreen : Color.white)
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.64))
                        .lineLimit(1)
                }

                Spacer(minLength: 12)

                Text(track.duration)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.55))
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 58)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isCurrent ? spotifyGreen.opacity(0.16) : Color.clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private func cardTile(_ item: CoverflowItem) -> some View {
        VStack(alignment: .center, spacing: 8) {
            artwork(url: item.artworkURL, cornerRadius: 16)
                .aspectRatio(1, contentMode: .fit)
            Text(item.title)
                .font(.headline)
                .lineLimit(1)
            Text(item.subtitle)
                .font(.subheadline)
                .foregroundStyle(Color.white.opacity(0.66))
                .lineLimit(2, reservesSpace: true)
        }
        .multilineTextAlignment(.center)
        .padding(8)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .hoverEffect(.highlight)
        .onTapGesture {
            if item.href.hasPrefix("/artist/") {
                model.openArtist(href: item.href)
            } else if item.href.hasPrefix("/playlist/") || item.href.hasPrefix("/album/") || item.href.hasPrefix("/collection/") {
                model.openDetail(item)
            } else {
                model.play(item)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                model.play(item)
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(spotifyGreen))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.lift)
            .padding(16)
        }
    }

    private func artwork(url: String, cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return shape
            .fill(LinearGradient(
                colors: [spotifyGreen.opacity(0.55), Color.black.opacity(0.35)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
            .overlay {
                if !url.isEmpty {
                    CachedAsyncImage(urlString: url) {
                        Color.clear
                    }
                }
            }
            .clipShape(shape)
    }
}
