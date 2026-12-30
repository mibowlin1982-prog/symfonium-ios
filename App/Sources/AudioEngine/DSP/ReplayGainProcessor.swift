import Core
import Foundation

/// ReplayGain selection mode.
public enum ReplayGainMode: String, Sendable, Codable, CaseIterable, Equatable {
    case off
    case track
    case album
}

/// Configuration for ReplayGain calculation and peak-limiting protection.
public struct ReplayGainConfiguration: Sendable, Codable, Equatable {
    public var mode: ReplayGainMode
    public var preampDB: Double
    public var fallbackGainDB: Double
    public var preventClipping: Bool
    public var ceilingLinear: Double

    public init(
        mode: ReplayGainMode = .track,
        preampDB: Double = 0.0,
        fallbackGainDB: Double = 0.0,
        preventClipping: Bool = true,
        ceilingLinear: Double = 1.0
    ) {
        self.mode = mode
        self.preampDB = preampDB
        self.fallbackGainDB = fallbackGainDB
        self.preventClipping = preventClipping
        self.ceilingLinear = max(0.01, min(1.0, ceilingLinear))
    }
}

/// Output of a ReplayGain computation.
public struct ReplayGainResult: Sendable, Equatable {
    public let appliedGainDB: Double
    public let linearGain: Float
    public let wasClipLimited: Bool

    public init(appliedGainDB: Double, linearGain: Float, wasClipLimited: Bool) {
        self.appliedGainDB = appliedGainDB
        self.linearGain = linearGain
        self.wasClipLimited = wasClipLimited
    }

    public static let unity = ReplayGainResult(appliedGainDB: 0.0, linearGain: 1.0, wasClipLimited: false)
}

/// Computes ReplayGain dB-to-linear gain factors with peak-limiting protection against clipping.
public enum ReplayGainProcessor {
    /// Converts a decibel gain value to a linear amplitude multiplier (`10^(dB / 20)`).
    public static func dbToLinear(_ gainDB: Double) -> Double {
        pow(10.0, gainDB / 20.0)
    }

    /// Converts a linear amplitude multiplier to decibels (`20 * log10(linear)`).
    public static func linearToDB(_ linear: Double) -> Double {
        guard linear > 0 else { return -Double.infinity }
        return 20.0 * log10(linear)
    }

    /// Parses standard ReplayGain tag strings such as `"-6.42 dB"`, `"+2.10 dB"`, or `"-3.5"`.
    public static func parseGainDB(from rawTag: String?) -> Double? {
        guard let rawTag else { return nil }
        let cleaned = rawTag
            .replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(cleaned)
    }

    /// Computes the ReplayGain linear multiplier and dB value for a track, applying peak-limiting clamp if enabled.
    public static func computeGain(
        for track: Track,
        peakLinear: Double? = nil,
        configuration: ReplayGainConfiguration
    ) -> ReplayGainResult {
        computeGain(
            trackGainDB: track.replayGainTrackDB,
            albumGainDB: track.replayGainAlbumDB,
            peakLinear: peakLinear,
            mode: configuration.mode,
            preampDB: configuration.preampDB,
            fallbackGainDB: configuration.fallbackGainDB,
            preventClipping: configuration.preventClipping,
            ceilingLinear: configuration.ceilingLinear
        )
    }

    /// Computes the ReplayGain linear multiplier from raw tag values.
    public static func computeGain(
        trackGainDB: Double?,
        albumGainDB: Double?,
        peakLinear: Double? = nil,
        mode: ReplayGainMode,
        preampDB: Double = 0.0,
        fallbackGainDB: Double = 0.0,
        preventClipping: Bool = true,
        ceilingLinear: Double = 1.0
    ) -> ReplayGainResult {
        guard mode != .off else {
            return .unity
        }

        let selectedDB: Double
        switch mode {
        case .off:
            return .unity
        case .track:
            selectedDB = trackGainDB ?? albumGainDB ?? fallbackGainDB
        case .album:
            selectedDB = albumGainDB ?? trackGainDB ?? fallbackGainDB
        }

        let targetDB = selectedDB + preampDB
        var linear = dbToLinear(targetDB)
        var appliedDB = targetDB
        var wasClipLimited = false

        if preventClipping, let peakLinear, peakLinear > 0 {
            let safeCeiling = max(0.01, min(1.0, ceilingLinear))
            let maxAllowedLinear = safeCeiling / peakLinear
            if linear > maxAllowedLinear {
                linear = maxAllowedLinear
                appliedDB = linearToDB(linear)
                wasClipLimited = true
            }
        }

        return ReplayGainResult(
            appliedGainDB: appliedDB,
            linearGain: Float(linear),
            wasClipLimited: wasClipLimited
        )
    }
}
