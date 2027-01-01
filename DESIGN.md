# Design System — Olein Player (Spotify-Inspired Dark Audio)

> **Product**: **Olein Player** (exact spelling `O-l-e-i-n`) — Native iOS lossless NAS music player (WebDAV / SMB / FTP + CarPlay + Chromecast).
> **Companion Document**: See [AGENTS.md](AGENTS.md) for architecture, engineering rules, Synology DS223 compatibility, and test requirements.
> **Schema**: 9-section `awesome-design-md` format adapted from `VoltAgent/awesome-design-md` (`design-md/spotify/DESIGN.md`) for iOS 18+ SwiftUI and CarPlay.

---

## 1. Visual Theme & Atmosphere

**Olein Player** adopts a **content-first, near-black dark audio cocoon** inspired by Spotify's tactile player aesthetic. The UI recedes into layered charcoal surfaces (`#121212`, `#181818`, `#1f1f1f`) so album artwork, lossless track metadata, and playback controls remain the visual hero.

Only two sources bring true chromatic energy into the app:
1. **Singular Brand Accent (`#1ed760`)** — reserved strictly for play controls, active tab/chip states, primary CTAs, favorites, and progress indicators.
2. **Optional Dynamic Artwork Tint** — allowed on the full-screen **Now Playing** screen (and subtle Mini-Player backdrop) via `SymfoniumThemeEngine`, smoothly cross-fading (`0.45s` easeInOut) into `#121212` while enforcing **WCAG AA (`>= 4.5:1`)** foreground contrast.

Geometry is unmistakably **pill-and-circle**: full capsules (`9999px` / `Capsule()`) for buttons, filter chips, and search bars; pure circles (`50%` / `Circle()`) for transport and play/pause buttons; and crisp **1:1 square non-cropped album covers** (`6pt–8pt` continuous corner radius).

### Brand Icon & Mascot Alignment (Minimalist Off-White Panda Head)

While the in-app interface is near-black dark immersion, **Olein Player's AppIcon and Launch Logo** use an intentionally warm, distinctive, minimalist identity so the icon pops effortlessly on both light and dark iOS home screens:
- **Canvas Background**: Warm minimalist off-white cream (`#F6F2E9`, RGB `246, 242, 233`) — flat, calm, zero busy gradients or corner borders.
- **Subject**: Minimalist centered panda head silhouette in matte charcoal ink (`#181818`) and clean off-white negative space, balanced generously inside iOS squircle safe margins (~16–20% padding around head/ears so iOS corner masking never clips the ears).
- **Audio Cue (Optional Subtle Accent)**: Clean minimalist headphones or single geometric music cue in `#181818` with optional restrained `#1ed760` dot/trim accent (never neon glow or loud multi-color clutter).
- **Technical Constraints**: `AppIcon.appiconset/icon-1024.png` MUST be **exact `1024×1024` RGB with NO alpha channel / NO transparency**, zero text inside the icon, and crisp legibility at 29pt–60pt SpringBoard sizes.
- **Launch Alignment**: `LaunchLogo.imageset` matches the same minimalist panda head art cleanly across `@1x/@2x/@3x`. In-app fallback vector badge (`OlienPandaLogo` in `OlienDesignSystem.swift`) mirrors `#F6F2E9` cream + `#181818` ink + `#1ed760` accent.

**Key Characteristics:**
- Near-black dark canvas (`#121212` → `#181818` → `#1f1f1f`) with zero visual clutter
- `#1ed760` singular functional accent (plus `#1db954` border / `#117a37` light-mode accessible text variant)
- Bold/regular typographic binary with full Traditional Chinese / Japanese / Korean CJK fallback stack
- Full pill buttons (`9999px`) & circular controls (`50%`)
- 1:1 square non-cropped album covers (`aspectRatio(1, contentMode: .fit)`)
- Heavy dark shadows (`0.30–0.50` black opacity) for floating surfaces
- Compact iPhone 17 Pro safe-area spacing

---

## 2. Color Palette & Roles

Mapped centrally in `App/Sources/Features/Theme/OlienDesignSystem.swift` (`OlienPalette`) and `SymfoniumThemeEngine.swift`. Do not hardcode raw hex values in feature views.

