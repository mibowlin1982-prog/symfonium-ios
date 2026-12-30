---
name: remote-protocol-adapter
description: Implements, debugs, or tests remote file-access providers for WebDAV, SMB2/3, and FTP/FTPS behind the unified RemoteMediaProvider protocol, tuned for Synology DS223 (DSM 7.x). Use when adding server protocols, fixing NAS connectivity, or implementing byte-range streaming.
---

# Remote Protocol Adapter (WebDAV / SMB / FTP — Synology DS223 Tuned)

## Unified Interface Contract
Every remote backend MUST implement:
- `testConnection() async throws -> ServerCapabilities`
- `listDirectory(path: String) async throws -> [RemoteFileEntry]`
- `stat(path: String) async throws -> RemoteFileEntry`
- `readRange(path: String, offset: Int64, length: Int) async throws -> Data`
- `openReadStream(path: String, offset: Int64) async throws -> AsyncThrowingStream<Data, Error>`

## Synology DS223 (DSM 7.x) Cross-Protocol Rules
- **Dual-Endpoint Resolver (`EndpointResolver`)**: Try `primaryHost` (LAN IP, short 2s TCP probe when on Wi-Fi) first, then automatically fall back to `fallbackHost` (DDNS / Tailscale / WireGuard) so home Wi-Fi works even without router NAT Loopback.
- **HDD Spin-Up Tolerance**: Once reachable, allow `>= 15s` initial read/response timeout with 1 retry backoff for DS223 HDD wake-up from hibernation, emitting a `.wakingNAS` state for UI feedback.
- **QuickConnect Validation**: Reject `quickconnect.to` URLs in Server Setup UI with a clear hint to use LAN IP, DDNS, or VPN.

## Protocol-Specific Rules
1. **WebDAV (`WebDAVProvider`)**:
   - Provide Synology presets: HTTP port `5005`, HTTPS port `5006`.
   - Use `URLSession` with custom `PROPFIND` (`Depth: 1`) requests and an `XMLParser`-based multistatus parser handling both `D:` and unprefixed DAV namespaces.
   - Properly percent-decode `href` paths containing CJK / UTF-8 filenames (Traditional Chinese / Japanese song titles).
   - Support HTTP `Range: bytes=start-end` and verify `206 Partial Content`.
   - Support Basic/Digest Auth from `KeychainStore` and optional user-approved per-host SHA-256 certificate pinning for self-signed DSM HTTPS (`5006`).
2. **SMB2/3 (`SMBProvider`)**:
   - Wrap `AMSMB2`'s `SMB2Manager` (port `445`) inside a Swift `actor` to serialize share connections and safely reconnect on idle timeout or Wi-Fi/VPN handoff.
   - Support both LAN IP (`smb://192.168.x.x`) and Bonjour/mDNS (`smb://<NAS>.local`) plus `listShares()` share discovery.
   - Use `SMB2FileHandle` offset reads (`pread`) for random-access streaming and header-only metadata scanning.
3. **FTP / FTPS (`FTPProvider`)**:
   - Default to port `21` and Passive Mode (`PASV` / `EPSV`, matching DSM default passive range `55536–55567`).
   - Send `OPTS UTF8 ON` after login; prefer `MLSD` for machine-readable listings with Unix `LIST` fallback.
   - Use `TYPE I` (binary) and `REST <offset>` + `RETR` for seekable audio streaming.
   - Cap concurrent FTP connections per server at `<= 2` to respect DSM's per-IP connection limit; disallow empty/`guest` login on Synology preset.

## Verification
- Write unit tests covering: UTF-8 CJK path encoding/decoding, WebDAV multistatus XML parsing, FTP `MLSD`/`LIST` line parsing, `EndpointResolver` LAN→DDNS fallback, and `readRange` boundary clamping.
- Verify no credentials appear in `OSLog` or `print` statements.
