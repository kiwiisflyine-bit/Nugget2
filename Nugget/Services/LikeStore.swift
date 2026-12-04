//
//  LikeStore.swift
//  Nugget
//
//  Created on 28/08/2026.
//

import Combine
import Foundation
import GRDB

@MainActor
class LikeStore: ObservableObject {
    static let shared = LikeStore()

    @Published private(set) var liked: [String: Bool] = [:]
    private var spotifyObserver: NSObjectProtocol?
    private var spotifyMatchObserver: NSObjectProtocol?

    private init() {
        spotifyObserver = NotificationCenter.default.addObserver(
            forName: .spotifyLibraryUpdated,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard SettingsStore.shared.librarySource == .spotify else { return }
            Task { await self?.refresh() }
        }
        spotifyMatchObserver = NotificationCenter.default.addObserver(
            forName: .spotifyTrackMatched,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard SettingsStore.shared.librarySource == .spotify else { return }
            Task { await self?.refresh() }
        }
        Task { await refresh() }
    }

    func isLiked(videoId: String) -> Bool {
        liked[videoId] ?? false
    }

    func isLiked(song: SongItem) -> Bool {
        liked[song.videoId] ?? false
    }

    func refresh() async {
        if SettingsStore.shared.librarySource == .spotify {
            let map = (try? await SpotifyLibraryStore.shared.fetchLikedIdMap()) ?? [:]
            liked = map
            return
        }
        let songs = (try? await DatabaseService.shared.fetchAllLikedSongs()) ?? []
        var dict: [String: Bool] = [:]
        for song in songs where song.liked {
            dict[song.id] = true
        }
        liked = dict
    }

    func toggle(song: SongItem) async {
        let videoId = song.videoId
        let target = !isLiked(videoId: videoId)

        var updated = liked
        updated[videoId] = target
        liked = updated

        do {
            if SettingsStore.shared.librarySource == .spotify {
                try await SpotifyLibraryService.shared.setTrackLiked(song: song, liked: target)
                await refresh()
            } else {
                if target {
                    try await SyncBridge.mutations.likeSong(videoId: videoId)
                } else {
                    try await SyncBridge.mutations.unlikeSong(videoId: videoId)
                }
            }
            if target, SettingsStore.shared.autoDownloadOnLike {
                await DownloadManager.shared.download(song: song)
            }
            let artist = song.artists.map(\.name).joined(separator: ", ")
            let track = song.title
            if !artist.isEmpty, !track.isEmpty {
                Task { await LastFMIntegration.shared.handleLove(artist: artist, track: track, love: target) }
            }
        } catch {
            var reverted = liked
            reverted[videoId] = !target
            liked = reverted
            Log.sync.error("toggleLike failed for videoId=\(videoId) target=\(target) error: \(error) (\(error.localizedDescription))")
        }
    }
}
