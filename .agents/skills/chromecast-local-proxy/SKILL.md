---
name: chromecast-local-proxy
description: Integrates Google Cast iOS SDK (GoogleCastDynamic via SPM) and builds the embedded LAN HTTP Range proxy server (CastLocalStreamProxy) so WebDAV, SMB, FTP, and offline tracks stream seamlessly to Chromecast with artwork and queue sync. Use for any Chromecast feature or debugging.
---

# Chromecast & Local HTTP Stream Proxy

## Why a Local Proxy Is Required
Chromecast receivers only pull unauthenticated HTTP/HTTPS media URLs with valid TLS certificates. They cannot directly access `smb://`, `ftp://`, or Synology WebDAV (`5006`) with Basic Auth / self-signed certificates. `CastLocalStreamProxy` solves this by serving tokenized LAN HTTP URLs directly from the iPhone while casting.

## Workflow
1. **Google Cast SDK Initialization (`CastSessionCoordinator`)**:
   - Initialize `GCKCastContext` at launch with `GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)` (`CC1AD845`).
   - Explicitly call `GCKCastContext.sharedInstance().discoveryManager.startDiscovery()` when opening a custom device picker (required since Cast SDK 4.5+).
   - Expose SwiftUI wrappers for the Cast button (`GCKUICastButton` or custom picker) and observe `GCKSessionManagerListener` + `GCKRemoteMediaClientListener`.
2. **Embedded LAN HTTP Proxy (`CastLocalStreamProxy`)**:
   - Build a lightweight HTTP/1.1 server using `Network.framework` (`NWListener` on ephemeral port) bound to the iPhone's active Wi-Fi IPv4 address (`en0`).
   - Start the listener **only** when a Cast session begins; tear down cleanly when the session ends.
   - Routes (protected by a per-session random UUID token):
     - `GET /stream/<token>/<trackID>.<ext>`: Reads from local Offline Cache if available, otherwise streams chunks via `RemoteMediaProvider.readRange`. MUST support `HEAD`, `Accept-Ranges: bytes`, `Range: bytes=start-end` (`206 Partial Content`), `Content-Length`, and accurate MIME types (`audio/flac`, `audio/mp4`, `audio/mpeg`, `audio/wav`, `audio/ogg`).
     - `GET /artwork/<token>/<albumHash>.jpg`: Serves cached album art so the TV/Nest Hub displays crisp covers.
   - Return `403 Forbidden` for missing/mismatched tokens.
3. **Playback & Queue Handoff**:
   - When casting starts: pause local `AudioPlayerEngine`, translate `PlaybackQueue` items into `[GCKMediaQueueItem]` with `GCKMediaMetadata` (title, artist, album, proxied artwork URL), and load at the current playback timestamp.
   - Keep `MPNowPlayingInfoCenter` and SwiftUI `NowPlayingView` synced with Cast playback state, seek position, and volume controls.
   - When casting disconnects: stop `CastLocalStreamProxy` and optionally resume local playback at the last known position.

## Verification
- Unit test HTTP request parser (`Range` header parsing, `206` vs `200` status code calculation, `Content-Range` formatting, invalid token `403` rejection, MIME type mapping).
- Verify `Info.plist` contains `NSBonjourServices` (`_googlecast._tcp`, `_CC1AD845._googlecast._tcp`) and `NSLocalNetworkUsageDescription`.
