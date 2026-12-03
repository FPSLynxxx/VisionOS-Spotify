import SwiftUI

/// Native Apple Music–style library ("Full Apple Music" in the preview): a Library sidebar and a
/// Made For You / Playlists grid or a playlist tracklist. Spotify's page stays mounted and hidden
/// underneath; this view only reads scraped state and drives the page through the model.
struct LibraryView: View {
    @ObservedObject var model: SpotifyWebViewModel

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 268)
                .background(Color.black.opacity(model.isFrameless ? 0 : 0.22))

            Divider().overlay(Color.white.opacity(0.10))

            VStack(alignment: .leading, spacing: 16) {
                header
                searchField
                if let detail = model.libraryDetail {
                    detailBody(detail)
                } else {
                    gridBody
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 26)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .glassBackgroundEffect(
            in: RoundedRectangle(cornerRadius: 34, style: .continuous),
            displayMode: model.isFrameless ? .never : .always
        )
    }

    // MARK: - Data

    private var homeMixes: [CoverflowItem] { model.coverflowLibrary.mixes }
    private var homeRecents: [CoverflowItem] {
        let mixes = Set(homeMixes.map(\.href))
        return model.coverflowLibrary.recents.filter { !mixes.contains($0.href) }
    }

    /// Saved library rows not already shown as a mix or recent.
    private var homeLibrary: [CoverflowItem] {
        let shown = Set((homeMixes + homeRecents).map(\.href))
        return model.coverflowLibrary.libraryRows.filter { !shown.contains($0.href) }
    }

    /// Sidebar list: everything known, mixes first.
    private var allPlaylists: [CoverflowItem] {
        homeMixes + homeRecents + homeLibrary
    }

    private func matchesSearch(_ text: String...) -> Bool {
        let query = model.librarySearch.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        return text.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private var madeForTitle: String {
        model.playback.userName.isEmpty ? "Made For You" : "Made For \(model.playback.userName)"
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Library")
                .font(.title2.weight(.bold))
                .padding(.horizontal, 12)
            Text("\(allPlaylists.count) Playlists")
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.62))
                .padding(.horizontal, 12)
                .padding(.bottom, 10)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    sidebarRow(
                        title: madeForTitle,
                        subtitle: "\(homeMixes.count) mixes",
                        artworkURL: nil,
                        systemIcon: "sparkles",
                        isSelected: model.libraryDetail == nil
                    ) {
                        model.goHome()
                    }
                    sidebarRow(
                        title: "Liked Songs",
                        subtitle: "Your saved songs",
                        artworkURL: nil,
                        systemIcon: "heart.fill",
                        isSelected: model.libraryDetail?.href == SpotifyWebViewModel.likedSongsItem.href
                    ) {
                        model.openLikedSongs()
                    }
                    ForEach(allPlaylists) { item in
                        sidebarRow(
                            title: item.title,
                            subtitle: item.subtitle,
                            artworkURL: item.artworkURL,
                            systemIcon: nil,
                            isSelected: model.libraryDetail?.href == item.href
                        ) {
                            model.openDetail(item)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 26)
        .padding(.bottom, 12)
    }

    private func sidebarRow(
        title: String,
        subtitle: String,
        artworkURL: String?,
        systemIcon: String?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                artwork(url: artworkURL, systemIcon: systemIcon, cornerRadius: 8)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.6))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.16))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    // MARK: - Header & Search

    private var header: some View {
        HStack(spacing: 12) {
            if model.libraryDetail != nil {
                pillButton("Back", systemImage: "chevron.left", primary: false) {
                    model.closeDetail()
                }
            }
            Text(headerTitle)
                .font(.largeTitle.weight(.bold))
                .lineLimit(1)
            Spacer(minLength: 12)
            if let detail = model.libraryDetail {
                pillButton("Play", systemImage: "play.fill", primary: true) {
                    model.play(detail)
                }
                pillButton("Shuffle", systemImage: "shuffle", primary: false) {
                    model.play(detail, shuffle: true)
                }
            } else {
                pillButton("Refresh", systemImage: "arrow.clockwise", primary: false) {
                    model.refreshLibrary()
                }
                pillButton("Quick Shuffle", systemImage: "shuffle", primary: true) {
                    model.quickShuffle()
                }
                .disabled(model.cachedCoverflowItems.isEmpty)
                pillButton("Coverflow", systemImage: "rectangle.stack", primary: false) {
                    model.toggleCoverflow()
                }
            }
        }
    }

    private var headerTitle: String {
        if let detail = model.libraryDetail { return detail.title }
        return madeForTitle
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.white.opacity(0.6))
            TextField(model.libraryDetail == nil ? "Search playlists and mixes" : "Search tracks and artists", text: $model.librarySearch)
                .textFieldStyle(.plain)
            if !model.librarySearch.isEmpty {
                Button {
                    model.librarySearch = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black.opacity(0.22))
        )
    }

    // MARK: - Grid (Made For You / Playlists)

    private struct GridSection: Identifiable {
        let title: String
        let items: [CoverflowItem]
        var id: String { title }
    }

    @ViewBuilder
    private var gridBody: some View {
        let sections = [
            GridSection(title: "Mixes", items: homeMixes),
            GridSection(title: "Recently Played", items: homeRecents),
            GridSection(title: "Your Library", items: homeLibrary)
        ]
        let filtered = sections
            .map { GridSection(title: $0.title, items: $0.items.filter { matchesSearch($0.title, $0.subtitle) }) }
            .filter { !$0.items.isEmpty }

        if filtered.isEmpty {
            VStack(spacing: 14) {
                emptyState(
                    !model.librarySearch.isEmpty ? "No playlists match “\(model.librarySearch)”."
                        : model.playback.isLoggedIn ? "Loading your mixes and recently played from Spotify…"
                        : "Sign in to Spotify to see your mixes and recently played."
                )
                if model.librarySearch.isEmpty && !model.playback.isLoggedIn {
                    pillButton("Sign in on the Spotify page", systemImage: "globe", primary: false) {
                        model.toggleSpotifyWeb()
                    }
                }
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(filtered) { section in
                        if !section.title.isEmpty {
                            Text(section.title)
                                .font(.title3.weight(.bold))
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 230), spacing: 20)], spacing: 22) {
                            ForEach(section.items) { item in
                                tile(item)
                            }
                        }
                    }
                }
                .padding(.bottom, 24)
            }
        }
    }

    /// Tap the tile to open its tracklist; the separate green button plays it directly.
    /// (Two sibling hit targets, no Button nested inside another Button.)
    private func tile(_ item: CoverflowItem) -> some View {
        VStack(alignment: .center, spacing: 8) {
            artwork(url: item.artworkURL, systemIcon: nil, cornerRadius: 16)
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
            model.openDetail(item)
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

    // MARK: - Detail (tracklist)

    @ViewBuilder
    private func detailBody(_ detail: CoverflowItem) -> some View {
        let tracks = model.detailTracks.filter { matchesSearch($0.title, $0.artist) }
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .bottom, spacing: 20) {
                    artwork(
                        url: detail.artworkURL,
                        systemIcon: detail.href == SpotifyWebViewModel.likedSongsItem.href ? "heart.fill" : nil,
                        cornerRadius: 18
                    )
                    .frame(width: 168, height: 168)
                    .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("PLAYLIST")
                            .font(.caption.weight(.semibold))
                            .tracking(1.2)
                            .foregroundStyle(Color.white.opacity(0.6))
                        Text(detail.title)
                            .font(.title.weight(.bold))
                            .lineLimit(2)
                        Text([detail.subtitle, model.detailTracks.isEmpty ? "" : "\(model.detailTracks.count) songs"]
                            .filter { !$0.isEmpty }
                            .joined(separator: " • "))
                            .font(.subheadline)
                            .foregroundStyle(Color.white.opacity(0.7))
                            .lineLimit(2)
                    }
                }

                if model.detailTracks.isEmpty {
                    emptyState("Loading tracks from Spotify…")
                } else if tracks.isEmpty {
                    emptyState("No tracks match “\(model.librarySearch)”.")
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { offset, track in
                            trackRow(track, number: offset + 1)
                        }
                    }
                }
            }
            .padding(.bottom, 24)
        }
    }

    private func trackRow(_ track: SpotifyTrack, number: Int) -> some View {
        let isCurrent = !model.playback.title.isEmpty && model.playback.title == track.title
        return HStack(spacing: 14) {
            Button {
                model.playTrack(track)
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
                    .frame(width: 32)

                    if !track.artworkURL.isEmpty {
                        artwork(url: track.artworkURL, systemIcon: nil, cornerRadius: 6)
                            .frame(width: 40, height: 40)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isCurrent ? spotifyGreen : Color.white)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.subheadline)
                            .foregroundStyle(Color.white.opacity(0.62))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !track.artistHref.isEmpty {
                Button {
                    model.openArtist(href: track.artistHref)
                } label: {
                    Image(systemName: "person.crop.circle")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.58))
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Open Artist")
            }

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
            .help(track.isLiked ? "Remove from Liked Songs" : "Add to Liked Songs")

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
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Shared

    /// The gradient shape owns the layout size; the image is only an overlay, so a large artwork
    /// download can never change the tile/row size.
    private func artwork(url: String?, systemIcon: String?, cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return shape
            .fill(LinearGradient(
                colors: [spotifyGreen.opacity(0.55), Color.black.opacity(0.35)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
            .overlay {
                if let systemIcon {
                    Image(systemName: systemIcon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .overlay {
                if let url, !url.isEmpty {
                    CachedAsyncImage(urlString: url) {
                        Color.clear
                    }
                }
            }
            .clipShape(shape)
    }

    private func pillButton(_ title: String, systemImage: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(primary ? Color.black : Color.white)
                .padding(.horizontal, 18)
                .frame(height: 44)
                .background(Capsule().fill(primary ? spotifyGreen : Color.white.opacity(0.14)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private func emptyState(_ message: String) -> some View {
        Text(message)
            .font(.body)
            .foregroundStyle(Color.white.opacity(0.62))
            .frame(maxWidth: .infinity, minHeight: 160)
    }
}
