import Core
import CryptoKit
import Foundation
import RemoteProviders

#if canImport(CoreGraphics) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

/// Target thumbnail dimensions managed by `ArtworkCache`.
public enum ArtworkSize: Int, Sendable, CaseIterable {
    /// 300px thumbnail for album grids and library lists.
    case grid300 = 300
    /// 1000px artwork for Now Playing screen and Cast/CarPlay display.
    case nowPlaying1000 = 1000

    public var filenameSuffix: String {
        switch self {
        case .grid300: return "300"
        case .nowPlaying1000: return "1000"
        }
    }
}

/// Placeholder monogram generated when neither embedded nor sidecar artwork exists.
public struct ArtworkMonogram: Sendable, Equatable {
    public let initials: String
    public let backgroundColorHex: String

    public init(initials: String, backgroundColorHex: String) {
        self.initials = initials
        self.backgroundColorHex = backgroundColorHex
    }
}

/// Result of resolving artwork for a track or album.
public enum ArtworkResolution: Sendable, Equatable {
    case cached(gridURL: URL, nowPlayingURL: URL, source: ArtworkSource)
    case monogram(ArtworkMonogram)
}

/// Origin of cached artwork.
public enum ArtworkSource: String, Sendable, Equatable {
    case embedded
    case sidecar
}

