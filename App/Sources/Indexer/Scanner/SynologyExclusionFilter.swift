import Core
import Foundation
import RemoteProviders

/// Filters Synology DSM / macOS system artifacts and non-audio files
/// during recursive library scans and remote folder browsing.
public struct SynologyExclusionFilter: Sendable, Equatable {
    /// Supported lossless and lossy audio file extensions (lowercased, without leading dot).
    public static let supportedAudioExtensions: Set<String> = [
        "flac", "alac", "m4a", "wav", "ape", "aiff", "aif",
        "mp3", "aac", "opus", "ogg", "dsf", "dff"
    ]

    /// Default Synology DSM and macOS hidden/system entry names and wildcard patterns.
    public static let defaultExcludedPatterns: [String] = ServerProfile.defaultSynologyIgnoredPatterns

    public let excludedPatterns: [String]
    public let allowedExtensions: Set<String>

    public init(
        excludedPatterns: [String] = SynologyExclusionFilter.defaultExcludedPatterns,
        allowedExtensions: Set<String> = SynologyExclusionFilter.supportedAudioExtensions
    ) {
        self.excludedPatterns = excludedPatterns
        self.allowedExtensions = Set(allowedExtensions.map { $0.lowercased() })
    }

    /// Returns `true` if a single file or directory name matches any excluded pattern
    /// (`@eaDir`, `#recycle`, `@SynoResource`, `@tmp`, `.DS_Store`, `._*`, etc.).
    public func shouldExclude(name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return RemotePathUtilities.isIgnored(name: trimmed, patterns: excludedPatterns)
    }

    /// Returns `true` if any path component in `path` matches an excluded pattern.
    public func shouldExclude(path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        return components.contains { shouldExclude(name: String($0)) }
    }

    /// Returns `true` if the filename has a supported audio extension and is not excluded.
    public func isSupportedAudioFile(name: String) -> Bool {
        guard !shouldExclude(name: name) else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        return allowedExtensions.contains(ext)
    }

    /// Returns `true` if the filename is a non-excluded `.cue` sheet.
    public func isCueSheetFile(name: String) -> Bool {
        guard !shouldExclude(name: name) else { return false }
        return (name as NSString).pathExtension.lowercased() == "cue"
    }

    /// Returns `true` if the full path points to a non-excluded supported audio file.
    public func isSupportedAudioFile(path: String) -> Bool {
        guard !shouldExclude(path: path) else { return false }
        let fileName = (path as NSString).lastPathComponent
        return isSupportedAudioFile(name: fileName)
    }

    /// Filters remote entries for Folder Browser mode, removing all Synology/macOS system entries.
    public func filterBrowseEntries(_ entries: [RemoteFileEntry]) -> [RemoteFileEntry] {
        entries.filter { entry in
            !shouldExclude(name: entry.name) && !shouldExclude(path: entry.path)
        }
    }

    /// Filters remote entries for library scanning, separating non-excluded directories
    /// and supported audio files.
    public func filterScanEntries(
        _ entries: [RemoteFileEntry]
    ) -> (directories: [RemoteFileEntry], audioFiles: [RemoteFileEntry]) {
        var directories: [RemoteFileEntry] = []
        var audioFiles: [RemoteFileEntry] = []

        for entry in entries {
            guard !shouldExclude(name: entry.name), !shouldExclude(path: entry.path) else {
                continue
            }
            if entry.isDirectory {
                directories.append(entry)
            } else if isSupportedAudioFile(name: entry.name) {
                audioFiles.append(entry)
            }
        }

        return (directories, audioFiles)
    }
}
