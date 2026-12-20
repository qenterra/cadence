import SwiftUI
import UniformTypeIdentifiers

struct SettingsEqualizerView: View {
    let isBypassed: Bool
    let didChange: () -> Void

    @AppStorage(CadencePreferences.Keys.equalizerMode)
    private var storedMode = ""
    @AppStorage(CadencePreferences.Keys.manualEqualizer)
    private var manualSettings = ""
    @AppStorage(CadencePreferences.Keys.headphoneEQPreset)
    private var presetID = HeadphoneEQPreset.offID
    @AppStorage(CadencePreferences.Keys.headphoneEQImports)
    private var importedPresets = Data()
    @AppStorage(CadencePreferences.Keys.headphoneEQHeadroom)
    private var extraHeadroom = 0.0
    @State private var showsImporter = false
    @State private var importError: String?

    init(isBypassed: Bool, didChange: @escaping () -> Void) {
        self.isBypassed = isBypassed
        self.didChange = didChange
    }

    var body: some View {
        SettingsCard(title: String(localized: "Equalizer"), symbol: "slider.horizontal.3") {
            Picker("Mode", selection: mode) {
                ForEach(PlaybackEqualizerMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            switch mode.wrappedValue {
            case .off:
                EmptyView()
            case .manual:
                manualControls
            case .headphoneCorrection:
                correctionControls
            }
            if mode.wrappedValue != .off, isBypassed {
                Label("Bypassed for the current playback path", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.plainText]) { importPreset($0) }
        .onChange(of: storedMode) { didChange() }
        .onChange(of: manualSettings) { didChange() }
        .onChange(of: presetID) { didChange() }
        .onChange(of: extraHeadroom) { didChange() }
    }

    private var mode: Binding<PlaybackEqualizerMode> {
        Binding(
            get: { PlaybackEqualizerMode.resolve(storedMode: storedMode, presetID: presetID) },
            set: { storedMode = $0.rawValue }
        )
    }

    private var manualControls: some View {
        let settings = ManualEqualizerSettings.read(manualSettings)
        return VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(ManualEqualizerSettings.frequencies.indices, id: \.self) { index in
                    gainRow(
                        title: frequencyLabel(ManualEqualizerSettings.frequencies[index]),
                        value: settings.gains[index],
                        binding: manualBinding(\.gains[index]),
                        range: ManualEqualizerSettings.gainRange
                    )
                }
                Divider()
                gainRow(
                    title: String(localized: "Preamp"),
                    value: settings.preamp,
                    binding: manualBinding(\.preamp),
                    range: ManualEqualizerSettings.preampRange
                )
            }
            Button("Reset to Flat") { manualSettings = "" }
                .disabled(settings == .flat)
        }
    }

    private func gainRow(
        title: String, value: Double, binding: Binding<Double>, range: ClosedRange<Double>
    ) -> some View {
        let number = value.formatted(.number.sign(strategy: .always(includingZero: false)))
        return GridRow {
            Text(verbatim: title)
                .accessibilityHidden(true)
            Slider(value: binding, in: range, step: 1) { Text(verbatim: title) }
                .labelsHidden()
                .accessibilityValue(Text("\(number) dB"))
            Text("\(number) dB")
                .monospacedDigit()
                .frame(minWidth: 48, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }

    private func frequencyLabel(_ frequency: Double) -> String {
        if frequency >= 1000 {
            return String(localized: "\((frequency / 1000).formatted()) kHz")
        }
        return String(localized: "\(frequency.formatted()) Hz")
    }

    private func manualBinding(_ keyPath: WritableKeyPath<ManualEqualizerSettings, Double>) -> Binding<Double> {
        Binding(
            get: { ManualEqualizerSettings.read(manualSettings)[keyPath: keyPath] },
            set: { value in
                var settings = ManualEqualizerSettings.read(manualSettings)
                settings[keyPath: keyPath] = value
                if let encoded = settings.encoded {
                    manualSettings = encoded
                }
            }
        )
    }

    private var correctionControls: some View {
        let imported = HeadphoneEQPreset.imported(from: importedPresets)
        let selected = (HeadphoneEQPreset.builtIn + imported).first { $0.id == presetID }
        let selection = Binding(get: { selected?.id ?? HeadphoneEQPreset.offID }, set: selectPreset)
        return Group {
            Picker("Preset", selection: selection) {
                Text("No preset").tag(HeadphoneEQPreset.offID)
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
                Slider(value: $extraHeadroom, in: 0 ... 12, step: 1) { Text("Extra headroom") }
                let preamp = selected.preamp - extraHeadroom
                Text("Preamp level \(preamp.formatted(.number.precision(.fractionLength(1)))) dB")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Import Preset…") { showsImporter = true }
                if imported.contains(where: { $0.id == presetID }) {
                    Button("Remove Imported Preset") { removeSelectedPreset(from: imported) }
                }
            }
            Text("Import an AutoEq or Equalizer APO parametric preset.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let importError {
                Text(importError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func importPreset(_ result: Result<URL, any Error>) {
        importError = nil
        Task { @MainActor in
            do {
                let url = try result.get()
                let preset = try await Task.detached(priority: .userInitiated) {
                    try HeadphoneEQImport.read(url: url)
                }.value
                var presets = HeadphoneEQPreset.imported(from: importedPresets)
                guard presets.count < HeadphoneEQPreset.maximumImportedPresets else {
                    throw HeadphoneEQImportError.tooManyPresets
                }
                presets.append(preset)
                importedPresets = try JSONEncoder().encode(presets)
                selectPreset(preset.id)
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    private func removeSelectedPreset(from imported: [HeadphoneEQPreset]) {
        let remaining = imported.filter { $0.id != presetID }
        guard let encoded = try? JSONEncoder().encode(remaining) else { return }
        importedPresets = encoded
        selectPreset(HeadphoneEQPreset.offID)
    }

    private func selectPreset(_ id: String) {
        if storedMode.isEmpty {
            storedMode = PlaybackEqualizerMode.headphoneCorrection.rawValue
        }
        presetID = id
    }
}
