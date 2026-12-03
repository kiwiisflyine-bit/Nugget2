//
//  SpotifyDetailViews.swift
//  Nugget
//
//  Detail screens for Spotify Liked Songs, Playlists, Albums, and Artists.
//  Tracks display their Spotify metadata and lazily resolve to YouTube audio
//  streams (using the YouTube Premium account when available, or normal
//  quality fallback) via SpotifyTrackMatcher at playback/download time.
//

import SwiftUI

// MARK: - Spotify Playlist / Liked Songs Detail

struct SpotifyPlaylistDetailView: View {
    let playlistId: String?
    let isLikedSongs: Bool

    @Environment(SettingsStore.self) private var settings
    @State private var title = ""
    @State private var subtitle: String?
    @State private var thumbnailUrl: String?
    @State private var songs: [SongItem] = []
    @State private var isLoading = true
    @State private var isSyncing = false
    @State private var errorMessage: String?
    @State private var likedSort: LibrarySongSort = .recentlyAdded
    @State private var pendingRoute: DetailRoute?
    @State private var showMoreSheet = false

    init(playlistId: String) {
        self.playlistId = playlistId
        self.isLikedSongs = false
    }

    init(likedSongs: Bool) {
        self.playlistId = nil
        self.isLikedSongs = likedSongs
    }