### Primary Brand & Canvas
| Role | Token (`OlienPalette`) | Dark Mode (Primary) | Light Mode Fallback | Usage |
|------|------------------------|---------------------|---------------------|-------|
| Near Black Canvas | `background` | `#121212` (`rgb(18,18,18)`) | `#F6F6F6` | Deepest screen canvas (Level 0) |
| Dark Surface | `surface` | `#181818` (`rgb(24,24,24)`) | `#EFEFEF` | Cards, list rows, grouped containers (Level 1) |
| Mid Dark Interactive | `pillContainer` | `#1F1F1F` (`96%`) | `#E8E8E8` (`96%`) | Top action pill bar, secondary pill controls |
| Elevated Card | `surfaceElevated` | `#252525` (`rgb(37,37,37)`) | `#FFFFFF` | Hero cards, carousels, modals, elevated tiles |
| Alt Card Surface | `surfaceCardAlt` | `#272727` (`rgb(39,39,39)`) | `#E8E8E8` | Alternate elevated rows / active containers |
| Spotify Green Accent | `primaryAccent` / `brandGreen` | `#1ED760` (`rgb(30,215,96)`) | `#117A37` (AA text) | Active states, links, indicators, progress |
| Green Border / Solid CTA | `brandGreenBorder` | `#1DB954` (`rgb(29,185,84)`) | `#1DB954` | Accent borders, solid play/CTA fills |
| Primary CTA Fill | `quickActionFill` | `#1ED760` | `#1DB954` | Play/Shuffle capsules, active filter chips |
| Foreground on CTA | `quickActionForeground` | `#000000` (`10.9:1` AAA) | `#000000` (`8.1:1` AAA) | Text/icons inside green pills |

### Text & Ink
| Role | Token (`OlienPalette`) | Dark Mode | Light Mode | Usage |
|------|------------------------|-----------|------------|-------|
| Primary Text | `textPrimary` | `#FFFFFF` | `#121212` | Titles, active nav, primary labels |
| High Emphasis | — | `#FDFDFD` | `#000000` | Hero titles, time readouts |
| Subtle Primary | `textSubtle` | `#CBCBCB` | `#404040` | Bright secondary metadata |
| Secondary / Muted | `textSecondary` | `#B3B3B3` | `#595959` | Artist/album subtitles, inactive nav, durations |

### Navigation & Badges
| Role | Token (`OlienPalette`) | Dark Mode | Light Mode | Usage |
|------|------------------------|-----------|------------|-------|
| Tab Bar Backdrop | `tabBarBackground` | `#121212` (`96%`) | `#FAFAFA` (`98%`) | Bottom 5-tab bar |
| Selected Tab Pill | `tabSelectedPill` | `#272727` | `#E3F5EA` | Capsule highlight behind active tab |
| Selected Tab Ink | `tabSelectedForeground` | `#1ED760` | `#0D692F` | Active tab icon & label |
| Favorite Tint | `favoriteTint` | `#1ED760` | `#117A37` | Liked/heart badge |
| Play Overlay Badge | `playBadgeBackground` | `#1F1F1F` (`90%`) | `#FFFFFF` (`92%`) | Circular play button overlay on artwork |
| Mini-Player Fallback | `miniPlayerFallbackTint` | `#252525` | `#EFEFEF` | Floating pill backdrop before artwork loads |

### Semantic & Borders
| Role | Token (`OlienPalette`) | Hex | Usage |
|------|------------------------|-----|-------|
| Negative / Settings Accent | `settingsAccent` / `semanticNegative` | `#F3727F` (light: `#D94B43`) | Errors, destructive actions, NAS failure, Settings icon |
| Warning | `semanticWarning` | `#FFA42B` | HDD hibernation / retrying NAS, QuickConnect warning |
| Announcement / Info | `semanticAnnouncement` | `#539DF5` | Cast/AirPlay info, sync status, Hi-Res cues |
| Subtle Border | `borderSubtle` | `#4D4D4D` (light: `#CCCCCC`) | Outlined pill borders, subtle dividers |
| Outlined Control Border | `borderOutlined` | `#7C7C7C` (light: `#8C8C8C`) | Inactive outlined buttons, search focus edge |
| Icon Cream Canvas | `iconCreamBackground` | `#F6F2E9` | Minimalist panda AppIcon & LaunchLogo background |

### Shadows
| Token | Value | Usage |
|-------|-------|-------|
| Heavy (`heavyShadowColor`) | `rgba(0, 0, 0, 0.50)`, blur `24pt`, y `8pt` | Floating Mini-Player, dialogs, sheets, popovers |
| Medium (`mediumShadowColor`) | `rgba(0, 0, 0, 0.30)`, blur `8pt`, y `8pt` | Elevated cards, context menus, artwork lift |
| Inset Border | `0 1px 0 #121212, inset 0 0 0 1px #7C7C7C` | Recessed search & text inputs |

