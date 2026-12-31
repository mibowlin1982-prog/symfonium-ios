import AVKit
import Core
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

/// Synchronizes `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` with the active player
/// without retain cycles, keeping Lock Screen, Control Center, and CarPlay in sync.
@MainActor
public final class NowPlayingBridge {
    public var onPlay: (@MainActor () -> Void)?
    public var onPause: (@MainActor () -> Void)?
    public var onTogglePlayPause: (@MainActor () -> Void)?
    public var onNextTrack: (@MainActor () -> Void)?
    public var onPreviousTrack: (@MainActor () -> Void)?
    public var onSeek: (@MainActor (TimeInterval) -> Void)?

    nonisolated(unsafe) private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var isRegistered = false

    public init() {}

    deinit {
        for (command, token) in commandTokens {
            command.removeTarget(token)
        }
    }

    /// Registers `MPRemoteCommandCenter` handlers using `[weak self]` to avoid retain cycles.
    /// Target closures are registered via `nonisolated` helpers so `MediaPlayer` may invoke them
    /// safely on any dispatch queue without tripping Swift 6 `@MainActor` isolation assertions.
    public func registerRemoteCommands() {
        guard !isRegistered else { return }
        isRegistered = true

        let center = MPRemoteCommandCenter.shared()

        let playToken = Self.addRemoteTarget(to: center.playCommand) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPlay?() }
            return .success
        }
        center.playCommand.isEnabled = true
        commandTokens.append((center.playCommand, playToken))

        let pauseToken = Self.addRemoteTarget(to: center.pauseCommand) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPause?() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        commandTokens.append((center.pauseCommand, pauseToken))

        let toggleToken = Self.addRemoteTarget(to: center.togglePlayPauseCommand) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onTogglePlayPause?() }
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        commandTokens.append((center.togglePlayPauseCommand, toggleToken))

        let nextToken = Self.addRemoteTarget(to: center.nextTrackCommand) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onNextTrack?() }
            return .success
        }
        center.nextTrackCommand.isEnabled = true
        commandTokens.append((center.nextTrackCommand, nextToken))

        let prevToken = Self.addRemoteTarget(to: center.previousTrackCommand) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPreviousTrack?() }
            return .success
        }
        center.previousTrackCommand.isEnabled = true
        commandTokens.append((center.previousTrackCommand, prevToken))

        let seekToken = Self.addRemoteTarget(to: center.changePlaybackPositionCommand) { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let targetTime = positionEvent.positionTime
            Task { @MainActor [weak self] in self?.onSeek?(targetTime) }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        commandTokens.append((center.changePlaybackPositionCommand, seekToken))
    }

    /// Removes all registered remote command targets.
    public func unregisterRemoteCommands() {
        for (command, token) in commandTokens {
            command.removeTarget(token)
        }
        commandTokens.removeAll()
        isRegistered = false
    }

    /// Updates `MPNowPlayingInfoCenter` metadata and playback timing.
    public func updateNowPlaying(
        track: Track?,
        elapsedTime: TimeInterval,
        duration: TimeInterval,
        playbackRate: Double,
        artworkImage: UIImage? = nil
    ) {
        let infoCenter = MPNowPlayingInfoCenter.default()
        guard let track else {
            infoCenter.nowPlayingInfo = nil
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artistName,
            MPMediaItemPropertyPlaybackDuration: max(0, duration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, elapsedTime),
            MPNowPlayingInfoPropertyPlaybackRate: playbackRate,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]

        if let albumTitle = track.albumTitle {
            info[MPMediaItemPropertyAlbumTitle] = albumTitle
        }
        if let trackNumber = track.trackNumber {
            info[MPMediaItemPropertyAlbumTrackNumber] = trackNumber
        }
        if let discNumber = track.discNumber {
            info[MPMediaItemPropertyDiscNumber] = discNumber
        }
        if let artworkImage {
            info[MPMediaItemPropertyArtwork] = Self.makeMediaArtwork(for: artworkImage)
        }

        infoCenter.nowPlayingInfo = info
    }

    // MARK: - Nonisolated MediaPlayer Callback Builders

    /// Creates an `MPMediaItemArtwork` outside `@MainActor` isolation so `MediaPlayer`'s
    /// background dispatch queue can invoke `requestHandler` without triggering `dispatch_assert_queue` traps.
    nonisolated public static func makeMediaArtwork(for image: UIImage) -> MPMediaItemArtwork {
        makeThreadSafeMediaArtwork(image)
    }

    nonisolated private static func addRemoteTarget(
        to command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) -> Any {
        command.addTarget(handler: handler)
    }
}

private struct SendableMediaArtworkImage: @unchecked Sendable {
    let image: UIImage
}

/// Top-level nonisolated helper ensuring the `MPMediaItemArtwork` `requestHandler` closure
/// never inherits `@MainActor` isolation checks in Swift 6.
private func makeThreadSafeMediaArtwork(_ image: UIImage) -> MPMediaItemArtwork {
    let box = SendableMediaArtworkImage(image: image)
    return MPMediaItemArtwork(boundsSize: image.size) { _ in
        box.image
    }
}

/// SwiftUI wrapper around `AVRoutePickerView` for AirPlay 2 output selection.
public struct AirPlayRoutePickerView: UIViewRepresentable {
    public var tintColor: UIColor?
    public var activeTintColor: UIColor?
    public var prioritizesVideoDevices: Bool

    public init(
        tintColor: UIColor? = nil,
        activeTintColor: UIColor? = nil,
        prioritizesVideoDevices: Bool = false
    ) {
        self.tintColor = tintColor
        self.activeTintColor = activeTintColor
        self.prioritizesVideoDevices = prioritizesVideoDevices
    }

    public func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = prioritizesVideoDevices
        if let tintColor {
            picker.tintColor = tintColor
        }
        if let activeTintColor {
            picker.activeTintColor = activeTintColor
        }
        return picker
    }

    public func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.prioritizesVideoDevices = prioritizesVideoDevices
        if let tintColor {
            uiView.tintColor = tintColor
        }
        if let activeTintColor {
            uiView.activeTintColor = activeTintColor
        }
    }
}
