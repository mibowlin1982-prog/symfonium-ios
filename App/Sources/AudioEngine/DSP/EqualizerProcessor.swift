import AVFoundation
import Foundation
import Observation

/// Serializable 10-band equalizer preset.
public struct EqualizerPreset: Sendable, Codable, Identifiable, Equatable {
    public let id: String
    public var name: String
    public var preampDB: Float
    public var bandGainsDB: [Float]
    public var isBuiltIn: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        preampDB: Float = 0,
        bandGainsDB: [Float],
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.preampDB = preampDB
        self.bandGainsDB = EqualizerProcessor.normalizeBandGains(bandGainsDB)
        self.isBuiltIn = isBuiltIn
    }

    public static let builtInPresets: [EqualizerPreset] = [
        EqualizerPreset(id: "builtin-flat", name: "Flat", preampDB: 0, bandGainsDB: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], isBuiltIn: true),
        EqualizerPreset(id: "builtin-rock", name: "Rock", preampDB: -1.0, bandGainsDB: [4.5, 3.5, 2.0, 0.5, -1.0, -0.5, 1.5, 3.0, 4.0, 4.5], isBuiltIn: true),
        EqualizerPreset(id: "builtin-jazz", name: "Jazz", preampDB: 0, bandGainsDB: [3.0, 2.0, 1.0, 2.0, -1.5, -1.5, 0, 1.5, 2.5, 3.0], isBuiltIn: true),
        EqualizerPreset(id: "builtin-classical", name: "Classical", preampDB: 0, bandGainsDB: [3.5, 2.5, 1.5, 0, -1.0, -1.0, 0, 2.0, 3.0, 3.5], isBuiltIn: true),
        EqualizerPreset(id: "builtin-acoustic", name: "Acoustic", preampDB: 0, bandGainsDB: [3.0, 2.5, 1.0, 0.5, 1.5, 1.5, 2.0, 2.5, 2.0, 1.5], isBuiltIn: true),
        EqualizerPreset(id: "builtin-bass", name: "Bass Boost", preampDB: -2.0, bandGainsDB: [6.0, 5.0, 3.5, 1.5, 0, 0, 0, 0, 0, 0], isBuiltIn: true),
        EqualizerPreset(id: "builtin-vocal", name: "Vocal", preampDB: 0, bandGainsDB: [-2.0, -1.5, -0.5, 1.5, 3.5, 4.0, 3.0, 1.5, 0, -1.0], isBuiltIn: true)
    ]
}

/// 10-band `AVAudioUnitEQ` processor (31Hz–16kHz) with preamp gain and preset persistence.
@MainActor
@Observable
public final class EqualizerProcessor {
    /// Standard 10-band ISO center frequencies in Hz.
    nonisolated public static let bandFrequencies: [Float] = [
        31, 62, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000
    ]

    nonisolated public static let minGainDB: Float = -24.0
    nonisolated public static let maxGainDB: Float = 24.0

    public let audioUnit: AVAudioUnitEQ

    public private(set) var isEnabled: Bool = false
    public private(set) var preampGainDB: Float = 0.0
    public private(set) var bandGainsDB: [Float] = Array(repeating: 0.0, count: 10)
    public private(set) var activePresetID: String? = "builtin-flat"
    public private(set) var customPresets: [EqualizerPreset] = []

    private let userDefaults: UserDefaults
    private let presetsStorageKey = "symfonium.eq.customPresets.v1"

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.audioUnit = AVAudioUnitEQ(numberOfBands: Self.bandFrequencies.count)
        configureBands()
        loadCustomPresets()
        applyToAudioUnit()
    }

    public var allPresets: [EqualizerPreset] {
        EqualizerPreset.builtInPresets + customPresets
    }

    // MARK: - Controls

    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        audioUnit.bypass = !enabled
    }

    public func setPreampGain(_ gainDB: Float) {
        let clamped = Self.clampGain(gainDB)
        preampGainDB = clamped
        audioUnit.globalGain = clamped
        activePresetID = nil
    }

    public func setBandGain(at index: Int, gainDB: Float) {
        guard bandGainsDB.indices.contains(index),
              audioUnit.bands.indices.contains(index) else {
            return
        }
        let clamped = Self.clampGain(gainDB)
        bandGainsDB[index] = clamped
        audioUnit.bands[index].gain = clamped
        activePresetID = nil
    }

    public func applyPreset(_ preset: EqualizerPreset) {
        preampGainDB = Self.clampGain(preset.preampDB)
        bandGainsDB = Self.normalizeBandGains(preset.bandGainsDB)
        activePresetID = preset.id
        applyToAudioUnit()
    }

    public func resetToFlat() {
        if let flat = EqualizerPreset.builtInPresets.first {
            applyPreset(flat)
        }
    }

    // MARK: - Preset Persistence

    @discardableResult
    public func saveCustomPreset(name: String) -> EqualizerPreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let presetName = trimmed.isEmpty ? "Custom Preset" : trimmed
        let preset = EqualizerPreset(
            name: presetName,
            preampDB: preampGainDB,
            bandGainsDB: bandGainsDB,
            isBuiltIn: false
        )
        customPresets.append(preset)
        activePresetID = preset.id
        persistCustomPresets()
        return preset
    }

    public func deleteCustomPreset(id: String) {
        customPresets.removeAll { $0.id == id }
        if activePresetID == id {
            activePresetID = nil
        }
        persistCustomPresets()
    }

    // MARK: - Helpers

    nonisolated public static func clampGain(_ gainDB: Float) -> Float {
        min(max(gainDB, minGainDB), maxGainDB)
    }

    nonisolated public static func normalizeBandGains(_ gains: [Float]) -> [Float] {
        var result = Array(repeating: Float(0.0), count: bandFrequencies.count)
        for index in 0..<min(gains.count, result.count) {
            result[index] = clampGain(gains[index])
        }
        return result
    }

    private func configureBands() {
        for (index, frequency) in Self.bandFrequencies.enumerated() {
            let band = audioUnit.bands[index]
            band.filterType = .parametric
            band.frequency = frequency
            band.bandwidth = 1.0
            band.gain = 0.0
            band.bypass = false
        }
    }

    private func applyToAudioUnit() {
        audioUnit.bypass = !isEnabled
        audioUnit.globalGain = preampGainDB
        for (index, gain) in bandGainsDB.enumerated() where audioUnit.bands.indices.contains(index) {
            audioUnit.bands[index].gain = gain
        }
    }

    private func loadCustomPresets() {
        guard let data = userDefaults.data(forKey: presetsStorageKey),
              let decoded = try? JSONDecoder().decode([EqualizerPreset].self, from: data) else {
            customPresets = []
            return
        }
        customPresets = decoded
    }

    private func persistCustomPresets() {
        if let data = try? JSONEncoder().encode(customPresets) {
            userDefaults.set(data, forKey: presetsStorageKey)
        }
    }
}
