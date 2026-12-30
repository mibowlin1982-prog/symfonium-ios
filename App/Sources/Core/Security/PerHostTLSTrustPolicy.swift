import CryptoKit
import Foundation
import Security

/// Result of evaluating a server's TLS certificate against pinned SHA-256 fingerprints.
public enum TLSTrustDecision: Sendable, Equatable {
    case trusted
    case untrusted(reason: String, presentedSHA256: String?)
}

/// Errors thrown by `PerHostTLSTrustPolicy`.
public enum TLSTrustPolicyError: Error, Sendable, Equatable {
    case invalidSHA256Fingerprint
}

/// Per-host SHA-256 certificate pinning policy for self-signed NAS certificates
/// (such as Synology DSM HTTPS on port 5006). Pinned fingerprints are persisted
/// in `KeychainStore` with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
public struct PerHostTLSTrustPolicy: Sendable {
    private let keychain: KeychainStore

    public init(keychain: KeychainStore = KeychainStore(service: "com.symfonium.ios.tls-pins")) {
        self.keychain = keychain
    }

    /// Normalizes a `host` and `port` into a canonical pin key.
    public static func normalizeHostKey(host: String, port: Int) -> String {
        let cleanedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "pin:\(cleanedHost):\(port)"
    }

    /// Normalizes a SHA-256 hex fingerprint (stripping colons/spaces) and validates 64 hex characters.
    public static func normalizeSHA256(_ fingerprint: String) -> String? {
        let stripped = fingerprint
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard stripped.count == 64 else {
            return nil
        }
        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        guard stripped.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else {
            return nil
        }
        return stripped
    }

    /// Computes the lowercase hex SHA-256 digest of a `SecCertificate` DER representation.
    public static func sha256Hex(of certificate: SecCertificate) -> String {
        let derData = SecCertificateCopyData(certificate) as Data
        let digest = SHA256.hash(data: derData)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Stores a trusted SHA-256 certificate fingerprint for `host:port`.
    public func trustCertificateSHA256(_ fingerprint: String, forHost host: String, port: Int) throws {
        guard let normalized = Self.normalizeSHA256(fingerprint) else {
            throw TLSTrustPolicyError.invalidSHA256Fingerprint
        }
        let key = Self.normalizeHostKey(host: host, port: port)
        try keychain.saveString(normalized, forAccount: key)
    }

    /// Returns the pinned SHA-256 fingerprint for `host:port`, if one has been trusted.
    public func trustedSHA256(forHost host: String, port: Int) throws -> String? {
        let key = Self.normalizeHostKey(host: host, port: port)
        return try keychain.loadString(forAccount: key)
    }

    /// Removes any pinned SHA-256 fingerprint for `host:port`.
    public func revokeTrust(forHost host: String, port: Int) throws {
        let key = Self.normalizeHostKey(host: host, port: port)
        try keychain.deleteData(forAccount: key)
    }

    /// Evaluates a `SecTrust` leaf certificate against the pinned SHA-256 fingerprint for `host:port`.
    public func evaluateServerTrust(_ serverTrust: SecTrust, forHost host: String, port: Int) -> TLSTrustDecision {
        guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let leafCertificate = chain.first else {
            return .untrusted(reason: "Missing server certificate chain", presentedSHA256: nil)
        }

        let presented = Self.sha256Hex(of: leafCertificate)

        do {
            guard let pinned = try trustedSHA256(forHost: host, port: port) else {
                return .untrusted(reason: "No pinned certificate for \(host):\(port)", presentedSHA256: presented)
            }
            if presented == pinned {
                return .trusted
            }
            return .untrusted(
                reason: "Certificate SHA-256 mismatch for \(host):\(port)",
                presentedSHA256: presented
            )
        } catch {
            return .untrusted(
                reason: "Failed to read pinned certificate from Keychain",
                presentedSHA256: presented
            )
        }
    }
}
