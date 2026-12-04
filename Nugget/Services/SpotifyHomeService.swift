//
//  SpotifyHomeService.swift
//  Nugget
//
//  Builds the Spotify Home screen feed: local Spotify Quick Picks / Keep Listening /
//  Forgotten Favorites plus remote Pathfinder `home` shelves, Made For You /
//  Daily Discover recommendations, and artist shelves.
//

import Foundation

actor SpotifyHomeService {
    static let shared = SpotifyHomeService()

    private init() {}

    // MARK: - Local fast shelves

    func buildLocalSections() async -> [HomeSection] {
        let settings = SettingsStore.shared
        var sections: [HomeSection] = []

        if settings.showQuickPicks {
            let liked = (try? await SpotifyLibraryStore.shared.fetchLikedTracks(sort: .recentlyAdded)) ?? []
            let mostPlayed = (try? await SpotifyLibraryStore.shared.fetchMostPlayedTracks(limit: 12)) ?? []
            var pool: [SpotifyTrackEntity] = []
            var seen = Set<String>()
            for t in (mostPlayed.shuffled().prefix(6) + liked.shuffled()) {
                if seen.insert(t.id).inserted {
                    pool.append(t)
                }
                if pool.count >= settings.topListsLength { break }
            }
            if !pool.isEmpty {
                sections.append(.quickPicks(items: pool.toSongItems().map(YTItem.song)))
            }
        }

        var keepListeningItems: [YTItem] = []
        if let recent = try? await SpotifyLibraryStore.shared.fetchRecentPlayedTracks(limit: 6) {
            keepListeningItems.append(contentsOf: recent.toSongItems().map(YTItem.song))
        }
        if let albums = try? await SpotifyLibraryStore.shared.fetchAlbums(limit: 6) {
            for album in albums where keepListeningItems.count < 12 {
                keepListeningItems.append(.album(AlbumItem(
                    browseId: "spotify:album:\(album.id)",
                    title: album.title,
                    artists: album.artistName.map { [YTArtist(name: $0, id: nil)] } ?? [],
                    thumbnailUrl: album.thumbnailUrl,
                    isExplicit: false
                )))
            }
        }
        if let artists = try? await SpotifyLibraryStore.shared.fetchArtists(limit: 6) {
            for artist in artists where keepListeningItems.count < 16 {
                keepListeningItems.append(.artist(ArtistItem(
                    browseId: "spotify:artist:\(artist.id)",
                    name: artist.name,
                    thumbnailUrl: artist.thumbnailUrl,
                    isSubscribed: true
                )))
            }
        }
        if !keepListeningItems.isEmpty {
            sections.append(.keepListening(items: keepListeningItems))
        }

        if let forgotten = try? await SpotifyLibraryStore.shared.fetchForgottenLikedTracks(days: 45, limit: 12),
           !forgotten.isEmpty {
            sections.append(.forgottenFavorites(items: forgotten.toSongItems().map(YTItem.song)))
        }

        return sections
    }

    // MARK: - Remote Spotify Home + Recommendations

    func fetchRemoteHome(facet: String? = nil) async -> (page: HomePage, phase2: [HomeSection]) {
        let isFilteredTopic = !(facet ?? "").isEmpty && facet?.lowercased() != "all"
        async let homeJson = SpotifyLibraryService.shared.fetchHomeQuery(facet: facet)

        var chips: [HomePage.Chip] = []
        var serverSections: [HomePage.Section] = []

        if let json = await homeJson {
            let parsed = parsePathfinderHome(json)
            chips = parsed.chips
            serverSections = parsed.sections
        }

        if isFilteredTopic {
            let page = HomePage(chips: chips, sections: serverSections, continuation: nil)
            return (page, [])
        }

        async let restBrowse = SpotifyLibraryService.shared.fetchRESTBrowseSections(limit: 12)
        async let playlists = (try? SpotifyLibraryStore.shared.fetchPlaylists(limit: 12)) ?? []
        async let likedTracks = (try? SpotifyLibraryStore.shared.fetchLikedTracks(sort: .recentlyAdded)) ?? []
        async let artists = (try? SpotifyLibraryStore.shared.fetchArtists(limit: 4)) ?? []
        async let localRecent = (try? SpotifyLibraryStore.shared.fetchRecentPlayedTracks(limit: 12)) ?? []

        let rest = await restBrowse
        let recentLocal = await localRecent
        if serverSections.isEmpty {
            if !recentLocal.isEmpty {
                serverSections.append(HomePage.Section(
                    title: "Recently Played",
                    items: recentLocal.toSongItems().map(YTItem.song)
                ))
            } else if !rest.recentTracks.isEmpty {
                serverSections.append(HomePage.Section(
                    title: "Recently Played on Spotify",
                    items: rest.recentTracks.toSongItems().map(YTItem.song)
                ))
            }
            if !rest.topTracks.isEmpty {
                serverSections.append(HomePage.Section(
                    title: "Your Top Spotify Tracks",
                    items: rest.topTracks.toSongItems().map(YTItem.song)
                ))
            }
            if !rest.playlists.isEmpty {
                serverSections.append(HomePage.Section(
                    title: "Made For You & Featured",
                    items: rest.playlists.map {
                        .playlist(PlaylistItem(
                            id: "spotify:playlist:\($0.id)",
                            title: $0.name,
                            author: $0.ownerName,
                            thumbnailUrl: $0.thumbnailUrl,
                            songCount: $0.remoteSongCount
                        ))
                    }
                ))
            }
            if !rest.albums.isEmpty {
                serverSections.append(HomePage.Section(
                    title: "New Releases",
                    items: rest.albums.map {
                        .album(AlbumItem(
                            browseId: "spotify:album:\($0.id)",
                            title: $0.title,
                            artists: $0.artistName.map { [YTArtist(name: $0, id: nil)] } ?? [],
                            thumbnailUrl: $0.thumbnailUrl,
                            isExplicit: false
                        ))
                    }
                ))
            }
        } else if !recentLocal.isEmpty,
                  !serverSections.contains(where: { $0.title.localizedCaseInsensitiveContains("recently played") }) {
            serverSections.insert(
                HomePage.Section(
                    title: "Recently Played",
                    items: recentLocal.toSongItems().map(YTItem.song)
                ),
                at: min(1, serverSections.count)
            )
        }

        var phase2: [HomeSection] = []

        let userPlaylists = await playlists
        if !userPlaylists.isEmpty {
            phase2.append(.accountPlaylists(items: userPlaylists.map {
                .playlist(PlaylistItem(
                    id: "spotify:playlist:\($0.id)",
                    title: $0.name,
                    author: $0.ownerName,
                    thumbnailUrl: $0.thumbnailUrl,
                    songCount: $0.remoteSongCount
                ))
            }))
        }

        // Daily Discover from a recent play or Spotify Liked Song seed
        let likedPool = await likedTracks
        if let seedTrack = recentLocal.first ?? likedPool.shuffled().first {
            var opts = RadioOptions.default
            opts.limit = 12
            if let radio = await SpotifyRadioService.shared.fetchRadio(for: seedTrack.toSongItem(), options: opts) {
                let recSongs = Array(radio.songs.dropFirst())
                if !recSongs.isEmpty {
                    phase2.append(.dailyDiscover(items: recSongs.map(YTItem.song)))
                }
            }
        }

        // Top tracks from followed Spotify artists
        for artist in await artists.prefix(2) {
            if let overview = try? await SpotifyLibraryService.shared.fetchArtistOverview(artistId: artist.id),
               !overview.topTracks.isEmpty {
                phase2.append(.similarRecommendation(
                    items: overview.topTracks.prefix(10).map { YTItem.song($0.toSongItem()) },
                    title: "More from \(artist.name)"
                ))
            }
        }

        let page = HomePage(chips: chips, sections: serverSections, continuation: nil)
        return (page, phase2)
    }

    // MARK: - Pathfinder `home` Parser

    private func parsePathfinderHome(_ json: [String: Any]) -> (chips: [HomePage.Chip], sections: [HomePage.Section]) {
        guard let data = json["data"] as? [String: Any],
              let home = data["home"] as? [String: Any]
        else { return ([], []) }

        var chips: [HomePage.Chip] = []
        if let homeChips = home["homeChips"] as? [[String: Any]] {
            for chip in homeChips {
                let labelObj = chip["label"] as? [String: Any]
                let label = (labelObj?["transformedLabel"] as? String)
                    ?? (labelObj?["text"] as? String)
                    ?? (chip["text"] as? String)
                    ?? (chip["title"] as? String)
                let id = (chip["id"] as? String)
                    ?? (chip["facetId"] as? String)
                    ?? (chip["uri"] as? String)
                if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                    chips.append(HomePage.Chip(title: label, params: id ?? ""))
                }
            }
        }

        let sectionItems = ((home["sectionContainer"] as? [String: Any])?["sections"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
        var parsedSections: [HomePage.Section] = []
        var discoveredTracks: [SpotifyTrackEntity] = []

        for (index, section) in sectionItems.enumerated() {
            let sectionData = section["data"] as? [String: Any] ?? [:]
            let rawTitle = ((sectionData["title"] as? [String: Any])?["transformedLabel"] as? String)
                ?? ((sectionData["title"] as? [String: Any])?["text"] as? String)
                ?? ((sectionData["heading"] as? [String: Any])?["text"] as? String)
                ?? (sectionData["title"] as? String)
            let trimmedTitle = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = trimmedTitle.isEmpty ? (index == 0 ? "Jump Back In" : "") : trimmedTitle
            guard !title.isEmpty else { continue }

            let rawItems = ((section["sectionItems"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            var ytItems: [YTItem] = []

            for entry in rawItems {
                let content = (entry["content"] as? [String: Any])
                    ?? (entry["item"] as? [String: Any])
                    ?? (entry["itemV2"] as? [String: Any])
                    ?? entry
                let itemData = (content["data"] as? [String: Any]) ?? content
                let uri = (entry["uri"] as? String)
                    ?? (content["uri"] as? String)
                    ?? (itemData["uri"] as? String)
                    ?? ""
                if uri.isEmpty { continue }

                if uri.contains(":collection") {
                    ytItems.append(.playlist(PlaylistItem(
                        id: "spotify:collection",
                        title: (itemData["name"] as? String) ?? "Liked Songs",
                        author: "Spotify",
                        thumbnailUrl: nil
                    )))
                } else if uri.hasPrefix("spotify:playlist:") {
                    let name = (itemData["name"] as? String) ?? "Playlist"
                    let owner = ((itemData["ownerV2"] as? [String: Any])?["data"] as? [String: Any])?["name"] as? String
                    let imgItems = ((itemData["images"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
                    let thumb = bestImageURL(fromSources: imgItems.first?["sources"] as? [[String: Any]])
                    ytItems.append(.playlist(PlaylistItem(id: uri, title: name, author: owner, thumbnailUrl: thumb)))
                } else if uri.hasPrefix("spotify:album:") {
                    let name = (itemData["name"] as? String) ?? "Album"
                    let artists = ((itemData["artists"] as? [String: Any])?["items"] as? [[String: Any]] ?? [])
                        .compactMap { ($0["profile"] as? [String: Any])?["name"] as? String }
                        .map { YTArtist(name: $0, id: nil) }
                    let sources = (itemData["coverArt"] as? [String: Any])?["sources"] as? [[String: Any]]
                    ytItems.append(.album(AlbumItem(
                        browseId: uri,
                        title: name,
                        artists: artists,
                        thumbnailUrl: bestImageURL(fromSources: sources),
                        isExplicit: false
                    )))
                } else if uri.hasPrefix("spotify:artist:") {
                    let name = ((itemData["profile"] as? [String: Any])?["name"] as? String) ?? (itemData["name"] as? String) ?? "Artist"
                    let sources = ((itemData["visuals"] as? [String: Any])?["avatarImage"] as? [String: Any])?["sources"] as? [[String: Any]]
                    ytItems.append(.artist(ArtistItem(
                        browseId: uri,
                        name: name,
                        thumbnailUrl: bestImageURL(fromSources: sources),
                        isSubscribed: false
                    )))
                } else if uri.hasPrefix("spotify:track:"),
                          let id = uri.split(separator: ":").last.map(String.init),
                          let name = itemData["name"] as? String {
                    let artistNames = ((itemData["artists"] as? [String: Any])?["items"] as? [[String: Any]] ?? [])
                        .compactMap { ($0["profile"] as? [String: Any])?["name"] as? String ?? ($0["name"] as? String) }
                    let ms = ((itemData["duration"] as? [String: Any])?["totalMilliseconds"] as? NSNumber)?.intValue ?? 0
                    let album = itemData["albumOfTrack"] as? [String: Any]
                    let thumb = bestImageURL(fromSources: (album?["coverArt"] as? [String: Any])?["sources"] as? [[String: Any]])
                    let track = SpotifyTrackEntity(
                        id: id,
                        uri: uri,
                        title: name,
                        artistName: artistNames.isEmpty ? "Unknown Artist" : artistNames.joined(separator: ", "),
                        albumName: album?["name"] as? String,
                        albumId: (album?["uri"] as? String)?.split(separator: ":").last.map(String.init),
                        duration: max(0, ms / 1000),
                        thumbnailUrl: thumb,
                        isExplicit: false,
                        liked: false,
                        likedPosition: nil,
                        youtubeVideoId: nil,
                        updatedAt: Date()
                    )
                    discoveredTracks.append(track)
                    ytItems.append(.song(track.toSongItem()))
                }
            }

            if !ytItems.isEmpty {
                parsedSections.append(HomePage.Section(title: title, items: ytItems))
            }
        }

        if !discoveredTracks.isEmpty {
            let tracksToSave = discoveredTracks
            Task { try? await SpotifyLibraryStore.shared.upsertTracks(tracksToSave) }
        }
        return (chips, parsedSections)
    }

    private func bestImageURL(fromSources sources: [[String: Any]]?) -> String? {
        guard let sources, !sources.isEmpty else { return nil }
        return sources.compactMap { src -> (String, Int)? in
            guard let url = src["url"] as? String, !url.isEmpty else { return nil }
            let width = (src["width"] as? NSNumber)?.intValue ?? 0
            return (url, width)
        }.max(by: { $0.1 < $1.1 })?.0
    }
}
