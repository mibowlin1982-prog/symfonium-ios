import AudioEngine
import Core
import Foundation
import GoogleCast
import Indexer

/// Translates Symfonium `PlaybackQueue` items into Google Cast `[GCKMediaQueueItem]`
/// with `GCKMediaMetadata` and tokenized `CastLocalStreamProxy` stream & artwork URLs.
public enum CastQueueSync {
    /// Builds `GCKMediaInformation` for a single `Track` using tokenized proxy URLs.
    @MainActor
    public static func makeMediaInformation(
        for track: Track,
        streamURL: URL,
        artworkURL: URL?,
        customData: [String: String]? = nil
    ) -> GCKMediaInformation {
        let metadata = GCKMediaMetadata(metadataType: .musicTrack)
        metadata.setString(track.title, forKey: kGCKMetadataKeyTitle)
        metadata.setString(track.artistName, forKey: kGCKMetadataKeyArtist)

        if let albumTitle = track.albumTitle, !albumTitle.isEmpty {
            metadata.setString(albumTitle, forKey: kGCKMetadataKeyAlbumTitle)
        }
        if let albumArtist = track.albumArtistName, !albumArtist.isEmpty {
            metadata.setString(albumArtist, forKey: kGCKMetadataKeyAlbumArtist)
        }
        if let trackNumber = track.trackNumber {
            metadata.setInteger(trackNumber, forKey: kGCKMetadataKeyTrackNumber)
        }
        if let discNumber = track.discNumber {
            metadata.setInteger(discNumber, forKey: kGCKMetadataKeyDiscNumber)
        }
        if let artworkURL {
            metadata.addImage(GCKImage(url: artworkURL, width: 1000, height: 1000))
        }

        let ext = URL(fileURLWithPath: track.filePath).pathExtension
        let contentType = CastLocalStreamProxy.mimeType(
            forExtension: ext.isEmpty ? track.audioFormat : ext
        )

        let builder = GCKMediaInformationBuilder(contentURL: streamURL)
        builder.contentType = contentType
        builder.streamType = .buffered
        builder.streamDuration = max(0, track.duration)
        builder.metadata = metadata
        if let customData {
            builder.customData = customData
        }
        return builder.build()
    }

    /// Translates `PlaybackQueue.items` into `[GCKMediaQueueItem]` and computes the matching start index.
    @MainActor
    public static func buildQueueItems(
        from queue: PlaybackQueue,
        proxy: CastLocalStreamProxy,
        startPosition: TimeInterval = 0
    ) async -> (items: [GCKMediaQueueItem], startIndex: UInt) {
        let queueItems = queue.items
        guard !queueItems.isEmpty else { return ([], 0) }

        let tracks = queueItems.map(\.track)
        await proxy.registerTracks(tracks)

        let currentID = queue.currentItem?.id
        var castItems: [GCKMediaQueueItem] = []
        var resolvedStartIndex: UInt = 0

        for item in queueItems {
            guard let streamURL = await proxy.streamURL(for: item.track) else {
                continue
            }

            let albumHash = item.track.artworkHash
                ?? ArtworkCache.albumHash(
                    albumTitle: item.track.albumTitle,
                    albumArtist: item.track.albumArtistName ?? item.track.artistName
                )
            let artworkURL = await proxy.artworkURL(forAlbumHash: albumHash)

            let mediaInfo = makeMediaInformation(
                for: item.track,
                streamURL: streamURL,
                artworkURL: artworkURL,
                customData: ["queueItemID": item.id.uuidString]
            )

            let itemBuilder = GCKMediaQueueItemBuilder()
            itemBuilder.mediaInformation = mediaInfo
            itemBuilder.autoplay = true

            if item.id == currentID {
                resolvedStartIndex = UInt(castItems.count)
                itemBuilder.startTime = max(0, startPosition)
            }

            castItems.append(itemBuilder.build())
        }

        return (castItems, resolvedStartIndex)
    }

    /// Maps Symfonium `RepeatMode` + shuffle state to `GCKMediaRepeatMode`.
    public static func castRepeatMode(repeatMode: RepeatMode, isShuffled: Bool) -> GCKMediaRepeatMode {
        switch (repeatMode, isShuffled) {
        case (.one, _):
            return .single
        case (.all, true):
            return .allAndShuffle
        case (.all, false):
            return .all
        case (.off, _):
            return .off
        }
    }
}
