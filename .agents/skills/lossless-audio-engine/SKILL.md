---
name: lossless-audio-engine
description: Builds and maintains the iOS lossless audio playback engine, remote byte-range streaming ring buffer, gapless playback scheduler, 10-band EQ, ReplayGain DSP, offline cache, and AirPlay/Lock Screen controls. Use for any audio playback or DSP task.
---

# Lossless Audio Engine & Streaming Buffer

## Architecture Rules
1. **Seekable Remote Input Source (`BufferedRemoteInputSource`)**:
   - Bridge `RemoteMediaProvider.readRange` into a non-blocking read-ahead cache (default 2–4 MB rolling window + optional full-track disk cache in `Caches/AudioCache/`).
   - Give active audio playback highest network priority over background library scanning.
   - Support instant seeking by cancelling stale prefetch tasks and issuing a new `readRange` from the target byte offset.
   - Detect offline-cached files first and play directly from local disk without network I/O.
2. **Playback & True Gapless (`AudioPlayerEngine`)**:
   - Decode FLAC, ALAC, WAV, AIFF, MP3, AAC, Opus, and Ogg Vorbis via `SFBAudioEngine` / `AVAudioEngine`.
   - Pre-open and pre-buffer the next track in `PlaybackQueue` when the current track reaches `<= 15s` remaining so PCM buffers chain seamlessly with zero silence gap.
   - Support seamless playback handoff to/from `CastSessionCoordinator` (pause local engine when Chromecast connects; resume local playback at current position if user disconnects Cast).
3. **DSP Pipeline**:
   - Chain `AVAudioUnitEQ` (10-band: 31Hz, 62Hz, 125Hz, 250Hz, 500Hz, 1kHz, 2kHz, 4kHz, 8kHz, 16kHz) with preset save/load and preamp gain.
   - Apply ReplayGain (`REPLAYGAIN_TRACK_GAIN` / `REPLAYGAIN_ALBUM_GAIN`) with peak-limiting protection against clipping.
4. **iOS System Integration**:
   - Configure `AVAudioSession` with `.playback` category and `.longFormAudio` policy; handle route changes (Bluetooth/headphones disconnect → pause) and phone call interruptions cleanly.
   - Synchronize `MPNowPlayingInfoCenter` (title, artist, album, duration, elapsed time, playback rate, artwork) and `MPRemoteCommandCenter` (play/pause, next/prev, scrub position) so Lock Screen and CarPlay stay in sync.
   - Expose `AVRoutePickerView` for AirPlay 2 output switching.

## Verification
- Unit test `PlaybackQueue` (shuffle, repeat off/all/one, drag-reorder, play-next injection, gapless next-track pre-selection).
- Unit test ReplayGain dB-to-linear gain conversion and peak-clipping clamp.
