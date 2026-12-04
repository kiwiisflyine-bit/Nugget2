//
// PlaybackStateService.swift
//  Nugget
//
// Created on 30/06/2026.
//

import Foundation
import GRDB

actor PlaybackStateService {
    nonisolated static let shared = PlaybackStateService()
    private let db = DatabaseService.shared
    private let innerTube = InnerTubeClient.nuggetShared

    private let historyDurationThreshold: TimeInterval = 15
    private var currentVideoId: String?
    private var currentPlaylistId: String?
    private var accumulatedPlayTime: TimeInterval = 0
    private var activeSegmentStart: Date?
    private var isTracking = false
    private var hasRecordedPlayback = false
    private var periodicCheckTask: Task<Void, Never>?
    private var bankedPlayTimeMs: Int64 = 0
    private var activeHistorySession: InnerTubeClient.PlaybackHistorySession?
    private var reportedWatchtimeSeconds: TimeInterval = 0

    private init() {}

    func startTracking(videoId: String) async {
        let playlistId = await MainActor.run {
            NowPlaying.shared.queueSongs.first(where: { $0.videoId == videoId })?.playlistId
        }
        currentVideoId = videoId
        currentPlaylistId = playlistId
        accumulatedPlayTime = 0
        activeSegmentStart = Date()
        isTracking = true
        hasRecordedPlayback = false
        bankedPlayTimeMs = 0
        activeHistorySession = nil
        reportedWatchtimeSeconds = 0
        Log.playbackState.debug("Started tracking videoId=\(videoId)")

        periodicCheckTask?.cancel()
        periodicCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, await self.isTracking else { return }
                let elapsed = await self.currentPlayedDuration()
                let current = await self.currentVideoId ?? ""
                // Bank every 5s chunk so skipped tracks still count toward Top 100.
                await self.bankPlayTime(videoId: current, elapsedMs: Int64(elapsed * 1000), minimumMs: 5_000)
                if elapsed >= self.historyDurationThreshold, !(await self.hasRecordedPlayback) {
                    await self.firePlayback(videoId: current, playTimeMs: Int64(elapsed * 1000))
                }
            }
        }
    }

    func setPaused(_ paused: Bool) {
        guard isTracking else { return }
        if paused {
            if let start = activeSegmentStart {
                accumulatedPlayTime += max(0, Date().timeIntervalSince(start))
                activeSegmentStart = nil
            }
        } else if activeSegmentStart == nil {
            activeSegmentStart = Date()
        }
    }

    private func currentPlayedDuration() -> TimeInterval {
        guard let start = activeSegmentStart else { return accumulatedPlayTime }
        return accumulatedPlayTime + max(0, Date().timeIntervalSince(start))
    }

    func stopTracking() async {
        periodicCheckTask?.cancel()
        periodicCheckTask = nil

        guard isTracking, let videoId = currentVideoId else {
            Log.playbackState.debug("stopTracking called but no active tracking")
            reset()
            return
        }
        let elapsed = currentPlayedDuration()
        let playlistId = currentPlaylistId
        let historySession = activeHistorySession
        let previousWatchtime = reportedWatchtimeSeconds
        Log.playbackState.debug("Stopped tracking videoId=\(videoId) totalElapsed=\(String(format: "%.1f", elapsed))s")
        defer { reset() }

        // Bank the remainder first (down to 1s) so short plays count.
        await bankPlayTime(videoId: videoId, elapsedMs: Int64(elapsed * 1000), minimumMs: 1_000)
        if elapsed >= historyDurationThreshold, !hasRecordedPlayback {
            await firePlayback(videoId: videoId, playTimeMs: Int64(elapsed * 1000))
        } else if let historySession,
                  let watchtimeUrl = historySession.watchtimeUrl,
                  elapsed > previousWatchtime + 2 {
            Task {
                try? await InnerTubeClient.nuggetShared.registerWatchtime(
                    trackingUrl: watchtimeUrl,
                    cpn: historySession.cpn,
                    startSeconds: previousWatchtime,
                    endSeconds: elapsed,
                    durationSeconds: historySession.durationSeconds,
                    state: "paused",
                    isFinal: true,
                    playlistId: playlistId,
                    client: .webRemix
                )
            }
        } else if elapsed < historyDurationThreshold {
            Log.playbackState.debug(
                "Elapsed \(String(format: "%.1f", elapsed))s below threshold \(self.historyDurationThreshold)s — skipping history recording"
            )
        }
    }

    private func firePlayback(videoId: String, playTimeMs: Int64) async {
        hasRecordedPlayback = true
        await recordPlayback(videoId: videoId, playTimeMs: playTimeMs)
    }

    @discardableResult
    private func bankPlayTime(videoId: String, elapsedMs: Int64, minimumMs: Int64) async -> Int64 {
        guard SettingsStore.shared.trackPlayHistory else { return 0 }
        let delta = elapsedMs - bankedPlayTimeMs
        guard delta >= minimumMs, delta > 0, !videoId.isEmpty else { return 0 }
        do {
            await ensureSongEntity(videoId: videoId)
            try await db.incrementTotalPlayTime(songId: videoId, playTimeMs: delta)
            bankedPlayTimeMs = elapsedMs
            return delta
        } catch {
            Log.playbackState.error("Failed to bank play time: \(error)")
            return 0
        }
    }

    /// Inserts the song row when missing (title/artwork from the queue),
    /// so banking and history never hit a missing row. No-op when present.
    private func ensureSongEntity(videoId: String) async {
        let queueSong: SongItem? = await MainActor.run {
            NowPlaying.shared.queueSongs.first(where: { $0.videoId == videoId })
        }
        do {
            try await db.write { db in
                guard try SongEntity.fetchOne(db, key: videoId) == nil else { return }
                let entity = SongEntity(
                    id: videoId,
                    title: queueSong?.title ?? videoId,
                    artistName: queueSong.flatMap { $0.artists.first?.name ?? $0.artistNamesDisplay },
                    albumName: queueSong?.album,
                    duration: queueSong?.duration ?? 0,
                    thumbnailUrl: queueSong?.thumbnailUrl ?? ArtworkURLs.fallback(for: videoId),
                    liked: false,
                    totalPlayTime: 0,
                    inLibrary: nil,
                    libraryAddToken: "",
                    libraryRemoveToken: "",
                    isEpisode: false,
                    isUploaded: false,
                    isVideo: false,
                    createDate: Date(),
                    modifyDate: Date()
                )
                try entity.insert(db, onConflict: .ignore)
                Log.playbackState.debug("Ensured SongEntity for \(videoId)")
            }
        } catch {
            Log.playbackState.error("Failed to ensure song entity: \(error)")
        }
    }

    private func recordPlayback(videoId: String, playTimeMs: Int64) async {
        guard SettingsStore.shared.trackPlayHistory else {
            Log.playbackState.debug("Play history tracking disabled — skipping recording")
            return
        }
        Log.playbackState.debug("Recording playback videoId=\(videoId) playTimeMs=\(playTimeMs)")
        await ensureSongEntity(videoId: videoId)
        do {
            try await db.write { db in
                var event = Event(id: nil, songId: videoId, timestamp: Date(), playTime: playTimeMs)
                event = try event.inserted(db, onConflict: .ignore)
                Log.playbackState.debug("Local event recorded id=\(event.id ?? 0)")
            }

            let now = Date()
            let calendar = Calendar.current
            try await db.incrementPlayCount(songId: videoId, year: calendar.component(.year, from: now), month: calendar.component(.month, from: now))
            Log.playbackState.debug("Play count incremented")

            let banked = await bankPlayTime(videoId: videoId, elapsedMs: playTimeMs, minimumMs: 0)
            if banked > 0 {
                Log.playbackState.debug("Total play time incremented (+\(banked)ms)")
            }

            if SettingsStore.shared.librarySource == .spotify {
                let recorded = (try? await SpotifyLibraryStore.shared.recordPlay(videoId: videoId)) ?? false
                if !recorded {
                    let song = await MainActor.run {
                        NowPlaying.shared.queueSongs.first(where: { $0.videoId == videoId })
                            ?? NowPlaying.shared.currentSong
                    }
                    if let song, let matched = await SpotifyLibraryService.shared.resolveSpotifyTrack(for: song) {
                        try? await SpotifyLibraryStore.shared.recordPlay(track: matched, youtubeVideoId: videoId)
                    }
                }
                await MainActor.run {
                    NotificationCenter.default.post(name: .spotifyLibraryUpdated, object: nil)
                }
                Log.playbackState.debug("Recorded play in Spotify local history for videoId=\(videoId)")
                return
            }

            await MainActor.run {
                NotificationCenter.default.post(name: .personalizationDataUpdated, object: nil)
            }

            let primaryStore = CookieStore.primary
            if await primaryStore.isLoggedIn() {
                let currentAuth = await innerTube.currentAuth()
                if currentAuth.cookies.isEmpty || currentAuth.sapisid == nil {
                    await innerTube.loadState(from: primaryStore)
                }
                await innerTube.syncNuggetLocale()

                let fallbackUrl = await getCachedTrackingUrl(videoId: videoId)
                let playlistId = currentPlaylistId
                let playedSeconds = TimeInterval(playTimeMs) / 1000
                do {
                    let session = try await innerTube.reportPlaybackToHistory(
                        videoId: videoId,
                        playedSeconds: playedSeconds,
                        playlistId: playlistId,
                        fallbackTrackingUrl: fallbackUrl
                    )
                    if isTracking && currentVideoId == videoId {
                        activeHistorySession = session
                        reportedWatchtimeSeconds = playedSeconds
                    }
                } catch {
                    Log.playbackState.error("YTM playback registration failed: \(error)")
                }
            } else {
                Log.playbackState.debug("Not signed in to YouTube Music — skipping remote YTM history registration")
            }
        } catch {
            Log.playbackState.error("Failed to record playback: \(error)")
        }
    }

    private func getCachedTrackingUrl(videoId: String) async -> String? {
        if let format = try? await db.fetchOne(FormatEntity.self, key: videoId),
           let url = format.playbackUrl {
            return url
        }
        return nil
    }

    private func reset() {
        currentVideoId = nil
        currentPlaylistId = nil
        accumulatedPlayTime = 0
        activeSegmentStart = nil
        isTracking = false
        bankedPlayTimeMs = 0
        activeHistorySession = nil
        reportedWatchtimeSeconds = 0
    }
}
