//
//  SpotifyTrackMatcher.swift
//  Nugget
//
//  Lazily resolves a synced Spotify track ("sp_<spotifyId>") to the best
//  matching YouTube Music song (videoId) and caches the mapping in SQLite so
//  subsequent plays/downloads reuse the YouTube Premium or normal audio path.
//

import Foundation

enum SpotifyMatchError: LocalizedError {
    case trackNotFound(String)
    case noYouTubeMatch(String)

    var errorDescription: String? {
        switch self {
        case .trackNotFound(let id):
            return "Spotify track metadata not found for \(id)."
        case .noYouTubeMatch(let title):
            return "No YouTube match found for \"\(title)\"."
        }
    }
}

actor SpotifyTrackMatcher {
    static let shared = SpotifyTrackMatcher()

    private var inflight: [String: Task<SongItem, Error>] = [:]

    private init() {}

    nonisolated static func isSyntheticId(_ videoId: String) -> Bool {
        SpotifyTrackEntity.isSyntheticVideoId(videoId)
    }

    /// Resolves any `SongItem` (which may carry a `"sp_<id>"` synthetic videoId)
    /// into a playable `SongItem` with a real YouTube `videoId`.
    func resolveSongItem(for song: SongItem) async throws -> SongItem {
        guard let spotifyId = SpotifyTrackEntity.spotifyTrackId(fromSynthetic: song.videoId) else {
            return song
        }
        return try await resolve(spotifyTrackId: spotifyId, fallbackSong: song)
    }

    /// Resolves a `"sp_<id>"` synthetic videoId using stored Spotify metadata or
    /// the current `NowPlaying` queue item.
    func resolve(syntheticVideoId: String) async throws -> SongItem {
        guard let spotifyId = SpotifyTrackEntity.spotifyTrackId(fromSynthetic: syntheticVideoId) else {
            throw SpotifyMatchError.trackNotFound(syntheticVideoId)
        }
        let queueSong = await MainActor.run {
            NowPlaying.shared.queueSongs.first { $0.videoId == syntheticVideoId }
        }
        return try await resolve(spotifyTrackId: spotifyId, fallbackSong: queueSong)
    }

    func resolve(spotifyTrackId: String, fallbackSong: SongItem? = nil) async throws -> SongItem {
        let stored = try? await SpotifyLibraryStore.shared.fetchTrack(id: spotifyTrackId)
        if let stored, let cachedVideoId = stored.youtubeVideoId, !cachedVideoId.isEmpty {
            return stored.toSongItem()
        }

        if let existingTask = inflight[spotifyTrackId] {
            return try await existingTask.value
        }

        let task = Task<SongItem, Error> {
            let title: String
            let artist: String
            let album: String?
            let duration: Int
            let thumbnailUrl: String?
            let isExplicit: Bool
            let likeStatus: String?

            if let stored {
                title = stored.title
                artist = stored.artistName
                album = stored.albumName
                duration = stored.duration
                thumbnailUrl = stored.thumbnailUrl
                isExplicit = stored.isExplicit
                likeStatus = stored.liked ? "LIKE" : nil
            } else if let fallbackSong {
                title = fallbackSong.title
                artist = fallbackSong.artists.map(\.name).joined(separator: ", ")
                album = fallbackSong.album
                duration = fallbackSong.duration
                thumbnailUrl = fallbackSong.thumbnailUrl
                isExplicit = fallbackSong.isExplicit
                likeStatus = fallbackSong.likeStatus
            } else {
                throw SpotifyMatchError.trackNotFound(spotifyTrackId)
            }

            guard let matched = try await searchBestYouTubeMatch(
                title: title,
                artist: artist,
                expectedDuration: duration
            ) else {
                throw SpotifyMatchError.noYouTubeMatch("\(title) - \(artist)")
            }

            try? await SpotifyLibraryStore.shared.saveMatchedYouTubeVideoId(
                matched.videoId,
                forSpotifyTrackId: spotifyTrackId
            )

            let resolved = SongItem(
                videoId: matched.videoId,
                title: title,
                artists: stored?.toSongItem().artists ?? fallbackSong?.artists ?? matched.artists,
                album: album ?? matched.album,
                albumId: matched.albumId,
                duration: matched.duration > 0 ? matched.duration : duration,
                thumbnailUrl: thumbnailUrl ?? matched.thumbnailUrl,
                isExplicit: isExplicit,
                playlistId: fallbackSong?.playlistId,
                likeStatus: likeStatus ?? fallbackSong?.likeStatus,
                musicVideoType: matched.musicVideoType
            )

            Log.spotify.info("Matched Spotify track '\(title)' (\(spotifyTrackId)) -> \(matched.videoId)")
            await MainActor.run {
                NotificationCenter.default.post(
                    name: .spotifyTrackMatched,
                    object: nil,
                    userInfo: ["spotifyTrackId": spotifyTrackId, "videoId": matched.videoId]
                )
            }
            return resolved
        }

        inflight[spotifyTrackId] = task
        defer { inflight.removeValue(forKey: spotifyTrackId) }
        return try await task.value
    }

    // MARK: - YouTube Music search & scoring

    private func searchBestYouTubeMatch(
        title: String,
        artist: String,
        expectedDuration: Int
    ) async throws -> SongItem? {
        let cleanedTitle = CanvasText.cleanedTrack(title)
        let primaryArtist = artist
            .components(separatedBy: CharacterSet(charactersIn: ",&•·"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? artist

        let queries = Array(Set([
            "\(cleanedTitle) \(primaryArtist)".trimmingCharacters(in: .whitespacesAndNewlines),
            "\(title) \(artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        ])).filter { !$0.isEmpty }

        for query in queries {
            let raw = try await InnerTubeClient.nuggetShared.search(query: query, params: nil, client: .webRemix)
            let sections = SearchParser.parseSearchResults(from: raw)
            let candidates = sections.flatMap { section in
                section.items.compactMap { item -> SongItem? in
                    if case .song(let song) = item { return song }
                    return nil
                }
            }
            if let best = bestCandidate(
                from: candidates,
                wantTitle: title,
                wantArtist: artist,
                expectedDuration: expectedDuration
            ) {
                return best
            }
        }
        return nil
    }

    private func bestCandidate(
        from candidates: [SongItem],
        wantTitle: String,
        wantArtist: String,
        expectedDuration: Int
    ) -> SongItem? {
        guard !candidates.isEmpty else { return nil }
        let normWantTitle = CanvasText.normalized(CanvasText.cleanedTrack(wantTitle))
        let wantArtists = Set(CanvasText.splitArtists(wantArtist))

        var bestScore = Int.min
        var bestSong: SongItem?

        for (index, candidate) in candidates.enumerated() {
            var score = max(0, 20 - index * 2)

            let normGotTitle = CanvasText.normalized(CanvasText.cleanedTrack(candidate.title))
            if normGotTitle == normWantTitle {
                score += 100
            } else if normGotTitle.contains(normWantTitle) || normWantTitle.contains(normGotTitle) {
                score += 55
            }

            let gotArtists = Set(candidate.artists.map { CanvasText.normalized($0.name) }.filter { !$0.isEmpty })
            let exactArtistHits = wantArtists.intersection(gotArtists).count
            score += exactArtistHits * 60
            if exactArtistHits == 0 {
                let joinedGot = gotArtists.joined(separator: " ")
                for want in wantArtists where joinedGot.contains(want) {
                    score += 30
                }
            }

            if expectedDuration > 0 && candidate.duration > 0 {
                let diff = abs(candidate.duration - expectedDuration)
                if diff <= 3 {
                    score += 50
                } else if diff <= 10 {
                    score += 30
                } else if diff <= 25 {
                    score += 10
                } else if diff > 45 {
                    score -= 40
                }
            }

            if !candidate.isMusicVideo {
                score += 20
            }
            if candidate.musicVideoType == "MUSIC_VIDEO_TYPE_ATV" {
                score += 15
            }

            if score > bestScore {
                bestScore = score
                bestSong = candidate
            }
        }

        return bestSong
    }
}
