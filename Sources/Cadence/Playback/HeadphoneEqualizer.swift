import Foundation

struct HeadphoneEQBand: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case peak = "PK"
        case lowShelf = "LSC"
        case highShelf = "HSC"
    }

    let kind: Kind
    let frequency: Double
    let gain: Double
    let qualityFactor: Double

    var isValid: Bool {
        (20 ... 20000).contains(frequency) && (-24 ... 24).contains(gain) && (0.1 ... 16).contains(qualityFactor)
    }

    var bandwidth: Float {
        Float(min(max(2 * asinh(1 / (2 * qualityFactor)) / log(2), 0.05), 5))
    }
}

struct HeadphoneEQPreset: Codable, Equatable, Identifiable, Sendable {
    static let maximumBands = 16
    static let maximumImportedPresets = 32
    static let offID = "off"

    let id: String
    let name: String
    let preamp: Double
    let bands: [HeadphoneEQBand]

    var isValid: Bool {
        !id.isEmpty && id != Self.offID && !name.isEmpty
            && !bands.isEmpty && bands.count <= Self.maximumBands
            && (-60 ... 0).contains(preamp) && bands.allSatisfy(\.isValid)
    }

    static func imported(from data: Data?) -> [HeadphoneEQPreset] {
        guard let data, let decoded = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        var ids = Set(builtIn.map(\.id))
        return Array(decoded.filter { $0.isValid && ids.insert($0.id).inserted }.prefix(maximumImportedPresets))
    }
}

enum PlaybackEqualizerMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case manual
    case headphoneCorrection

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .manual: String(localized: "Manual")
        case .headphoneCorrection: String(localized: "Headphone correction")
        }
    }

    static func resolve(storedMode: String, presetID: String) -> Self {
        if storedMode.isEmpty {
            // Existing installations used the selected preset as their on/off switch.
            return presetID == HeadphoneEQPreset.offID ? .off : .headphoneCorrection
        }
        return Self(rawValue: storedMode) ?? .off
    }
}

struct ManualEqualizerSettings: Codable, Equatable, Sendable {
    static let frequencies: [Double] = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let gainRange: ClosedRange<Double> = -12 ... 12
    static let preampRange: ClosedRange<Double> = -24 ... 0
    static let flat = Self(gains: frequencies.map { _ in 0 }, preamp: 0)

    var gains: [Double]
    var preamp: Double

    static func read(_ rawValue: String) -> Self {
        guard rawValue.utf8.count <= 1024,
              let value = try? JSONDecoder().decode(Self.self, from: Data(rawValue.utf8)),
              value.gains.count == frequencies.count, value.gains.allSatisfy(gainRange.contains),
              preampRange.contains(value.preamp) else { return .flat }
        return value
    }

    var encoded: String? {
        (try? JSONEncoder().encode(self)).flatMap { String(bytes: $0, encoding: .utf8) }
    }

    var configuration: PlaybackEqualizerConfiguration? {
        guard self != .flat else { return nil }
        let bands = zip(Self.frequencies, gains).map { frequency, gain in
            HeadphoneEQBand(kind: .peak, frequency: frequency, gain: gain, qualityFactor: 1.41)
        }
        return PlaybackEqualizerConfiguration(bands: bands, preamp: Float(preamp))
    }
}

struct PlaybackEqualizerConfiguration: Equatable, Sendable {
    let bands: [HeadphoneEQBand]
    let preamp: Float

    init(bands: [HeadphoneEQBand], preamp: Float) {
        self.bands = bands
        self.preamp = preamp
    }

    init(preset: HeadphoneEQPreset, extraHeadroom: Double) {
        let attenuation = extraHeadroom.isFinite ? min(max(extraHeadroom, 0), 12) : 0
        self.init(bands: preset.bands, preamp: Float(preset.preamp - attenuation))
    }

    static func read(from defaults: UserDefaults) -> Self? {
        let keys = CadencePreferences.Keys.self
        let selection = defaults.string(forKey: keys.headphoneEQPreset) ?? HeadphoneEQPreset.offID
        let mode = PlaybackEqualizerMode.resolve(
            storedMode: defaults.string(forKey: keys.equalizerMode) ?? "",
            presetID: selection
        )
        switch mode {
        case .off:
            return nil
        case .manual:
            return ManualEqualizerSettings.read(defaults.string(forKey: keys.manualEqualizer) ?? "").configuration
        case .headphoneCorrection:
            let preset = HeadphoneEQPreset.builtIn.first { $0.id == selection }
                ?? HeadphoneEQPreset.imported(from: defaults.data(forKey: keys.headphoneEQImports))
                .first { $0.id == selection }
            return preset.map { Self(preset: $0, extraHeadroom: defaults.double(forKey: keys.headphoneEQHeadroom)) }
        }
    }
}

