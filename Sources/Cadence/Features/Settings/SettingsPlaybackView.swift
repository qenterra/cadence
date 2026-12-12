import SwiftUI
import UniformTypeIdentifiers

struct SettingsPlaybackView: View {
    @Bindable var model: CadenceAppModel

    @AppStorage(CadencePreferences.Keys.playbackTimeDisplay)
    private var timeDisplayRawValue = PlaybackTimeDisplayMode.elapsed.rawValue
    @AppStorage(CadencePreferences.Keys.restoresQueue)
    private var restoresQueue = true
    @AppStorage(CadencePreferences.Keys.previousTrackBehavior)
    private var previousBehaviorRawValue =
        PreviousTrackBehavior.restartCurrent.rawValue
    @AppStorage(CadencePreferences.Keys.seekInterval)
    private var seekIntervalRawValue = SeekInterval.seconds15.rawValue
    @AppStorage(CadencePreferences.Keys.volumeNormalization)
    private var normalizationRawValue = VolumeNormalizationMode.off.rawValue
    @AppStorage(CadencePreferences.Keys.volumeAdjustmentStep)
    private var volumeAdjustmentStepRawValue =
        VolumeAdjustmentStep.percent5.rawValue
    @AppStorage(CadencePreferences.Keys.crossfadeDuration)
    private var crossfadeDurationRawValue = CrossfadeDuration.off.rawValue
    @AppStorage(CadencePreferences.Keys.resumesAfterRouteRecovery)
    private var resumesAfterRouteRecovery = true
    @AppStorage(CadencePreferences.Keys.preventsDisplaySleep)
    private var preventsDisplaySleep = false
    @AppStorage(CadencePreferences.Keys.lyricsTextSize)
    private var lyricsTextSizeRawValue = LyricsTextSize.standard.rawValue
    @AppStorage(CadencePreferences.Keys.showsTechnicalInformation)
    private var showsTechnicalInformation = true

    @AppStorage(CadenceModePreferences.isEnabledKey)
    private var isCadenceModeEnabled = CadenceModeOptions.default.isEnabled
    @AppStorage(CadenceModePreferences.reactsToBassKey)
    private var cadenceModeReactsToBass = CadenceModeOptions.default.reactsToBass
    @AppStorage(CadenceModePreferences.showsLyricsKey)
    private var cadenceModeShowsLyrics = CadenceModeOptions.default.showsLyrics
    @AppStorage(CadenceModePreferences.showsTrackInformationKey)
    private var cadenceModeShowsTrackInformation =
        CadenceModeOptions.default.showsTrackInformation
    @AppStorage(CadenceModePreferences.staysActiveKey)
    private var staysInCadenceMode = CadenceModeOptions.default.staysActive

    @AppStorage(CadencePreferences.Keys.headphoneEQPreset)
    private var headphoneEQPresetID = HeadphoneEQPreset.offID
    @AppStorage(CadencePreferences.Keys.headphoneEQImports)
    private var headphoneEQImports = Data()
    @AppStorage(CadencePreferences.Keys.headphoneEQHeadroom)
    private var headphoneEQHeadroom = 0.0
    @State private var showsHeadphoneEQImporter = false
    @State private var headphoneEQImportError: String?

    var body: some View {
        playbackBehaviorCard
        headphoneEqualizerCard
        nowPlayingCard
        cadenceModeCard
    }

