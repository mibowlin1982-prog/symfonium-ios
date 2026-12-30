import Core
import Foundation

/// Manages offline-cached audio tracks stored in `Caches/AudioCache/` with local-first lookup,
/// size accounting, and LRU/manual eviction.
public actor OfflineCacheManager {
    public static let defaultMaxCacheSizeBytes: Int64 = 2 * 1024 * 1024 * 1024 // 2 GB

    public let cacheDirectory: URL
    public private(set) var maxCacheSizeBytes: Int64

    private let fileManager: FileManager
    private var lruOrder: [String: Date] = [:]

    /// Initializes the offline cache manager.
    /// - Parameters:
    ///   - cacheDirectory: Directory for cached audio files. Defaults to `Caches/AudioCache/`.
    ///   - maxCacheSizeBytes: Maximum total cache size before LRU eviction triggers.
    ///   - fileManager: FileManager instance (injectable for testing).
    public init(
        cacheDirectory: URL? = nil,
        maxCacheSizeBytes: Int64 = OfflineCacheManager.defaultMaxCacheSizeBytes,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        self.maxCacheSizeBytes = max(0, maxCacheSizeBytes)

        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let cachesRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.cacheDirectory = cachesRoot.appendingPathComponent("AudioCache", isDirectory: true)
        }

        try? fileManager.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
        self.lruOrder = Self.scanDiskTimestamps(in: self.cacheDirectory, fileManager: fileManager)
    }

    // MARK: - Local-First Lookup

    /// Returns the local file URL for `track` if it exists in the offline cache, or `nil` otherwise.
    /// Updates the track's LRU access timestamp on cache hit.
    public func cachedFileURL(for track: Track) -> URL? {
        if let explicitPath = track.offlineCachedPath, !explicitPath.isEmpty {
            let explicitURL = URL(fileURLWithPath: explicitPath)
            if isUsableCachedFile(at: explicitURL, expectedSize: track.fileSize) {
                recordAccess(forKey: explicitURL.lastPathComponent, url: explicitURL)
                return explicitURL
            }
        }

        let canonicalURL = destinationURL(for: track)
        if isUsableCachedFile(at: canonicalURL, expectedSize: track.fileSize) {
            recordAccess(forKey: canonicalURL.lastPathComponent, url: canonicalURL)
            return canonicalURL
        }

        // Fallback: match `<track.id.uuidString>.*` in case extension metadata differed.
        let prefix = track.id.uuidString + "."
        if let contents = try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in contents where url.lastPathComponent.hasPrefix(prefix) && !url.lastPathComponent.hasSuffix(".part") {
                if isUsableCachedFile(at: url, expectedSize: track.fileSize) {
                    recordAccess(forKey: url.lastPathComponent, url: url)
                    return url
                }
            }
        }

        return nil
    }

    /// Returns `true` if a usable cached file exists on disk for `track`.
    public func isCached(_ track: Track) -> Bool {
        cachedFileURL(for: track) != nil
    }

    /// Canonical cache file URL for `track` inside `cacheDirectory`.
    public func destinationURL(for track: Track) -> URL {
        let ext = Self.fileExtension(for: track)
        let filename = ext.isEmpty ? track.id.uuidString : "\(track.id.uuidString).\(ext)"
        return cacheDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    /// Temporary staging URL used during write-through caching before atomic commit.
    public func temporaryStagingURL(for track: Track) -> URL {
        cacheDirectory.appendingPathComponent("\(track.id.uuidString)-\(UUID().uuidString).part", isDirectory: false)
    }

    // MARK: - Store & Commit

    /// Stores complete audio data for `track` in the offline cache and enforces LRU size limits.
    @discardableResult
    public func storeData(_ data: Data, for track: Track) throws -> URL {
        try ensureCacheDirectoryExists()
        let dest = destinationURL(for: track)
        try data.write(to: dest, options: [.atomic])
        recordAccess(forKey: dest.lastPathComponent, url: dest)
        try evictIfNeeded()
        return dest
    }

    /// Atomically moves a completed temporary file into the cache for `track` and enforces LRU size limits.
    @discardableResult
    public func commitTemporaryFile(at tempURL: URL, for track: Track) throws -> URL {
        try ensureCacheDirectoryExists()
        let dest = destinationURL(for: track)
        if fileManager.fileExists(atPath: dest.path) {
            try fileManager.removeItem(at: dest)
        }
        try fileManager.moveItem(at: tempURL, to: dest)
        recordAccess(forKey: dest.lastPathComponent, url: dest)
        try evictIfNeeded()
        return dest
    }

    // MARK: - Accounting & Eviction

    /// Updates the maximum cache size limit and evicts oldest entries if currently over budget.
    public func setMaxCacheSizeBytes(_ newLimit: Int64) throws {
        maxCacheSizeBytes = max(0, newLimit)
        try evictIfNeeded()
    }

    /// Total size in bytes of all completed cached audio files in `cacheDirectory`.
    public func totalCacheSizeBytes() -> Int64 {
        cachedFileEntries().reduce(into: Int64(0)) { total, entry in
            total += entry.size
        }
    }

    /// Number of completed cached audio files in `cacheDirectory`.
    public func cachedTrackCount() -> Int {
        cachedFileEntries().count
    }

    /// Size in bytes of the cached file for `track`, or `nil` if not cached.
    public func cachedFileSize(for track: Track) -> Int64? {
        guard let url = cachedFileURL(for: track) else { return nil }
        return fileSize(at: url)
    }

    /// Evicts least-recently-used cached files until total size is within `targetMaxBytes` (or `maxCacheSizeBytes`).
    /// - Returns: Total number of bytes freed.
    @discardableResult
    public func evictIfNeeded(targetMaxBytes: Int64? = nil) throws -> Int64 {
        let limit = max(0, targetMaxBytes ?? maxCacheSizeBytes)
        var entries = cachedFileEntries()
        var currentTotal = entries.reduce(into: Int64(0)) { $0 += $1.size }
        guard currentTotal > limit else { return 0 }

        // Sort oldest access first.
        entries.sort { lhs, rhs in
            let lhsDate = lruOrder[lhs.url.lastPathComponent] ?? lhs.modifiedAt
            let rhsDate = lruOrder[rhs.url.lastPathComponent] ?? rhs.modifiedAt
            if lhsDate != rhsDate {
                return lhsDate < rhsDate
            }
            return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

        var freedBytes: Int64 = 0
        for entry in entries {
            guard currentTotal > limit else { break }
            try fileManager.removeItem(at: entry.url)
            lruOrder.removeValue(forKey: entry.url.lastPathComponent)
            currentTotal -= entry.size
            freedBytes += entry.size
        }
        return freedBytes
    }

    /// Manually removes the cached file for `track` if present.
    public func removeCachedFile(for track: Track) throws {
        let canonical = destinationURL(for: track)
        if fileManager.fileExists(atPath: canonical.path) {
            try fileManager.removeItem(at: canonical)
            lruOrder.removeValue(forKey: canonical.lastPathComponent)
        }
        if let explicitPath = track.offlineCachedPath, !explicitPath.isEmpty {
            let explicitURL = URL(fileURLWithPath: explicitPath)
            if explicitURL != canonical, fileManager.fileExists(atPath: explicitURL.path) {
                try fileManager.removeItem(at: explicitURL)
                lruOrder.removeValue(forKey: explicitURL.lastPathComponent)
            }
        }
    }

    /// Removes all cached audio files and temporary staging files from `cacheDirectory`.
    public func clearCache() throws {
        guard fileManager.fileExists(atPath: cacheDirectory.path) else {
            lruOrder.removeAll()
            return
        }
        let contents = try fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for url in contents {
            try fileManager.removeItem(at: url)
        }
        lruOrder.removeAll()
    }

    // MARK: - Private Helpers

    private func ensureCacheDirectoryExists() throws {
        if !fileManager.fileExists(atPath: cacheDirectory.path) {
            try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
    }

    private func isUsableCachedFile(at url: URL, expectedSize: Int64) -> Bool {
        guard let size = fileSize(at: url), size > 0 else {
            return false
        }
        if expectedSize > 0 && size < expectedSize {
            return false
        }
        return true
    }

    private func fileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return nil
        }
        return Int64(size)
    }

    private func recordAccess(forKey key: String, url: URL) {
        let now = Date()
        lruOrder[key] = now
        try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
    }

    private struct CachedFileEntry {
        let url: URL
        let size: Int64
        let modifiedAt: Date
    }

    private func cachedFileEntries() -> [CachedFileEntry] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls.compactMap { url in
            guard !url.lastPathComponent.hasSuffix(".part"),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                return nil
            }
            return CachedFileEntry(
                url: url,
                size: Int64(size),
                modifiedAt: values.contentModificationDate ?? .distantPast
            )
        }
    }

    private static func scanDiskTimestamps(in directory: URL, fileManager: FileManager) -> [String: Date] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }

        var map: [String: Date] = [:]
        for url in urls where !url.lastPathComponent.hasSuffix(".part") {
            if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
               values.isRegularFile == true {
                map[url.lastPathComponent] = values.contentModificationDate ?? .distantPast
            }
        }
        return map
    }

    private static func fileExtension(for track: Track) -> String {
        let pathExt = URL(fileURLWithPath: track.filePath).pathExtension.lowercased()
        if !pathExt.isEmpty {
            return pathExt
        }
        return track.audioFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
