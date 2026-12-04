//
//  PlayerHeaderViews.swift
//  Nugget
//
//  Created on 2/07/2026.
//

import SwiftUI

/// Title + artist marquee block shared by the FullPlayer, Queue and Lyrics
/// header rows with audio quality badge support.
struct PlayerTitleBlock: View {
    var title: String
    var artist: String
    var spacing: CGFloat = 2
    var titleFont: Font = .body.weight(.semibold)
    var titleHeight: CGFloat = 24
    var titleColor: Color = .white
    var artistColor: Color? = nil
    var badge: String? = nil
    var is256AAC: Bool = false
    var isDownloaded: Bool = false
    var showsBadge: Bool = true
    var resetKey: String = ""
    var onTitleTap: (() -> Void)? = nil

    private var effectiveBadgeText: String? {
        if let badge, !badge.isEmpty {
            return badge
        }
        return isDownloaded ? "DL" : nil
    }

    private var shouldRenderBadge: Bool {
        guard effectiveBadgeText != nil else { return false }
        return isDownloaded || showsBadge
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack(alignment: .center, spacing: 6) {
                Group {
                    if let onTitleTap {
                        Button(action: onTitleTap) {
                            MarqueeText(
                                text: title,
                                font: titleFont,
                                frameHeight: titleHeight,
                                textColor: titleColor
                            )
                            .id("\(resetKey)|\(title)")
                        }
                        .buttonStyle(.plain)
                    } else {
                        MarqueeText(
                            text: title,
                            font: titleFont,
                            frameHeight: titleHeight,
                            textColor: titleColor
                        )
                        .id("\(resetKey)|\(title)")
                    }
                }

                if shouldRenderBadge, let text = effectiveBadgeText {
                    AudioQualityBadge(
                        badge: text,
                        is256AAC: is256AAC,
                        isPlayerSurface: true,
                        isDownloaded: isDownloaded
                    )
                }
            }

            if !artist.isEmpty {
                Text(artist)
                    .font(.subheadline)
                    .foregroundStyle(artistColor ?? titleColor.opacity(0.7))
                    .lineLimit(1)
            }
        }
    }
}

/// Like toggle for player surfaces (FullPlayer, Queue, Lyrics).
/// Uses a red heart in YouTube mode and a circular green tick in Spotify mode.
struct PlayerLikeButton: View {
    var isLiked: Bool
    var activeColor: Color = .red
    var inactiveColor: Color = .white
    var fontSize: CGFloat = 17
    let onToggle: () -> Void

    @State private var settings = SettingsStore.shared

    private var isSpotifyMode: Bool {
        settings.librarySource == .spotify
    }

    private var symbolName: String {
        if isSpotifyMode {
            return isLiked ? "checkmark.circle.fill" : "plus.circle"
        }
        return isLiked ? "heart.fill" : "heart"
    }

    private var symbolColor: Color {
        if isLiked {
            return isSpotifyMode ? Color(red: 0.11, green: 0.72, blue: 0.33) : activeColor
        }
        return inactiveColor
    }

    var body: some View {
        Button(action: onToggle) {
            Image(systemName: symbolName)
                .font(.system(size: isSpotifyMode ? fontSize + 3 : fontSize, weight: isSpotifyMode ? .medium : .regular))
                .foregroundStyle(symbolColor)
                .frame(width: 36, height: 36)
        }
    }
}

/// ⋮ button for player surfaces. The options sheet stays owned by the caller.
struct PlayerOptionsButton: View {
    var color: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("⋮")
                .font(.system(size: 20, weight: .black))
                .foregroundStyle(color)
                .frame(width: 36, height: 36)
        }
        .accessibilityLabel("Song options")
    }
}
