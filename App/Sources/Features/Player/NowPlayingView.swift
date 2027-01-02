import AudioEngine
import Core
import Indexer
import RemoteProviders
import SwiftUI
import UIKit

/// Configurable actions in the Now Playing bottom action row (kept public for compatibility).
public enum NowPlayingAction: String, CaseIterable, Identifiable, Codable, Sendable {
    case shuffle
    case favorite
    case lyrics
    case sleepTimer
    case equalizer
    case repeatMode

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .shuffle: return "隨機播放"
        case .favorite: return "最愛"
        case .lyrics: return "歌詞"
        case .sleepTimer: return "睡眠計時"
        case .equalizer: return "等化器"
        case .repeatMode: return "重複"
        }
    }

    public var systemImage: String {
        switch self {
        case .shuffle: return "shuffle"
        case .favorite: return "heart"
        case .lyrics: return "text.bubble"
        case .sleepTimer: return "moon"
        case .equalizer: return "sparkles"
        case .repeatMode: return "repeat"
        }
    }
}

/// Full-screen Olein-inspired Now Playing screen with warm artwork-derived gradient,
/// queue pill, full-width rounded artwork (tap to flip to lyrics, swipe to skip),
/// draggable seek bar with buffered portion, three-slot time + playback speed row,
/// centered metadata + subtle quality pill + NAS waking badge, circular play/pause + prev/next,
/// and 6-icon bottom row (shuffle, heart, lyrics, sleep timer, DSP/EQ sparkles, repeat).
public struct NowPlayingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env: AppEnvironment?

    @Bindable public var engine: AudioPlayerEngine
    public var themeEngine: OleinThemeEngine
    public var sourceProtocolLabel: String?
    public var castDeviceName: String?
    public var bufferProgress: Double
    public var isWakingNAS: Bool
    public var lyrics: ParsedLyrics?
    public var isLoadingLyrics: Bool
    public var artworkURLProvider: (@Sendable (Track) -> URL?)?
    public var onToggleFavorite: ((Track) -> Void)?
    public var onToggleOfflineCache: ((Track) -> Void)?
    public var onSelectAlbum: ((Track) -> Void)?
    public var onSelectArtist: ((Track) -> Void)?
    public var onTapCast: (() -> Void)?

    @State private var isShowingLyricsOverlay = false
    @State private var isShowingQueueSheet = false
    @State private var isShowingLyricsSheet = false
    @State private var isShowingEQSheet = false
    @State private var isShowingSleepTimerSheet = false
    @State private var isShowingPlaylistSheet = false
    @State private var isShowingQueuePlaylistSheet = false

    @State private var artworkDragOffset: CGFloat = 0
    @State private var isScrubbing = false
    @State private var scrubTime: TimeInterval = 0
    @State private var highResArtwork: UIImage?
    @State private var warmPalette: PlayerWarmPalette = .default
    @State private var optimisticFavorite: Bool?
    @State private var sleepTimer = SleepTimerController()
    @State private var resolvedLyrics: ParsedLyrics?
    @State private var isResolvingLyrics = false
    @State private var shuffleFeedbackMessage: String?
    @State private var shuffleFeedbackTask: Task<Void, Never>?

    private static let speedSteps: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    public init(
        engine: AudioPlayerEngine,
        themeEngine: OleinThemeEngine,
        sourceProtocolLabel: String? = nil,
        castDeviceName: String? = nil,
        bufferProgress: Double = 0,
        isWakingNAS: Bool = false,
        lyrics: ParsedLyrics? = nil,
        isLoadingLyrics: Bool = false,
        artworkURLProvider: (@Sendable (Track) -> URL?)? = nil,
        onToggleFavorite: ((Track) -> Void)? = nil,
        onToggleOfflineCache: ((Track) -> Void)? = nil,
        onSelectAlbum: ((Track) -> Void)? = nil,
        onSelectArtist: ((Track) -> Void)? = nil,
        onTapCast: (() -> Void)? = nil
    ) {
        self.engine = engine
        self.themeEngine = themeEngine
        self.sourceProtocolLabel = sourceProtocolLabel
        self.castDeviceName = castDeviceName
        self.bufferProgress = bufferProgress
        self.isWakingNAS = isWakingNAS
        self.lyrics = lyrics
        self.isLoadingLyrics = isLoadingLyrics
        self.artworkURLProvider = artworkURLProvider
        self.onToggleFavorite = onToggleFavorite
        self.onToggleOfflineCache = onToggleOfflineCache
        self.onSelectAlbum = onSelectAlbum
        self.onSelectArtist = onSelectArtist
        self.onTapCast = onTapCast
    }

    private var artworkTaskKey: String {
        guard let track = engine.currentTrack else { return "none" }
        let hash = env?.effectiveArtworkHash(for: track) ?? track.artworkHash
        let refreshVersion = ArtworkRefreshCenter.shared.version(for: hash)
        return "\(track.id.uuidString)_\(refreshVersion)"
    }

    private var displayedElapsed: TimeInterval {
        isScrubbing ? scrubTime : engine.elapsedTime
    }

    private var effectiveBufferProgress: Double {
        min(max(max(bufferProgress, engine.bufferProgress), 0), 1)
    }

    private var effectiveLyrics: ParsedLyrics? {
        lyrics ?? resolvedLyrics
    }

    private var effectiveLoadingLyrics: Bool {
        isLoadingLyrics || isResolvingLyrics
    }

    private var isPlayingOrBuffering: Bool {
        if engine.isCastActive {
            return engine.isCastPlaying
        }
        return engine.playbackState == .playing || engine.playbackState == .buffering
    }

    private var showWakingNASBadge: Bool {
        isWakingNAS || engine.playbackState == .loading
    }

    private func isFavorite(for track: Track) -> Bool {
        optimisticFavorite ?? track.isFavorite
    }

    public var body: some View {
        GeometryReader { geometry in
            let safeWidth = geometry.size.width
            let safeHeight = geometry.size.height
            let isCompactHeight = safeHeight < 700
            let horizontalMargin: CGFloat = 16
            let maxArtByWidth = max(180, safeWidth - (horizontalMargin * 2))
            let maxArtByHeight = max(180, safeHeight * (isCompactHeight ? 0.36 : 0.41))
            let artworkSize = min(maxArtByWidth, maxArtByHeight)
            let playButtonSize: CGFloat = isCompactHeight ? 66 : 74
            let sectionSpacing: CGFloat = isCompactHeight ? 10 : 14

            ZStack {
                warmPalette.backgroundGradient
                    .ignoresSafeArea()

                VStack(spacing: sectionSpacing) {
                    topBar

                    if let track = engine.currentTrack {
                        Spacer(minLength: 0)

                        artworkOrLyricsFlipCard(for: track, size: artworkSize)

                        Spacer(minLength: 0)

                        seekBarSection

                        metadataSection(for: track, isCompact: isCompactHeight)

                        Spacer(minLength: 0)

                        transportControls(playSize: playButtonSize)

                        if let shuffleFeedbackMessage {
                            Text(shuffleFeedbackMessage)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(warmPalette.surfacePill.swiftUIColor)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(warmPalette.inkPrimary.swiftUIColor.opacity(0.92), in: Capsule())
                                .transition(.opacity.combined(with: .scale(scale: 0.95)))
                        }

                        bottomIconRow(for: track)
                            .padding(.top, isCompactHeight ? 6 : 12)
                            .padding(.bottom, isCompactHeight ? 18 : 34)
                    } else {
                        Spacer()
                        ContentUnavailableView {
                            Label("目前沒有播放內容", systemImage: "music.note")
                                .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                        } description: {
                            Text("請從媒體庫選擇歌曲或專輯開始播放。")
                                .foregroundStyle(warmPalette.inkSecondary.swiftUIColor)
                        }
                        Spacer()
                    }
                }
                .padding(.horizontal, horizontalMargin)
                .padding(.top, 8)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .preferredColorScheme(.light)
        .task(id: artworkTaskKey) {
            optimisticFavorite = nil
            await loadArtworkAndPalette()
            await loadLyricsIfNeeded()
        }
        .onChange(of: engine.currentTrack?.id) { oldID, newID in
            sleepTimer.handleTrackDidChange(oldID: oldID, newID: newID, engine: engine)
        }
        .onDisappear {
            shuffleFeedbackTask?.cancel()
        }
        .sheet(isPresented: $isShowingQueueSheet) {
            QueueSheet(
                engine: engine,
                themeEngine: themeEngine,
                artworkURLProvider: artworkURLProvider,
                warmPalette: warmPalette
            )
        }
        .sheet(isPresented: $isShowingLyricsSheet) {
            LyricsView(
                engine: engine,
                themeEngine: themeEngine,
                lyrics: effectiveLyrics,
                isLoading: effectiveLoadingLyrics,
                isEmbeddedOverlay: false,
                warmPalette: warmPalette
            )
        }
        .sheet(isPresented: $isShowingEQSheet) {
            EQSheet(
                engine: engine,
                themeEngine: themeEngine,
                warmPalette: warmPalette
            )
        }
        .sheet(isPresented: $isShowingSleepTimerSheet) {
            SleepTimerSheet(
                controller: sleepTimer,
                engine: engine,
                palette: warmPalette
            )
        }
        .sheet(isPresented: $isShowingPlaylistSheet) {
            if let track = engine.currentTrack {
                PlaylistPickerSheet(
                    track: track,
                    queueTracks: [],
                    artworkURLProvider: artworkURLProvider
                )
            }
        }
        .sheet(isPresented: $isShowingQueuePlaylistSheet) {
            let queueTracks = engine.queue.items.map(\.track)
            if !queueTracks.isEmpty {
                BatchAddToPlaylistSheet(
                    target: PlaylistBatchTarget(
                        title: "目前播放佇列",
                        subtitle: "\(queueTracks.count) 首歌曲",
                        tracks: queueTracks,
                        suggestedPlaylistName: nil,
                        artworkHash: engine.currentTrack?.artworkHash
                    )
                )
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                    .frame(width: 38, height: 38)
                    .background(warmPalette.surfacePill.swiftUIColor)
                    .clipShape(Circle())
            }
            .accessibilityLabel("關閉正在播放")

            Button {
                isShowingQueueSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.line.first.and.arrowtriangle.forward")
                        .font(.system(size: 13, weight: .semibold))
                    Text(queuePillText)
                        .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                .padding(.horizontal, 14)
                .frame(height: 38)
                .background(warmPalette.surfacePill.swiftUIColor)
                .clipShape(Capsule())
            }
            .accessibilityLabel("開啟播放佇列：\(queuePillText)")

            Spacer(minLength: 4)

            if let onTapCast {
                Button {
                    onTapCast()
                } label: {
                    GoogleCastIcon(isActive: engine.isCastActive, size: 20)
                        .foregroundStyle(
                            engine.isCastActive
                                ? warmPalette.accent.swiftUIColor
                                : warmPalette.inkPrimary.swiftUIColor
                        )
                        .frame(width: 38, height: 38)
                        .background(warmPalette.surfacePill.swiftUIColor)
                        .clipShape(Circle())
                }
                .accessibilityLabel("Chromecast 投放")
            }

            AirPlayRoutePickerView(
                tintColor: UIColor(warmPalette.inkPrimary.swiftUIColor),
                activeTintColor: UIColor(warmPalette.accent.swiftUIColor)
            )
            .frame(width: 38, height: 38)
            .background(warmPalette.surfacePill.swiftUIColor)
            .clipShape(Circle())
            .accessibilityLabel("AirPlay 音訊輸出")

            overflowMenu
        }
    }

    private var queuePillText: String {
        let count = engine.queue.count
        guard count > 0, let index = engine.queue.currentIndex else {
            return "正在播放"
        }
        return "正在播放 \(index + 1) / \(count)"
    }

    private var overflowMenu: some View {
        Menu {
            if let track = engine.currentTrack {
                if let onSelectAlbum {
                    Button {
                        onSelectAlbum(track)
                    } label: {
                        Label("前往專輯", systemImage: "square.stack")
                    }
                }
                if let onSelectArtist {
                    Button {
                        onSelectArtist(track)
                    } label: {
                        Label("前往演出者", systemImage: "music.mic")
                    }
                }
                Button {
                    handleToggleFavorite(for: track)
                } label: {
                    let fav = isFavorite(for: track)
                    Label(
                        fav ? "取消最愛" : "加入最愛",
                        systemImage: fav ? "heart.slash" : "heart"
                    )
                }
                Button {
                    isShowingPlaylistSheet = true
                } label: {
                    Label("加入播放清單（此曲目）", systemImage: "text.badge.plus")
                }
                if let onToggleOfflineCache {
                    Button {
                        onToggleOfflineCache(track)
                    } label: {
                        Label(
                            track.isOfflineAvailable ? "移除離線快取" : "快取供離線播放",
                            systemImage: track.isOfflineAvailable ? "trash" : "arrow.down.circle"
                        )
                    }
                }
            }

            Divider()

            Button {
                isShowingQueueSheet = true
            } label: {
                Label("檢視播放佇列", systemImage: "list.bullet")
            }
            if engine.queue.count > 1 {
                Button {
                    isShowingQueuePlaylistSheet = true
                } label: {
                    Label("將佇列存為播放清單（\(engine.queue.count) 首）", systemImage: "square.stack.3d.up")
                }
            }
            Button {
                isShowingLyricsSheet = true
            } label: {
                Label("全螢幕歌詞", systemImage: "text.bubble")
            }
            Button {
                isShowingSleepTimerSheet = true
            } label: {
                Label("睡眠計時器", systemImage: "moon")
            }
            Button {
                isShowingEQSheet = true
            } label: {
                Label("等化器與 DSP", systemImage: "sparkles")
            }
        } label: {
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(90))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                .frame(width: 38, height: 38)
                .background(warmPalette.surfacePill.swiftUIColor)
                .clipShape(Circle())
        }
        .accessibilityLabel("更多選項")
    }

    // MARK: - Artwork / Lyrics Flip Card

    private func artworkOrLyricsFlipCard(for track: Track, size: CGFloat) -> some View {
        ZStack {
            // Front: Square Rounded Artwork (preserves aspect ratio without cropping)
            Group {
                if let highResArtwork {
                    ZStack {
                        warmPalette.surfacePill.swiftUIColor.opacity(0.55)
                        Image(uiImage: highResArtwork)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    PlayerArtworkThumbnail(
                        track: track,
                        artworkURL: artworkURLProvider?(track),
                        size: size,
                        cornerRadius: 20
                    )
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: warmPalette.accent.swiftUIColor.opacity(0.22), radius: 18, x: 0, y: 10)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .onTapGesture {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                    isShowingLyricsOverlay = true
                }
            }
            .opacity(isShowingLyricsOverlay ? 0 : 1)
            .allowsHitTesting(!isShowingLyricsOverlay)
            .rotation3DEffect(
                .degrees(isShowingLyricsOverlay ? 180 : 0),
                axis: (x: 0, y: 1, z: 0),
                perspective: 0.6
            )

            // Back: Embedded Synced Lyrics
            ZStack(alignment: .topTrailing) {
                LyricsView(
                    engine: engine,
                    themeEngine: themeEngine,
                    lyrics: effectiveLyrics,
                    isLoading: effectiveLoadingLyrics,
                    isEmbeddedOverlay: true,
                    warmPalette: warmPalette
                )

                Button {
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                        isShowingLyricsOverlay = false
                    }
                } label: {
                    Label("封面", systemImage: "photo")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(warmPalette.backgroundTop.swiftUIColor.opacity(0.9))
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
                }
                .buttonStyle(.plain)
                .padding(12)
                .accessibilityLabel("翻回專輯封面")
            }
            .frame(width: size, height: size)
            .background(warmPalette.surfacePill.swiftUIColor.opacity(0.94))
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(warmPalette.accent.swiftUIColor.opacity(0.18), lineWidth: 1)
            )
            .opacity(isShowingLyricsOverlay ? 1 : 0)
            .allowsHitTesting(isShowingLyricsOverlay)
            .rotation3DEffect(
                .degrees(isShowingLyricsOverlay ? 0 : -180),
                axis: (x: 0, y: 1, z: 0),
                perspective: 0.6
            )
        }
        .offset(x: isShowingLyricsOverlay ? 0 : artworkDragOffset)
        .gesture(
            DragGesture(minimumDistance: 24)
                .onChanged { value in
                    guard !isShowingLyricsOverlay else { return }
                    if abs(value.translation.width) > abs(value.translation.height) {
                        artworkDragOffset = value.translation.width * 0.35
                    }
                }
                .onEnded { value in
                    guard !isShowingLyricsOverlay else { return }
                    let dx = value.translation.width
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                        artworkDragOffset = 0
                    }
                    if dx < -70 {
                        Task { await engine.skipToNext() }
                    } else if dx > 70 {
                        Task { await engine.skipToPrevious() }
                    }
                }
        )
        .accessibilityHint("點按翻轉檢視歌詞，左右滑動切換曲目。")
    }

    // MARK: - Seek Bar & Three-Slot Time / Speed Row

    private var seekBarSection: some View {
        VStack(spacing: 10) {
            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                let duration = max(engine.duration, 0.001)
                let playedRatio = min(max(displayedElapsed / duration, 0), 1)
                let bufferedRatio = min(max(effectiveBufferProgress, playedRatio), 1)
                let thumbWidth: CGFloat = isScrubbing ? 6 : 4
                let thumbHeight: CGFloat = isScrubbing ? 24 : 20

                ZStack(alignment: .leading) {
                    // Unplayed track
                    Capsule()
                        .fill(warmPalette.accentMuted.swiftUIColor)
                        .frame(height: 6)

                    // Buffered track
                    Capsule()
                        .fill(warmPalette.accentBuffered.swiftUIColor)
                        .frame(width: width * bufferedRatio, height: 6)

                    // Played track
                    Capsule()
                        .fill(warmPalette.accent.swiftUIColor)
                        .frame(width: max(4, width * playedRatio), height: 6)

                    // Vertical pill thumb (Olein style)
                    Capsule()
                        .fill(warmPalette.accent.swiftUIColor)
                        .frame(width: thumbWidth, height: thumbHeight)
                        .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                        .offset(x: min(max(width * playedRatio - (thumbWidth / 2), 0), width - thumbWidth))
                }
                .frame(height: 26)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isScrubbing = true
                            let ratio = min(max(value.location.x / width, 0), 1)
                            scrubTime = ratio * engine.duration
                        }
                        .onEnded { value in
                            let ratio = min(max(value.location.x / width, 0), 1)
                            let target = ratio * engine.duration
                            isScrubbing = false
                            Task { await engine.seek(to: target) }
                        }
                )
            }
            .frame(height: 26)
            .accessibilityElement()
            .accessibilityLabel("播放進度")
            .accessibilityValue("\(PlayerTimeFormatter.formatTimestamp(displayedElapsed)) / \(PlayerTimeFormatter.formatTimestamp(engine.duration))")

            // Three-slot row: elapsed | tappable playback speed pill | total
            HStack {
                Text(PlayerTimeFormatter.formatTimestamp(displayedElapsed))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(warmPalette.surfacePill.swiftUIColor)
                    .clipShape(Capsule())

                Spacer()

                Button {
                    cyclePlaybackSpeed()
                } label: {
                    Text("播放速度：\(formattedSpeed(engine.playbackRate))")
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(warmPalette.surfacePill.swiftUIColor)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切換播放速度，目前 \(formattedSpeed(engine.playbackRate))")

                Spacer()

                Text(PlayerTimeFormatter.formatTimestamp(engine.duration))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(warmPalette.surfacePill.swiftUIColor)
                    .clipShape(Capsule())
            }
        }
    }

    // MARK: - Title / Album / Artist / Quality Pill

    private func metadataSection(for track: Track, isCompact: Bool) -> some View {
        VStack(spacing: isCompact ? 5 : 8) {
            Text(TrackDisplayHelper.displayTitle(for: track))
                .font(.system(size: isCompact ? 21 : 25, weight: .bold))
                .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            if let album = TrackDisplayHelper.displayAlbum(for: track) {
                Button {
                    onSelectAlbum?(track)
                } label: {
                    HStack(spacing: 3) {
                        Text(album)
                            .font(.system(size: isCompact ? 15 : 17, weight: .regular))
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                        if onSelectAlbum != nil {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .opacity(0.55)
                        }
                    }
                    .foregroundStyle(warmPalette.inkSecondary.swiftUIColor)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(onSelectAlbum == nil)
                .accessibilityLabel("前往專輯：\(album)")
            }

            Button {
                onSelectArtist?(track)
            } label: {
                HStack(spacing: 3) {
                    Text(TrackDisplayHelper.displayArtist(for: track))
                        .font(.system(size: isCompact ? 14 : 16, weight: .medium))
                        .lineLimit(1)
                    if onSelectArtist != nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .opacity(0.5)
                    }
                }
                .foregroundStyle(warmPalette.inkPrimary.swiftUIColor.opacity(0.86))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onSelectArtist == nil)
            .accessibilityLabel("前往演出者：\(TrackDisplayHelper.displayArtist(for: track))")

            HStack(spacing: 8) {
                // Subtle audio quality / cast pill
                HStack(spacing: 5) {
                    if engine.isCastActive, let castDeviceName, !castDeviceName.isEmpty {
                        GoogleCastIcon(isActive: true, size: 14, lineWidth: 1.35)
                        Text("投放至 \(castDeviceName)")
                    } else {
                        Text(qualityPillText(for: track))
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(warmPalette.inkSecondary.swiftUIColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(warmPalette.surfacePill.swiftUIColor.opacity(0.85))
                .clipShape(Capsule())

                Button {
                    isShowingPlaylistSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("播放清單")
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(warmPalette.surfacePill.swiftUIColor.opacity(0.95))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("加入播放清單或匯出")

                if showWakingNASBadge {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(warmPalette.accent.swiftUIColor)
                        Text("喚醒 NAS…")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(warmPalette.accent.swiftUIColor)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(warmPalette.surfacePill.swiftUIColor)
                    .clipShape(Capsule())
                    .transition(.opacity)
                }
            }
            .padding(.top, 2)

            if case let .error(message) = engine.playbackState {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                    Text("播放失敗：\(message)")
                        .font(.caption.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.red)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 4)
            }
        }
    }

    private func qualityPillText(for track: Track) -> String {
        if let sourceProtocolLabel, !sourceProtocolLabel.isEmpty {
            return "\(track.formattedQualityBadge) • \(sourceProtocolLabel)"
        }
        return track.formattedQualityBadge
    }

    // MARK: - Transport Controls

    private func transportControls(playSize: CGFloat) -> some View {
        HStack(spacing: 0) {
            Spacer()

            Button {
                Task { await engine.skipToPrevious() }
            } label: {
                Image(systemName: "backward.end")
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(warmPalette.accent.swiftUIColor)
                    .frame(width: 56, height: 56)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一首")

            Spacer()

            Button {
                engine.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(warmPalette.accent.swiftUIColor)
                        .frame(width: playSize, height: playSize)
                        .shadow(color: warmPalette.accent.swiftUIColor.opacity(0.28), radius: 12, y: 6)

                    Image(systemName: isPlayingOrBuffering ? "pause" : "play")
                        .font(.system(size: playSize * 0.36, weight: .semibold))
                        .foregroundStyle(warmPalette.inkPrimary.swiftUIColor)
                        .offset(x: isPlayingOrBuffering ? 0 : 2)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlayingOrBuffering ? "暫停" : "播放")

            Spacer()

            Button {
                Task { await engine.skipToNext() }
            } label: {
                Image(systemName: "forward.end")
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(warmPalette.accent.swiftUIColor)
                    .frame(width: 56, height: 56)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("下一首")

            Spacer()
        }
    }

    // MARK: - Bottom 6-Icon Row

    private func bottomIconRow(for track: Track) -> some View {
        HStack(spacing: 0) {
            // 1. Shuffle (off -> queue -> smart -> off)
            Button {
                handleCycleShuffle()
            } label: {
                let shuffleMode = engine.queue.shuffleMode
                let isActive = shuffleMode != .off
                Group {
                    if shuffleMode == .smart {
                        HStack(spacing: 1) {
                            Image(systemName: "shuffle")
                                .font(.system(size: 15, weight: .semibold))
                            Image(systemName: "sparkle")
                                .font(.system(size: 9.5, weight: .bold))
                                .offset(y: -4)
                        }
                        .padding(.horizontal, 5)
                    } else {
                        Image(systemName: "shuffle")
                            .font(.system(size: 18, weight: .semibold))
                    }
                }
                .foregroundStyle(
                    isActive
                        ? warmPalette.surfacePill.swiftUIColor
                        : warmPalette.inkPrimary.swiftUIColor
                )
                .frame(minWidth: shuffleMode == .smart ? 40 : 34, minHeight: 34)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isActive ? warmPalette.inkPrimary.swiftUIColor : Color.clear)
                )
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(shuffleAccessibilityLabel(for: engine.queue.shuffleMode))

            // 2. Favorite Heart
            Button {
                handleToggleFavorite(for: track)
            } label: {
                let fav = isFavorite(for: track)
                bottomIconLabel(
                    systemName: fav ? "heart.fill" : "heart",
                    isActive: fav,
                    badge: nil
                )
            }
            .accessibilityLabel(isFavorite(for: track) ? "取消最愛" : "加入最愛")

            // 3. Lyrics
            Button {
                isShowingLyricsSheet = true
            } label: {
                bottomIconLabel(
                    systemName: isShowingLyricsOverlay ? "text.bubble.fill" : "text.bubble",
                    isActive: isShowingLyricsOverlay,
                    badge: nil
                )
            }
            .accessibilityLabel("開啟歌詞")

            // 4. Sleep Timer
            Button {
                isShowingSleepTimerSheet = true
            } label: {
                bottomIconLabel(
                    systemName: sleepTimer.isActive ? "moon.fill" : "moon",
                    isActive: sleepTimer.isActive,
                    badge: sleepTimer.badgeText
                )
            }
            .accessibilityLabel("睡眠計時器")

            // 5. DSP / EQ Sparkles
            Button {
                isShowingEQSheet = true
            } label: {
                bottomIconLabel(
                    systemName: "sparkles",
                    isActive: engine.equalizer.isEnabled || engine.replayGainConfig.mode != .off,
                    badge: nil
                )
            }
            .accessibilityLabel("等化器與 DSP")

            // 6. Repeat (off / all / one)
            Button {
                engine.queue.cycleRepeatMode()
            } label: {
                let repeatMode = engine.queue.repeatMode
                let icon = repeatMode == .one ? "repeat.1" : "repeat"
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(
                        repeatMode != .off
                            ? warmPalette.surfacePill.swiftUIColor
                            : warmPalette.inkPrimary.swiftUIColor
                    )
                    .frame(width: 34, height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(repeatMode != .off ? warmPalette.inkPrimary.swiftUIColor : Color.clear)
                    )
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("重複模式：\(engine.queue.repeatMode.rawValue)")
        }
        .buttonStyle(.plain)
    }

    private func bottomIconLabel(systemName: String, isActive: Bool, badge: String?) -> some View {
        VStack(spacing: 2) {
            Image(systemName: systemName)
                .font(.system(size: 20, weight: isActive ? .semibold : .regular))
                .foregroundStyle(
                    isActive
                        ? warmPalette.inkPrimary.swiftUIColor
                        : warmPalette.inkPrimary.swiftUIColor.opacity(0.86)
                )
            if let badge {
                Text(badge)
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundStyle(warmPalette.accent.swiftUIColor)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }

    // MARK: - Actions & Async Loaders

    private func shuffleAccessibilityLabel(for mode: ShuffleMode) -> String {
        switch mode {
        case .off: return "隨機播放：關閉"
        case .queue: return "隨機播放：目前佇列"
        case .smart: return "智慧隨機播放：依類似曲風或歌手"
        }
    }

    private func handleCycleShuffle() {
        Task {
            let result: (mode: ShuffleMode, addedCount: Int)
            if let env {
                result = await env.cycleShuffleModeWithSmartRecommendation()
            } else {
                let next = engine.queue.cycleShuffleMode()
                result = (next, 0)
            }

            let message: String
            switch result.mode {
            case .off:
                message = "已關閉隨機播放"
            case .queue:
                message = "隨機播放：目前佇列"
            case .smart:
                message = result.addedCount > 0
                    ? "智慧隨機播放：依類似曲風與歌手推薦（\(result.addedCount) 首）"
                    : "智慧隨機播放：依類似曲風與歌手"
            }
            showShuffleFeedback(message)
        }
    }

    private func showShuffleFeedback(_ message: String) {
        shuffleFeedbackTask?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            shuffleFeedbackMessage = message
        }
        shuffleFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                shuffleFeedbackMessage = nil
            }
        }
    }

    private func handleToggleFavorite(for track: Track) {
        let next = !isFavorite(for: track)
        optimisticFavorite = next
        if let onToggleFavorite {
            onToggleFavorite(track)
        } else if let env {
            Task {
                let saved = await env.toggleFavorite(for: track)
                optimisticFavorite = saved
            }
        }
    }

    private func cyclePlaybackSpeed() {
        let steps = Self.speedSteps
        let current = engine.playbackRate
        if let idx = steps.firstIndex(where: { abs($0 - current) < 0.01 }) {
            let next = steps[(idx + 1) % steps.count]
            engine.setPlaybackRate(next)
        } else {
            engine.setPlaybackRate(1.0)
        }
    }

    private func formattedSpeed(_ rate: Float) -> String {
        if abs(rate - rate.rounded()) < 0.001 {
            return String(format: "%.0fx", rate)
        }
        if abs((rate * 10) - (rate * 10).rounded()) < 0.001 {
            return String(format: "%.1fx", rate)
        }
        return String(format: "%.2fx", rate)
    }

    private func loadArtworkAndPalette() async {
        guard let track = engine.currentTrack else {
            highResArtwork = nil
            warmPalette = .default
            themeEngine.resetToDefault()
            return
        }

        let cacheKey = track.artworkHash ?? track.id.uuidString
        var url = artworkURLProvider?(track)
        if url == nil, let env {
            url = await env.artworkURL(for: track, size: .nowPlaying1000)
        }

        guard let url else {
            highResArtwork = nil
            withAnimation(.easeInOut(duration: OleinThemeEngine.transitionDuration)) {
                warmPalette = PlayerWarmPalette.fromThemeEngine(themeEngine)
            }
            return
        }

        let imageData = await Task.detached(priority: .userInitiated) {
            try? Data(contentsOf: url)
        }.value

        let image = imageData.flatMap { UIImage(data: $0) }
        let extractedWarm = await PlayerWarmPalette.extract(fromData: imageData)

        guard !Task.isCancelled else { return }
        highResArtwork = image
        withAnimation(.easeInOut(duration: OleinThemeEngine.transitionDuration)) {
            warmPalette = extractedWarm
        }
        themeEngine.updateTheme(from: image, cacheKey: cacheKey)
    }

    private func loadLyricsIfNeeded() async {
        guard lyrics == nil else { return }
        resolvedLyrics = nil
        guard let track = engine.currentTrack else { return }
        guard track.hasEmbeddedLyrics || track.sidecarLyricsPath != nil else { return }
        guard let env else { return }

        isResolvingLyrics = true
        defer { isResolvingLyrics = false }

        guard let provider = await env.makeProvider(for: track.serverID) else { return }
        let dirPath = (track.filePath as NSString).deletingLastPathComponent
        let entries = (try? await provider.listDirectory(path: dirPath)) ?? []
        let parsed = await LRCParser.resolveLyrics(
            audioPath: track.filePath,
            embeddedLyrics: nil,
            directoryEntries: entries,
            provider: provider
        )
        guard !Task.isCancelled else { return }
        resolvedLyrics = parsed
    }
}
