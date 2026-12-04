//
//  SpotifyLibraryStore.swift
//  Nugget
//
//  GRDB persistence helpers for synced Spotify playlists, albums, artists,
//  liked tracks, and cached YouTube videoId mappings.
//

import Foundation
import GRDB

actor SpotifyLibraryStore {
    static let shared = SpotifyLibraryStore()
    private let db = DatabaseService.shared

    private init() {}

    // MARK: - Reads

    func fetchPlaylists(limit: Int = 100) async throws -> [SpotifyPlaylistEntity] {
        try await db.fetchAll(
            SpotifyPlaylistEntity.self,
            sql: "SELECT * FROM spotify_playlist ORDER BY name COLLATE NOCASE LIMIT ?",
            arguments: [limit]
        )
    }

    func fetchAlbums(limit: Int = 100) async throws -> [SpotifyAlbumEntity] {
        try await db.fetchAll(
            SpotifyAlbumEntity.self,
            sql: "SELECT * FROM spotify_album ORDER BY title COLLATE NOCASE LIMIT ?",
            arguments: [limit]
        )
    }

    func fetchArtists(limit: Int = 100) async throws -> [SpotifyArtistEntity] {
        try await db.fetchAll(
            SpotifyArtistEntity.self,
            sql: "SELECT * FROM spotify_artist ORDER BY name COLLATE NOCASE LIMIT ?",
            arguments: [limit]
        )
    }

    func fetchLikedCount() async throws -> Int {
        try await db.read { db in
            try SpotifyTrackEntity.filter(Column("liked") == true).fetchCount(db)
        }
    }

    func fetchLikedTracks(sort: LibrarySongSort = .recentlyAdded) async throws -> [SpotifyTrackEntity] {
        try await db.read { db in
            var request = SpotifyTrackEntity.filter(Column("liked") == true)
            switch sort {
            case .recentlyAdded:
                request = request.order(Column("liked_position").asc, Column("updated_at").desc)
            case .title:
                request = request.order(Column("title").asc)
            case .artist:
                request = request.order(Column("artist_name").asc, Column("title").asc)
            case .mostPlayed:
                request = request.order(Column("liked_position").asc)
            }
            return try request.fetchAll(db)
        }
    }

    func fetchPlaylist(id: String) async throws -> SpotifyPlaylistEntity? {
        try await db.fetchOne(SpotifyPlaylistEntity.self, key: id)
    }

    func fetchPlaylistTracks(playlistId: String) async throws -> [SpotifyTrackEntity] {
        try await db.fetchAll(
            SpotifyTrackEntity.self,
            sql: """
                SELECT t.* FROM spotify_track t
                INNER JOIN spotify_playlist_track m ON m.track_id = t.id
                WHERE m.playlist_id = ?
                ORDER BY m.position ASC
                """,
            arguments: [playlistId]
        )
    }

    func fetchAlbum(id: String) async throws -> SpotifyAlbumEntity? {
        try await db.fetchOne(SpotifyAlbumEntity.self, key: id)
    }

    func fetchAlbumTracks(albumId: String) async throws -> [SpotifyTrackEntity] {
        try await db.fetchAll(
            SpotifyTrackEntity.self,
            sql: """
                SELECT t.* FROM spotify_track t
                INNER JOIN spotify_album_track m ON m.track_id = t.id
                WHERE m.album_id = ?
                ORDER BY m.position ASC
                """,
            arguments: [albumId]
        )
    }

    func fetchArtist(id: String) async throws -> SpotifyArtistEntity? {
        try await db.fetchOne(SpotifyArtistEntity.self, key: id)
    }

    func fetchTrack(id: String) async throws -> SpotifyTrackEntity? {
        try await db.fetchOne(SpotifyTrackEntity.self, key: id)
    }

    func findTrack(byYouTubeVideoId videoId: String) async throws -> SpotifyTrackEntity? {
        try await db.read { db in
            try SpotifyTrackEntity
                .filter(Column("youtube_video_id") == videoId)
                .fetchOne(db)
        }
    }

    func fetchLikedIdMap() async throws -> [String: Bool] {
        let rows = try await db.read { db in
            try SpotifyTrackEntity.filter(Column("liked") == true).fetchAll(db)
        }
        var map: [String: Bool] = [:]
        for row in rows {
            map[row.syntheticVideoId] = true
            if let ytId = row.youtubeVideoId, !ytId.isEmpty {
                map[ytId] = true
            }
        }
        return map
    }

    func fetchRecentPlayedTracks(limit: Int = 12) async throws -> [SpotifyTrackEntity] {
        try await db.fetchAll(
            SpotifyTrackEntity.self,
            sql: "SELECT * FROM spotify_track WHERE last_played_at IS NOT NULL ORDER BY last_played_at DESC LIMIT ?",
            arguments: [limit]
        )
    }

    func fetchMostPlayedTracks(limit: Int = 20) async throws -> [SpotifyTrackEntity] {
        try await db.fetchAll(
            SpotifyTrackEntity.self,
            sql: "SELECT * FROM spotify_track WHERE play_count > 0 ORDER BY play_count DESC, last_played_at DESC LIMIT ?",
            arguments: [limit]
        )
    }

    func fetchForgottenLikedTracks(days: Int = 45, limit: Int = 12) async throws -> [SpotifyTrackEntity] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        return try await db.fetchAll(
            SpotifyTrackEntity.self,
            sql: """
                SELECT * FROM spotify_track
                WHERE liked = 1 AND (last_played_at IS NULL OR last_played_at < ?)
                ORDER BY play_count ASC, liked_position DESC
                LIMIT ?
                """,
            arguments: [cutoff, limit]
        )
    }

    func fetchPlaylistTrackCounts() async throws -> [String: Int] {
        try await db.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT playlist_id, COUNT(*) AS cnt FROM spotify_playlist_track GROUP BY playlist_id"
            )
            var counts: [String: Int] = [:]
            for row in rows {
                if let id = row["playlist_id"] as? String, let cnt = row["cnt"] as? Int {
                    counts[id] = cnt
                }
            }
            return counts
        }
    }

    // MARK: - Writes

    func saveLibraryOverview(
        playlists: [SpotifyPlaylistEntity],
        albums: [SpotifyAlbumEntity],
        artists: [SpotifyArtistEntity]
    ) async throws {
        try await db.write { db in
            for playlist in playlists {
                try playlist.save(db)
            }
            if !playlists.isEmpty {
                let ids = playlists.map(\.id)
                let placeholders = DatabaseService.placeholders(count: ids.count)
                try db.execute(
                    sql: "DELETE FROM spotify_playlist_track WHERE playlist_id NOT IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
                try db.execute(
                    sql: "DELETE FROM spotify_playlist WHERE id NOT IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
            }

            for album in albums {
                try album.save(db)
            }
            if !albums.isEmpty {
                let ids = albums.map(\.id)
                let placeholders = DatabaseService.placeholders(count: ids.count)
                try db.execute(
                    sql: "DELETE FROM spotify_album_track WHERE album_id NOT IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
                try db.execute(
                    sql: "DELETE FROM spotify_album WHERE id NOT IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
            }

            for artist in artists {
                try artist.save(db)
            }
            if !artists.isEmpty {
                let ids = artists.map(\.id)
                let placeholders = DatabaseService.placeholders(count: ids.count)
                try db.execute(
                    sql: "DELETE FROM spotify_artist WHERE id NOT IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
            }
        }
    }

    func saveLikedTracks(_ tracks: [SpotifyTrackEntity]) async throws {
        try await db.write { db in
            try db.execute(sql: "UPDATE spotify_track SET liked = 0, liked_position = NULL WHERE liked = 1")
            for (index, incoming) in tracks.enumerated() {
                let existing = try SpotifyTrackEntity.fetchOne(db, key: incoming.id)
                var merged = incoming
                merged.liked = true
                merged.likedPosition = index
                merged.youtubeVideoId = existing?.youtubeVideoId ?? incoming.youtubeVideoId
                merged.lastPlayedAt = existing?.lastPlayedAt
                merged.playCount = existing?.playCount ?? 0
                try merged.save(db)
            }
        }
    }

    func savePlaylistTracks(playlistId: String, tracks: [SpotifyTrackEntity], updatedHeader: SpotifyPlaylistEntity? = nil) async throws {
        try await db.write { db in
            if let header = updatedHeader {
                try header.save(db)
            }
            try db.execute(sql: "DELETE FROM spotify_playlist_track WHERE playlist_id = ?", arguments: [playlistId])
            for (index, incoming) in tracks.enumerated() {
                let existing = try SpotifyTrackEntity.fetchOne(db, key: incoming.id)
                var merged = incoming
                merged.liked = existing?.liked ?? incoming.liked
                merged.likedPosition = existing?.likedPosition
                merged.youtubeVideoId = existing?.youtubeVideoId ?? incoming.youtubeVideoId
                merged.lastPlayedAt = existing?.lastPlayedAt
                merged.playCount = existing?.playCount ?? 0
                try merged.save(db)

                let map = SpotifyPlaylistTrackMap(playlistId: playlistId, trackId: incoming.id, position: index)
                try map.insert(db, onConflict: .replace)
            }
        }
    }

    func saveAlbumTracks(albumId: String, tracks: [SpotifyTrackEntity], updatedHeader: SpotifyAlbumEntity? = nil) async throws {
        try await db.write { db in
            if let header = updatedHeader {
                try header.save(db)
            }
            try db.execute(sql: "DELETE FROM spotify_album_track WHERE album_id = ?", arguments: [albumId])
            for (index, incoming) in tracks.enumerated() {
                let existing = try SpotifyTrackEntity.fetchOne(db, key: incoming.id)
                var merged = incoming
                merged.liked = existing?.liked ?? incoming.liked
                merged.likedPosition = existing?.likedPosition
                merged.youtubeVideoId = existing?.youtubeVideoId ?? incoming.youtubeVideoId
                merged.lastPlayedAt = existing?.lastPlayedAt
                merged.playCount = existing?.playCount ?? 0
                try merged.save(db)

                let map = SpotifyAlbumTrackMap(albumId: albumId, trackId: incoming.id, position: index)
                try map.insert(db, onConflict: .replace)
            }
        }
    }

    func upsertTracks(_ tracks: [SpotifyTrackEntity]) async throws {
        guard !tracks.isEmpty else { return }
        try await db.write { db in
            for incoming in tracks {
                let existing = try SpotifyTrackEntity.fetchOne(db, key: incoming.id)
                var merged = incoming
                merged.liked = existing?.liked ?? incoming.liked
                merged.likedPosition = existing?.likedPosition ?? incoming.likedPosition
                merged.youtubeVideoId = existing?.youtubeVideoId ?? incoming.youtubeVideoId
                merged.lastPlayedAt = existing?.lastPlayedAt ?? incoming.lastPlayedAt
                merged.playCount = max(existing?.playCount ?? 0, incoming.playCount)
                try merged.save(db)
            }
        }
    }

    func setTrackLiked(_ track: SpotifyTrackEntity, liked: Bool) async throws {
        try await db.write { db in
            let existing = try SpotifyTrackEntity.fetchOne(db, key: track.id)
            var merged = existing ?? track
            merged.liked = liked
            if liked {
                let minPos = try Int.fetchOne(db, sql: "SELECT MIN(liked_position) FROM spotify_track WHERE liked = 1") ?? 0
                merged.likedPosition = minPos - 1
            } else {
                merged.likedPosition = nil
            }
            merged.youtubeVideoId = merged.youtubeVideoId ?? track.youtubeVideoId
            merged.updatedAt = Date()
            try merged.save(db)
        }
    }

    func upsertPlaylist(_ playlist: SpotifyPlaylistEntity) async throws {
        try await db.write { db in
            try playlist.save(db)
        }
    }

    func addTrackToLocalPlaylist(playlistId: String, track: SpotifyTrackEntity) async throws {
        try await db.write { db in
            let existing = try SpotifyTrackEntity.fetchOne(db, key: track.id)
            var merged = existing ?? track
            merged.youtubeVideoId = merged.youtubeVideoId ?? track.youtubeVideoId
            merged.updatedAt = Date()
            try merged.save(db)

            let maxPos = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(position), -1) FROM spotify_playlist_track WHERE playlist_id = ?",
                arguments: [playlistId]
            ) ?? -1
            let map = SpotifyPlaylistTrackMap(playlistId: playlistId, trackId: merged.id, position: maxPos + 1)
            try map.insert(db, onConflict: .replace)

            if var playlist = try SpotifyPlaylistEntity.fetchOne(db, key: playlistId) {
                playlist.remoteSongCount = (playlist.remoteSongCount ?? 0) + 1
                playlist.updatedAt = Date()
                try playlist.save(db)
            }
        }
    }

    @discardableResult
    func recordPlay(videoId: String) async throws -> Bool {
        var matched = false
        try await db.write { db in
            let spotifyId = SpotifyTrackEntity.spotifyTrackId(fromSynthetic: videoId)
            let row: SpotifyTrackEntity?
            if let spotifyId {
                row = try SpotifyTrackEntity.fetchOne(db, key: spotifyId)
            } else {
                row = try SpotifyTrackEntity.fetchOne(
                    db,
                    sql: "SELECT * FROM spotify_track WHERE youtube_video_id = ? LIMIT 1",
                    arguments: [videoId]
                )
            }
            guard var track = row else {
                return
            }
            track.lastPlayedAt = Date()
            track.playCount += 1
            try track.save(db)
            matched = true
        }
        return matched
    }

    func recordPlay(track: SpotifyTrackEntity, youtubeVideoId: String?) async throws {
        try await db.write { db in
            let existing = try SpotifyTrackEntity.fetchOne(db, key: track.id)
            var merged = existing ?? track
            if let youtubeVideoId, !youtubeVideoId.isEmpty, (merged.youtubeVideoId?.isEmpty != false) {
                merged.youtubeVideoId = youtubeVideoId
            }
            merged.lastPlayedAt = Date()
            merged.playCount += 1
            merged.updatedAt = Date()
            try merged.save(db)
        }
    }

    func saveMatchedYouTubeVideoId(_ videoId: String, forSpotifyTrackId trackId: String) async throws {
        try await db.write { db in
            try db.execute(
                sql: "UPDATE spotify_track SET youtube_video_id = ? WHERE id = ?",
                arguments: [videoId, trackId]
            )
        }
    }

    func clearYouTubeMatch(forSpotifyTrackId trackId: String) async throws {
        try await db.write { db in
            try db.execute(
                sql: "UPDATE spotify_track SET youtube_video_id = NULL WHERE id = ?",
                arguments: [trackId]
            )
        }
    }

    func searchLocal(query: String) async throws -> (
        tracks: [SpotifyTrackEntity],
        albums: [SpotifyAlbumEntity],
        artists: [SpotifyArtistEntity],
        playlists: [SpotifyPlaylistEntity]
    ) {
        let pattern = "%\(query)%"
        async let tracks = db.fetchAll(
            SpotifyTrackEntity.self,
            sql: "SELECT * FROM spotify_track WHERE title LIKE ? OR artist_name LIKE ? ORDER BY play_count DESC, updated_at DESC LIMIT 40",
            arguments: [pattern, pattern]
        )
        async let albums = db.fetchAll(
            SpotifyAlbumEntity.self,
            sql: "SELECT * FROM spotify_album WHERE title LIKE ? OR artist_name LIKE ? LIMIT 20",
            arguments: [pattern, pattern]
        )
        async let artists = db.fetchAll(
            SpotifyArtistEntity.self,
            sql: "SELECT * FROM spotify_artist WHERE name LIKE ? LIMIT 20",
            arguments: [pattern]
        )
        async let playlists = db.fetchAll(
            SpotifyPlaylistEntity.self,
            sql: "SELECT * FROM spotify_playlist WHERE name LIKE ? LIMIT 20",
            arguments: [pattern]
        )
        return try await (tracks, albums, artists, playlists)
    }

    func clearAll() async {
        do {
            try await db.write { db in
                try db.execute(sql: "DELETE FROM spotify_playlist_track")
                try db.execute(sql: "DELETE FROM spotify_album_track")
                try db.execute(sql: "DELETE FROM spotify_playlist")
                try db.execute(sql: "DELETE FROM spotify_album")
                try db.execute(sql: "DELETE FROM spotify_artist")
                try db.execute(sql: "DELETE FROM spotify_track")
            }
        } catch {
            Log.spotify.error("Failed to clear Spotify tables: \(error)")
        }
    }
}
