//
//  SpotifyRadioService.swift
//  Nugget
//
//  Generates Spotify-based radio / "Up Next" / "Similar" queues for a seed song.
//  Each queued track carries Spotify metadata and lazily resolves to YouTube
//  audio (Premium or normal fallback) via SpotifyTrackMatcher at playback time.
//

import Foundation

actor SpotifyRadioService {
    static let shared = SpotifyRadioService()

    private init() {}

    func fetchRadio(
        for seed: SongItem,
        options: RadioOptions = .default
    ) async -> (songs: [SongItem], currentIndex: Int)? {
        let resolvedSeed = await SpotifyLibraryService.shared.resolveSpotifyTrack(for: seed)
        let seedTrackId = resolvedSeed?.id ?? SpotifyTrackEntity.spotifyTrackId(fromSynthetic: seed.videoId)

        var candidates: [SpotifyTrackEntity] = []

        if let trackId = seedTrackId {
            // 1. Official Spotify inspiredby-mix (Track Radio)
            if let radioPlaylistId = await SpotifyLibraryService.shared.fetchInspiredByMixPlaylistId(seedTrackId: trackId) {
                let mixTracks = await SpotifyLibraryService.shared.fetchPlaylistTracksUnstored(playlistId: radioPlaylistId)
                candidates.append(contentsOf: mixTracks)
            }

            // 2. REST recommendations fallback
            if candidates.count < 10 {
                let recs = await SpotifyLibraryService.shared.fetchRecommendationsREST(
                    seedTrackId: trackId,
                    limit: max(25, options.limit)
                )
                candidates.append(contentsOf: recs)
            }
        }

        // 3. Artist catalog / search tracks fallback
        if candidates.count < 8 {
            let primaryArtist = seed.artists.first?.name
                ?? resolvedSeed?.artistName.components(separatedBy: ",").first
                ?? ""
            let artistQuery = primaryArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !artistQuery.isEmpty {
                let catalog = await SpotifyLibraryService.shared.searchCatalog(query: artistQuery, limit: 15)
                candidates.append(contentsOf: catalog.songs)
                if let firstArtist = catalog.artists.first,
                   let overview = try? await SpotifyLibraryService.shared.fetchArtistOverview(artistId: firstArtist.id) {
                    candidates.append(contentsOf: overview.topTracks)
                }
            }
        }

        // 4. Local Spotify liked / library fallback if still sparse
        if candidates.count < 5 {
            if let liked = try? await SpotifyLibraryStore.shared.fetchLikedTracks(sort: .recentlyAdded) {
                candidates.append(contentsOf: liked.shuffled().prefix(15))
            }
        }

        guard !candidates.isEmpty else { return nil }

        // Deduplicate while excluding the seed itself
        var seenIds = Set<String>()
        if let seedTrackId { seenIds.insert(seedTrackId) }
        var filtered: [SpotifyTrackEntity] = []
        for track in candidates {
            guard seenIds.insert(track.id).inserted else { continue }
            if !SpotifyTrackMatcher.isSyntheticId(seed.videoId),
               track.youtubeVideoId == seed.videoId {
                continue
            }
            if !options.allowExplicit, track.isExplicit { continue }
            filtered.append(track)
        }

        guard !filtered.isEmpty else { return nil }

        switch options.style {
        case .similar:
            break
        case .variety:
            filtered.shuffle()
        case .deepCuts:
            if filtered.count > 4 {
                filtered = Array(filtered.dropFirst(3))
            }
        }

        let limited = Array(filtered.prefix(max(1, options.limit)))
        let queueSongs = [seed] + limited.toSongItems()
        return (queueSongs, 0)
    }

    func fetchSimilarTracks(for seed: SongItem, limit: Int = 25) async -> [SongItem] {
        var opts = RadioOptions.default
        opts.limit = limit
        guard let radio = await fetchRadio(for: seed, options: opts) else { return [] }
        return Array(radio.songs.dropFirst())
    }
}
