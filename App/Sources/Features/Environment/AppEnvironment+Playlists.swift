import Core
import Foundation
import GRDB

/// Outcome returned after importing a `.json` or `.m3u8` playlist file into the local library.
public struct PlaylistImportResult: Sendable, Equatable {
    public let playlist: Playlist
    public let matchedCount: Int
    public let missingCount: Int

    public init(playlist: Playlist, matchedCount: Int, missingCount: Int) {
        self.playlist = playlist
        self.matchedCount = matchedCount
        self.missingCount = missingCount
    }
}

// MARK: - AppEnvironment Playlist Helpers

extension AppEnvironment {
    /// Returns all saved playlists ordered by most recently updated, then name.
    public func allPlaylists() async -> [Playlist] {
        do {
            return try await database.fetchAllPlaylists()
        } catch is CancellationError {
            return []
        } catch {
            AppLogger.shared.error("Playlists", "Failed to fetch playlists: \(error.localizedDescription)")
            return []
        }
    }

    /// Returns all tracks inside `playlistID` in saved position order.
    public func tracks(inPlaylist playlistID: UUID) async -> [Track] {
        do {
            return try await database.fetchTracks(inPlaylist: playlistID)
        } catch is CancellationError {
            return []
        } catch {
            AppLogger.shared.error("Playlists", "Failed to fetch tracks for playlist \(playlistID.uuidString): \(error.localizedDescription)")
            return []
        }
    }

    /// Returns the IDs of all playlists that already contain `trackID`.
    public func playlistIDs(containingTrack trackID: UUID) async -> Set<UUID> {
        do {
            return try await database.playlistIDs(containingTrack: trackID)
        } catch is CancellationError {
            return []
        } catch {
            AppLogger.shared.error("Playlists", "Failed to lookup playlists for track \(trackID.uuidString): \(error.localizedDescription)")
            return []
        }
    }

    /// Creates a new persistent playlist with optional description and initial tracks, then notifies observers.
    @discardableResult
    public func createPlaylist(
        name: String,
        description: String? = nil,
        trackIDs: [UUID] = []
    ) async throws -> Playlist {
        let created = try await database.createPlaylist(
            name: name,
            description: description,
            trackIDs: trackIDs
        )
        bumpLibraryVersion()
        return created
    }

    /// Renames a playlist without modifying its description.
    public func renamePlaylist(id: UUID, name: String) async throws {
        try await database.renamePlaylist(id: id, name: name)
        bumpLibraryVersion()
    }

    /// Updates both name and description of a playlist.
    @discardableResult
    public func updatePlaylist(
        id: UUID,
        name: String,
        description: String?
    ) async throws -> Playlist {
        let updated = try await database.updatePlaylist(id: id, name: name, description: description)
        bumpLibraryVersion()
        return updated
    }

    /// Deletes a playlist and its ordered track links.
    public func deletePlaylist(id: UUID) async throws {
        try await database.deletePlaylist(id: id)
        bumpLibraryVersion()
    }

    /// Adds a track to a playlist if not already present. Returns `true` if newly added.
    @discardableResult
    public func addTrack(_ track: Track, toPlaylist playlistID: UUID) async throws -> Bool {
        try await addTrack(trackID: track.id, toPlaylist: playlistID)
    }

    /// Adds a track ID to a playlist if not already present. Returns `true` if newly added.
    @discardableResult
    public func addTrack(trackID: UUID, toPlaylist playlistID: UUID) async throws -> Bool {
        let added = try await database.addTrack(trackID: trackID, toPlaylist: playlistID)
        if added {
            bumpLibraryVersion()
        }
        return added
    }

    /// Adds multiple tracks to a playlist in order, skipping duplicates. Returns the count newly added.
    @discardableResult
    public func addTracks(_ tracks: [Track], toPlaylist playlistID: UUID) async throws -> Int {
        let addedCount = try await database.addTracks(
            trackIDs: tracks.map(\.id),
            toPlaylist: playlistID
        )
        if addedCount > 0 {
            bumpLibraryVersion()
        }
        return addedCount
    }

    /// Removes a track from a playlist and compacts remaining track positions.
    public func removeTrack(trackID: UUID, fromPlaylist playlistID: UUID) async throws {
        try await database.removeTrack(trackID: trackID, fromPlaylist: playlistID)
        bumpLibraryVersion()
    }

    /// Persists a user-reordered track sequence inside `playlistID`.
    public func reorderTracks(inPlaylist playlistID: UUID, orderedTrackIDs: [UUID]) async throws {
        try await database.reorderTracks(inPlaylist: playlistID, orderedTrackIDs: orderedTrackIDs)
        bumpLibraryVersion()
    }

    /// Imports an exported `.json` or `.m3u8` playlist file by matching tracks against the local library
    /// using normalized file path first, then case-insensitive `title + artist` fallback.
    public func importPlaylist(from url: URL) async throws -> PlaylistImportResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        let fallbackName = url.deletingPathExtension().lastPathComponent
        let document = try PlaylistExporter.parse(
            data: data,
            fileExtension: url.pathExtension,
            fallbackName: fallbackName.isEmpty ? "匯入的播放清單" : fallbackName
        )

        let libraryTracks: [Track] = try await database.dbWriter.read { db in
            try Track.fetchAll(db)
        }

        var byPath: [String: UUID] = [:]
        var byTitleArtist: [String: UUID] = [:]
        byPath.reserveCapacity(libraryTracks.count)
        byTitleArtist.reserveCapacity(libraryTracks.count)

        for track in libraryTracks {
            let normPath = track.filePath.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normPath.isEmpty, byPath[normPath] == nil {
                byPath[normPath] = track.id
            }
            let titleKey = track.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let artistKey = track.artistName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !titleKey.isEmpty {
                let composite = "\(titleKey)\u{0}\(artistKey)"
                if byTitleArtist[composite] == nil {
                    byTitleArtist[composite] = track.id
                }
            }
        }

        var matchedIDs: [UUID] = []
        var seenIDs = Set<UUID>()
        var missingCount = 0

        for entry in document.tracks {
            let normPath = entry.relativePath.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var resolvedID: UUID? = !normPath.isEmpty ? byPath[normPath] : nil

            if resolvedID == nil {
                let titleKey = entry.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let artistKey = entry.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !titleKey.isEmpty {
                    resolvedID = byTitleArtist["\(titleKey)\u{0}\(artistKey)"]
                }
            }

            if let resolvedID {
                if seenIDs.insert(resolvedID).inserted {
                    matchedIDs.append(resolvedID)
                }
            } else {
                missingCount += 1
            }
        }

        let created = try await createPlaylist(
            name: document.name,
            description: document.description,
            trackIDs: matchedIDs
        )
        AppLogger.shared.info(
            "Playlists",
            "Imported playlist '\(created.name)' from \(url.lastPathComponent) (matched=\(matchedIDs.count), missing=\(missingCount))"
        )
        return PlaylistImportResult(
            playlist: created,
            matchedCount: matchedIDs.count,
            missingCount: missingCount
        )
    }
}