---

## 3. Typography Rules

### Font Families & Full CJK Fallback Stack
On iOS, Olein Player uses **SF Pro / SF Pro Display** via `Font.system(...)` (mapping to SpotifyMixUI / CircularSp's compact geometric neutrality) paired with full Traditional Chinese, Japanese, and Korean CJK fallback support. For web/docs/CarPlay asset rendering or custom font descriptors, use:

- **Title Stack**: `SF Pro Display, SpotifyMixUITitle, PingFang TC, Noto Sans TC, Hiragino Sans, Hiragino Kaku Gothic ProN, Apple SD Gothic Neo, Noto Sans CJK TC, Noto Sans CJK JP, Noto Sans CJK KR, Helvetica Neue, Arial, sans-serif`
- **UI / Body Stack**: `SF Pro Text, SpotifyMixUI, PingFang TC, Noto Sans TC, Hiragino Sans, Hiragino Kaku Gothic ProN, Apple SD Gothic Neo, Noto Sans CJK TC, Noto Sans CJK JP, Noto Sans CJK KR, Helvetica Neue, Arial, sans-serif`
- **Numeric / Audio Spec**: Monospaced digits (`.monospacedDigit()`) for track timers (`03:42`), sample rates (`24-bit / 96 kHz`), and bitrates (`2840 kbps`) so scrubbing never causes horizontal jitter.

### Hierarchy Table

| Role | SwiftUI Font | Size | Weight | Line Height | Tracking | Notes |
|------|--------------|------|--------|-------------|----------|-------|
| Section Title | `.title2.bold()` | 24pt | 700 (Bold) | 1.20 | -0.2pt | Home/Library section headers |
| Feature Heading | `.headline.weight(.semibold)` | 18pt | 600 (Semibold) | 1.30 | 0 | Album/Artist cards & modal titles |
| Track / Body Bold | `.body.bold()` | 16pt | 700 (Bold) | 1.25 | 0 | Primary track title, active row |
| Body | `.body` | 16pt | 400 (Regular) | 1.30 | 0 | Standard descriptions |
| Button Uppercase | `.subheadline.bold()` | 14pt | 600–700 | 1.00 | +1.4pt | English micro-CTAs / uppercase labels |
| Button / Nav Bold | `.subheadline.bold()` | 14pt | 700 (Bold) | 1.20 | +0.1pt | Active nav pills, primary actions |
| Nav / Caption | `.subheadline` | 14pt | 400 (Regular) | 1.35 | 0 | Inactive nav, artist/album subtitle |
| Small Bold | `.caption.bold()` | 12pt | 700 (Bold) | 1.40 | +0.2pt | Counts, codec tags, playlist stats |
| Small / Fine Print | `.caption` | 12pt | 400 (Regular) | 1.40 | 0 | Timestamps, secondary metadata |
| Badge / Audio Pill | `.caption2.weight(.semibold)` | 10.5pt | 600 (Semibold) | 1.33 | +0.4pt | `FLAC • 24-bit / 96 kHz • 2840 kbps` |
| Micro | `.system(size: 10)` | 10pt | 400 (Regular) | 1.20 | 0 | Bottom tab bar compact labels |

### Principles
- **Bold / Regular Binary**: Rely on **700 (Bold)** vs **400 (Regular)** for fast scanning across 12,000+ track libraries; use 600 sparingly for headings and badges.
- **Compact Sizing (10pt–24pt)**: This is a listening utility, not an editorial site. Keep vertical rhythm tight so more tracks and albums sit above the fold.
- **CJK Legibility**: Never apply aggressive negative tracking to Traditional Chinese / Japanese / Korean strings; keep tracking `0` for CJK body/titles and reserve `+1.4pt` tracking only for Latin uppercase pills.
- **Dynamic Type Friendly**: Prefer semantic SwiftUI text styles when possible; ensure rows expand gracefully without truncating track titles or codec badges awkwardly.

---

## 4. Component Stylings

### Buttons
- **Primary Green Pill (Play / Shuffle / CTA)**: Fill `#1ED760`, foreground `#000000`, `Capsule()` (`9999pt`), vertical padding `10pt`, horizontal padding `20pt`, `.subheadline.bold()`. Minimum tap target `44×44pt`.
- **Dark Secondary Pill**: Fill `#1F1F1F`, foreground `#FFFFFF` (or `#B3B3B3` inactive), `Capsule()` (`9999pt`), padding `8pt 16pt`, no visible border.
- **Outlined Pill (Follow / Add to Playlist / Filter Secondary)**: Transparent fill, `1pt` `#7C7C7C` stroke, foreground `#FFFFFF`, `Capsule()`, padding `6pt 16pt`.
- **Circular Play / Pause Button**: `Circle()` (`50%`), `#1ED760` fill + `#000000` glyph for primary Now Playing / hero play; `#1F1F1F` fill + `#FFFFFF` glyph for compact card overlays. Sizes: `36pt` (card overlay), `44pt` (Mini-Player), `64pt` (Now Playing primary).

### Cards & Album Artwork
- **Standard Surface Card**: `#181818` background (`#252525` when elevated), continuous corner radius `8pt` (`OlienRadius.card`), zero heavy wireframe border.
- **Album / Playlist Artwork**: **Strict `1:1` square aspect ratio, NEVER cropped** (`.aspectRatio(1, contentMode: .fit)`), continuous corner radius `6pt` (`OlienRadius.small`) for compact list thumbnails or `8pt` (`OlienRadius.tile`) for grid cards and hero covers. Subtle fallback placeholder (`#252525` + centered SF Symbol).

### Inputs & Search Pills
- **Search Pill**: `#1F1F1F` background, `#FFFFFF` text, `#B3B3B3` placeholder, `Capsule()` / `500pt` radius, height `42–44pt`, leading magnifying glass icon + trailing clear button. Subtle inset stroke `1pt` `#4D4D4D` (`#7C7C7C` on focus).

### Navigation & Persistent Chrome
- **Top Action Bar**: Compact floating capsule (`#1F1F1F` at `96%`) containing Search, Filter, Cast (`AVRoutePickerView` / Google Cast), and Settings (`#F3727F` gear accent).
- **Bottom 5-Tab Bar** (`首頁 / 專輯 / 演出者 / 歌曲 / 佇列`): `#121212` (`96%`) backdrop, active tab highlighted with `#272727` pill + `#1ED760` icon/label, inactive `#B3B3B3`.
- **Floating Mini-Player Bar**: Elevated directly above the tab bar with `8pt` horizontal inset, continuous rounded pill (`14pt–16pt` or capsule ends), `#181818` / subtle artwork-tinted dark surface, `1:1` mini cover (`44×44pt`), track/artist stack, play/pause + favorite circular controls, hairline `#1ED760` bottom progress bar, and heavy shadow (`rgba(0,0,0,0.50)`, blur `24pt`, y `8pt`). Supports left/right swipe to skip and tap/drag to expand.

### Now Playing & Sheets
- **Now Playing Screen**: Full-screen modal using `SymfoniumThemeEngine` artwork-derived gradient blending smoothly down into `#121212`. Displays large non-cropped `1:1` artwork, audio quality pill (`FLAC • 24-bit / 96 kHz • 2840 kbps`), scrubbing bar with monospaced timers, Shuffle / Prev / Circular Play / Next / Repeat controls, and bottom action row (Add to Playlist, Lyrics, Queue, EQ/DSP, AirPlay, Chromecast).
- **AppIcon & LaunchLogo**: Minimalist cream (`#F6F2E9`) background + centered charcoal (`#181818`) panda head with safe squircle padding. Zero alpha channel in `icon-1024.png`.

---

## 5. Layout Principles

### Spacing System (4pt / 8pt Base Grid)
- Base unit: **8pt** (`4pt` micro steps for icon-text gaps).
- Standard scale: `4, 6, 8, 12, 16, 20, 24, 32pt`.
- **iPhone 17 Pro Compact Safe-Area Gutters**:
  - Horizontal screen padding: `16pt` leading/trailing (`12pt` inside dense 2-column grids).
  - Grid inter-item spacing: `12pt` horizontal, `16pt` vertical.
  - Bottom scroll clearance: `>= 140pt` (accounts for floating Mini-Player `~64pt` + Tab Bar `~56pt` + Home Indicator safe area) so the last track row is never hidden behind persistent chrome.
  - Top safe area: Always honor Dynamic Island / status bar inset; avoid placing tappable controls above `safeAreaInsets.top`.

### Whitespace Philosophy (Dark Compression)
- Prioritize **scannable music density** over airy marketing whitespace. Dark backgrounds naturally separate content blocks through tonal shifts (`#121212` → `#181818` → `#1F1F1F`), reducing the need for wide margins or divider lines.

### Border Radius Scale (`OlienRadius`)
| Token | Value | Use |
|-------|-------|-----|
| `minimal` | `2pt` | Explicit tags, tiny quality badges |
| `subtle` | `4pt` | Small inputs, progress bar caps |
| `small` | `6pt` | Compact album thumbnails in track rows |
| `tile` | `8pt` | Album/artist grid covers |
| `card` | `8pt` | Standard cards, grouped containers |
| `comfortable` | `8pt` | Sections, inline alert banners |
| `sheet` | `20pt` | Bottom sheets, overlay panels |
| `largePill` | `500pt` | Large primary pills, search bar |
| `pill` / `circle` | `9999pt` | Full capsule chips, circular play buttons |

---

## 6. Depth & Elevation

| Level | Surface / Treatment | Shadow | Usage |
|-------|---------------------|--------|-------|
| Level 0 (Base) | `#121212` | None | App canvas, scroll backgrounds |
| Level 1 (Surface) | `#181818` or `#1F1F1F` | None | Track rows, cards, tab containers, pills |
| Level 2 (Elevated) | `#252525` or `#272727` | `rgba(0,0,0,0.30) 0px 8px 8px` | Carousel highlights, context menus, active tab pill |
| Level 3 (Floating / Dialog) | `#181818` / artwork-tinted dark | `rgba(0,0,0,0.50) 0px 8px 24px` | Mini-Player bar, modals, sheets, alerts |
| Inset (Input) | `#1F1F1F` | `inset 0 0 0 1px #7C7C7C` | Search bar, server credential text fields |

**Shadow Philosophy**: Light, delicate shadows disappear on near-black canvases. Elevated components require deeper black opacity (`0.30–0.50`) combined with subtle surface step-ups (`#121212` → `#181818` → `#252525`).

---

## 7. Do's and Don'ts

### Do
- Keep primary UI surfaces near-black (`#121212`–`#1F1F1F`) with depth built through surface tonal steps.
- Reserve `#1ED760` strictly for functional states (play, active tab/chip, CTA fill, progress, favorite).
- Always use `#000000` ink on solid `#1ED760` / `#1DB954` pills for AAA readability (`>= 8.1:1`).
- Keep album artwork strictly **`1:1` square and non-cropped** (`.aspectRatio(1, contentMode: .fit)`).
- Always spell the product **`Olein Player`** (`O-l-e-i-n`).
- Keep lossless codec metadata visible (`FLAC • 24-bit / 96 kHz • 2840 kbps`) with monospaced digits.
- Respect CJK line height and zero/neutral tracking for Traditional Chinese, Japanese, and Korean metadata.
- Keep AppIcon `icon-1024.png` as flat cream (`#F6F2E9`) minimalist panda head, **1024×1024 RGB with NO alpha channel**.

### Don't
- Don't flood backgrounds or decorative headers with `#1ED760` green.
- Don't use raw bright gray/white wireframe borders around dark cards — use surface contrast (`#181818` on `#121212`) or subtle shadows.
- Don't use square/sharp buttons — pill (`9999pt`) and circle (`50%`) define the interaction language.
- Don't crop non-square album covers with `.scaledToFill().clipped()` in primary artwork slots if it cuts off titles/faces; keep `1:1` framing clean.
- Don't expose raw filenames when valid metadata tags exist (except in Direct Folder Browser).
- Don't display lyrics or complex multi-step chrome on CarPlay templates (strictly `<= 3` levels deep).
- Don't revert to sky-blue Material-3 accents or put neon glow/text inside the AppIcon.
- Don't hardcode hex colors inside individual SwiftUI views when `OlienPalette` provides the token.

---

## 8. Responsive Behavior

| Surface / Class | Dimensions | Layout Strategy |
|-----------------|------------|-----------------|
| **iPhone 17 Pro (Primary Compact)** | `402×874pt` (`compact`) | Single-column track lists, 2-column album grid (`12pt` gap), `16pt` outer gutters, persistent Mini-Player above 5-tab bar, Dynamic Island top clearance. |
| **iPhone Compact Small** | `<390pt` width | Tighten horizontal padding to `12pt`, hide non-essential trailing metadata pills before truncating titles. |
| **iPhone Pro Max / Large** | `>=430pt` width | 2-column expanded album grid or 3-column compact artwork tiles; generous artwork size on Now Playing. |
| **iPad / Regular Width** | `>=768pt` width | 3–5 column album grid; split-safe navigation; floating centered Now Playing modal sheets. |
| **CarPlay Audio** | Vehicle head unit | Native `CPTabBarTemplate`, `CPListTemplate`, `CPNowPlayingTemplate` ONLY. Max `3` levels deep, zero lyrics, bold high-contrast artwork & concise titles, Offline tab always reachable. |

### Collapsing Strategy
- Persistent Mini-Player remains anchored above the tab bar across all mobile library tabs.
- Search pill collapses to full-width inside sheet/overlay on compact iPhone, expanding cleanly on regular width.
- Album/Artist action pills wrap horizontally via scrollable pill row rather than squeezing labels vertically.

---

## 9. Agent Prompt Guide

### Quick Color Reference
- Canvas: `#121212` (`OlienPalette.background`)
- Card / Row: `#181818` (`OlienPalette.surface`)
- Interactive Pill: `#1F1F1F` (`OlienPalette.pillContainer`)
- Elevated Card: `#252525` (`OlienPalette.surfaceElevated`)
- Primary Text: `#FFFFFF` (`OlienPalette.textPrimary`)
- Secondary Text: `#B3B3B3` (`OlienPalette.textSecondary`)
- Brand Accent: `#1ED760` (`OlienPalette.primaryAccent` / `quickActionFill`)
- On-Green Ink: `#000000` (`OlienPalette.quickActionForeground`)
- Error / Settings: `#F3727F` (`OlienPalette.settingsAccent`)
- Warning: `#FFA42B` (`OlienPalette.semanticWarning`)
- AppIcon Cream: `#F6F2E9` (`OlienPalette.iconCreamBackground`)

### Example SwiftUI Component Prompts
- **Dark Album Card**: "`OlienPalette.surface` (`#181818`) background, `OlienRadius.card` (`8pt`) continuous corner radius, `1:1` non-cropped artwork with `OlienRadius.small` (`6pt`). Title `.subheadline.bold()` in `OlienPalette.textPrimary`, subtitle `.caption` in `OlienPalette.textSecondary`. No harsh border."
- **Primary Play / Shuffle Pill**: "`OlienPalette.quickActionFill` (`#1ED760`) `Capsule()`, foreground `OlienPalette.quickActionForeground` (`#000000`), `.subheadline.bold()`, horizontal padding `20pt`, min height `44pt`."
- **Filter Chip (Inactive / Active)**: "Inactive: `OlienPalette.surface` (`#181818`) capsule, `#FFFFFF` text. Active: `OlienPalette.quickActionFill` (`#1ED760`) capsule, `#000000` bold text."
- **Circular Play Button**: "`Circle()` filled with `#1ED760`, `#000000` SF Symbol `play.fill`, `44×44pt` minimum tap target (`64×64pt` on Now Playing)."
- **Floating Mini-Player**: "`#181818` (or subtle artwork-tinted dark) container, `14pt` continuous radius, `1:1` `44×44pt` album cover, `.subheadline.bold()` title + `.caption` artist, circular play/pause + favorite icon, hairline `#1ED760` progress bar, heavy shadow `Color.black.opacity(0.50)` radius `16` y `6`."

### AppIcon & Branding Checklist (for `@branding-r2`)
1. Exact product name everywhere in UI/metadata: **`Olein Player`** (`O-l-e-i-n`).
2. Keep `PRODUCT_BUNDLE_IDENTIFIER` unchanged (`com.olien.player`) so updates preserve the local library database & Keychain credentials.
3. AppIcon canvas: flat warm off-white **`#F6F2E9`**, centered minimalist panda head in **`#181818`**, clean safe margin inside iOS squircle mask, no text, no neon/clutter.
4. Export `icon-1024.png` as **1024×1024 RGB (no alpha channel / no transparency)** + matching `LaunchLogo` assets.

### Iteration Checklist
1. Verify dark surfaces layer cleanly (`#121212` → `#181818` → `#1F1F1F` → `#252525`).
2. Confirm `#1ED760` is strictly functional with `#000000` text on filled green buttons.
3. Check all album art maintains `1:1` non-cropped aspect ratio.
4. Check Traditional Chinese / Japanese / Korean metadata wraps cleanly with no clipped descenders or tight negative tracking.
5. Check bottom inset clearance above Mini-Player + 5-tab bar on iPhone 17 Pro.