    private var playbackBehaviorCard: some View {
        SettingsCard(title: "Playback behavior", symbol: "play.circle") {
            SettingsToggleRow("Restore queue on launch", isOn: $restoresQueue)

            Picker("Previous button", selection: previousBehaviorBinding) {
                ForEach(PreviousTrackBehavior.allCases) { behavior in
                    Text(behavior.title).tag(behavior)
                }
            }

            Picker("Seek interval", selection: seekIntervalBinding) {
                ForEach(SeekInterval.allCases) { interval in
                    Text(interval.title).tag(interval)
                }
            }

            Picker("Volume adjustment", selection: volumeAdjustmentStepBinding) {
                ForEach(VolumeAdjustmentStep.allCases) { step in
                    Text(step.title).tag(step)
                }
            }

            Picker("Volume normalization", selection: normalizationBinding) {
                ForEach(VolumeNormalizationMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            Picker("Crossfade", selection: crossfadeDurationBinding) {
                ForEach(CrossfadeDuration.allCases) { duration in
                    Text(duration.title).tag(duration)
                }
            }

            SettingsToggleRow(
                "Resume after audio output reconnects",
                isOn: $resumesAfterRouteRecovery
            )

            SettingsToggleRow(
                "Keep display awake while playing",
                isOn: $preventsDisplaySleep
            )

            Text(
                """
                Restored queues open paused. Crossfade works between tracks \
                played in order. Normalization uses ReplayGain when the file \
                provides it.
                """
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onChange(of: seekIntervalRawValue) {
            model.refreshPlaybackPreferences()
        }
        .onChange(of: normalizationRawValue) {
            model.refreshPlaybackPreferences()
        }
        .onChange(of: volumeAdjustmentStepRawValue) {
            model.refreshPlaybackPreferences()
        }
        .onChange(of: crossfadeDurationRawValue) {
            model.refreshPlaybackPreferences()
        }
        .onChange(of: restoresQueue) {
            model.refreshPlaybackPreferences()
        }
    }

    private var headphoneEqualizerCard: some View {
        let imported = HeadphoneEQPreset.imported(from: headphoneEQImports)
        let selected = (HeadphoneEQPreset.builtIn + imported).first { $0.id == headphoneEQPresetID }
        return SettingsCard(title: String(localized: "Headphone equalization"), symbol: "headphones") {
            Picker("Preset", selection: $headphoneEQPresetID) {
                Text("Off").tag(HeadphoneEQPreset.offID)
                Section("Built-in") {
                    ForEach(HeadphoneEQPreset.builtIn) { preset in
                        Text(preset.name).tag(preset.id)
                    }
                }
                if !imported.isEmpty {
                    Section("Imported") {
                        ForEach(imported) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                    }
                }
            }
            if let selected {
                Slider(value: $headphoneEQHeadroom, in: 0 ... 12, step: 1) {
                    Text("Extra headroom")
                }
                let preamp = selected.preamp - headphoneEQHeadroom
                Text("Preamp level \(preamp.formatted(.number.precision(.fractionLength(1)))) dB")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if model.isHeadphoneEqualizerBypassedByPlayback {
                    Label("Bypassed for the current playback path", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Import Preset…") { showsHeadphoneEQImporter = true }
                if imported.contains(where: { $0.id == headphoneEQPresetID }) {
                    Button("Remove Imported Preset") { removeSelectedHeadphonePreset(from: imported) }
                }
            }
            Text("Use an AutoEq or Equalizer APO parametric preset. Equalization applies to the PCM playback path.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let headphoneEQImportError {
                Text(headphoneEQImportError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .fileImporter(isPresented: $showsHeadphoneEQImporter, allowedContentTypes: [.plainText]) { result in
            importHeadphonePreset(result)
        }
        .onChange(of: headphoneEQPresetID) { model.refreshHeadphoneEqualizer() }
        .onChange(of: headphoneEQHeadroom) { model.refreshHeadphoneEqualizer() }
    }

    private func importHeadphonePreset(_ result: Result<URL, any Error>) {
        headphoneEQImportError = nil
        Task { @MainActor in
            do {
                let url = try result.get()
                let preset = try await Task.detached(priority: .userInitiated) {
                    try HeadphoneEQImport.read(url: url)
                }.value
                var presets = HeadphoneEQPreset.imported(from: headphoneEQImports)
                guard presets.count < HeadphoneEQPreset.maximumImportedPresets else {
                    throw HeadphoneEQImportError.tooManyPresets
                }
                presets.append(preset)
                headphoneEQImports = try JSONEncoder().encode(presets)
                headphoneEQPresetID = preset.id
            } catch {
                headphoneEQImportError = error.localizedDescription
            }
        }
    }

    private func removeSelectedHeadphonePreset(from imported: [HeadphoneEQPreset]) {
        let remaining = imported.filter { $0.id != headphoneEQPresetID }
        guard let encoded = try? JSONEncoder().encode(remaining) else { return }
        headphoneEQImports = encoded
        headphoneEQPresetID = HeadphoneEQPreset.offID
    }

    private var nowPlayingCard: some View {
        SettingsCard(title: "Now Playing", symbol: "music.note.list") {
            Picker("Time display", selection: timeDisplayBinding) {
                ForEach(PlaybackTimeDisplayMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            Picker("Lyrics size", selection: lyricsTextSizeBinding) {
                ForEach(LyricsTextSize.allCases) { size in
                    Text(size.title).tag(size)
                }
            }

            SettingsToggleRow(
                "Show audio details",
                isOn: $showsTechnicalInformation
            )
        }
    }

    private var cadenceModeCard: some View {
        SettingsCard(title: "Cadence Mode", symbol: "waveform") {
            SettingsToggleRow(
                "Enable Cadence Mode",
                isOn: $isCadenceModeEnabled
            )
            SettingsToggleRow(
                "React to bass",
                isOn: $cadenceModeReactsToBass
            )
            .disabled(!isCadenceModeEnabled)
            SettingsToggleRow(
                "Show synced lyrics",
                isOn: $cadenceModeShowsLyrics
            )
            .disabled(!isCadenceModeEnabled)
            SettingsToggleRow(
                "Show track details",
                isOn: $cadenceModeShowsTrackInformation
            )
            .disabled(!isCadenceModeEnabled)
            SettingsToggleRow(
                "Stay open",
                isOn: $staysInCadenceMode
            )
            .disabled(!isCadenceModeEnabled)

            Text(cadenceModeHelpText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var cadenceModeHelpText: LocalizedStringKey {
        guard isCadenceModeEnabled else {
            return "The Z + X shortcut and Cadence Mode effects are off."
        }
        return staysInCadenceMode
            ? "Cadence Mode stays open until you close it."
            : "Cadence Mode closes after ten seconds without input."
    }

    private var timeDisplayBinding: Binding<PlaybackTimeDisplayMode> {
        rawBinding(
            $timeDisplayRawValue,
            fallback: PlaybackTimeDisplayMode.elapsed
        )
    }

    private var previousBehaviorBinding: Binding<PreviousTrackBehavior> {
        rawBinding(
            $previousBehaviorRawValue,
            fallback: PreviousTrackBehavior.restartCurrent
        )
    }

    private var seekIntervalBinding: Binding<SeekInterval> {
        Binding(
            get: {
                SeekInterval(rawValue: seekIntervalRawValue) ?? .seconds15
            },
            set: { seekIntervalRawValue = $0.rawValue }
        )
    }

    private var normalizationBinding: Binding<VolumeNormalizationMode> {
        rawBinding(
            $normalizationRawValue,
            fallback: VolumeNormalizationMode.off
        )
    }

    private var volumeAdjustmentStepBinding: Binding<VolumeAdjustmentStep> {
        Binding(
            get: {
                VolumeAdjustmentStep(rawValue: volumeAdjustmentStepRawValue)
                    ?? .percent5
            },
            set: { volumeAdjustmentStepRawValue = $0.rawValue }
        )
    }

    private var crossfadeDurationBinding: Binding<CrossfadeDuration> {
        Binding(
            get: {
                CrossfadeDuration(rawValue: crossfadeDurationRawValue) ?? .off
            },
            set: { crossfadeDurationRawValue = $0.rawValue }
        )
    }

    private var lyricsTextSizeBinding: Binding<LyricsTextSize> {
        rawBinding(
            $lyricsTextSizeRawValue,
            fallback: LyricsTextSize.standard
        )
    }

    private func rawBinding<Value: RawRepresentable>(
        _ rawValue: Binding<String>,
        fallback: Value
    ) -> Binding<Value> where Value.RawValue == String {
        Binding(
            get: { Value(rawValue: rawValue.wrappedValue) ?? fallback },
            set: { rawValue.wrappedValue = $0.rawValue }
        )
    }
}