enum HeadphoneEQImportError: LocalizedError {
    case tooLarge
    case invalidText
    case unsupportedLine(Int)
    case invalidPreset
    case tooManyPresets

    var errorDescription: String? {
        switch self {
        case .tooLarge: String(localized: "Choose a preset file smaller than 64 KB.")
        case .invalidText: String(localized: "Choose a UTF-8 Equalizer APO parametric preset.")
        case let .unsupportedLine(line): String(localized: "Unsupported equalizer setting on line \(line).")
        case .invalidPreset: String(localized: "A preset needs 1–16 supported filters and a valid preamp.")
        case .tooManyPresets: String(localized: "Remove an imported preset before adding another.")
        }
    }
}

enum HeadphoneEQImport {
    static let maximumBytes = 64 * 1024

    static func read(url: URL) throws -> HeadphoneEQPreset {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let data: Data
        do {
            data = try BoundedFileReader.read(url, maximumBytes: maximumBytes)
        } catch BoundedFileReader.ReadError.tooLarge {
            throw HeadphoneEQImportError.tooLarge
        }
        guard let text = String(data: data, encoding: .utf8) else { throw HeadphoneEQImportError.invalidText }
        let filename = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return try parse(text, id: UUID().uuidString, name: String(filename.prefix(80)))
    }

    static func parse(_ text: String, id: String, name: String) throws -> HeadphoneEQPreset {
        var preamp: Double?
        var bands: [HeadphoneEQBand] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        for (index, line) in lines.enumerated() {
            let uncommented = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let content = uncommented.trimmingCharacters(in: whitespace)
            guard !content.isEmpty else { continue }
            let parts = content.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { throw HeadphoneEQImportError.unsupportedLine(index + 1) }
            let tokens = parts[1].split(whereSeparator: \.isWhitespace).map(String.init)
            let label = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            if label == "preamp", preamp == nil, tokens.count == 2, tokens[1].lowercased() == "db",
               let value = Double(tokens[0]), (-60 ... 0).contains(value) {
                preamp = value
            } else if label == "filter" || label.hasPrefix("filter ") {
                if tokens.first?.uppercased() == "OFF" {
                    continue
                }
                guard let band = filter(tokens) else { throw HeadphoneEQImportError.unsupportedLine(index + 1) }
                bands.append(band)
                guard bands.count <= HeadphoneEQPreset.maximumBands else { throw HeadphoneEQImportError.invalidPreset }
            } else {
                throw HeadphoneEQImportError.unsupportedLine(index + 1)
            }
        }
        let attenuation = preamp ?? -bands.reduce(0) { $0 + max($1.gain, 0) }
        let preset = HeadphoneEQPreset(id: id, name: name, preamp: attenuation, bands: bands)
        guard preset.isValid else { throw HeadphoneEQImportError.invalidPreset }
        return preset
    }

    private static func filter(_ input: [String]) -> HeadphoneEQBand? {
        let tokens = input.map { $0.uppercased() }
        guard tokens.count == 8 || tokens.count == 10,
              tokens[0] == "ON", tokens[2] == "FC", tokens[4] == "HZ", tokens[5] == "GAIN", tokens[7] == "DB",
              let frequency = Double(tokens[3]), let gain = Double(tokens[6]) else { return nil }
        let code = ["LS": "LSC", "HS": "HSC"][tokens[1]] ?? tokens[1]
        guard let kind = HeadphoneEQBand.Kind(rawValue: code) else { return nil }
        let qualityFactor: Double
        if tokens.count == 10, tokens[8] == "Q", let value = Double(tokens[9]) {
            qualityFactor = value
        } else if tokens.count == 8, kind != .peak {
            qualityFactor = 0.707
        } else {
            return nil
        }
        let band = HeadphoneEQBand(kind: kind, frequency: frequency, gain: gain, qualityFactor: qualityFactor)
        return band.isValid ? band : nil
    }
}
