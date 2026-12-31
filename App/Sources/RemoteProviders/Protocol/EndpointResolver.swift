import Core
import Foundation
import Network
import os

/// The resolved host and port selected by `EndpointResolver`.
public struct ResolvedEndpoint: Sendable, Equatable {
    public let host: String
    public let port: Int
    public let usedFallback: Bool

    public init(host: String, port: Int, usedFallback: Bool) {
        self.host = host
        self.port = port
        self.usedFallback = usedFallback
    }
}

/// Resolves dual-endpoint `ServerProfile` hosts (LAN primary -> DDNS/VPN fallback)
/// and provides Synology DS223 HDD spin-up retry handling (`>= 15s` timeout + 1 retry).
public actor EndpointResolver {
    /// Closure that probes TCP reachability for `(host, port, timeoutSeconds)`.
    public typealias TCPProbe = @Sendable (_ host: String, _ port: Int, _ timeout: TimeInterval) async -> Bool
    /// Closure used for retry backoff sleeping (injectable for fast unit tests).
    public typealias SleepHandler = @Sendable (_ seconds: TimeInterval) async throws -> Void

    public let lanProbeTimeoutSeconds: TimeInterval
    public let retryBackoffSeconds: TimeInterval

    private let tcpProbe: TCPProbe
    private let sleepHandler: SleepHandler

    public init(
        lanProbeTimeoutSeconds: TimeInterval = 2.0,
        retryBackoffSeconds: TimeInterval = 1.0,
        tcpProbe: TCPProbe? = nil,
        sleepHandler: SleepHandler? = nil
    ) {
        self.lanProbeTimeoutSeconds = max(0.1, lanProbeTimeoutSeconds)
        self.retryBackoffSeconds = max(0.0, retryBackoffSeconds)
        self.tcpProbe = tcpProbe ?? Self.defaultTCPProbe
        self.sleepHandler = sleepHandler ?? { seconds in
            guard seconds > 0 else { return }
            try await Task.sleep(for: .seconds(seconds))
        }
    }

    /// Probes `profile.primaryHost` with a short 2s LAN TCP timeout first, falling back to
    /// `profile.fallbackHost` (DDNS/VPN) if unreachable. Rejects `quickconnect.to` hosts.
    public func resolve(
        profile: ServerProfile,
        onStateChange: RemoteConnectionStateHandler? = nil
    ) async throws -> ResolvedEndpoint {
        if profile.usesQuickConnectHost {
            throw RemoteProviderError.quickConnectUnsupported
        }

        let primary = profile.primaryHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !primary.isEmpty else {
            throw RemoteProviderError.invalidURL("Primary host is empty.")
        }

        onStateChange?(.resolvingEndpoint)

        let rawFallback = profile.fallbackHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasFallback = rawFallback.map { !$0.isEmpty } ?? false
        let primaryTimeout = hasFallback ? max(lanProbeTimeoutSeconds, 3.0) : min(max(lanProbeTimeoutSeconds, profile.connectionTimeoutSeconds), 15.0)

        if await tcpProbe(primary, profile.port, primaryTimeout) {
            return ResolvedEndpoint(host: primary, port: profile.port, usedFallback: false)
        }

        if let rawFallback, !rawFallback.isEmpty {
            if ServerProfile.isQuickConnectHost(rawFallback) {
                throw RemoteProviderError.quickConnectUnsupported
            }
            let fallbackTimeout = min(max(lanProbeTimeoutSeconds, profile.connectionTimeoutSeconds), 10.0)
            if await tcpProbe(rawFallback, profile.port, fallbackTimeout) {
                return ResolvedEndpoint(host: rawFallback, port: profile.port, usedFallback: true)
            }
            throw RemoteProviderError.endpointUnreachable(primary: primary, fallback: rawFallback)
        }

        throw RemoteProviderError.endpointUnreachable(primary: primary, fallback: nil)
    }

    /// Executes an initial/read operation with a `>= 15s` timeout and 1 automatic retry backoff
    /// to tolerate Synology DS223 HDD hibernation spin-up, emitting `.wakingNAS(attempt: 1)`.
    public func executeWithSpinUpRetry<T: Sendable>(
        timeoutSeconds: TimeInterval,
        onStateChange: RemoteConnectionStateHandler? = nil,
        operation: @Sendable (_ attemptTimeout: TimeInterval) async throws -> T
    ) async throws -> T {
        let effectiveTimeout = max(15.0, timeoutSeconds)
        do {
            return try await operation(effectiveTimeout)
        } catch {
            guard Self.isTransientWakeError(error) else {
                throw error
            }
            onStateChange?(.wakingNAS(attempt: 1))
            try await sleepHandler(retryBackoffSeconds)
            return try await operation(effectiveTimeout)
        }
    }

    /// Determines whether an error is a transient timeout or connection drop warranting a NAS wake retry.
    public static func isTransientWakeError(_ error: Error) -> Bool {
        if let providerError = error as? RemoteProviderError {
            switch providerError {
            case .timeout:
                return true
            case .connectionFailed(let detail):
                let lower = detail.lowercased()
                if lower.contains("tls")
                    || lower.contains("ssl")
                    || lower.contains("-1200")
                    || lower.contains("osstatus")
                    || lower.contains("憑證")
                    || lower.contains("certificate")
                    || lower.contains("http 而非 https") {
                    return false
                }
                return true
            default:
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotConnectToHost, .networkConnectionLost, .cannotFindHost:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// Default `Network.framework` TCP reachability probe with bounded timeout.
    public static let defaultTCPProbe: TCPProbe = { host, port, timeout in
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return false
        }
        let nwHost = NWEndpoint.Host(host)
        let connection = NWConnection(host: nwHost, port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "com.symfonium.ios.endpoint-probe")

        return await withCheckedContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)

            @Sendable func finish(_ result: Bool) {
                let shouldResume = settled.withLock { alreadySettled -> Bool in
                    if alreadySettled { return false }
                    alreadySettled = true
                    return true
                }
                guard shouldResume else { return }
                connection.cancel()
                continuation.resume(returning: result)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }

            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(false)
            }
        }
    }
}
