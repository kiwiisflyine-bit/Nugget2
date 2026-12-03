//
//  SongRowView.swift
//  Nugget
//
// Created on 12/09/2026.
//

import SwiftUI

/// Trailing ⋮ button shared by every song row.
struct MoreButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action, label: {
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(90))
                .font(.system(size: 14, weight: .heavy))
                .foregroundStyle(Color.primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        })
        .buttonStyle(.plain)
        .accessibilityLabel("More")
    }
}

/// Unified song row: artwork + title + artists • duration + overflow menu.
/// Replaces AlbumSongRow, PlaylistSongRow, PodcastEpisodeRow, DownloadedSongRow
/// and the song branch of YouTubeListItemView.
struct SongRowView: View {
    let song: SongItem
    var artSize: CGFloat = DesignTokens.thumbSmall
    var artRadius: CGFloat = DesignTokens.thumbRadius
    var onTap: () -> Void
    var onNavigate: ((DetailRoute) -> Void)?

    @State private var durations = DurationResolver()
    @State private var showSongMenu = false
    @ObservedObject private var downloadManager = DownloadManager.shared

    private var isDownloaded: Bool {
        downloadManager.isDownloaded(videoId: song.videoId)
    }

    private var resolvedAudioBadge: String? {
        if let track = downloadManager.track(for: song.videoId), let badge = track.audioBadgeText {
            return badge
        }
        return song.audioBadge ?? (isDownloaded ? "DL" : nil)
    }

    private var is256AAC: Bool {
        if let track = downloadManager.track(for: song.videoId) {
            return track.is256AAC
        }
        return song.is256AAC ?? false
    }

    private var isActivelyDownloading: Bool {
        if case .downloading = downloadManager.downloads[song.videoId] {
            return true
        }
        return false
    }

    var body: some View {
        HStack(spacing: DesignTokens.rowSpacing) {
            AsyncImageView(url: song.thumbnailUrl)
                .frame(width: artSize, height: artSize)
                .clipShape(RoundedRectangle(cornerRadius: artRadius, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 6) {
                    Text(song.title)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    if let badge = resolvedAudioBadge {
                        AudioQualityBadge(
                            badge: badge,
                            is256AAC: is256AAC,
                            isDownloaded: isDownloaded
                        )
                    }
                }

                Text(song.subtitleLine(duration: durations.effectiveDuration(known: song.duration)))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            HStack(spacing: 2) {
                MoreButton {
                    showSongMenu = true
                }
            }
            .sheet(isPresented: $showSongMenu) {
                SongMenuSheet(
                    song: song,
                    onNavigate: { onNavigate?($0) }
                )
            }
        }
        .background {
            if isActivelyDownloading {
                DownloadCellProgressView(videoId: song.videoId)
            }
        }
        .padding(.horizontal, DesignTokens.screenHPadding)
        .padding(.vertical, DesignTokens.rowVPadding)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .task {
            if !SpotifyTrackMatcher.isSyntheticId(song.videoId) {
                await durations.resolve(videoId: song.videoId, knownDuration: song.duration)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .durationDidUpdate)) { notification in
            durations.handleUpdate(notification, videoId: song.videoId)
        }
    }
}

/// Full-cell progress background shown while a song is actively downloading.
struct DownloadCellProgressView: View {
    let videoId: String
    @ObservedObject private var downloadManager = DownloadManager.shared

    var body: some View {
        let state = downloadManager.downloads[videoId] ?? .notStarted
        GeometryReader { geo in
            if case .downloading(let fraction) = state {
                Color.accentColor.opacity(0.25)
                    .frame(
                        width: geo.size.width * CGFloat(min(max(fraction, 0), 1)),
                        height: geo.size.height
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: state)
    }
}
