//
//  HomeViewModel.swift
//  Nugget
//
//  Created on 01/07/2026.
//

import Foundation
import SwiftUI

@MainActor
@Observable
final class HomeViewModel {
    var homePage: HomePage?
    var homeSections: [HomeSection] = []
    var isLoading = true
    var isRefreshing = false
    var selectedChip: HomePage.Chip?
    var error: Error?

    var isLoggedIn = false

    var hideExplicit = false {
        didSet { mergeSections() }
    }

    private var isHomeDataLoaded = false
    private var isLoadingMore = false
    private var loadGeneration = 0
    private var previousHomePage: HomePage?
    private let cookieStore = CookieStore()
    private let personalization = PersonalizationService.shared

    private var cachedLocalSections: [HomeSection] = []
    private var cachedPhase2Sections: [HomeSection] = []

    private let cleanup = HomeViewModelCleanup()

    deinit {
        if let observer = cleanup.notificationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let spotifyObserver = cleanup.spotifyObserver {
            NotificationCenter.default.removeObserver(spotifyObserver)
        }
        cleanup.chipTask?.cancel()
    }

    init() {
        hideExplicit = SettingsStore.shared.hideExplicit
        if let existing = cleanup.notificationObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        cleanup.notificationObserver = NotificationCenter.default.addObserver(
            forName: .personalizationDataUpdated,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshLocalSections()
        }
        cleanup.spotifyObserver = NotificationCenter.default.addObserver(
            forName: .spotifyLibraryUpdated,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if SettingsStore.shared.librarySource == .spotify {
                self?.refreshLocalSections()
            }
        }
    }

