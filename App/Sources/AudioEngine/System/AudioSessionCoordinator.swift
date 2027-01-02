import AVFoundation
import Core
import Foundation
import Observation

/// Pure, unit-testable representation of an audio output port for route-change decisions.
public struct AudioRoutePortDescriptor: Sendable, Equatable {
    public let uid: String
    public let portName: String
    public let isExternal: Bool

    public init(uid: String, portName: String, isExternal: Bool) {
        self.uid = uid
        self.portName = portName
        self.isExternal = isExternal
    }
}

/// Decision emitted when iOS reports an `AVAudioSession.routeChangeNotification`.
public enum AudioRouteAction: Sendable, Equatable {
    case ignore
    case pauseForDisconnect
    case externalRouteSwitched(portName: String, uid: String)
}

/// Pure route-change policy supporting seamless Bluetooth-to-Bluetooth device switching
/// while keeping safety pause when falling back to the built-in speaker.
public enum AudioRouteChangePolicy {
    public static let defaultAutoResumeWindow: TimeInterval = 20.0

    public static func isExternalAudioOutput(_ portType: AVAudioSession.Port) -> Bool {
        switch portType {
        case .bluetoothA2DP,
             .bluetoothHFP,
             .bluetoothLE,
             .headphones,
             .carAudio,
             .airPlay,
             .usbAudio,
             .lineOut,
             .HDMI:
            return true
        default:
            return false
        }
    }

    public static func evaluate(
        reason: AVAudioSession.RouteChangeReason,
        lastExternalUID: String?,
        currentOutputs: [AudioRoutePortDescriptor]
    ) -> AudioRouteAction {
        let currentExternal = currentOutputs.first(where: \.isExternal)

        switch reason {
        case .oldDeviceUnavailable:
            if let currentExternal {
                // Atomic switch from External A -> External B (no speaker fallback).
                if currentExternal.uid != lastExternalUID {
                    return .externalRouteSwitched(
                        portName: currentExternal.portName,
                        uid: currentExternal.uid
                    )
                }
                return .ignore
            }
            // No external device remains (built-in speaker/receiver) -> pause safely.
            return .pauseForDisconnect

        case .newDeviceAvailable, .override, .categoryChange, .routeConfigurationChange:
            if let currentExternal, currentExternal.uid != lastExternalUID {
                return .externalRouteSwitched(
                    portName: currentExternal.portName,
                    uid: currentExternal.uid
                )
            }
            return .ignore

        default:
            return .ignore
        }
    }

    /// Returns `true` when at least one output descriptor is an external audio device
    /// (Bluetooth, headphones, CarPlay, AirPlay, USB, line out, or HDMI).
    public static func hasExternalOutput(in outputs: [AudioRoutePortDescriptor]) -> Bool {
        outputs.contains(where: \.isExternal)
    }

    /// Returns `true` only when playback was paused by an automatic route disconnect
    /// within `windowSeconds` (and NOT manually paused by the user).
    public static func isWithinAutoResumeWindow(
        pausedByDisconnectAt: Date?,
        now: Date = Date(),
        windowSeconds: TimeInterval = defaultAutoResumeWindow
    ) -> Bool {
        guard let pausedByDisconnectAt else { return false }
        let elapsed = now.timeIntervalSince(pausedByDisconnectAt)
        return elapsed >= 0 && elapsed <= windowSeconds
    }

    /// Returns `true` only when playback was paused by an automatic route disconnect
    /// within `windowSeconds` (and NOT manually paused by the user) AND an external
    /// output port is currently active (never auto-resume onto built-in speaker/receiver).
    public static func shouldAutoResume(
        pausedByDisconnectAt: Date?,
        hasExternalOutput: Bool,
        now: Date = Date(),
        windowSeconds: TimeInterval = defaultAutoResumeWindow
    ) -> Bool {
        guard hasExternalOutput else { return false }
        return isWithinAutoResumeWindow(
            pausedByDisconnectAt: pausedByDisconnectAt,
            now: now,
            windowSeconds: windowSeconds
        )
    }

    /// Convenience overload checking `currentOutputs` for an active external output port.
    public static func shouldAutoResume(
        pausedByDisconnectAt: Date?,
        currentOutputs: [AudioRoutePortDescriptor],
        now: Date = Date(),
        windowSeconds: TimeInterval = defaultAutoResumeWindow
    ) -> Bool {
        shouldAutoResume(
            pausedByDisconnectAt: pausedByDisconnectAt,
            hasExternalOutput: hasExternalOutput(in: currentOutputs),
            now: now,
            windowSeconds: windowSeconds
        )
    }

    /// Returns `true` only when playback was actively playing right before an audio interruption
    /// (e.g. a phone call) AND iOS signals `.shouldResume` when the interruption ends.
    public static func shouldResumeAfterInterruption(
        wasPlayingBeforeInterruption: Bool,
        systemShouldResume: Bool
    ) -> Bool {
        wasPlayingBeforeInterruption && systemShouldResume
    }
}

