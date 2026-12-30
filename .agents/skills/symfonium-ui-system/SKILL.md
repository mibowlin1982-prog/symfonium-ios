---
name: symfonium-ui-system
description: Designs and implements Symfonium-inspired SwiftUI interfaces including dynamic album-art color extraction, customizable Now Playing screen, gesture Mini-Player, queue drawer, synced lyrics view, and filterable library tabs. Use for all UI/UX work.
---

# Symfonium-Style SwiftUI Design System

## Visual & Interaction Principles
1. **Dynamic Artwork Theming (`SymfoniumThemeEngine`)**:
   - Extract primary, secondary, and surface accent colors from the current album cover using downsampled Core Image / vImage k-means or `CIAreaAverage` + vibrancy adjustment.
   - Smoothly cross-fade Now Playing gradients (`animation(.easeInOut(duration: 0.45))`) while enforcing WCAG AA (`>= 4.5:1`) contrast for foreground typography and controls.
2. **Customizable Now Playing Screen**:
   - Top bar: dismiss chevron, source/queue context label, unified Cast/AirPlay output buttons, overflow menu.
   - Center: High-res album art (swipe left/right to change track; tap to toggle synced lyrics overlay).
   - Metadata & Audio Quality Pill: Title, Artist/Album link, and a subtle pill badge (`FLAC • 24-bit/96kHz • WebDAV` or `Casting to Living Room`).
   - Seek bar with elapsed/remaining time, live buffer progress indicator, and subtle `"Waking NAS..."` badge if the DS223 is spinning up.
   - Configurable bottom action row: Queue, Lyrics, 10-band EQ/DSP, Offline Cache toggle, Favorite, Sleep Timer.
3. **Persistent Mini-Player**:
   - Floating glass/tinted bar above the TabView; displays artwork, scrolling marquee title, play/pause, and thin top progress line.
   - Horizontal swipe skips tracks; tap or upward drag expands into Now Playing.
4. **Library & Folder Views**:
   - Tabs: Home, Library (Albums / Artists / Genres / Songs / Playlists), Folders (live remote tree browser), Search.
   - Horizontal sort/filter chip bar (e.g., Offline Only, Lossless Only, Sort by Album Artist / Year / Recently Added).
   - Server Setup UI includes a one-tap **Synology NAS (DSM 7)** preset filling default ports (`5006` HTTPS WebDAV / `445` SMB / `21` FTP) and dual LAN/External host fields.

## Verification
- Ensure all views support Dynamic Type, Dark Mode, and iPhone Safe Area / Dynamic Island geometry without text truncation or overlapping controls.
- Keep all UI state updates on `@MainActor` and never perform image color extraction or database queries on the main thread.
