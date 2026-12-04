//
//  SpotifyEntities.swift
//  Nugget
//
//  Database entities for the user's synced Spotify library and cached
//  YouTube videoId resolutions.
//

import Foundation
import GRDB

struct SpotifyTrackEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var uri: String
    var title: String
    var artistName: String
    var albumName: String?
    var albumId: String?
    var duration: Int
    var thumbnailUrl: String?
    var isExplicit: Bool
    var liked: Bool
    var likedPosition: Int?
    var youtubeVideoId: String?
    var updatedAt: Date
    var lastPlayedAt: Date? = nil
    var playCount: Int = 0

    static let databaseTableName = "spotify_track"

    enum CodingKeys: String, CodingKey {
        case id
        case uri
        case title
        case artistName = "artist_name"
        case albumName = "album_name"
        case albumId = "album_id"
        case duration
        case thumbnailUrl = "thumbnail_url"
        case isExplicit = "is_explicit"
        case liked
        case likedPosition = "liked_position"
        case youtubeVideoId = "youtube_video_id"
        case updatedAt = "updated_at"
        case lastPlayedAt = "last_played_at"
        case playCount = "play_count"
    }
}

extension SpotifyTrackEntity {
    static let syntheticPrefix = "sp_"

    var syntheticVideoId: String {
        Self.syntheticPrefix + id
    }

    static func isSyntheticVideoId(_ videoId: String) -> Bool {
        videoId.hasPrefix(syntheticPrefix)
    }

    static func spotifyTrackId(fromSynthetic videoId: String) -> String? {
        guard isSyntheticVideoId(videoId) else { return nil }
        let raw = String(videoId.dropFirst(syntheticPrefix.count))
        return raw.isEmpty ? nil : raw
    }

    /// Converts the Spotify track to a `SongItem` backed either by its cached
    /// YouTube `videoId` or by a synthetic `"sp_<trackId>"` identifier that
    /// `PlaybackManager` / `DownloadManager` lazily resolves via YouTube search.
    func toSongItem() -> SongItem {
        let artists = artistName
            .components(separatedBy: ", ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { YTArtist(name: $0, id: nil) }

        return SongItem(
            videoId: (youtubeVideoId?.isEmpty == false) ? youtubeVideoId! : syntheticVideoId,
            title: title,
            artists: artists.isEmpty ? [YTArtist(name: artistName, id: nil)] : artists,
            album: albumName,
            albumId: nil,
            duration: duration,
            thumbnailUrl: thumbnailUrl,
            isExplicit: isExplicit,
            playlistId: nil,
            likeStatus: liked ? "LIKE" : nil
        )
    }
}

extension Array where Element == SpotifyTrackEntity {
    func toSongItems() -> [SongItem] {
        map { $0.toSongItem() }
    }
}

struct SpotifyPlaylistEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var uri: String
    var name: String
    var ownerName: String?
    var thumbnailUrl: String?
    var remoteSongCount: Int?
    var updatedAt: Date

    static let databaseTableName = "spotify_playlist"

    enum CodingKeys: String, CodingKey {
        case id
        case uri
        case name
        case ownerName = "owner_name"
        case thumbnailUrl = "thumbnail_url"
        case remoteSongCount = "remote_song_count"
        case updatedAt = "updated_at"
    }
}

struct SpotifyPlaylistTrackMap: Codable, Hashable, FetchableRecord, PersistableRecord {
    var playlistId: String
    var trackId: String
    var position: Int

    static let databaseTableName = "spotify_playlist_track"

    enum CodingKeys: String, CodingKey {
        case playlistId = "playlist_id"
        case trackId = "track_id"
        case position
    }
}

struct SpotifyAlbumEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var uri: String
    var title: String
    var artistName: String?
    var thumbnailUrl: String?
    var songCount: Int
    var updatedAt: Date

    static let databaseTableName = "spotify_album"

    enum CodingKeys: String, CodingKey {
        case id
        case uri
        case title
        case artistName = "artist_name"
        case thumbnailUrl = "thumbnail_url"
        case songCount = "song_count"
        case updatedAt = "updated_at"
    }
}

struct SpotifyAlbumTrackMap: Codable, Hashable, FetchableRecord, PersistableRecord {
    var albumId: String
    var trackId: String
    var position: Int

    static let databaseTableName = "spotify_album_track"

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case trackId = "track_id"
        case position
    }
}

struct SpotifyArtistEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var uri: String
    var name: String
    var thumbnailUrl: String?
    var updatedAt: Date

    static let databaseTableName = "spotify_artist"

    enum CodingKeys: String, CodingKey {
        case id
        case uri
        case name
        case thumbnailUrl = "thumbnail_url"
        case updatedAt = "updated_at"
    }
}