/// Actor managing `Caches/Artwork/` keyed by deterministic album hash, storing 300px grid
/// and 1000px Now Playing thumbnails downscaled off the main thread.
public actor ArtworkCache {
    /// Ordered priority list of remote folder sidecar artwork filenames.
    public static let preferredSidecarFilenames: [String] = [
        "cover.jpg",
        "folder.jpg",
        "front.jpg",
        "cover.png",
        "folder.png",
        "front.png",
        "cover.jpeg",
        "folder.jpeg",
        "front.jpeg",
        "album.jpg",
        "album.png"
    ]

    public let cacheDirectory: URL
    private let fileManager: FileManager

    public init(cacheDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let cachesRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.cacheDirectory = cachesRoot.appendingPathComponent("Artwork", isDirectory: true)
        }
        try? fileManager.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Deterministic Album Hashing

    /// Computes a stable SHA-256 hex key for an album using normalized artist and album title.
    public nonisolated static func albumHash(albumTitle: String?, albumArtist: String?) -> String {
        let normalizedArtist = (albumArtist ?? "Unknown Artist")
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedAlbum = (albumTitle ?? "Unknown Album")
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let input = "\(normalizedArtist)|\(normalizedAlbum)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Cache Lookup & Storage

    /// Returns the local file URL for `albumHash` and `size` if present on disk.
    public func cachedArtworkURL(albumHash: String, size: ArtworkSize) -> URL? {
        let url = fileURL(for: albumHash, size: size)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// Returns `true` when `data` appears to be a complete, non-truncated JPEG or PNG image.
    /// Rejects partial embedded `covr`/`APIC` slices that render half-black or half-gray.
    public nonisolated static func isCompleteImageData(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = Array(data.prefix(12))

        // Trim trailing null padding bytes (common at the end of ID3v2 APIC/PIC frames).
        var effectiveEnd = data.endIndex
        let minScan = max(data.startIndex, data.endIndex - 4096)
        while effectiveEnd > minScan && data[data.index(before: effectiveEnd)] == 0x00 {
            effectiveEnd = data.index(before: effectiveEnd)
        }
        let trimmed = data[data.startIndex..<effectiveEnd]
        guard trimmed.count >= 4 else { return false }

        // JPEG: SOI (FF D8) ... EOI (FF D9) near the end
        if bytes[0] == 0xFF && bytes[1] == 0xD8 {
            let tail = Array(trimmed.suffix(64))
            guard tail.count >= 2 else { return false }
            for i in 0..<(tail.count - 1) {
                if tail[i] == 0xFF && tail[i + 1] == 0xD9 {
                    return true
                }
            }
            return false
        }
        // PNG: 8-byte signature ... IEND chunk near the end
        let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if bytes.count >= 8 && Array(bytes.prefix(8)) == pngSig {
            let tail = trimmed.suffix(32)
            return tail.range(of: Data("IEND".utf8)) != nil
        }
        // WebP / other valid container: let ImageIO verify
        if bytes.count >= 12 && Array(bytes.prefix(4)) == [0x52, 0x49, 0x46, 0x46] && Array(bytes[8..<12]) == [0x57, 0x45, 0x42, 0x50] {
            return true
        }
        return true
    }

    /// Removes all cached artwork thumbnails (used when repairing corrupt/truncated cache entries).
    public func purgeAllCachedArtwork() {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in contents {
            try? fileManager.removeItem(at: url)
        }
    }

    /// Downscales (off the main thread) and writes 300px and 1000px thumbnails to `Caches/Artwork/`.
    @discardableResult
    public func storeArtwork(_ imageData: Data, albumHash: String) async throws -> (gridURL: URL, nowPlayingURL: URL) {
        guard Self.isCompleteImageData(imageData) else {
            throw NSError(
                domain: "com.olein.player.artwork",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Incomplete or truncated artwork image data."]
            )
        }
        try ensureCacheDirectoryExists()

        let gridURL = fileURL(for: albumHash, size: .grid300)
        let nowPlayingURL = fileURL(for: albumHash, size: .nowPlaying1000)

        let (gridData, nowPlayingData) = await Task.detached(priority: .utility) {
            let grid = Self.downscaleImageData(imageData, maxPixelSize: ArtworkSize.grid300.rawValue)
            let full = Self.downscaleImageData(imageData, maxPixelSize: ArtworkSize.nowPlaying1000.rawValue)
            return (grid, full)
        }.value

        try gridData.write(to: gridURL, options: [.atomic])
        try nowPlayingData.write(to: nowPlayingURL, options: [.atomic])
        return (gridURL, nowPlayingURL)
    }

    // MARK: - Priority Resolution

    /// Resolves artwork in strict priority order:
    /// (1) embedded cover art -> (2) remote folder sidecar (`cover.jpg`, `folder.jpg`, `front.jpg`, `cover.png`)
    /// with NFC/NFD Unicode matching -> (3) placeholder monogram.
    public func resolveArtwork(
        albumHash: String,
        albumTitle: String?,
        artistName: String,
        embeddedArtData: Data? = nil,
        directoryEntries: [RemoteFileEntry] = [],
        provider: (any RemoteMediaProvider)? = nil,
        maxSidecarBytes: Int = 8 * 1024 * 1024
    ) async throws -> ArtworkResolution {
        if let gridURL = cachedArtworkURL(albumHash: albumHash, size: .grid300),
           let nowPlayingURL = cachedArtworkURL(albumHash: albumHash, size: .nowPlaying1000) {
            return .cached(gridURL: gridURL, nowPlayingURL: nowPlayingURL, source: .embedded)
        }

        // Priority 1: Embedded cover art
        if let embeddedArtData, !embeddedArtData.isEmpty {
            let urls = try await storeArtwork(embeddedArtData, albumHash: albumHash)
            return .cached(gridURL: urls.gridURL, nowPlayingURL: urls.nowPlayingURL, source: .embedded)
        }

        // Priority 2: Remote folder sidecar with NFC/NFD Unicode matching
        if let sidecar = Self.findSidecarArtwork(in: directoryEntries), let provider {
            let length = Int(min(Int64(maxSidecarBytes), max(1, sidecar.size ?? Int64(maxSidecarBytes))))
            if let sidecarData = try? await provider.readRange(path: sidecar.path, offset: 0, length: length),
               !sidecarData.isEmpty {
                let urls = try await storeArtwork(sidecarData, albumHash: albumHash)
                return .cached(gridURL: urls.gridURL, nowPlayingURL: urls.nowPlayingURL, source: .sidecar)
            }
        }

        // Priority 3: Placeholder monogram
        return .monogram(Self.monogram(for: albumTitle, artist: artistName))
    }

    /// Finds the highest-priority sidecar image in `entries`, matching filenames with NFC/NFD normalization.
    /// When `allowAnyImageFallback` is `true` (used for CUE album folders), falls back to the largest
    /// `.jpg`/`.jpeg`/`.png` image in the same folder if no standard cover filename is found.
    public nonisolated static func findSidecarArtwork(
        in entries: [RemoteFileEntry],
        allowAnyImageFallback: Bool = false
    ) -> RemoteFileEntry? {
        let fileEntries = entries.filter { !$0.isDirectory }
        for targetName in preferredSidecarFilenames {
            let targetNFC = targetName.precomposedStringWithCanonicalMapping.lowercased()
            let targetNFD = targetName.decomposedStringWithCanonicalMapping.lowercased()

            if let match = fileEntries.first(where: { entry in
                let nameNFC = entry.name.precomposedStringWithCanonicalMapping.lowercased()
                let nameNFD = entry.name.decomposedStringWithCanonicalMapping.lowercased()
                return nameNFC == targetNFC || nameNFD == targetNFD || nameNFC == targetNFD
            }) {
                return match
            }
        }
        guard allowAnyImageFallback else { return nil }
        let imageCandidates = fileEntries.filter { entry in
            let lower = entry.name.lowercased()
            guard !lower.hasPrefix(".") else { return false }
            return lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".png")
        }
        return imageCandidates.max { ($0.size ?? 0) < ($1.size ?? 0) }
    }

    /// Generates a deterministic monogram placeholder from the album title or artist name.
    public nonisolated static func monogram(for albumTitle: String?, artist: String) -> ArtworkMonogram {
        let palette = [
            "#1E3A5F", "#2D4F4A", "#4A355B", "#5C3A2E",
            "#2A446E", "#3B5249", "#63324D", "#474A59"
        ]
        let source = (albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? albumTitle!
            : artist
        let words = source.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
        let initials: String
        if words.count >= 2 {
            initials = String(words[0].prefix(1) + words[1].prefix(1)).uppercased()
        } else if let first = words.first {
            initials = String(first.prefix(2)).uppercased()
        } else {
            initials = "♪"
        }

        let hashValue = source.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
        let colorHex = palette[abs(hashValue) % palette.count]
        return ArtworkMonogram(initials: initials, backgroundColorHex: colorHex)
    }

    // MARK: - Helpers

    private func fileURL(for albumHash: String, size: ArtworkSize) -> URL {
        cacheDirectory.appendingPathComponent("\(albumHash)_\(size.filenameSuffix).jpg", isDirectory: false)
    }

    private func ensureCacheDirectoryExists() throws {
        if !fileManager.fileExists(atPath: cacheDirectory.path) {
            try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
    }

    private nonisolated static func downscaleImageData(_ data: Data, maxPixelSize: Int) -> Data {
        #if canImport(CoreGraphics) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return data
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return data
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return data
        }
        let destOptions: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.88]
        CGImageDestinationAddImage(destination, thumbnail, destOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return data
        }
        return output as Data
        #else
        return data
        #endif
    }
}