/// Coordinates iOS `AVAudioSession` configuration (`.playback` + `.longFormAudio`),
/// route-change handling (Bluetooth disconnect -> pause; Bluetooth device switch -> auto-resume),
/// and audio interruptions.
@MainActor
@Observable
public final class AudioSessionCoordinator {
    public private(set) var isSessionActive: Bool = false
    public private(set) var currentRouteDescription: String = ""
    public private(set) var lastExternalOutputUID: String?

    public var onRouteDisconnected: (@MainActor () -> Void)?
    public var onRouteSwitchedToExternalOutput: (@MainActor (_ portName: String, _ uid: String) -> Void)?
    public var onInterruptionBegan: (@MainActor () -> Void)?
    public var onInterruptionEnded: (@MainActor (_ shouldResume: Bool) -> Void)?

    nonisolated(unsafe) private var routeChangeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?

    public init() {
        registerObservers()
        refreshRouteDescription()
    }

    deinit {
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
    }

    /// Configures `AVAudioSession` for long-form lossless music playback and activates it.
    public func activate() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playback,
            mode: .default,
            policy: .longFormAudio,
            options: []
        )
        try session.setActive(true)
        isSessionActive = true
        refreshRouteDescription()
    }

    /// Returns whether the live `AVAudioSession` output route contains an external port
    /// along with a human-readable description of the current output port names.
    public func currentOutputStatus() -> (hasExternalOutput: Bool, routeDescription: String) {
        let outputs = Self.currentPortDescriptors()
        let hasExternal = AudioRouteChangePolicy.hasExternalOutput(in: outputs)
        let description = outputs.map(\.portName).joined(separator: ", ")
        return (hasExternal, description)
    }

    /// Whether the active audio route currently includes at least one external output
    /// (Bluetooth, headphones, CarPlay, AirPlay, USB, line out, HDMI).
    public var hasExternalOutput: Bool {
        AudioRouteChangePolicy.hasExternalOutput(in: Self.currentPortDescriptors())
    }

    /// Deactivates the audio session when playback is fully stopped.
    public func deactivate() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            isSessionActive = false
        } catch {
            // Deactivation can fail transiently if another audio unit is still tearing down.
        }
    }

    private func registerObservers() {
        let center = NotificationCenter.default

        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let prevRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let prevNames = prevRoute?.outputs.map(\.portName).joined(separator: ", ") ?? "none"
            let prevExternalUID = prevRoute?.outputs.first(where: { AudioRouteChangePolicy.isExternalAudioOutput($0.portType) })?.uid
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previousRecordedUID = self.lastExternalOutputUID ?? prevExternalUID
                let currentOutputs = Self.currentPortDescriptors()
                let currentNames = currentOutputs.map(\.portName).joined(separator: ", ")
                self.refreshRouteDescription()

                guard let reasonRaw,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else {
                    return
                }

                let action = AudioRouteChangePolicy.evaluate(
                    reason: reason,
                    lastExternalUID: previousRecordedUID,
                    currentOutputs: currentOutputs
                )

                // Always track the latest active external output UID for subsequent transitions.
                self.lastExternalOutputUID = currentOutputs.first(where: \.isExternal)?.uid

                switch action {
                case .ignore:
                    break
                case .pauseForDisconnect:
                    AppLogger.shared.info(
                        "AudioEngine",
                        "Route disconnected: [\(prevNames)] -> [\(currentNames)] (reason=\(reasonRaw)) -> pausing safely"
                    )
                    self.onRouteDisconnected?()
                case let .externalRouteSwitched(portName, uid):
                    AppLogger.shared.info(
                        "AudioEngine",
                        "Route switched to external output: [\(prevNames)] -> [\(portName)] (reason=\(reasonRaw))"
                    )
                    self.onRouteSwitchedToExternalOutput?(portName, uid)
                }
            }
        }

        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self,
                      let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                    return
                }
                switch type {
                case .began:
                    self.onInterruptionBegan?()
                case .ended:
                    let options = optionsRaw.map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
                    self.onInterruptionEnded?(options.contains(.shouldResume))
                @unknown default:
                    break
                }
            }
        }
    }

    private func refreshRouteDescription() {
        let outputs = Self.currentPortDescriptors()
        currentRouteDescription = outputs.map(\.portName).joined(separator: ", ")
        if let external = outputs.first(where: \.isExternal) {
            lastExternalOutputUID = external.uid
        }
    }

    private static func currentPortDescriptors() -> [AudioRoutePortDescriptor] {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { port in
            AudioRoutePortDescriptor(
                uid: port.uid,
                portName: port.portName,
                isExternal: AudioRouteChangePolicy.isExternalAudioOutput(port.portType)
            )
        }
    }
}
