//
//  MiniPlayerBarView.swift
//  Nugget
//
//  
//

import SwiftUI
import Nuke

/// The mini player bar, hosted as the TabView's native bottom accessory.
/// Swiping left/right pages through the queue with the artwork and text sliding
/// together, exactly tracking the drag state. When the tab bar minimizes on
/// scroll the bar collapses into a compact inline form that merges with the
/// tab bar, matching the Apple Music behavior; otherwise it renders as the
/// 48pt floating glass capsule.
struct MiniPlayerBarView: View {
    let onExpand: () -> Void

    @Environment(MiniPlayerScrollState.self) private var scrollState
    @Environment(\.colorScheme) private var colorScheme

    private let player = PlayerController.shared
    @Bindable private var np = NowPlaying.shared

    @State private var dragOffset: CGFloat = 0
    @State private var dragAxis: DragAxis?
    @State private var isCommitting = false

    private enum DragAxis {
        case horizontal
        case vertical
    }

    private var isInline: Bool {
        scrollState.isInline
    }

    private var barHeight: CGFloat {
        48
    }

    private var artworkSize: CGFloat {
        30
    }

    private var isDarkMode: Bool {
        if let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
           let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
            return window.traitCollection.userInterfaceStyle == .dark
        }
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = scene.windows.first {
            return window.traitCollection.userInterfaceStyle == .dark
        }
        return colorScheme == .dark
    }

    private var titleColor: Color {
        isDarkMode ? .white : .black
    }

    private var artistColor: Color {
        isDarkMode ? Color.white.opacity(0.85) : Color.black.opacity(0.80)
    }

    var body: some View {
        HStack(spacing: 12) {
            pagingArea
            transportControls
                .padding(.trailing, 14)
        }
        .frame(height: barHeight)
        .frame(maxWidth: .infinity)
        .clipShape(Capsule())
        .onChange(of: np.videoId) { _, _ in
            dragOffset = 0
            preloadLyrics()
        }
        .onChange(of: np.queueSongs.count) { _, _ in
            dragOffset = 0
            np.preloadNeighborArtwork()
        }
        .onChange(of: np.queueIndex) { _, _ in
            dragOffset = 0
            np.preloadNeighborArtwork()
        }
        .task { np.preloadNeighborArtwork() }
    }

    private func preloadLyrics() {
        guard let id = np.videoId else { return }
        let upcoming = np.upcomingSongs(prefixLimit: 3).map(\.videoId)
        Task { await LyricsService.shared.preload(videoId: id, upcoming: upcoming) }
    }

    // MARK: - Paging area

    private var pagingArea: some View {
        GeometryReader { geo in
            let pageWidth = geo.size.width
            ZStack(alignment: .center) {
                if let prev = prevSong {
                    page(for: prev, width: pageWidth)
                        .offset(x: -pageWidth)
                }
                if let current = currentSong {
                    page(for: current, width: pageWidth)
                }
                if let next = nextSong {
                    page(for: next, width: pageWidth)
                        .offset(x: pageWidth)
                }
            }
            .frame(width: pageWidth, height: barHeight, alignment: .center)
            .offset(x: dragOffset)
            .frame(width: pageWidth, height: barHeight, alignment: .center)
            .clipped()
            .mask(trailingFadeMask)
            .contentShape(Rectangle())
            .gesture(dragGesture(pageWidth: pageWidth))
            .onTapGesture { onExpand() }
        }
        .frame(height: barHeight)
    }

    private var trailingFadeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.80),
                .init(color: .clear, location: 1.0)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private func page(for song: SongItem, width: CGFloat) -> some View {
        let isActive = song.videoId == np.videoId
        let displayTitle = isActive && !np.title.isEmpty ? np.title : song.title
        let marqueeIdentity = "\(song.videoId)-\(np.queueIndex)-\(displayTitle)"
        return HStack(spacing: 8) {
            barArtwork(for: song.videoId)

            VStack(alignment: .leading, spacing: 0) {
                if isInline {
                    Text(displayTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(titleColor)
                } else {
                    MarqueeText(
                        text: displayTitle,
                        font: .system(size: 13, weight: .semibold),
                        frameHeight: 16,
                        textColor: titleColor
                    )
                    .id(marqueeIdentity)
                }

                Text(artistLine(for: song))
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(artistColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(width: width, height: barHeight, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func barArtwork(for videoId: String) -> some View {
        let isCurrent = videoId == np.videoId
        ZStack {
            if isCurrent, let uiImage = np.thumbnailUIImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                MiniArtworkView(
                    videoId: videoId,
                    fallbackThumbnailUrl: np.queueSongs.first(where: { $0.videoId == videoId })?.thumbnailUrl
                )
            }
        }
        .frame(width: artworkSize, height: artworkSize)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var transportControls: some View {
        HStack(spacing: 14) {
            playPauseButton
            nextTrackButton
        }
    }

    private var playPauseButton: some View {
        Button(action: { player.togglePlayPause() }, label: {
            Image(systemName: np.isPlaying ? "pause.fill" : "play.fill")
                .contentTransition(.symbolEffect(.replace))
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(titleColor)
                .frame(width: 28, height: 28)
        })
        .buttonStyle(.plain)
        .accessibilityLabel(np.isPlaying ? "Pause" : "Play")
    }

    private var nextTrackButton: some View {
        Button(action: { np.playNext() }, label: {
            Image(systemName: "forward.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(np.hasNext ? titleColor : titleColor.opacity(0.35))
                .frame(width: 28, height: 28)
        })
        .buttonStyle(.plain)
        .disabled(!np.hasNext)
        .accessibilityLabel("Next track")
    }

    // MARK: - Data

    private var activeIndex: Int {
        if let videoId = np.videoId,
           let idx = np.queueSongs.firstIndex(where: { $0.videoId == videoId }) {
            return idx
        }
        return np.queueIndex
    }

    private var currentSong: SongItem? {
        if let match = np.currentSong {
            return match
        }
        guard np.queueSongs.indices.contains(np.queueIndex) else { return nil }
        return np.queueSongs[np.queueIndex]
    }

    private var prevSong: SongItem? {
        let prevIdx = activeIndex - 1
        guard np.queueSongs.indices.contains(prevIdx) else { return nil }
        return np.queueSongs[prevIdx]
    }

    private func artistLine(for song: SongItem) -> String {
        let own = artistDisplayString(from: song.artists)
        if !own.isEmpty { return own }
        if song.videoId == np.videoId { return np.displayArtist }
        return own
    }

    private var nextSong: SongItem? {
        let nextIdx = activeIndex + 1
        guard np.queueSongs.indices.contains(nextIdx) else { return nil }
        return np.queueSongs[nextIdx]
    }

    // MARK: - Gesture

    private func dragGesture(pageWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .local)
            .onChanged { value in
                guard !isCommitting else { return }
                if dragAxis == nil {
                    dragAxis = abs(value.translation.width) > abs(value.translation.height)
                        ? .horizontal
                        : .vertical
                }
                guard dragAxis == .horizontal else { return }

                let minOffset = nextSong != nil ? -pageWidth : 0
                let maxOffset = prevSong != nil ? pageWidth : 0
                dragOffset = min(max(value.translation.width, minOffset), maxOffset)
            }
            .onEnded { value in
                guard !isCommitting else { return }
                defer { dragAxis = nil }

                switch dragAxis {
                case .horizontal:
                    if dragOffset <= -pageWidth * 0.35, nextSong != nil {
                        commitSwipe(to: .next, pageWidth: pageWidth)
                    } else if dragOffset >= pageWidth * 0.35, prevSong != nil {
                        commitSwipe(to: .previous, pageWidth: pageWidth)
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            dragOffset = 0
                        }
                    }
                case .vertical:
                    if value.translation.height < -40 {
                        onExpand()
                    }
                case nil:
                    break
                }
            }
    }

    private enum SwipeDirection {
        case next
        case previous
    }

    private func commitSwipe(to direction: SwipeDirection, pageWidth: CGFloat) {
        isCommitting = true
        let target: CGFloat = direction == .next ? -pageWidth : pageWidth
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            dragOffset = target
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 220_000_000)
            switch direction {
            case .next: np.playNext()
            case .previous: np.playPrevious()
            }
            withAnimation(nil) { dragOffset = 0 }
            isCommitting = false
        }
    }
}

// MARK: - Per-song artwork (memory-cache fast path)

@MainActor
private struct MiniArtworkView: View {
    let videoId: String
    var fallbackThumbnailUrl: String? = nil

    @State private var uiImage: UIImage?

    var body: some View {
        ZStack {
            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.white.opacity(0.12)
                Image(systemName: "music.note")
                    .font(.system(size: 20))
                    .foregroundStyle(.white.opacity(0.4))
            }
        }
        .onAppear { load() }
    }

    private func load() {
        if let cached = cachedArtwork(for: videoId, fallbackThumbnailUrl: fallbackThumbnailUrl) {
            uiImage = cached
            return
        }
        let targetString: String? = {
            if let fallbackThumbnailUrl, !fallbackThumbnailUrl.isEmpty {
                return ArtworkURLs.highRes(fallbackThumbnailUrl) ?? fallbackThumbnailUrl
            }
            return SpotifyTrackMatcher.isSyntheticId(videoId) ? nil : NowPlaying.artworkURL(for: videoId)
        }()
        guard let targetString, let url = URL(string: targetString) else { return }
        loggedTask(Log.nowPlaying, "Mini artwork load failed") {
            let image = try await ArtworkLoader.image(for: url)
            let cropped = image.centerCroppedSquare()
            await MainActor.run { uiImage = cropped }
        }
    }
}

@MainActor
private func cachedArtwork(for videoId: String, fallbackThumbnailUrl: String? = nil) -> UIImage? {
    let targetString: String? = {
        if let fallbackThumbnailUrl, !fallbackThumbnailUrl.isEmpty {
            return ArtworkURLs.highRes(fallbackThumbnailUrl) ?? fallbackThumbnailUrl
        }
        return SpotifyTrackMatcher.isSyntheticId(videoId) ? nil : NowPlaying.artworkURL(for: videoId)
    }()
    guard let targetString, let url = URL(string: targetString) else { return nil }
    return ArtworkLoader.cachedImage(for: url)?.centerCroppedSquare()
}
