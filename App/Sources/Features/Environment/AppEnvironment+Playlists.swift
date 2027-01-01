import Core
import Foundation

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
}
