//
//  SpotifyLibraryService.swift
//  Nugget
//
//  Syncs the logged-in user's Spotify playlists, liked songs, albums, and
//  followed artists using Nugget's existing open.spotify.com web-player
//  token + Pathfinder GraphQL pipeline (with Web API REST fallback).
//

import Foundation

enum SpotifySyncError: LocalizedError {
    case notLoggedIn
    case missingAccessToken
    case requestFailed(String)

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Not logged in to Spotify."
        case .missingAccessToken:
            return "Could not obtain a Spotify session token."
        case .requestFailed(let detail):
            return detail
        }
    }
}

actor SpotifyLibraryService {
    static let shared = SpotifyLibraryService()

    private enum Operation {
        static let libraryV3 = "libraryV3"
        static let fetchLibraryTracks = "fetchLibraryTracks"
        static let fetchPlaylist = "fetchPlaylist"
        static let getAlbum = "getAlbum"
        static let artistOverview = "queryArtistOverview"
        static let home = "home"
        static let searchDesktop = "searchDesktop"
        static let searchTracks = "searchTracks"
        static let addToLibrary = "addToLibrary"
        static let removeFromLibrary = "removeFromLibrary"
        static let addToPlaylist = "addToPlaylist"

        // Known baseline persisted-query hashes; CanvasQueryHashes resolves
        // live hashes from open.spotify.com bundles on mismatch/stale responses.
        static let fallbackHashes: [String: String] = [
            libraryV3: "17d801ba80f3a3d7405966641818c334fe32158f97e9e8b38f1a92f764345df9",
            fetchLibraryTracks: "087278b20b743578a6262c2b0b4bcd20d879c503cc359a80c8f2b1cb14d7c12a",
            fetchPlaylist: "7982b11e21535cd2594badc40030b745671b61a1fa66766e569d45e6364f3422",
            getAlbum: "8f4cd5650f9d80349dbe68684057476d8bf27a5c51687b2b1686099ab5631589",
            artistOverview: "4bc52527bb77a5f8bbb9afe491e9aa725698d29ab737f2209859ce097f27664c",
            home: "d61c72f98f4d0e6f3d0e64f5b20d52b695e2f900cc2c35f14b4b0dc0f6c542f7",
            searchDesktop: "d6329199c4e5b5f8bb0752e90b3058f385a8f6fa0f95e92784871583f3e072e1",
            searchTracks: CanvasEndpoints.searchQueryHash,
            addToLibrary: "a3c1ff58e6a36fec5fe1e3a193dc95d9071d96b9ba53c5ba9c1494fb1ee73915",
            removeFromLibrary: "a3c1ff58e6a36fec5fe1e3a193dc95d9071d96b9ba53c5ba9c1494fb1ee73915",
            addToPlaylist: "47b2b6c2c38f8676d04d6c756d0217f8d38d8c80e76d9e64c4ab63b06f0c6d8e"
        ]
    }

    private var lastSyncedAt = Date.distantPast
    private var syncInFlight: Task<Void, Error>?
    private static let staleInterval: TimeInterval = 5 * 60

    private init() {}

    func syncIfStale() async {
        guard SpotifyAccountStore.shared.isLoggedIn else { return }
        guard Date().timeIntervalSince(lastSyncedAt) >= Self.staleInterval else { return }
        try? await forceFullSync()
    }

    func forceFullSync() async throws {
        if let existing = syncInFlight {
            return try await existing.value
        }
        let task = Task {
            try await self.performFullSync()
        }
        syncInFlight = task
        defer { syncInFlight = nil }
        try await task.value
    }

    private func performFullSync() async throws {
        guard SpotifyAccountStore.shared.isLoggedIn else {
            throw SpotifySyncError.notLoggedIn
        }
        let creds = try await credentials()
        let settings = SettingsStore.shared

        var playlists: [SpotifyPlaylistEntity] = []
        var albums: [SpotifyAlbumEntity] = []
        var artists: [SpotifyArtistEntity] = []

        if settings.syncPlaylists || settings.syncAlbums || settings.syncArtists {
            let overview = try await fetchLibraryOverview(creds: creds)
            if overview.succeeded {
                playlists = settings.syncPlaylists ? overview.playlists : []
                albums = settings.syncAlbums ? overview.albums : []
                artists = settings.syncArtists ? overview.artists : []
                try await SpotifyLibraryStore.shared.saveLibraryOverview(
                    playlists: playlists,
                    albums: albums,
                    artists: artists
                )
            }
        }

        var likedCount = 0
        if settings.syncSongs {
            let likedResult = try await fetchAllLikedTracks(creds: creds)
            likedCount = likedResult.tracks.count
            if likedResult.succeeded {
                try await SpotifyLibraryStore.shared.saveLikedTracks(likedResult.tracks)
            }
        }

        lastSyncedAt = Date()
        Log.spotify.info(
            "Spotify sync complete: \(playlists.count) playlists, \(albums.count) albums, \(artists.count) artists, \(likedCount) liked tracks"
        )
        await MainActor.run {
            NotificationCenter.default.post(name: .spotifyLibraryUpdated, object: nil)
        }
    }

    // MARK: - Playlist / Album / Artist detail

    func syncPlaylistDetail(playlistId: String) async throws -> (header: SpotifyPlaylistEntity?, tracks: [SpotifyTrackEntity]) {
        let creds = try await credentials()
        let result = try await fetchPlaylistTracks(playlistId: playlistId, creds: creds)
        try await SpotifyLibraryStore.shared.savePlaylistTracks(
            playlistId: playlistId,
            tracks: result.tracks,
            updatedHeader: result.header
        )
        await MainActor.run {
            NotificationCenter.default.post(name: .spotifyLibraryUpdated, object: nil)
        }
        return result
    }

    func syncAlbumDetail(albumId: String) async throws -> (header: SpotifyAlbumEntity?, tracks: [SpotifyTrackEntity]) {
        let creds = try await credentials()
        let result = try await fetchAlbumTracks(albumId: albumId, creds: creds)
        try await SpotifyLibraryStore.shared.saveAlbumTracks(
            albumId: albumId,
            tracks: result.tracks,
            updatedHeader: result.header
        )
        await MainActor.run {
            NotificationCenter.default.post(name: .spotifyLibraryUpdated, object: nil)
        }
        return result
    }

    func fetchArtistOverview(artistId: String) async throws -> (artist: SpotifyArtistEntity?, topTracks: [SpotifyTrackEntity], albums: [SpotifyAlbumEntity]) {
        let creds = try await credentials()
        if let json = await queryPathfinder(
            operation: Operation.artistOverview,
            variables: [
                "uri": "spotify:artist:\(artistId)",
                "locale": "",
                "includePrerelease": true
            ],
            creds: creds
        ),
           let union = (json["data"] as? [String: Any])?["artistUnion"] as? [String: Any] {
            let profile = union["profile"] as? [String: Any]
            let name = (profile?["name"] as? String) ?? "Artist"
            let avatarSources = ((union["visuals"] as? [String: Any])?["avatarImage"] as? [String: Any])?["sources"] as? [[String: Any]]
            let thumb = bestImageURL(fromSources: avatarSources)

            let artist = SpotifyArtistEntity(
                id: artistId,
                uri: "spotify:artist:\(artistId)",
                name: name,
                thumbnailUrl: thumb,
                updatedAt: Date()
            )

            let topTrackItems = (((union["discography"] as? [String: Any])?["topTracks"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            let topTracks = topTrackItems.compactMap { entry -> SpotifyTrackEntity? in
                guard let track = entry["track"] as? [String: Any] else { return nil }
                return parsePathfinderTrack(track, fallbackAlbumThumb: thumb)
            }

            let albumGroups = (((union["discography"] as? [String: Any])?["albums"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            var albums: [SpotifyAlbumEntity] = []
            for group in albumGroups {
                let releases = ((group["releases"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
                for release in releases {
                    if let parsed = parsePathfinderAlbum(release, fallbackArtist: name) {
                        albums.append(parsed)
                    }
                }
            }
            return (artist, topTracks, albums)
        }

        // REST fallback
        let artistJson = await getREST(urlString: "https://api.spotify.com/v1/artists/\(artistId)", creds: creds)
        let topJson = await getREST(urlString: "https://api.spotify.com/v1/artists/\(artistId)/top-tracks?market=from_token", creds: creds)
        let albumsJson = await getREST(urlString: "https://api.spotify.com/v1/artists/\(artistId)/albums?limit=20", creds: creds)

        let artist: SpotifyArtistEntity? = artistJson.map {
            SpotifyArtistEntity(
                id: artistId,
                uri: ($0["uri"] as? String) ?? "spotify:artist:\(artistId)",
                name: ($0["name"] as? String) ?? "Artist",
                thumbnailUrl: bestImageURL(fromSources: $0["images"] as? [[String: Any]]),
                updatedAt: Date()
            )
        }
        let tracks = (topJson?["tracks"] as? [[String: Any]] ?? []).compactMap { parseRESTTrack($0) }
        let albums = (albumsJson?["items"] as? [[String: Any]] ?? []).compactMap { parseRESTAlbum($0) }
        return (artist, tracks, albums)
    }

    // MARK: - Search, Likes, Playlists, Home & Radio APIs

    func searchTracks(query: String, limit: Int = 10) async -> [SpotifyTrackEntity] {
        guard let creds = try? await credentials() else { return [] }

        let vars: [String: Any] = [
            "searchTerm": query,
            "offset": 0,
            "limit": limit,
            "numberOfTopResults": 5,
            "includeAudiobooks": false,
            "includePreReleases": false
        ]
        if let json = await queryPathfinder(operation: Operation.searchTracks, variables: vars, creds: creds),
           let tracksV2 = ((json["data"] as? [String: Any])?["searchV2"] as? [String: Any])?["tracksV2"] as? [String: Any],
           let items = tracksV2["items"] as? [[String: Any]] {
            let parsed = items.compactMap { entry -> SpotifyTrackEntity? in
                guard let data = (entry["item"] as? [String: Any])?["data"] as? [String: Any] else { return nil }
                return parsePathfinderTrack(data)
            }
            if !parsed.isEmpty {
                try? await SpotifyLibraryStore.shared.upsertTracks(parsed)
                return parsed
            }
        }

        if let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let rest = await getREST(urlString: "https://api.spotify.com/v1/search?q=\(encoded)&type=track&limit=\(limit)", creds: creds),
           let items = (rest["tracks"] as? [String: Any])?["items"] as? [[String: Any]] {
            let parsed = items.compactMap { parseRESTTrack($0) }
            try? await SpotifyLibraryStore.shared.upsertTracks(parsed)
            return parsed
        }
        return []
    }

    func searchCatalog(query: String, limit: Int = 15) async -> (
        songs: [SpotifyTrackEntity],
        albums: [SpotifyAlbumEntity],
        artists: [SpotifyArtistEntity],
        playlists: [SpotifyPlaylistEntity]
    ) {
        guard let creds = try? await credentials() else { return ([], [], [], []) }

        var songs: [SpotifyTrackEntity] = []
        var albums: [SpotifyAlbumEntity] = []
        var artists: [SpotifyArtistEntity] = []
        var playlists: [SpotifyPlaylistEntity] = []

        let vars: [String: Any] = [
            "searchTerm": query,
            "offset": 0,
            "limit": limit,
            "numberOfTopResults": 5,
            "includeAudiobooks": false,
            "includePreReleases": false,
            "includeArtistHasConcertsField": false
        ]
        if let json = await queryPathfinder(operation: Operation.searchDesktop, variables: vars, creds: creds),
           let searchV2 = (json["data"] as? [String: Any])?["searchV2"] as? [String: Any] {
            let trackItems = ((searchV2["tracksV2"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            songs = trackItems.compactMap { entry -> SpotifyTrackEntity? in
                let data = ((entry["item"] as? [String: Any])?["data"] as? [String: Any]) ?? (entry["data"] as? [String: Any])
                guard let data else { return nil }
                return parsePathfinderTrack(data)
            }
            let albumItems = ((searchV2["albumsV2"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            albums = albumItems.compactMap { entry -> SpotifyAlbumEntity? in
                let data = (entry["data"] as? [String: Any]) ?? ((entry["item"] as? [String: Any])?["data"] as? [String: Any])
                guard let data else { return nil }
                return parsePathfinderAlbum(data)
            }
            let artistItems = ((searchV2["artists"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            artists = artistItems.compactMap { entry -> SpotifyArtistEntity? in
                let data = (entry["data"] as? [String: Any]) ?? ((entry["item"] as? [String: Any])?["data"] as? [String: Any])
                guard let data,
                      let uri = data["uri"] as? String,
                      let id = idFromURI(uri)
                else { return nil }
                let name = ((data["profile"] as? [String: Any])?["name"] as? String) ?? "Artist"
                let sources = ((data["visuals"] as? [String: Any])?["avatarImage"] as? [String: Any])?["sources"] as? [[String: Any]]
                return SpotifyArtistEntity(id: id, uri: uri, name: name, thumbnailUrl: bestImageURL(fromSources: sources), updatedAt: Date())
            }
            let playlistItems = ((searchV2["playlists"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            playlists = playlistItems.compactMap { entry -> SpotifyPlaylistEntity? in
                let data = (entry["data"] as? [String: Any]) ?? ((entry["item"] as? [String: Any])?["data"] as? [String: Any])
                guard let data,
                      let uri = data["uri"] as? String,
                      let id = idFromURI(uri)
                else { return nil }
                let owner = ((data["ownerV2"] as? [String: Any])?["data"] as? [String: Any])?["name"] as? String
                let imgItems = ((data["images"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
                let thumb = bestImageURL(fromSources: imgItems.first?["sources"] as? [[String: Any]])
                return SpotifyPlaylistEntity(
                    id: id,
                    uri: uri,
                    name: (data["name"] as? String) ?? "Playlist",
                    ownerName: owner,
                    thumbnailUrl: thumb,
                    remoteSongCount: nil,
                    updatedAt: Date()
                )
            }
        }

        // REST /v1/search fallback for any missing category
        if songs.isEmpty || albums.isEmpty || artists.isEmpty || playlists.isEmpty,
           let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let rest = await getREST(
            urlString: "https://api.spotify.com/v1/search?q=\(encoded)&type=track,album,artist,playlist&limit=\(limit)",
            creds: creds
           ) {
            if songs.isEmpty {
                songs = ((rest["tracks"] as? [String: Any])?["items"] as? [[String: Any]] ?? []).compactMap { parseRESTTrack($0) }
            }
            if albums.isEmpty {
                albums = ((rest["albums"] as? [String: Any])?["items"] as? [[String: Any]] ?? []).compactMap { parseRESTAlbum($0) }
            }
            if artists.isEmpty {
                artists = ((rest["artists"] as? [String: Any])?["items"] as? [[String: Any]] ?? []).compactMap { dict -> SpotifyArtistEntity? in
                    guard let id = dict["id"] as? String else { return nil }
                    return SpotifyArtistEntity(
                        id: id,
                        uri: (dict["uri"] as? String) ?? "spotify:artist:\(id)",
                        name: (dict["name"] as? String) ?? "Artist",
                        thumbnailUrl: bestImageURL(fromSources: dict["images"] as? [[String: Any]]),
                        updatedAt: Date()
                    )
                }
            }
            if playlists.isEmpty {
                playlists = ((rest["playlists"] as? [String: Any])?["items"] as? [[String: Any]] ?? []).compactMap { dict -> SpotifyPlaylistEntity? in
                    guard let id = dict["id"] as? String else { return nil }
                    return SpotifyPlaylistEntity(
                        id: id,
                        uri: (dict["uri"] as? String) ?? "spotify:playlist:\(id)",
                        name: (dict["name"] as? String) ?? "Playlist",
                        ownerName: (dict["owner"] as? [String: Any])?["display_name"] as? String,
                        thumbnailUrl: bestImageURL(fromSources: dict["images"] as? [[String: Any]]),
                        remoteSongCount: (dict["tracks"] as? [String: Any])?["total"] as? Int,
                        updatedAt: Date()
                    )
                }
            }
        }

        // Final fallback for songs: proven `searchTracks` Pathfinder query used by Canvas
        if songs.isEmpty {
            songs = await searchTracks(query: query, limit: limit)
        } else {
            try? await SpotifyLibraryStore.shared.upsertTracks(songs)
        }

        return (songs, albums, artists, playlists)
    }

    func resolveSpotifyTrack(for song: SongItem) async -> SpotifyTrackEntity? {
        if let spotifyId = SpotifyTrackEntity.spotifyTrackId(fromSynthetic: song.videoId) {
            if let stored = try? await SpotifyLibraryStore.shared.fetchTrack(id: spotifyId) {
                return stored
            }
            return SpotifyTrackEntity(
                id: spotifyId,
                uri: "spotify:track:\(spotifyId)",
                title: song.title,
                artistName: song.artists.map(\.name).joined(separator: ", "),
                albumName: song.album,
                albumId: nil,
                duration: song.duration,
                thumbnailUrl: song.thumbnailUrl,
                isExplicit: song.isExplicit,
                liked: false,
                likedPosition: nil,
                youtubeVideoId: nil,
                updatedAt: Date()
            )
        }
        if let byYouTube = try? await SpotifyLibraryStore.shared.findTrack(byYouTubeVideoId: song.videoId) {
            return byYouTube
        }
        let artist = song.artists.first?.name ?? ""
        let query = "\(CanvasText.cleanedTrack(song.title)) \(artist)".trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let hits = await searchTracks(query: query, limit: 8)
        let normTitle = CanvasText.normalized(CanvasText.cleanedTrack(song.title))
        let matched = hits.first(where: { CanvasText.normalized(CanvasText.cleanedTrack($0.title)) == normTitle }) ?? hits.first
        if var found = matched {
            if !SpotifyTrackMatcher.isSyntheticId(song.videoId) {
                found.youtubeVideoId = song.videoId
                try? await SpotifyLibraryStore.shared.saveMatchedYouTubeVideoId(song.videoId, forSpotifyTrackId: found.id)
            }
            return found
        }
        return nil
    }

    func setTrackLiked(song: SongItem, liked: Bool) async throws {
        guard SpotifyAccountStore.shared.isLoggedIn else { throw SpotifySyncError.notLoggedIn }
        guard let track = await resolveSpotifyTrack(for: song) else {
            throw SpotifySyncError.requestFailed("Could not match \"\(song.title)\" on Spotify.")
        }
        let creds = try await credentials()
        let uri = track.uri.isEmpty ? "spotify:track:\(track.id)" : track.uri
        let op = liked ? Operation.addToLibrary : Operation.removeFromLibrary

        var succeeded = false
        for vars in [["libraryItemUris": [uri]], ["uris": [uri]]] {
            if await queryPathfinder(operation: op, variables: vars, creds: creds, allowGET: false) != nil {
                succeeded = true
                break
            }
        }

        if !succeeded {
            succeeded = await sendREST(
                urlString: "https://api.spotify.com/v1/me/tracks?ids=\(track.id)",
                method: liked ? "PUT" : "DELETE",
                body: nil,
                creds: creds
            )
        }

        if !succeeded {
            succeeded = await sendREST(
                urlString: "https://api.spotify.com/v1/me/tracks",
                method: liked ? "PUT" : "DELETE",
                body: ["ids": [track.id]],
                creds: creds
            )
        }

        guard succeeded else {
            Log.spotify.error("Spotify like mutation failed for \(uri) liked=\(liked)")
            throw SpotifySyncError.requestFailed("Spotify rejected the like update.")
        }

        try await SpotifyLibraryStore.shared.setTrackLiked(track, liked: liked)
        await MainActor.run {
            NotificationCenter.default.post(name: .spotifyLibraryUpdated, object: nil)
        }
    }

    func addTrackToPlaylist(playlistId: String, song: SongItem) async throws {
        guard SpotifyAccountStore.shared.isLoggedIn else { throw SpotifySyncError.notLoggedIn }
        guard let track = await resolveSpotifyTrack(for: song) else {
            throw SpotifySyncError.requestFailed("Could not match \"\(song.title)\" on Spotify.")
        }
        let creds = try await credentials()
        let trackURI = track.uri.isEmpty ? "spotify:track:\(track.id)" : track.uri
        let playlistURI = "spotify:playlist:\(playlistId)"

        let vars: [String: Any] = [
            "playlistItemUris": [trackURI],
            "playlistUri": playlistURI,
            "newPosition": [
                "moveType": "BOTTOM_OF_PLAYLIST",
                "fromUid": NSNull()
            ]
        ]
        let pathfinderOK = (await queryPathfinder(operation: Operation.addToPlaylist, variables: vars, creds: creds, allowGET: false)) != nil
        var restOK = false
        if !pathfinderOK {
            restOK = await sendREST(
                urlString: "https://api.spotify.com/v1/playlists/\(playlistId)/tracks",
                method: "POST",
                body: ["uris": [trackURI]],
                creds: creds
            )
        }
        guard pathfinderOK || restOK else {
            throw SpotifySyncError.requestFailed("Could not add track to Spotify playlist.")
        }

        try await SpotifyLibraryStore.shared.addTrackToLocalPlaylist(playlistId: playlistId, track: track)
        await MainActor.run {
            NotificationCenter.default.post(name: .spotifyLibraryUpdated, object: nil)
        }
    }

    func createPlaylist(title: String) async throws -> String {
        guard SpotifyAccountStore.shared.isLoggedIn else { throw SpotifySyncError.notLoggedIn }
        let creds = try await credentials()

        var userId = SpotifyAccountStore.shared.profile()?.userId
        if userId == nil, let profile = await SpotifyCanvas.fetchProfileViaPathfinder(token: creds.accessToken, clientToken: creds.clientToken) {
            userId = profile.userId
        }

        guard let userId, !userId.isEmpty else {
            throw SpotifySyncError.requestFailed("Missing Spotify user ID.")
        }

        if let json = await postREST(
            urlString: "https://api.spotify.com/v1/users/\(userId)/playlists",
            body: ["name": title, "public": false],
            creds: creds
        ),
           let id = json["id"] as? String, !id.isEmpty {
            let entity = SpotifyPlaylistEntity(
                id: id,
                uri: (json["uri"] as? String) ?? "spotify:playlist:\(id)",
                name: (json["name"] as? String) ?? title,
                ownerName: SpotifyAccountStore.shared.profile()?.displayName,
                thumbnailUrl: nil,
                remoteSongCount: 0,
                updatedAt: Date()
            )
            try await SpotifyLibraryStore.shared.upsertPlaylist(entity)
            await MainActor.run {
                NotificationCenter.default.post(name: .spotifyLibraryUpdated, object: nil)
            }
            return id
        }

        throw SpotifySyncError.requestFailed("Could not create Spotify playlist.")
    }

    func fetchHomeQuery(facet: String? = nil) async -> [String: Any]? {
        guard let creds = try? await credentials() else { return nil }
        let spT = await CanvasSpotifyToken.shared.spT() ?? ""
        let normalizedFacet = (facet?.lowercased() == "all") ? "" : (facet ?? "")
        let vars: [String: Any] = [
            "timeZone": TimeZone.current.identifier,
            "sp_t": spT,
            "facet": normalizedFacet,
            "sectionItemsLimit": 20
        ]
        return await queryPathfinder(operation: Operation.home, variables: vars, creds: creds)
    }

    func fetchInspiredByMixPlaylistId(seedTrackId: String) async -> String? {
        guard let creds = try? await credentials(),
              let url = URL(string: "https://spclient.wg.spotify.com/inspiredby-mix/v2/seed_to_playlist/spotify:track:\(seedTrackId)?response-format=json")
        else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        if let clientToken = creds.clientToken {
            request.setValue(clientToken, forHTTPHeaderField: "Client-Token")
        }
        request.setValue("WebPlayer", forHTTPHeaderField: "App-Platform")
        request.setValue(CanvasEndpoints.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let mediaItems = json["mediaItems"] as? [[String: Any]],
           let uri = mediaItems.first?["uri"] as? String,
           let id = idFromURI(uri) {
            return id
        }
        if let uri = json["playlistUri"] as? String ?? json["uri"] as? String {
            return idFromURI(uri)
        }
        return nil
    }

    func fetchPlaylistTracksUnstored(playlistId: String) async -> [SpotifyTrackEntity] {
        guard let creds = try? await credentials(),
              let res = try? await fetchPlaylistTracks(playlistId: playlistId, creds: creds)
        else { return [] }
        try? await SpotifyLibraryStore.shared.upsertTracks(res.tracks)
        return res.tracks
    }

    func fetchRecommendationsREST(seedTrackId: String, limit: Int = 25) async -> [SpotifyTrackEntity] {
        guard let creds = try? await credentials(),
              let json = await getREST(
                urlString: "https://api.spotify.com/v1/recommendations?seed_tracks=\(seedTrackId)&limit=\(limit)",
                creds: creds
              ),
              let tracks = json["tracks"] as? [[String: Any]]
        else { return [] }
        let parsed = tracks.compactMap { parseRESTTrack($0) }
        try? await SpotifyLibraryStore.shared.upsertTracks(parsed)
        return parsed
    }

    func fetchRESTBrowseSections(limit: Int = 12) async -> (
        playlists: [SpotifyPlaylistEntity],
        albums: [SpotifyAlbumEntity],
        topTracks: [SpotifyTrackEntity],
        recentTracks: [SpotifyTrackEntity]
    ) {
        guard let creds = try? await credentials() else { return ([], [], [], []) }
        async let featured = getREST(urlString: "https://api.spotify.com/v1/browse/featured-playlists?limit=\(limit)", creds: creds)
        async let releases = getREST(urlString: "https://api.spotify.com/v1/browse/new-releases?limit=\(limit)", creds: creds)
        async let top = getREST(urlString: "https://api.spotify.com/v1/me/top/tracks?limit=\(limit)", creds: creds)
        async let recent = getREST(urlString: "https://api.spotify.com/v1/me/player/recently-played?limit=\(limit)", creds: creds)

        let playlists: [SpotifyPlaylistEntity] = ((await featured?["playlists"] as? [String: Any])?["items"] as? [[String: Any]] ?? []).compactMap { dict in
            guard let id = dict["id"] as? String else { return nil }
            return SpotifyPlaylistEntity(
                id: id,
                uri: (dict["uri"] as? String) ?? "spotify:playlist:\(id)",
                name: (dict["name"] as? String) ?? "Playlist",
                ownerName: (dict["owner"] as? [String: Any])?["display_name"] as? String,
                thumbnailUrl: bestImageURL(fromSources: dict["images"] as? [[String: Any]]),
                remoteSongCount: (dict["tracks"] as? [String: Any])?["total"] as? Int,
                updatedAt: Date()
            )
        }
        let albums: [SpotifyAlbumEntity] = ((await releases?["albums"] as? [String: Any])?["items"] as? [[String: Any]] ?? []).compactMap { parseRESTAlbum($0) }
        let topTracks: [SpotifyTrackEntity] = (await top?["items"] as? [[String: Any]] ?? []).compactMap { parseRESTTrack($0) }
        let recentTracks: [SpotifyTrackEntity] = (await recent?["items"] as? [[String: Any]] ?? []).compactMap { entry in
            (entry["track"] as? [String: Any]).flatMap { parseRESTTrack($0) }
        }
        try? await SpotifyLibraryStore.shared.upsertTracks(topTracks + recentTracks)
        return (playlists, albums, topTracks, recentTracks)
    }

    private func sendREST(urlString: String, method: String, body: [String: Any]?, creds: Credentials) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        if let clientToken = creds.clientToken {
            request.setValue(clientToken, forHTTPHeaderField: "Client-Token")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(CanvasEndpoints.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://open.spotify.com", forHTTPHeaderField: "Origin")
        request.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else { return false }
        return (200...299).contains(status)
    }

    private func postREST(urlString: String, body: [String: Any], creds: Credentials) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        if let clientToken = creds.clientToken {
            request.setValue(clientToken, forHTTPHeaderField: "Client-Token")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(CanvasEndpoints.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://open.spotify.com", forHTTPHeaderField: "Origin")
        request.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode,
              (200...299).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }

    // MARK: - Auth

    private struct Credentials {
        let accessToken: String
        let clientToken: String?
    }

    private func credentials() async throws -> Credentials {
        guard let token = await CanvasSpotifyToken.shared.accessToken(), !token.isEmpty else {
            throw SpotifySyncError.missingAccessToken
        }
        let clientToken = await CanvasSpotifyToken.shared.clientToken()
        return Credentials(accessToken: token, clientToken: clientToken)
    }

    // MARK: - Library Overview (Playlists, Albums, Artists)

    private struct LibraryOverview {
        var playlists: [SpotifyPlaylistEntity] = []
        var albums: [SpotifyAlbumEntity] = []
        var artists: [SpotifyArtistEntity] = []
        var succeeded: Bool = false
    }

    private func fetchLibraryOverview(creds: Credentials) async throws -> LibraryOverview {
        var out = LibraryOverview()
        var seenPlaylists = Set<String>()
        var seenAlbums = Set<String>()
        var seenArtists = Set<String>()

        var offset = 0
        let limit = 50
        var pathfinderSucceeded = false

        while offset < 1000 {
            let vars: [String: Any] = [
                "filters": [String](),
                "order": NSNull(),
                "textFilter": "",
                "features": ["LIKED_SONGS", "YOUR_EPISODES_V2", "PRERELEASES", "EVENTS"],
                "limit": limit,
                "offset": offset,
                "flatten": true,
                "expandedFolders": [String](),
                "folderUri": NSNull(),
                "includeFoldersWhenFlattening": true
            ]
            guard let json = await queryPathfinder(operation: Operation.libraryV3, variables: vars, creds: creds),
                  let me = (json["data"] as? [String: Any])?["me"] as? [String: Any],
                  let lib = me["libraryV3"] as? [String: Any],
                  let items = lib["items"] as? [[String: Any]]
            else {
                break
            }

            pathfinderSucceeded = true
            let now = Date()

            for wrapper in items {
                let item = wrapper["item"] as? [String: Any] ?? wrapper
                let data = item["data"] as? [String: Any] ?? item
                let uri = (item["_uri"] as? String) ?? (data["uri"] as? String) ?? ""
                let typeName = (data["__typename"] as? String) ?? (item["__typename"] as? String) ?? ""

                if typeName.localizedCaseInsensitiveContains("PseudoPlaylist") || uri.contains(":collection") {
                    continue
                }

                if uri.hasPrefix("spotify:playlist:"), let id = idFromURI(uri) {
                    if seenPlaylists.insert(id).inserted {
                        let owner = ((data["ownerV2"] as? [String: Any])?["data"] as? [String: Any])?["name"] as? String
                        let imgItems = ((data["images"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
                        let firstSources = imgItems.first?["sources"] as? [[String: Any]]
                        let thumb = bestImageURL(fromSources: firstSources)
                        let count = (data["content"] as? [String: Any])?["totalCount"] as? Int
                        out.playlists.append(
                            SpotifyPlaylistEntity(
                                id: id,
                                uri: uri,
                                name: (data["name"] as? String) ?? "Playlist",
                                ownerName: owner,
                                thumbnailUrl: thumb,
                                remoteSongCount: count,
                                updatedAt: now
                            )
                        )
                    }
                } else if uri.hasPrefix("spotify:album:"), let id = idFromURI(uri) {
                    if seenAlbums.insert(id).inserted,
                       let album = parsePathfinderAlbum(data, fallbackUri: uri) {
                        out.albums.append(album)
                    }
                } else if uri.hasPrefix("spotify:artist:"), let id = idFromURI(uri) {
                    if seenArtists.insert(id).inserted {
                        let name = ((data["profile"] as? [String: Any])?["name"] as? String) ?? (data["name"] as? String) ?? "Artist"
                        let sources = ((data["visuals"] as? [String: Any])?["avatarImage"] as? [String: Any])?["sources"] as? [[String: Any]]
                        out.artists.append(
                            SpotifyArtistEntity(
                                id: id,
                                uri: uri,
                                name: name,
                                thumbnailUrl: bestImageURL(fromSources: sources),
                                updatedAt: now
                            )
                        )
                    }
                }
            }

            let totalCount = (lib["totalCount"] as? Int) ?? 0
            offset += items.count
            if items.isEmpty || (totalCount > 0 && offset >= totalCount) || items.count < limit {
                break
            }
        }

        if pathfinderSucceeded {
            out.succeeded = true
            return out
        }

        // REST fallback when Pathfinder operation hash isn't matched
        async let restPlaylists = fetchRESTPlaylists(creds: creds)
        async let restAlbums = fetchRESTAlbums(creds: creds)
        async let restArtists = fetchRESTArtists(creds: creds)
        let p = await restPlaylists
        let a = await restAlbums
        let ar = await restArtists
        return LibraryOverview(
            playlists: p,
            albums: a,
            artists: ar,
            succeeded: !p.isEmpty || !a.isEmpty || !ar.isEmpty
        )
    }

    // MARK: - Liked Songs

    private func fetchAllLikedTracks(creds: Credentials) async throws -> (tracks: [SpotifyTrackEntity], succeeded: Bool) {
        var result: [SpotifyTrackEntity] = []
        var offset = 0
        let limit = 50
        var pathfinderSucceeded = false

        while offset < 2500 {
            guard let json = await queryPathfinder(
                operation: Operation.fetchLibraryTracks,
                variables: ["offset": offset, "limit": limit],
                creds: creds
            ),
                  let me = (json["data"] as? [String: Any])?["me"] as? [String: Any],
                  let library = me["library"] as? [String: Any],
                  let tracksObj = library["tracks"] as? [String: Any],
                  let items = tracksObj["items"] as? [[String: Any]]
            else {
                break
            }
            pathfinderSucceeded = true
            for entry in items {
                let trackContainer = entry["track"] as? [String: Any] ?? entry
                let trackData = (trackContainer["data"] as? [String: Any]) ?? trackContainer
                let fallbackUri = trackContainer["_uri"] as? String
                if var parsed = parsePathfinderTrack(trackData, fallbackUri: fallbackUri) {
                    parsed.liked = true
                    parsed.likedPosition = result.count
                    result.append(parsed)
                }
            }
            let total = (tracksObj["totalCount"] as? Int) ?? 0
            offset += items.count
            if items.isEmpty || (total > 0 && offset >= total) || items.count < limit {
                break
            }
        }

        if pathfinderSucceeded {
            return (result, true)
        }

        // REST fallback: /v1/me/tracks
        var restOffset = 0
        var restSucceeded = false
        while restOffset < 2500 {
            guard let json = await getREST(
                urlString: "https://api.spotify.com/v1/me/tracks?limit=50&offset=\(restOffset)",
                creds: creds
            ),
                  let items = json["items"] as? [[String: Any]]
            else { break }
            restSucceeded = true
            for entry in items {
                if let trackDict = entry["track"] as? [String: Any],
                   var parsed = parseRESTTrack(trackDict) {
                    parsed.liked = true
                    parsed.likedPosition = result.count
                    result.append(parsed)
                }
            }
            if items.count < 50 { break }
            restOffset += items.count
        }
        if !restSucceeded {
            Log.spotify.error("Failed to fetch Spotify Liked Songs via both Pathfinder fetchLibraryTracks and REST /v1/me/tracks")
        }
        return (result, restSucceeded)
    }

    // MARK: - Playlist Tracks

    private func fetchPlaylistTracks(
        playlistId: String,
        creds: Credentials
    ) async throws -> (header: SpotifyPlaylistEntity?, tracks: [SpotifyTrackEntity]) {
        var tracks: [SpotifyTrackEntity] = []
        var header: SpotifyPlaylistEntity?
        var offset = 0
        let limit = 100
        var pathfinderSucceeded = false

        while offset < 3000 {
            let vars: [String: Any] = [
                "uri": "spotify:playlist:\(playlistId)",
                "offset": offset,
                "limit": limit,
                "enableWatchFeedEntrypoint": false
            ]
            guard let json = await queryPathfinder(operation: Operation.fetchPlaylist, variables: vars, creds: creds),
                  let playlistV2 = (json["data"] as? [String: Any])?["playlistV2"] as? [String: Any],
                  let content = playlistV2["content"] as? [String: Any],
                  let items = content["items"] as? [[String: Any]]
            else {
                break
            }
            pathfinderSucceeded = true

            if header == nil {
                let owner = ((playlistV2["ownerV2"] as? [String: Any])?["data"] as? [String: Any])?["name"] as? String
                let imgItems = ((playlistV2["images"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
                let thumb = bestImageURL(fromSources: imgItems.first?["sources"] as? [[String: Any]])
                let totalCount = content["totalCount"] as? Int
                header = SpotifyPlaylistEntity(
                    id: playlistId,
                    uri: (playlistV2["uri"] as? String) ?? "spotify:playlist:\(playlistId)",
                    name: (playlistV2["name"] as? String) ?? "Playlist",
                    ownerName: owner,
                    thumbnailUrl: thumb,
                    remoteSongCount: totalCount,
                    updatedAt: Date()
                )
            }

            for entry in items {
                let itemV2 = entry["itemV2"] as? [String: Any] ?? entry
                let trackData = (itemV2["data"] as? [String: Any]) ?? itemV2
                let typeName = (trackData["__typename"] as? String) ?? ""
                if !typeName.isEmpty && typeName != "Track" { continue }
                if let parsed = parsePathfinderTrack(trackData) {
                    tracks.append(parsed)
                }
            }

            let totalCount = (content["totalCount"] as? Int) ?? 0
            offset += items.count
            if items.isEmpty || (totalCount > 0 && offset >= totalCount) || items.count < limit {
                break
            }
        }

        if pathfinderSucceeded {
            return (header, tracks)
        }

        // REST fallback
        if let playlistJson = await getREST(urlString: "https://api.spotify.com/v1/playlists/\(playlistId)", creds: creds) {
            let owner = (playlistJson["owner"] as? [String: Any])?["display_name"] as? String
            let thumb = bestImageURL(fromSources: playlistJson["images"] as? [[String: Any]])
            let count = (playlistJson["tracks"] as? [String: Any])?["total"] as? Int
            header = SpotifyPlaylistEntity(
                id: playlistId,
                uri: (playlistJson["uri"] as? String) ?? "spotify:playlist:\(playlistId)",
                name: (playlistJson["name"] as? String) ?? "Playlist",
                ownerName: owner,
                thumbnailUrl: thumb,
                remoteSongCount: count,
                updatedAt: Date()
            )
        }
        var restOffset = 0
        while restOffset < 3000 {
            guard let json = await getREST(
                urlString: "https://api.spotify.com/v1/playlists/\(playlistId)/tracks?limit=100&offset=\(restOffset)",
                creds: creds
            ),
                  let items = json["items"] as? [[String: Any]]
            else { break }
            for entry in items {
                if let trackDict = entry["track"] as? [String: Any],
                   let parsed = parseRESTTrack(trackDict) {
                    tracks.append(parsed)
                }
            }
            if items.count < 100 { break }
            restOffset += items.count
        }
        return (header, tracks)
    }

    // MARK: - Album Tracks

    private func fetchAlbumTracks(
        albumId: String,
        creds: Credentials
    ) async throws -> (header: SpotifyAlbumEntity?, tracks: [SpotifyTrackEntity]) {
        let vars: [String: Any] = [
            "uri": "spotify:album:\(albumId)",
            "locale": "",
            "offset": 0,
            "limit": 100
        ]
        if let json = await queryPathfinder(operation: Operation.getAlbum, variables: vars, creds: creds),
           let union = (json["data"] as? [String: Any])?["albumUnion"] as? [String: Any] {
            let title = (union["name"] as? String) ?? "Album"
            let artists = ((union["artists"] as? [String: Any])?["items"] as? [[String: Any]] ?? [])
                .compactMap { ($0["profile"] as? [String: Any])?["name"] as? String }
            let artistName = artists.isEmpty ? nil : artists.joined(separator: ", ")
            let thumb = bestImageURL(fromSources: (union["coverArt"] as? [String: Any])?["sources"] as? [[String: Any]])

            let trackItems = ((union["tracksV2"] as? [String: Any])?["items"] as? [[String: Any]])
                ?? ((union["tracks"] as? [String: Any])?["items"] as? [[String: Any]])
                ?? []
            let tracks = trackItems.compactMap { entry -> SpotifyTrackEntity? in
                let raw = (entry["track"] as? [String: Any]) ?? entry
                return parsePathfinderTrack(
                    raw,
                    fallbackAlbumName: title,
                    fallbackAlbumId: albumId,
                    fallbackAlbumThumb: thumb
                )
            }
            let header = SpotifyAlbumEntity(
                id: albumId,
                uri: "spotify:album:\(albumId)",
                title: title,
                artistName: artistName,
                thumbnailUrl: thumb,
                songCount: tracks.count,
                updatedAt: Date()
            )
            return (header, tracks)
        }

        // REST fallback
        guard let albumJson = await getREST(urlString: "https://api.spotify.com/v1/albums/\(albumId)", creds: creds) else {
            return (nil, [])
        }
        let header = parseRESTAlbum(albumJson)
        let items = ((albumJson["tracks"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
        let tracks = items.compactMap {
            parseRESTTrack($0, fallbackAlbumName: header?.title, fallbackAlbumId: albumId, fallbackAlbumThumb: header?.thumbnailUrl)
        }
        return (header, tracks)
    }

    // MARK: - REST Helpers

    private func fetchRESTPlaylists(creds: Credentials) async -> [SpotifyPlaylistEntity] {
        var out: [SpotifyPlaylistEntity] = []
        var offset = 0
        while offset < 500 {
            guard let json = await getREST(urlString: "https://api.spotify.com/v1/me/playlists?limit=50&offset=\(offset)", creds: creds),
                  let items = json["items"] as? [[String: Any]]
            else { break }
            let now = Date()
            for item in items {
                guard let id = item["id"] as? String, !id.isEmpty else { continue }
                out.append(SpotifyPlaylistEntity(
                    id: id,
                    uri: (item["uri"] as? String) ?? "spotify:playlist:\(id)",
                    name: (item["name"] as? String) ?? "Playlist",
                    ownerName: (item["owner"] as? [String: Any])?["display_name"] as? String,
                    thumbnailUrl: bestImageURL(fromSources: item["images"] as? [[String: Any]]),
                    remoteSongCount: (item["tracks"] as? [String: Any])?["total"] as? Int,
                    updatedAt: now
                ))
            }
            if items.count < 50 { break }
            offset += items.count
        }
        return out
    }

    private func fetchRESTAlbums(creds: Credentials) async -> [SpotifyAlbumEntity] {
        var out: [SpotifyAlbumEntity] = []
        var offset = 0
        while offset < 500 {
            guard let json = await getREST(urlString: "https://api.spotify.com/v1/me/albums?limit=50&offset=\(offset)", creds: creds),
                  let items = json["items"] as? [[String: Any]]
            else { break }
            for item in items {
                if let albumDict = item["album"] as? [String: Any],
                   let parsed = parseRESTAlbum(albumDict) {
                    out.append(parsed)
                }
            }
            if items.count < 50 { break }
            offset += items.count
        }
        return out
    }

    private func fetchRESTArtists(creds: Credentials) async -> [SpotifyArtistEntity] {
        guard let json = await getREST(urlString: "https://api.spotify.com/v1/me/following?type=artist&limit=50", creds: creds),
              let artists = json["artists"] as? [String: Any],
              let items = artists["items"] as? [[String: Any]]
        else { return [] }
        let now = Date()
        return items.compactMap { item -> SpotifyArtistEntity? in
            guard let id = item["id"] as? String, !id.isEmpty else { return nil }
            return SpotifyArtistEntity(
                id: id,
                uri: (item["uri"] as? String) ?? "spotify:artist:\(id)",
                name: (item["name"] as? String) ?? "Artist",
                thumbnailUrl: bestImageURL(fromSources: item["images"] as? [[String: Any]]),
                updatedAt: now
            )
        }
    }

    // MARK: - Pathfinder & HTTP

    private func hasValidData(_ json: [String: Any]) -> Bool {
        guard let data = json["data"] else { return false }
        return !(data is NSNull)
    }

    private func queryPathfinder(
        operation: String,
        variables: [String: Any],
        creds: Credentials,
        allowGET: Bool = true
    ) async -> [String: Any]? {
        let fallback = Operation.fallbackHashes[operation] ?? ""
        let hash = await CanvasQueryHashes.shared.hash(operation: operation, fallback: fallback)

        func execute(usingHash currentHash: String) async -> (json: [String: Any]?, staleHash: Bool) {
            if allowGET, let json = await getPathfinder(operation: operation, hash: currentHash, variables: variables, creds: creds) {
                if hasValidData(json) { return (json, false) }
                if isPersistedQueryError(json) { return (nil, true) }
            }
            if let json = await postPathfinder(operation: operation, hash: currentHash, variables: variables, creds: creds) {
                if hasValidData(json) { return (json, false) }
                if isPersistedQueryError(json) { return (nil, true) }
                if let errors = json["errors"] {
                    Log.spotify.error("Pathfinder \(operation) GraphQL error: \(errors)")
                }
            }
            return (nil, false)
        }

        let firstAttempt = await execute(usingHash: hash)
        if let valid = firstAttempt.json {
            return valid
        }

        let refreshed = await CanvasQueryHashes.shared.hash(
            operation: operation,
            fallback: fallback,
            forceRefresh: true
        )
        if refreshed != hash || firstAttempt.staleHash {
            let secondAttempt = await execute(usingHash: refreshed)
            if let valid = secondAttempt.json {
                return valid
            }
        }
        return nil
    }

    private func getPathfinder(
        operation: String,
        hash: String,
        variables: [String: Any],
        creds: Credentials
    ) async -> [String: Any]? {
        guard !hash.isEmpty,
              let varData = try? JSONSerialization.data(withJSONObject: variables),
              let varString = String(data: varData, encoding: .utf8)
        else { return nil }
        for endpoint in [CanvasEndpoints.pathfinderSearch, CanvasEndpoints.pathfinderCanvas] {
            guard var components = URLComponents(string: endpoint) else { continue }
            components.queryItems = [
                URLQueryItem(name: "operationName", value: operation),
                URLQueryItem(name: "variables", value: varString),
                URLQueryItem(name: "extensions", value: #"{"persistedQuery":{"version":1,"sha256Hash":"\#(hash)"}}"#)
            ]
            guard let url = components.url else { continue }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
            if let clientToken = creds.clientToken {
                request.setValue(clientToken, forHTTPHeaderField: "Client-Token")
            }
            request.setValue("WebPlayer", forHTTPHeaderField: "App-platform")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("en", forHTTPHeaderField: "Accept-Language")
            request.setValue(CanvasEndpoints.webUserAgent, forHTTPHeaderField: "User-Agent")

            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            return json
        }
        return nil
    }

    private func postPathfinder(
        operation: String,
        hash: String,
        variables: [String: Any],
        creds: Credentials
    ) async -> [String: Any]? {
        guard !hash.isEmpty else { return nil }
        for endpoint in [CanvasEndpoints.pathfinderSearch, CanvasEndpoints.pathfinderCanvas] {
            guard let url = URL(string: endpoint) else { continue }
            let payload: [String: Any] = [
                "operationName": operation,
                "variables": variables,
                "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash]]
            ]
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("WebPlayer", forHTTPHeaderField: "App-platform")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("en", forHTTPHeaderField: "Accept-Language")
            request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
            if let clientToken = creds.clientToken {
                request.setValue(clientToken, forHTTPHeaderField: "Client-Token")
            }
            request.setValue(CanvasEndpoints.webUserAgent, forHTTPHeaderField: "User-Agent")

            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            return json
        }
        return nil
    }

    private func isPersistedQueryError(_ json: [String: Any]) -> Bool {
        if json["data"] != nil { return false }
        let errors = (json["errors"] as? [[String: Any]])?.compactMap { $0["message"] as? String } ?? []
        return errors.contains { $0.localizedCaseInsensitiveContains("PersistedQueryNotFound") }
    }

    private func getREST(urlString: String, creds: Credentials) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        if let clientToken = creds.clientToken {
            request.setValue(clientToken, forHTTPHeaderField: "Client-Token")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(CanvasEndpoints.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://open.spotify.com", forHTTPHeaderField: "Origin")
        request.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }

    // MARK: - Parsers

    private func idFromURI(_ uri: String?) -> String? {
        guard let uri, !uri.isEmpty else { return nil }
        let parts = uri.split(separator: ":")
        guard let last = parts.last, !last.isEmpty else { return nil }
        return String(last)
    }

    private func bestImageURL(fromSources sources: [[String: Any]]?) -> String? {
        guard let sources, !sources.isEmpty else { return nil }
        let ranked = sources.compactMap { src -> (String, Int)? in
            guard let url = src["url"] as? String, !url.isEmpty else { return nil }
            let width = (src["width"] as? NSNumber)?.intValue ?? 0
            return (url, width)
        }
        return ranked.max(by: { $0.1 < $1.1 })?.0
    }

    private func parsePathfinderAlbum(
        _ data: [String: Any],
        fallbackArtist: String? = nil,
        fallbackUri: String? = nil
    ) -> SpotifyAlbumEntity? {
        let uri = (data["uri"] as? String) ?? fallbackUri ?? ""
        guard let id = idFromURI(uri) else { return nil }
        let title = (data["name"] as? String) ?? "Album"
        let artistNames = ((data["artists"] as? [String: Any])?["items"] as? [[String: Any]] ?? [])
            .compactMap { ($0["profile"] as? [String: Any])?["name"] as? String }
        let artistName = artistNames.isEmpty ? fallbackArtist : artistNames.joined(separator: ", ")
        let sources = (data["coverArt"] as? [String: Any])?["sources"] as? [[String: Any]]
        let songCount = ((data["tracks"] as? [String: Any])?["totalCount"] as? Int)
            ?? ((data["tracksV2"] as? [String: Any])?["totalCount"] as? Int)
            ?? 0
        return SpotifyAlbumEntity(
            id: id,
            uri: uri,
            title: title,
            artistName: artistName,
            thumbnailUrl: bestImageURL(fromSources: sources),
            songCount: songCount,
            updatedAt: Date()
        )
    }

    private func parsePathfinderTrack(
        _ data: [String: Any],
        fallbackUri: String? = nil,
        fallbackAlbumName: String? = nil,
        fallbackAlbumId: String? = nil,
        fallbackAlbumThumb: String? = nil
    ) -> SpotifyTrackEntity? {
        let uri = (data["uri"] as? String) ?? fallbackUri ?? ""
        guard uri.hasPrefix("spotify:track:"), let id = idFromURI(uri) else { return nil }
        guard let name = data["name"] as? String, !name.isEmpty else { return nil }

        let artistNames = ((data["artists"] as? [String: Any])?["items"] as? [[String: Any]] ?? [])
            .compactMap { item -> String? in
                ((item["profile"] as? [String: Any])?["name"] as? String) ?? (item["name"] as? String)
            }
        let artistName = artistNames.isEmpty ? "Unknown Artist" : artistNames.joined(separator: ", ")

        let ms = ((data["trackDuration"] as? [String: Any])?["totalMilliseconds"] as? NSNumber)?.intValue
            ?? ((data["duration"] as? [String: Any])?["totalMilliseconds"] as? NSNumber)?.intValue
            ?? 0
        let durationSeconds = max(0, ms / 1000)

        let album = data["albumOfTrack"] as? [String: Any]
        let albumName = (album?["name"] as? String) ?? fallbackAlbumName
        let albumId = idFromURI(album?["uri"] as? String) ?? fallbackAlbumId
        let coverSources = (album?["coverArt"] as? [String: Any])?["sources"] as? [[String: Any]]
        let thumb = bestImageURL(fromSources: coverSources) ?? fallbackAlbumThumb

        let rating = ((data["contentRating"] as? [String: Any])?["label"] as? String)?.uppercased()
        let isExplicit = rating == "EXPLICIT"

        return SpotifyTrackEntity(
            id: id,
            uri: uri,
            title: name,
            artistName: artistName,
            albumName: albumName,
            albumId: albumId,
            duration: durationSeconds,
            thumbnailUrl: thumb,
            isExplicit: isExplicit,
            liked: false,
            likedPosition: nil,
            youtubeVideoId: nil,
            updatedAt: Date()
        )
    }

    private func parseRESTAlbum(_ dict: [String: Any]) -> SpotifyAlbumEntity? {
        guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
        let artists = (dict["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        return SpotifyAlbumEntity(
            id: id,
            uri: (dict["uri"] as? String) ?? "spotify:album:\(id)",
            title: (dict["name"] as? String) ?? "Album",
            artistName: artists.isEmpty ? nil : artists.joined(separator: ", "),
            thumbnailUrl: bestImageURL(fromSources: dict["images"] as? [[String: Any]]),
            songCount: (dict["total_tracks"] as? Int) ?? 0,
            updatedAt: Date()
        )
    }

    private func parseRESTTrack(
        _ dict: [String: Any],
        fallbackAlbumName: String? = nil,
        fallbackAlbumId: String? = nil,
        fallbackAlbumThumb: String? = nil
    ) -> SpotifyTrackEntity? {
        guard let id = dict["id"] as? String, !id.isEmpty,
              let name = dict["name"] as? String, !name.isEmpty
        else { return nil }
        let artists = (dict["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let ms = (dict["duration_ms"] as? NSNumber)?.intValue ?? 0
        let album = dict["album"] as? [String: Any]
        let thumb = bestImageURL(fromSources: album?["images"] as? [[String: Any]]) ?? fallbackAlbumThumb
        return SpotifyTrackEntity(
            id: id,
            uri: (dict["uri"] as? String) ?? "spotify:track:\(id)",
            title: name,
            artistName: artists.isEmpty ? "Unknown Artist" : artists.joined(separator: ", "),
            albumName: (album?["name"] as? String) ?? fallbackAlbumName,
            albumId: (album?["id"] as? String) ?? fallbackAlbumId,
            duration: max(0, ms / 1000),
            thumbnailUrl: thumb,
            isExplicit: (dict["explicit"] as? Bool) ?? false,
            liked: false,
            likedPosition: nil,
            youtubeVideoId: nil,
            updatedAt: Date()
        )
    }
}
