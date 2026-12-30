import AVFoundation
import Foundation
import Observation

/// Coordinates iOS `AVAudioSession` configuration (`.playback` + `.longFormAudio`),
/// route-change handling (e.g. headphone/Bluetooth disconnect -> pause), and audio interruptions.
@MainActor
@Observable
public final class AudioSessionCoordinator {
    public private(set) var isSessionActive: Bool = false
    public private(set) var currentRouteDescription: String = ""

    public var onRouteDisconnected: (@MainActor () -> Void)?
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
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshRouteDescription()
                if let reasonRaw,
                   let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw),
                   reason == .oldDeviceUnavailable {
                    self.onRouteDisconnected?()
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
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        currentRouteDescription = outputs.map(\.portName).joined(separator: ", ")
    }
}
