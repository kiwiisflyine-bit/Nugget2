//
//  DetailRoute.swift
//  Nugget
//
//  Created on 03/07/2026.
//

import Foundation
import SwiftUI

/// Route destinations for detail view navigation.
/// Used with NavigationStack + NavigationPath to push detail screens.
enum DetailRoute: Hashable, Identifiable {
    var id: String {
        switch self {
        case .album(let browseId): return "album_\(browseId)"
        case .artist(let browseId): return "artist_\(browseId)"
        case .playlist(let playlistId): return "playlist_\(playlistId)"
        case .podcast(let browseId): return "podcast_\(browseId)"
        case .autoPlaylist(let route): return "autoPlaylist_\(String(describing: route))"
        case .spotifyLikedSongs: return "spotify_liked"
        case .spotifyPlaylist(let playlistId): return "spotify_playlist_\(playlistId)"
        case .spotifyAlbum(let albumId): return "spotify_album_\(albumId)"
        case .spotifyArtist(let artistId): return "spotify_artist_\(artistId)"
        case .history: return "history"
        case .settings: return "settings"
        case .downloads: return "downloads"
        }
    }

    case album(browseId: String)
    case artist(browseId: String)
    case playlist(playlistId: String)
    case podcast(browseId: String)
    case autoPlaylist(AutoPlaylistRoute)
    case spotifyLikedSongs
    case spotifyPlaylist(playlistId: String)
    case spotifyAlbum(albumId: String)
    case spotifyArtist(artistId: String)
    case history
    case settings
    case downloads
}

/// Shared view resolving a `DetailRoute` to its target destination view.
struct DetailRouteDestinationView: View {
    let route: DetailRoute

    var body: some View {
        switch route {
        case .album(let browseId):
            AlbumDetailView(browseId: browseId)
        case .artist(let browseId):
            ArtistDetailView(browseId: browseId)
        case .playlist(let playlistId):
            PlaylistDetailView(playlistId: playlistId)
        case .podcast(let browseId):
            PodcastDetailView(browseId: browseId)
        case .autoPlaylist(let autoRoute):
            PlaylistDetailView(autoPlaylistRoute: autoRoute)
        case .spotifyLikedSongs:
            SpotifyPlaylistDetailView(likedSongs: true)
        case .spotifyPlaylist(let playlistId):
            SpotifyPlaylistDetailView(playlistId: playlistId)
        case .spotifyAlbum(let albumId):
            SpotifyAlbumDetailView(albumId: albumId)
        case .spotifyArtist(let artistId):
            SpotifyArtistDetailView(artistId: artistId)
        case .history:
            HistoryScreenView()
        case .settings:
            SettingsView()
        case .downloads:
            DownloadsView()
        }
    }
}

enum AutoPlaylistRoute: Hashable {
    case likedSongs
    case topSongs(limit: Int)
}

/// Dispatches a tapped `YTItem` to playback or a pushed detail route.
/// Collapses the per-tab `handleItemTap`/`openItem` switches (Home/Search/Explore).
enum YTItemRouter {
    static func route(
        _ item: YTItem,
        playSong: (SongItem) -> Void,
        appendRoute: (DetailRoute) -> Void
    ) {
        switch item {
        case .song(let s):
            playSong(s)
        case .episode(let e):
            playSong(e.toSongItem())
        case .album(let a):
            if a.browseId.hasPrefix("spotify:album:") {
                let id = String(a.browseId.dropFirst("spotify:album:".count))
                appendRoute(.spotifyAlbum(albumId: id))
            } else {
                appendRoute(.album(browseId: a.browseId))
            }
        case .artist(let a):
            if a.browseId.hasPrefix("spotify:artist:") {
                let id = String(a.browseId.dropFirst("spotify:artist:".count))
                appendRoute(.spotifyArtist(artistId: id))
            } else {
                appendRoute(.artist(browseId: a.browseId))
            }
        case .playlist(let p):
            if p.id == "spotify:collection" {
                appendRoute(.spotifyLikedSongs)
            } else if p.id.hasPrefix("spotify:playlist:") {
                let id = String(p.id.dropFirst("spotify:playlist:".count))
                appendRoute(.spotifyPlaylist(playlistId: id))
            } else {
                appendRoute(.playlist(playlistId: p.id))
            }
        case .podcast(let p):
            appendRoute(.podcast(browseId: p.browseId))
        }
    }
}

enum TopPeriod: String, CaseIterable, Hashable, Identifiable {
    case allTime = "All Time"
    case year = "Past Year"
    case month = "Past Month"
    case day = "Past 24 Hours"

    var id: String { rawValue }
    var displayName: String { rawValue }

    var dateFrom: Date {
        let now = Date()
        switch self {
        case .allTime: return Date.distantPast
        case .year: return Calendar.current.date(byAdding: .year, value: -1, to: now) ?? now
        case .month: return Calendar.current.date(byAdding: .month, value: -1, to: now) ?? now
        case .day: return Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now
        }
    }
}