    var body: some View {
        ScrollView {
            if isLoading && songs.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 280)
            } else if let errorMessage, songs.isEmpty {
                ContentUnavailableView(
                    "Unable to Load",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else {
                LazyVStack(spacing: 0) {
                    headerView
                        .padding(.bottom, 8)

                    if isLikedSongs {
                        HStack {
                            Spacer()
                            Picker("Sort", selection: $likedSort) {
                                ForEach(LibrarySongSort.allCases) { sort in
                                    Text(sort.displayName).tag(sort)
                                }
                            }
                            .pickerStyle(.menu)
                        }
                        .padding(.horizontal, DesignTokens.screenHPadding)
                    }

                    if songs.isEmpty {
                        VStack(spacing: 8) {
                            Spacer().frame(height: 40)
                            Text("No songs found")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    } else {
                        ForEach(Array(songs.enumerated()), id: \.offset) { _, song in
                            SongRowView(
                                song: song,
                                onTap: {
                                    PlaybackQueue.play(song, in: songs, log: Log.spotify, context: "spotifyPlaylist")
                                },
                                onNavigate: { pendingRoute = $0 }
                            )
                        }
                    }
                }
            }
        }
        .scrollIndicators(.automatic)
        .miniPlayerTracksScroll()
        .navigationTitle(title.isEmpty ? (isLikedSongs ? "Spotify Liked Songs" : "Spotify Playlist") : title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadFromCache()
            await refreshRemoteIfNeeded()
        }
        .onChange(of: likedSort) {
            Task { await loadFromCache() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .spotifyTrackMatched)) { _ in
            Task { await loadFromCache() }
        }
        .refreshable {
            await refreshRemoteIfNeeded(force: true)
        }
        .detailRouteSheet(item: $pendingRoute)
        .sheet(isPresented: $showMoreSheet) {
            SpotifyCollectionActionSheet(
                title: title,
                songCount: songs.count,
                isSyncing: isSyncing,
                onSync: { Task { await refreshRemoteIfNeeded(force: true) } },
                onDownloadAll: downloadAll
            )
            .presentationDetents([.height(220)])
        }
    }

    @ViewBuilder
    private var headerView: some View {
        VStack(spacing: 12) {
            if isLikedSongs {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(
                            LinearGradient(
                                colors: [settings.accentColor.opacity(0.6), settings.accentColor],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 200, height: 200)
                    Image(systemName: "heart.fill")
                        .font(.system(size: 64))
                        .foregroundColor(.white)
                }
                .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
            } else if let thumbnailUrl {
                HeroArtworkView(url: thumbnailUrl)
            } else {
                let songArtwork = songs.prefix(4).compactMap(\.thumbnailUrl)
                if songArtwork.count >= 4 {
                    ArtworkMosaicView(urls: songArtwork)
                } else if let firstArtwork = songArtwork.first {
                    HeroArtworkView(url: firstArtwork)
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(LinearGradient(colors: [.green.opacity(0.7), .green], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 200, height: 200)
                        .overlay(
                            Image(systemName: "music.note.list")
                                .font(.system(size: 60))
                                .foregroundColor(.white.opacity(0.85))
                        )
                        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
                }
            }

            Text(title.isEmpty ? (isLikedSongs ? "Liked Songs" : "Playlist") : title)
                .font(.title2)
                .fontWeight(.bold)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            let meta = metaParts
            if !meta.isEmpty {
                Text(meta.joined(separator: " | "))
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            PlaybackControlsView(
                accent: settings.accentColor,
                showsMore: true,
                onPlay: { PlaybackQueue.play(songs, log: Log.spotify, context: "spotifyPlayAll") },
                onShuffle: { PlaybackQueue.playShuffled(songs, log: Log.spotify, context: "spotifyShuffle") },
                onMore: { showMoreSheet = true }
            )
        }
        .padding(.vertical, 16)
    }

    private var metaParts: [String] {
        var parts: [String] = []
        if !songs.isEmpty {
            parts.append("\(songs.count) song\(songs.count == 1 ? "" : "s")")
        }
        let totalDuration = songs.reduce(0) { $0 + $1.duration }
        if totalDuration > 0 {
            parts.append(totalDuration.formattedDuration)
        }
        return parts
    }

    private func loadFromCache() async {
        do {
            if isLikedSongs {
                title = "Spotify Liked Songs"
                let tracks = try await SpotifyLibraryStore.shared.fetchLikedTracks(sort: likedSort)
                songs = tracks.toSongItems()
            } else if let playlistId {
                if let header = try await SpotifyLibraryStore.shared.fetchPlaylist(id: playlistId) {
                    title = header.name
                    subtitle = header.ownerName
                    thumbnailUrl = header.thumbnailUrl
                }
                let tracks = try await SpotifyLibraryStore.shared.fetchPlaylistTracks(playlistId: playlistId)
                songs = tracks.toSongItems()
            }
            isLoading = false
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    private func refreshRemoteIfNeeded(force: Bool = false) async {
        guard SpotifyAccountStore.shared.isLoggedIn else { return }
        if !force && !songs.isEmpty { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            if isLikedSongs {
                try await SpotifyLibraryService.shared.forceFullSync()
            } else if let playlistId {
                _ = try await SpotifyLibraryService.shared.syncPlaylistDetail(playlistId: playlistId)
            }
            await loadFromCache()
            errorMessage = nil
        } catch {
            if songs.isEmpty {
                errorMessage = error.localizedDescription
            }
            Log.spotify.error("Failed to refresh Spotify playlist: \(error.localizedDescription)")
        }
    }

    private func downloadAll() {
        if isLikedSongs, likedSort != .recentlyAdded {
            Task {
                let ordered = (try? await SpotifyLibraryStore.shared.fetchLikedTracks(sort: .recentlyAdded)) ?? []
                let target = ordered.isEmpty ? Array(songs.reversed()) : Array(ordered.toSongItems().reversed())
                DownloadManager.shared.enqueueDownloads(songs: target)
            }
            return
        }
        DownloadManager.shared.enqueueDownloads(songs: Array(songs.reversed()))
    }
}

// MARK: - Spotify Album Detail

struct SpotifyAlbumDetailView: View {
    let albumId: String

    @Environment(SettingsStore.self) private var settings
    @State private var album: SpotifyAlbumEntity?
    @State private var songs: [SongItem] = []
    @State private var isLoading = true
    @State private var isSyncing = false
    @State private var errorMessage: String?
    @State private var pendingRoute: DetailRoute?
    @State private var showMoreSheet = false

    var body: some View {
        ScrollView {
            if isLoading && songs.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 280)
            } else if let errorMessage, songs.isEmpty {
                ContentUnavailableView(
                    "Unable to Load",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else {
                LazyVStack(spacing: 0) {
                    VStack(spacing: 12) {
                        if let url = album?.thumbnailUrl {
                            HeroArtworkView(url: url)
                        }
                        Text(album?.title ?? "Album")
                            .font(.title2)
                            .fontWeight(.bold)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        if let artistName = album?.artistName, !artistName.isEmpty {
                            Text(artistName)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        if !songs.isEmpty {
                            let totalDuration = songs.reduce(0) { $0 + $1.duration }
                            let meta = [
                                "\(songs.count) song\(songs.count == 1 ? "" : "s")",
                                totalDuration > 0 ? totalDuration.formattedDuration : nil
                            ].compactMap { $0 }
                            Text(meta.joined(separator: " | "))
                                .font(.subheadline)
                                .foregroundStyle(.tertiary)
                        }
                        PlaybackControlsView(
                            accent: settings.accentColor,
                            showsMore: true,
                            onPlay: { PlaybackQueue.play(songs, log: Log.spotify, context: "spotifyAlbumAll") },
                            onShuffle: { PlaybackQueue.playShuffled(songs, log: Log.spotify, context: "spotifyAlbumShuffle") },
                            onMore: { showMoreSheet = true }
                        )
                    }
                    .padding(.vertical, 16)

                    ForEach(Array(songs.enumerated()), id: \.offset) { _, song in
                        SongRowView(
                            song: song,
                            onTap: {
                                PlaybackQueue.play(song, in: songs, log: Log.spotify, context: "spotifyAlbum")
                            },
                            onNavigate: { pendingRoute = $0 }
                        )
                    }
                }
            }
        }
        .scrollIndicators(.automatic)
        .miniPlayerTracksScroll()
        .navigationTitle(album?.title ?? "Spotify Album")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadFromCache()
            await refreshRemoteIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .spotifyTrackMatched)) { _ in
            Task { await loadFromCache() }
        }
        .refreshable {
            await refreshRemoteIfNeeded(force: true)
        }
        .detailRouteSheet(item: $pendingRoute)
        .sheet(isPresented: $showMoreSheet) {
            SpotifyCollectionActionSheet(
                title: album?.title ?? "Album",
                songCount: songs.count,
                isSyncing: isSyncing,
                onSync: { Task { await refreshRemoteIfNeeded(force: true) } },
                onDownloadAll: { DownloadManager.shared.enqueueDownloads(songs: Array(songs.reversed())) }
            )
            .presentationDetents([.height(220)])
        }
    }

    private func loadFromCache() async {
        do {
            album = try await SpotifyLibraryStore.shared.fetchAlbum(id: albumId)
            let tracks = try await SpotifyLibraryStore.shared.fetchAlbumTracks(albumId: albumId)
            songs = tracks.toSongItems()
            isLoading = false
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    private func refreshRemoteIfNeeded(force: Bool = false) async {
        guard SpotifyAccountStore.shared.isLoggedIn else { return }
        if !force && !songs.isEmpty { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            _ = try await SpotifyLibraryService.shared.syncAlbumDetail(albumId: albumId)
            await loadFromCache()
            errorMessage = nil
        } catch {
            if songs.isEmpty {
                errorMessage = error.localizedDescription
            }
            Log.spotify.error("Failed to refresh Spotify album: \(error.localizedDescription)")
        }
    }
}

// MARK: - Spotify Artist Detail

struct SpotifyArtistDetailView: View {
    let artistId: String

    @Environment(SettingsStore.self) private var settings
    @State private var artist: SpotifyArtistEntity?
    @State private var topSongs: [SongItem] = []
    @State private var albums: [SpotifyAlbumEntity] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var pendingRoute: DetailRoute?

    var body: some View {
        ScrollView {
            if isLoading && topSongs.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 280)
            } else if let errorMessage, topSongs.isEmpty && albums.isEmpty {
                ContentUnavailableView(
                    "Unable to Load",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else {
                LazyVStack(alignment: .leading, spacing: 16) {
                    VStack(spacing: 12) {
                        if let url = artist?.thumbnailUrl {
                            AsyncImageView(url: url)
                                .frame(width: 160, height: 160)
                                .clipShape(Circle())
                                .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
                        }
                        Text(artist?.name ?? "Artist")
                            .font(.title2)
                            .fontWeight(.bold)
                        if !topSongs.isEmpty {
                            PlaybackControlsView(
                                accent: settings.accentColor,
                                showsMore: false,
                                onPlay: { PlaybackQueue.play(topSongs, log: Log.spotify, context: "spotifyArtistAll") },
                                onShuffle: { PlaybackQueue.playShuffled(topSongs, log: Log.spotify, context: "spotifyArtistShuffle") }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)

                    if !topSongs.isEmpty {
                        Text("Top Tracks")
                            .font(.title3)
                            .fontWeight(.bold)
                            .padding(.horizontal, DesignTokens.screenHPadding)

                        LazyVStack(spacing: 0) {
                            ForEach(Array(topSongs.enumerated()), id: \.offset) { _, song in
                                SongRowView(
                                    song: song,
                                    onTap: {
                                        PlaybackQueue.play(song, in: topSongs, log: Log.spotify, context: "spotifyArtist")
                                    },
                                    onNavigate: { pendingRoute = $0 }
                                )
                            }
                        }
                    }

                    if !albums.isEmpty {
                        Text("Albums")
                            .font(.title3)
                            .fontWeight(.bold)
                            .padding(.horizontal, DesignTokens.screenHPadding)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 14) {
                                ForEach(albums, id: \.id) { album in
                                    NavigationLink(value: DetailRoute.spotifyAlbum(albumId: album.id)) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            AsyncImageView(url: album.thumbnailUrl)
                                                .frame(width: 140, height: 140)
                                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                            Text(album.title)
                                                .font(.callout)
                                                .lineLimit(1)
                                                .frame(width: 140, alignment: .leading)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, DesignTokens.screenHPadding)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
        }
        .scrollIndicators(.automatic)
        .miniPlayerTracksScroll()
        .navigationTitle(artist?.name ?? "Spotify Artist")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await load()
        }
        .detailRouteSheet(item: $pendingRoute)
    }

    private func load() async {
        artist = try? await SpotifyLibraryStore.shared.fetchArtist(id: artistId)
        guard SpotifyAccountStore.shared.isLoggedIn else {
            isLoading = false
            return
        }
        do {
            let overview = try await SpotifyLibraryService.shared.fetchArtistOverview(artistId: artistId)
            if let fetchedArtist = overview.artist {
                artist = fetchedArtist
            }
            topSongs = overview.topTracks.toSongItems()
            albums = overview.albums
            isLoading = false
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }
}

// MARK: - Action Sheet

private struct SpotifyCollectionActionSheet: View {
    let title: String
    let songCount: Int
    let isSyncing: Bool
    let onSync: () -> Void
    let onDownloadAll: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Button {
                    dismiss()
                    onSync()
                } label: {
                    Label(isSyncing ? "Syncing..." : "Sync from Spotify", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(isSyncing)

                Button {
                    dismiss()
                    onDownloadAll()
                } label: {
                    Label("Download All (\(songCount))", systemImage: "arrow.down.circle")
                }
                .disabled(songCount == 0)
            }
            .navigationTitle(title.isEmpty ? "Options" : title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
