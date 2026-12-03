//
//  SettingsView.swift
//  Nugget
//
//  Created on 16/07/2026.
//

import SwiftUI

struct SettingsView: View {
    @Environment(SettingsStore.self) private var settings
    @Bindable private var accountState = AccountSheetState.shared
    @State private var showSpotifyWebView = false
    @State private var spotifyProfile: SpotifyProfile?
    @State private var hasSpotifySession = false

    private var isSpotifyLoggedIn: Bool { spotifyProfile != nil || hasSpotifySession }

    var body: some View {
        @Bindable var settings = settings
        List {
            accountSection
            librarySourceSection

            Section {
                SettingsNavigationRow("Appearance", icon: "paintpalette") {
                    AppearanceSettingsView()
                }
            } header: {
                Text("Appearance")
            }

            Section {
                SettingsNavigationRow("Player", icon: "play.circle") {
                    PlayerSettingsView()
                }
                SettingsNavigationRow("Downloads", icon: "arrow.down.circle") {
                    DownloadSettingsView()
                }
            } header: {
                Text("Playback & Offline")
            }

            Section {
                SettingsNavigationRow("Content", icon: "globe") {
                    ContentSettingsView()
                }
                SettingsNavigationRow("Lyrics", icon: "text.quote") {
                    LyricsSettingsView()
                }
            } header: {
                Text("Content & Lyrics")
            }

            Section {
                SettingsNavigationRow("Integrations", icon: "puzzlepiece.extension") {
                    IntegrationsSettingsView()
                }
            } header: {
                Text("Integrations")
            }

            Section {
                SettingsNavigationRow("About", icon: "info.circle") {
                    AboutSettingsView()
                }
            } header: {
                Text("About")
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerTracksScroll()
        .loginSheet(state: accountState)
        .sheet(isPresented: $showSpotifyWebView) {
            SpotifyAuthWebView { success in
                if success {
                    refreshSpotifyAccount(syncLibrary: true)
                }
            }
        }
        .onChange(of: showSpotifyWebView) { _, isPresented in
            if !isPresented {
                refreshSpotifyAccount(syncLibrary: false)
            }
        }
        .task {
            refreshSpotifyAccount(syncLibrary: false)
            await accountState.restoreSession()
            await accountState.fetchAccountInfo()
            await accountState.fetchPremiumAccountInfo()
        }
    }

    private var librarySourceSection: some View {
        @Bindable var settings = settings
        return Section {
            Picker("Library Source", selection: $settings.librarySource) {
                ForEach(LibrarySource.allCases) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Library Sync Source")
        } footer: {
            Text("Switch between your YouTube Music and Spotify library. Audio still streams via your YouTube Premium account (or normal quality if unavailable).")
        }
    }

    private var accountSection: some View {
        Section {
            // Primary Account (Library & Sync)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    AccountButtonView(
                        isLoggedIn: accountState.isLoggedIn,
                        accountImageUrl: accountState.accountImageUrl,
                        onTap: {}
                    )
                    .scaleEffect(1.3)
                    .frame(width: 40, height: 40)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Primary Account")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            if accountState.isLoggedIn {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                    .font(.caption)
                            }
                        }
                        Text(accountState.isLoggedIn ? accountState.accountName : "Guest")
                            .font(.headline)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if accountState.isLoggedIn {
                        Button("Logout", action: accountState.signOut)
                            .buttonStyle(.bordered)
                            .tint(settings.accentColor)
                    } else {
                        Button("Login") { accountState.isLoginSheetPresented = true }
                            .buttonStyle(.borderedProminent)
                            .tint(settings.accentColor)
                    }
                }

                Text("Library, playlists, recommendations, and search.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)

            // Spotify Sync Account (Playlists, Liked Songs, Albums, Artists + Canvas)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    if isSpotifyLoggedIn {
                        CachedAvatarView(url: spotifyProfile?.avatarURL, size: 40)
                            .overlay(Circle().stroke(Color.white.opacity(0.08), lineWidth: 1))
                            .frame(width: 40, height: 40)
                    } else {
                        Image(systemName: "person.crop.circle.badge.xmark")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Spotify Sync Account")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            if isSpotifyLoggedIn {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                    .font(.caption)
                            }
                        }
                        Text(spotifyProfile?.displayName ?? (hasSpotifySession ? "Spotify Connected" : "Guest"))
                            .font(.headline)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if isSpotifyLoggedIn {
                        Button("Logout", action: logoutSpotify)
                            .buttonStyle(.bordered)
                            .tint(settings.accentColor)
                    } else {
                        Button("Login") { showSpotifyWebView = true }
                            .buttonStyle(.borderedProminent)
                            .tint(settings.accentColor)
                    }
                }

                Text("Syncs your Spotify playlists, liked songs, albums, and artists. Audio plays via YouTube.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)

            // Premium Stream Account (256kbps Audio)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    AccountButtonView(
                        isLoggedIn: accountState.isPremiumLoggedIn,
                        accountImageUrl: accountState.premiumAccountImageUrl,
                        onTap: {}
                    )
                    .scaleEffect(1.3)
                    .frame(width: 40, height: 40)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Premium Stream Account")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            if accountState.isPremiumLoggedIn {
                                switch accountState.premiumStatus {
                                case .active:
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.green)
                                        .font(.caption)
                                case .checking:
                                    ProgressView()
                                        .controlSize(.mini)
                                case .none:
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundColor(.orange)
                                        .font(.caption)
                                case .unknown:
                                    EmptyView()
                                }
                            } else if accountState.isLoggedIn {
                                Image(systemName: "arrow.triangle.merge")
                                    .foregroundColor(.blue)
                                    .font(.caption)
                            }
                        }
                        Text(accountState.isPremiumLoggedIn ? accountState.premiumAccountName : (accountState.isLoggedIn ? "Using Primary Account" : "Guest (Not logged in)"))
                            .font(.headline)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if accountState.isPremiumLoggedIn {
                        Button("Logout", action: accountState.signOutOfPremium)
                            .buttonStyle(.bordered)
                            .tint(settings.accentColor)
                    } else {
                        Button("Login") { accountState.isPremiumLoginSheetPresented = true }
                            .buttonStyle(.borderedProminent)
                            .tint(settings.accentColor)
                    }
                }

                if accountState.isPremiumLoggedIn, accountState.premiumStatus == .none {
                    Text("No premium found. Automatically falling back to normal quality audio.")
                        .font(.caption)
                        .foregroundColor(.orange)
                } else {
                    Text("High-quality audio streaming (256kbps AAC) and offline downloads.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        } header: {
            Text("Accounts")
        }
    }

    private func refreshSpotifyAccount(syncLibrary: Bool) {
        spotifyProfile = SpotifyAccountStore.shared.profile()
        hasSpotifySession = SpotifyAccountStore.shared.isLoggedIn
        guard hasSpotifySession else { return }
        if spotifyProfile == nil {
            Task {
                guard let token = await CanvasSpotifyToken.shared.accessToken() else { return }
                let client = await CanvasSpotifyToken.shared.clientToken()
                guard let fresh = await SpotifyCanvas.fetchProfileViaPathfinder(token: token, clientToken: client),
                      let cookie = SpotifyAccountStore.shared.cookie()
                else { return }
                SpotifyAccountStore.shared.store(cookie: cookie, profile: fresh)
                await MainActor.run { spotifyProfile = fresh }
            }
        }
        if syncLibrary {
            Task { try? await SpotifyLibraryService.shared.forceFullSync() }
        }
    }

    private func logoutSpotify() {
        SpotifyAccountStore.shared.clear()
        spotifyProfile = nil
        hasSpotifySession = false
        Task {
            await CanvasSpotifyToken.shared.invalidate()
            await CanvasRepository.shared.clear()
            await SpotifyLibraryStore.shared.clearAll()
            await SpotifyAccountStore.deleteWebCookies()
        }
    }
}
