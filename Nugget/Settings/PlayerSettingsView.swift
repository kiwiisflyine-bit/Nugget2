//
//  PlayerSettingsView.swift
//  Nugget
//
//  Created on 20/08/2026.
//

import SwiftUI

struct PlayerSettingsView: View {
    @Environment(\.settingsStore) private var settings
    @State private var accountState = AccountSheetState.shared

    private var lacksPremium: Bool {
        accountState.isPremiumLoggedIn && accountState.premiumStatus == .none
    }

    var body: some View {
        @Bindable var settings = settings

        List {
            Section {
                SettingsPickerRow("Player Background", icon: "circle.lefthalf.filled", selection: $settings.playerBackgroundStyle)

                if settings.playerBackgroundStyle == .blur {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Blur Intensity", systemImage: "aqi.medium")
                            Spacer()
                            Text("\(Int((settings.playerBlurIntensity * 100).rounded()))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.playerBlurIntensity, in: 0.1...1.0)
                    }
                    .padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Transparent Intensity", systemImage: "square.stack.3d.up")
                            Spacer()
                            Text("\(Int((settings.playerTransparentIntensity * 100).rounded()))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.playerTransparentIntensity, in: 0.0...1.0)
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("Appearance")
            }

            Section {
                SettingsNavigationRow("Equalizer", icon: "slider.vertical.3") {
                    EqualizerView()
                }
            } header: {
                Text("Equalizer")
            } footer: {
                Text("Adjust the sound with presets or a custom curve.")
            }

            Section {
                SettingsPickerRow("Audio Quality", icon: "waveform", selection: $settings.audioQuality)
                    .onChange(of: settings.audioQuality) { _, newValue in
                        if lacksPremium, newValue == .aac256 {
                            settings.audioQuality = .auto
                        }
                    }
                SettingsToggleRow("Audio Normalization", icon: "speaker.wave.2", isOn: $settings.audioNormalization)
                SettingsToggleRow("Gapless Playback", icon: "arrow.right.arrow.left", isOn: $settings.gaplessPlayback)
            } header: {
                Text("Audio")
            } footer: {
                if lacksPremium {
                    Text("No premium found on the Premium Stream Account. Automatically using normal quality audio.")
                        .foregroundStyle(.orange)
                }
            }

            Section {
                SettingsToggleRow("Autoplay Similar", icon: "infinity", isOn: $settings.autoplaySimilar)
                SettingsToggleRow("Persist Queue", icon: "clock.arrow.circlepath", isOn: $settings.persistQueue)
            } header: {
                Text("Queue")
            } footer: {
                Text("Persist Queue restores your queue, shuffle, and repeat state when the app relaunches.")
            }

            Section {
                SettingsToggleRow("Swipe Artwork to Skip", icon: "hand.draw", isOn: $settings.artworkSwipeNavigation)
            } header: {
                Text("Gestures")
            } footer: {
                Text("Swipe left or right on the artwork in the full player to play the next or previous song.")
            }
        }
        .navigationTitle("Player")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerTracksScroll()
    }
}