    private nonisolated func refreshLocalSections() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if SettingsStore.shared.librarySource == .spotify {
                self.cachedLocalSections = await SpotifyHomeService.shared.buildLocalSections()
                if self.selectedChip == nil,
                   let recentTracks = try? await SpotifyLibraryStore.shared.fetchRecentPlayedTracks(limit: 12),
                   !recentTracks.isEmpty {
                    let recentItems = recentTracks.toSongItems().map(YTItem.song)
                    if var sections = self.homePage?.sections {
                        if let idx = sections.firstIndex(where: { $0.title.localizedCaseInsensitiveContains("recently played") }) {
                            sections[idx].items = recentItems
                        } else if !sections.isEmpty {
                            sections.insert(HomePage.Section(title: "Recently Played", items: recentItems), at: min(1, sections.count))
                        }
                        self.homePage?.sections = sections
                    }
                }
                self.mergeSections()
                return
            }
            let settings = SettingsStore.shared
            async let qp: HomeSection = settings.showQuickPicks
                ? await personalization.buildQuickPicks(limit: settings.topListsLength)
                : .quickPicks(items: [])
            async let kl: HomeSection = await personalization.buildKeepListening()
            async let ff: HomeSection = await personalization.buildForgottenFavorites()
            let (qpResult, klResult, ffResult) = await (qp, kl, ff)
            var local: [HomeSection] = []
            if !qpResult.items.isEmpty { local.append(qpResult) }
            if !klResult.items.isEmpty { local.append(klResult) }
            if !ffResult.items.isEmpty { local.append(ffResult) }
            self.cachedLocalSections = local
            self.mergeSections()
            await self.personalization.drainEnrichments()
            let refreshed = await (
                self.personalization.buildForgottenFavorites(),
                self.personalization.buildKeepListening()
            )
            var merged = local
            merged.removeAll { section in
                switch section {
                case .forgottenFavorites, .keepListening: return true
                default: return false
                }
            }
            if !refreshed.0.items.isEmpty { merged.append(refreshed.0) }
            if !refreshed.1.items.isEmpty { merged.append(refreshed.1) }
            self.cachedLocalSections = merged
            self.mergeSections()
        }
    }

    /// Re-reads settings that affect the feed (explicit filter, quick picks).
    func syncSettings() {
        let settings = SettingsStore.shared
        hideExplicit = settings.hideExplicit
    }

    func loadHomeData() {
        guard !isHomeDataLoaded else { return }
        isHomeDataLoaded = true
        Task { await load() }
    }

    func handleSourceChange() async {
        selectedChip = nil
        previousHomePage = nil
        homePage = nil
        cachedLocalSections = []
        cachedPhase2Sections = []
        await load()
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        cachedLocalSections = []
        cachedPhase2Sections = []
        await load()
        isRefreshing = false
    }

    func restoreSession() async {
        let loggedIn = await cookieStore.isLoggedIn()
        isLoggedIn = loggedIn
        guard loggedIn else { return }
        await InnerTubeClient.nuggetShared.loadState(from: cookieStore)
    }

    func handleSessionChange(loggedIn: Bool) {
        isLoggedIn = loggedIn
        if loggedIn {
            Task {
                await InnerTubeClient.nuggetShared.loadState(from: cookieStore)
                await loadPhase2Sections()
            }
        } else {
            cachedPhase2Sections = []
            mergeSections()
        }
    }

    // MARK: - Home Data Loading

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        error = nil

        if SettingsStore.shared.librarySource == .spotify {
            await loadSpotifyHome(generation: generation)
            return
        }

        async let localTask: Void = storeLocalSections()
        _ = await localTask
        guard generation == loadGeneration else { return }
        await personalization.drainEnrichments()

        async let phase2Work: Void = loadPhase2Sections()

        await fetchHomePage(generation: generation)
        guard generation == loadGeneration else {
            await phase2Work
            return
        }
        await ensureQuickPicksAvailable(generation: generation)
        guard generation == loadGeneration else {
            await phase2Work
            return
        }
        await phase2Work

        guard generation == loadGeneration else { return }
        mergeSections()
        isLoading = false
    }

    private func loadSpotifyHome(generation: Int) async {
        guard SpotifyAccountStore.shared.isLoggedIn else {
            homePage = nil
            cachedLocalSections = []
            cachedPhase2Sections = []
            homeSections = []
            isLoading = false
            return
        }

        cachedLocalSections = await SpotifyHomeService.shared.buildLocalSections()
        guard generation == loadGeneration else { return }
        if !cachedLocalSections.isEmpty {
            mergeSections()
            isLoading = false
        }

        await SpotifyLibraryService.shared.syncIfStale()
        guard generation == loadGeneration else { return }

        cachedLocalSections = await SpotifyHomeService.shared.buildLocalSections()
        let remote = await SpotifyHomeService.shared.fetchRemoteHome(facet: selectedChip?.params)
        guard generation == loadGeneration else { return }
        homePage = remote.page
        cachedPhase2Sections = remote.phase2
        mergeSections()
        isLoading = false
    }

    private func ensureQuickPicksAvailable(generation: Int) async {
        guard SettingsStore.shared.showQuickPicks else { return }
        var attempts = 0
        while attempts < 3,
              generation == loadGeneration,
              !hasQuickPicksServerSection(),
              !isLoadingMore,
              let continuation = homePage?.continuation {
            attempts += 1
            isLoadingMore = true
            do {
                let json = try await InnerTubeClient.nuggetShared.browse(continuation: continuation)
                guard let (newSections, next) = HomePageParser.parseContinuationSections(from: json) else {
                    isLoadingMore = false
                    break
                }
                homePage?.sections.append(contentsOf: newSections)
                homePage?.continuation = next
                mergeSections()
                isLoadingMore = false
            } catch {
                isLoadingMore = false
                break
            }
        }
    }

    private func hasQuickPicksServerSection() -> Bool {
        homePage?.sections.contains { section in
            if case .quickPicks = mapServerSection(section, index: 0) { return true }
            return false
        } ?? false
    }

    private func fetchHomePage(generation: Int) async {
        do {
            let json = try await InnerTubeClient.nuggetShared.browse(browseId: "FEmusic_home")
            guard let page = HomePageParser.parseHomePage(from: json) else {
                if generation == loadGeneration {
                    error = InnerTubeError.decodingFailed
                }
                return
            }
            homePage = page
        } catch {
            if generation == loadGeneration {
                self.error = error
            }
        }
    }

    private func storeLocalSections() async {
        let settings = SettingsStore.shared
        async let qp: HomeSection = settings.showQuickPicks
            ? personalization.buildQuickPicks(limit: settings.topListsLength)
            : .quickPicks(items: [])
        async let kl: HomeSection = personalization.buildKeepListening()
        async let ff: HomeSection = personalization.buildForgottenFavorites()

        let (qpResult, klResult, ffResult) = await (qp, kl, ff)

        var local: [HomeSection] = []
        if !qpResult.items.isEmpty { local.append(qpResult) }
        if !klResult.items.isEmpty { local.append(klResult) }
        if !ffResult.items.isEmpty { local.append(ffResult) }
        cachedLocalSections = local
    }

    private func loadPhase2Sections() async {
        guard isLoggedIn else { return }

        async let ap: HomeSection = personalization.buildAccountPlaylists()
        async let dd: HomeSection = personalization.buildDailyDiscover()
        async let ct: HomeSection = personalization.buildFromTheCommunity()
        async let sr: [HomeSection] = personalization.buildSimilarRecommendations()

        let (apResult, ddResult, ctResult, srResults) = await (ap, dd, ct, sr)
        var phase2: [HomeSection] = []
        if !apResult.items.isEmpty { phase2.append(apResult) }
        if !ddResult.items.isEmpty { phase2.append(ddResult) }
        if !ctResult.items.isEmpty { phase2.append(ctResult) }
        phase2.append(contentsOf: srResults)
        cachedPhase2Sections = phase2

        mergeSections()
    }

    func toggleChip(_ chip: HomePage.Chip?) {
        cleanup.chipTask?.cancel()
        let isAllReset = chip?.title.lowercased() == "all" && (chip?.params ?? "").isEmpty
        if chip == nil || chip?.title == selectedChip?.title || (isAllReset && selectedChip != nil) {
            if let previousHomePage {
                homePage = previousHomePage
            }
            previousHomePage = nil
            selectedChip = nil
            mergeSections()
            return
        }
        if isAllReset {
            return
        }

        if selectedChip == nil {
            previousHomePage = homePage
        }

        selectedChip = chip
        let generation = loadGeneration
        cleanup.chipTask = Task {
            if SettingsStore.shared.librarySource == .spotify {
                let remote = await SpotifyHomeService.shared.fetchRemoteHome(facet: chip?.params)
                guard !Task.isCancelled, generation == loadGeneration else { return }
                homePage?.sections = remote.page.sections
                homePage?.continuation = nil
                mergeSections()
                return
            }
            do {
                let json = try await InnerTubeClient.nuggetShared.browse(
                    browseId: "FEmusic_home",
                    params: chip?.params
                )
                guard !Task.isCancelled, generation == loadGeneration else { return }
                if let page = HomePageParser.parseHomePage(from: json) {
                    homePage?.sections = page.sections
                    // The filtered feed carries its own continuation; reusing
                    // the unfiltered one would page wrong sections in below.
                    homePage?.continuation = page.continuation
                    mergeSections()
                }
            } catch {
                guard !Task.isCancelled else { return }
                guard generation == loadGeneration else { return }
                homePage = previousHomePage
                previousHomePage = nil
                selectedChip = nil
                mergeSections()
            }
        }
    }

    func loadMoreIfNeeded(currentIndex: Int, total: Int) {
        guard total - currentIndex <= 3,
              let continuation = homePage?.continuation,
              !isLoadingMore else { return }
        isLoadingMore = true
        Task {
            defer { isLoadingMore = false }
            do {
                let json = try await InnerTubeClient.nuggetShared.browse(continuation: continuation)
                if let (newSections, newContinuation) = HomePageParser.parseContinuationSections(from: json) {
                    homePage?.sections.append(contentsOf: newSections)
                    homePage?.continuation = newContinuation
                    mergeSections()
                }
            } catch {
                Log.homeViewModel.error("Continuation error: \(error)")
            }
        }
    }

    // MARK: - Section Management

    private func mergeSections() {
        let serverSections = homePage?.sections.enumerated().map { mapServerSection($1, index: $0) } ?? []
        if selectedChip != nil {
            homeSections = serverSections.compactMap { section -> HomeSection? in
                let filtered = applyFilters(section)
                return filtered.items.isEmpty ? nil : filtered
            }
            return
        }
        // Preserve the exact server feed order first when available; use local
        // and phase-2 personalized shelves as non-overwriting supplements below
        // (or as the primary feed when offline / logged out).
        let ordered = orderSections(server: serverSections, supplementary: cachedLocalSections + cachedPhase2Sections)
        homeSections = ordered
    }

    private func mapServerSection(_ section: HomePage.Section, index: Int) -> HomeSection {
        let title = section.title.lowercased()
        if title == "quick picks" || title.contains("quick pick") {
            if !SettingsStore.shared.showQuickPicks {
                return .quickPicks(items: [])
            }
            return .quickPicks(items: section.items)
        }
        if title.contains("listen again") || title.contains("keep listening") {
            return .keepListening(items: section.items)
        }
        if title.contains("forgotten") || title.contains("favorite") {
            return .forgottenFavorites(items: section.items)
        }
        return .homePageSection(section, index: index)
    }

    private func orderSections(server: [HomeSection], supplementary: [HomeSection]) -> [HomeSection] {
        var result: [HomeSection] = []
        var seenIds = Set<String>()

        for section in server {
            let filtered = applyFilters(section)
            let isEmpty = filtered.items.isEmpty
            if case .quickPicks = filtered {
                if !SettingsStore.shared.showQuickPicks { continue }
            } else if isEmpty {
                continue
            }
            if seenIds.insert(filtered.id).inserted {
                result.append(filtered)
            }
        }

        let sortedSupplements = supplementary.compactMap { section -> HomeSection? in
            let filtered = applyFilters(section)
            if case .quickPicks = filtered {
                return SettingsStore.shared.showQuickPicks ? filtered : nil
            }
            return filtered.items.isEmpty ? nil : filtered
        }.sorted { sectionWeight($0) > sectionWeight($1) }

        for section in sortedSupplements where seenIds.insert(section.id).inserted {
            result.append(section)
        }

        return result
    }

    private func applyFilters(_ section: HomeSection) -> HomeSection {
        let filteredItems = section.items.filter { item in
            if hideExplicit {
                switch item {
                case .song(let s) where s.isExplicit: return false
                case .album(let a) where a.isExplicit: return false
                default: break
                }
            }
            return true
        }

        switch section {
        case .quickPicks: return .quickPicks(items: filteredItems)
        case .keepListening: return .keepListening(items: filteredItems)
        case .forgottenFavorites: return .forgottenFavorites(items: filteredItems)
        case .homePageSection(let sectionData, let index):
            let filteredSectionItems = sectionData.items.filter { item in
                if hideExplicit {
                    switch item {
                    case .song(let s) where s.isExplicit: return false
                    case .album(let a) where a.isExplicit: return false
                    default: break
                    }
                }
                return true
            }
            var newSection = sectionData
            newSection.items = filteredSectionItems
            return .homePageSection(newSection, index: index)
        case .accountPlaylists: return .accountPlaylists(items: filteredItems)
        case .similarRecommendation(_, let t): return .similarRecommendation(items: filteredItems, title: t)
        case .dailyDiscover: return .dailyDiscover(items: filteredItems)
        case .fromTheCommunity: return .fromTheCommunity(items: filteredItems)
        case .speedDial: return .speedDial(items: filteredItems)
        case .moodAndGenres: return .moodAndGenres(items: filteredItems)
        }
    }

    private func sectionWeight(_ section: HomeSection) -> Int {
        switch section {
        case .quickPicks: return 100
        case .keepListening: return 80
        case .forgottenFavorites: return 60
        case .homePageSection(_, let index): return 40 - index
        case .dailyDiscover: return 50
        case .similarRecommendation: return 35
        case .accountPlaylists: return 30
        case .fromTheCommunity: return 25
        case .speedDial: return 20
        case .moodAndGenres: return 15
        }
    }
}

private final class HomeViewModelCleanup: @unchecked Sendable {
    var chipTask: Task<Void, Never>?
    var notificationObserver: NSObjectProtocol?
    var spotifyObserver: NSObjectProtocol?
}
