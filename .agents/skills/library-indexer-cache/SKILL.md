---
name: library-indexer-cache
description: Implements the GRDB.swift SQLite database, incremental remote folder scanner with Synology exclusions, header-only audio tag reader (ID3/FLAC/MP4), album artwork cache, synced LRC lyrics parser, and Smart Playlist query builder. Use for library scanning, search, or metadata tasks.
---

# Library Indexer, Artwork & Lyrics Cache

## Workflow
1. **Database Schema (`GRDB.swift`)**:
   - Tables: `server_profiles`, `tracks`, `albums`, `artists`, `playlists`, `playlist_tracks`, `smart_playlists`, `play_history`.
   - Create an FTS5 virtual table (`tracks_fts`) indexing `title`, `artist`, `album_artist`, `album`, `genre`, and `file_path` for instant search (including CJK characters).
   - Track `remote_etag` / `modified_at` + `file_size` per file to enable fast incremental syncs (skip unchanged files, prune deleted files).
2. **Synology DS223 Scanner Hygiene**:
   - Always skip Synology/macOS hidden metadata folders and files during recursive scans and folder browsing: `@eaDir`, `#recycle`, `@SynoResource`, `@tmp`, `.DS_Store`, `._*`.
   - Throttle concurrent directory/header requests (`<= 4` on WebDAV/SMB, `<= 2` on FTP) to keep DSM CPU/disk I/O responsive.
3. **Header-Only Remote Tag Extraction**:
   - Read only metadata headers via `RemoteMediaProvider.readRange` (e.g., first 128 KB for ID3v2 / FLAC `VORBIS_COMMENT` + `PICTURE` blocks / MP4 `moov` atom, plus tail read if `moov` or ID3v1 is at EOF).
   - Extract: Title, Artist, Album Artist, Album, Track/Disc Number, Year, Genre, Duration, Sample Rate, Bit Depth, Bitrate, Codec, ReplayGain tags, and embedded cover offset.
4. **Album Artwork & Lyrics**:
   - Artwork priority: (1) embedded cover art, (2) remote folder sidecar (`cover.jpg`, `folder.jpg`, `front.jpg`, `cover.png`), (3) placeholder monogram.
   - Downscale and store thumbnails (300px grid / 1000px Now Playing) in `Caches/Artwork/` keyed by album hash.
   - Lyrics priority: (1) embedded synced/unsynced tags, (2) remote sidecar `.lrc` matching the audio basename (normalize NFC/NFD Unicode when matching CJK filenames), (3) `.txt` sidecar. Parse `[mm:ss.xx]` timestamps into sorted `LyricLine` arrays.
5. **Smart Playlists**:
   - Translate `SmartPlaylistRule` predicates (e.g., `genre == "Mandopop" AND playCount >= 5`, `addedAt within 30 days`, `codec == "FLAC"`) into parameterized GRDB SQL queries.

## Verification
- Unit test Synology exclusion filter (`@eaDir`, `#recycle`, `._track.flac` must all be skipped).
- Unit test `LRCParser` with multi-timestamp lines (`[00:12.34][01:05.20]Lyric`), offset tags (`[offset:+500]`), and UTF-8/Big5/Shift-JIS fallback handling.
- Unit test incremental scanner diffing (added, modified, deleted remote entries).
