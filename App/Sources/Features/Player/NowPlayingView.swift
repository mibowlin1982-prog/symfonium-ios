import AudioEngine
import Core
import Indexer
import SwiftUI
import UIKit

/// Configurable actions in the Now Playing bottom action row.
public enum NowPlayingAction: String, CaseIterable, Identifiable, Codable, Sendable {
    case queue
    case lyrics
    case equalizer
    case offlineCache
    case favorite
    case sleepTimer

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .queue: return "Queue"
        case .lyrics: return "Lyrics"
        case .equalizer: return "EQ / DSP"
        case .offlineCache: return "Offline"
        case .favorite: return "Favorite"
        case .sleepTimer: return "Sleep Timer"
        }
    }

    public var systemImage: String {
        switch self {
        case .queue: return "list.bullet"
        case .lyrics: return "quote.bubble"
        case .equalizer: return "slider.vertical.3"
        case .offlineCache: return "arrow.down.circle"
        case .favorite: return "heart"
        case .sleepTimer: return "moon.zzz"
        }
    }
}

/// Full-screen Symfonium-inspired Now Playing screen with adaptive artwork gradients,
/// audio quality pill, live buffer/NAS waking indicator, swipe-to-skip artwork,
/// tap-to-toggle synced lyrics overlay, AirPlay/Cast output, and configurable action row.
public struct NowPlayingView: View {
    @Environment(\.dismiss) private var dismiss

    @Bindable public var engine: AudioPlayerEngine
    public var themeEngine: SymfoniumThemeEngine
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
    @State private var isShowingActionConfigSheet = false

    @State private var artworkDragOffset: CGFloat = 0
    @State private var isScrubbing = false
    @State private var scrubTime: TimeInterval = 0
    @State private var highResArtwork: UIImage?

    @State private var sleepTimerRemaining: TimeInterval?
    @State private var sleepTimerTask: Task<Void, Never>?
    @State private var sleepAfterCurrentTrack = false

    @AppStorage("symfonium.nowplaying.enabledActions.v1")
    private var enabledActionsStorage: String = NowPlayingAction.allCases.map(\.rawValue).joined(separator: ",")

    public init(
        engine: AudioPlayerEngine,
        themeEngine: SymfoniumThemeEngine,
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

    private var enabledActions: [NowPlayingAction] {
        let parsed = enabledActionsStorage
            .split(separator: ",")
            .compactMap { NowPlayingAction(rawValue: String($0)) }
        return parsed.isEmpty ? NowPlayingAction.allCases : parsed
    }

    private var displayedElapsed: TimeInterval {
        isScrubbing ? scrubTime : engine.elapsedTime
    }

    private var isPlayingOrBuffering: Bool {
        engine.playbackState == .playing || engine.playbackState == .buffering
    }

    private var showWakingNASBadge: Bool {
        isWakingNAS || engine.playbackState == .loading
    }

    public var body: some View {
        ZStack {
            themeEngine.backgroundGradient
                .ignoresSafeArea()

            VStack(spacing: 18) {
                topBar

                if let track = engine.currentTrack {
                    centerArtworkOrLyrics(for: track)
                    metadataAndQualitySection(for: track)
                    seekBarSection
                    transportControls
                    bottomActionRow(for: track)
                } else {
                    Spacer()
                    ContentUnavailableView(
                        "Nothing Playing",
                        systemImage: "music.note",
                        description: Text("Choose a track from your library to start playback.")
                    )
                    .foregroundStyle(themeEngine.foregroundPrimary)
                    Spacer()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .preferredColorScheme(.dark)
        .task(id: engine.currentTrack?.id) {
            await loadHighResArtworkAndTheme()
        }
        .onChange(of: engine.currentTrack?.id) { oldID, newID in
            if sleepAfterCurrentTrack, oldID != nil, oldID != newID {
                sleepAfterCurrentTrack = false
                sleepTimerRemaining = nil
                engine.pause()
            }
        }
        .sheet(isPresented: $isShowingQueueSheet) {
            QueueSheet(
                engine: engine,
                themeEngine: themeEngine,
                artworkURLProvider: artworkURLProvider
            )
        }
        .sheet(isPresented: $isShowingLyricsSheet) {
            LyricsView(
                engine: engine,
                themeEngine: themeEngine,
                lyrics: lyrics,
                isLoading: isLoadingLyrics,
                isEmbeddedOverlay: false
            )
        }
        .sheet(isPresented: $isShowingEQSheet) {
            EQSheet(engine: engine, themeEngine: themeEngine)
        }
        .sheet(isPresented: $isShowingActionConfigSheet) {
            actionConfigurationSheet
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(themeEngine.foregroundPrimary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss Now Playing")

            Spacer()

            VStack(spacing: 2) {
                Text(queueContextLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(themeEngine.foregroundSecondary)
                    .textCase(.uppercase)
                    .lineLimit(1)

                if let album = engine.currentTrack?.albumTitle, !album.isEmpty {
                    Text(album)
                        .font(.caption2)
                        .foregroundStyle(themeEngine.foregroundSecondary.opacity(0.85))
                        .lineLimit(1)
                }
            }

            Spacer()

            HStack(spacing: 8) {
                AirPlayRoutePickerView(tintColor: UIColor(themeEngine.foregroundPrimary))
                    .frame(width: 32, height: 32)
                    .accessibilityLabel("AirPlay Output")

                Button {
                    onTapCast?()
                } label: {
                    Image(systemName: engine.isCastActive ? "tv.badge.wifi.fill" : "tv.badge.wifi")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(
                            engine.isCastActive
                                ? themeEngine.surfaceAccentColor
                                : themeEngine.foregroundPrimary
                        )
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Chromecast Output")

                overflowMenu
            }
        }
    }

    private var queueContextLabel: String {
        if engine.isCastActive {
            return "Casting"
        }
        if engine.queue.isShuffled {
            return "Shuffled Queue"
        }
        return "Playing from Queue"
    }

    private var overflowMenu: some View {
        Menu {
            if let track = engine.currentTrack {
                if let onSelectAlbum {
                    Button {
                        onSelectAlbum(track)
                    } label: {
                        Label("Go to Album", systemImage: "square.stack")
                    }
                }
                if let onSelectArtist {
                    Button {
                        onSelectArtist(track)
                    } label: {
                        Label("Go to Artist", systemImage: "music.mic")
                    }
                }
                Button {
                    onToggleFavorite?(track)
                } label: {
                    Label(
                        track.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                        systemImage: track.isFavorite ? "heart.slash" : "heart"
                    )
                }
                Button {
                    onToggleOfflineCache?(track)
                } label: {
                    Label(
                        track.isOfflineAvailable ? "Remove Offline Cache" : "Cache Offline",
                        systemImage: track.isOfflineAvailable ? "trash" : "arrow.down.circle"
                    )
                }
            }

            Divider()

            Button {
                isShowingActionConfigSheet = true
            } label: {
                Label("Customize Action Row", systemImage: "slider.horizontal.3")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(themeEngine.foregroundPrimary)
                .frame(width: 32, height: 32)
        }
        .accessibilityLabel("More Options")
    }

    // MARK: - Center Album Art / Lyrics Overlay

    @ViewBuilder
    private func centerArtworkOrLyrics(for track: Track) -> some View {
        ZStack {
            if isShowingLyricsOverlay {
                LyricsView(
                    engine: engine,
                    themeEngine: themeEngine,
                    lyrics: lyrics,
                    isLoading: isLoadingLyrics,
                    isEmbeddedOverlay: true
                )
                .background(Color.black.opacity(0.35))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )
                .transition(.opacity)
            } else {
                Group {
                    if let highResArtwork {
                        Image(uiImage: highResArtwork)
                            .resizable()
                            .scaledToFill()
                    } else {
                        PlayerArtworkThumbnail(
                            track: track,
                            artworkURL: artworkURLProvider?(track),
                            size: 320,
                            cornerRadius: 20
                        )
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 24, x: 0, y: 14)
                .offset(x: artworkDragOffset)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: 360, maxHeight: 360)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.25)) {
                isShowingLyricsOverlay.toggle()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 24)
                .onChanged { value in
                    guard !isShowingLyricsOverlay else { return }
                    if abs(value.translation.width) > abs(value.translation.height) {
                        artworkDragOffset = value.translation.width * 0.4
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
        .accessibilityHint("Tap to toggle synced lyrics overlay. Swipe left or right to skip tracks.")
    }

    // MARK: - Metadata & Audio Quality Pill

    @ViewBuilder
    private func metadataAndQualitySection(for track: Track) -> some View {
        VStack(spacing: 8) {
            Text(TrackDisplayHelper.displayTitle(for: track))
                .font(.title2.weight(.bold))
                .foregroundStyle(themeEngine.foregroundPrimary)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            HStack(spacing: 6) {
                Text(TrackDisplayHelper.displayArtist(for: track))
                if let album = track.albumTitle, !album.isEmpty {
                    Text("•")
                    Text(album)
                }
            }
            .font(.subheadline)
            .foregroundStyle(themeEngine.foregroundSecondary)
            .lineLimit(1)

            // Audio Quality / Cast Pill
            HStack(spacing: 6) {
                if engine.isCastActive, let castDeviceName, !castDeviceName.isEmpty {
                    Image(systemName: "tv.badge.wifi.fill")
                        .font(.caption2)
                    Text("Casting to \(castDeviceName)")
                } else {
                    Image(systemName: "hifispeaker.fill")
                        .font(.caption2)
                    Text(qualityPillText(for: track))
                }
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(themeEngine.pillBackgroundColor)
            .foregroundStyle(themeEngine.foregroundPrimary)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(themeEngine.surfaceAccentColor.opacity(0.35), lineWidth: 0.5)
            )
        }
        .padding(.top, 4)
    }

    private func qualityPillText(for track: Track) -> String {
        if let sourceProtocolLabel, !sourceProtocolLabel.isEmpty {
            return "\(track.formattedQualityBadge) • \(sourceProtocolLabel)"
        }
        return track.formattedQualityBadge
    }

    // MARK: - Seek Bar & Buffer / NAS Waking Indicator

    private var seekBarSection: some View {
        VStack(spacing: 8) {
            if showWakingNASBadge {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(themeEngine.surfaceAccentColor)
                    Text("Waking NAS...")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(themeEngine.foregroundPrimary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.12))
                .clipShape(Capsule())
                .transition(.opacity)
            }

            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                let duration = max(engine.duration, 0.001)
                let playedRatio = min(max(displayedElapsed / duration, 0), 1)
                let bufferedRatio = min(max(bufferProgress, playedRatio), 1)

                ZStack(alignment: .leading) {
                    // Track background
                    Capsule()
                        .fill(Color.white.opacity(0.18))
                        .frame(height: 5)

                    // Live buffer progress
                    Capsule()
                        .fill(Color.white.opacity(0.34))
                        .frame(width: width * bufferedRatio, height: 5)

                    // Played progress
                    Capsule()
                        .fill(themeEngine.surfaceAccentColor)
                        .frame(width: width * playedRatio, height: 5)

                    // Scrub thumb
                    Circle()
                        .fill(themeEngine.foregroundPrimary)
                        .frame(width: isScrubbing ? 16 : 12, height: isScrubbing ? 16 : 12)
                        .shadow(radius: 3)
                        .offset(x: min(max(width * playedRatio - 6, 0), width - 12))
                }
                .frame(height: 24)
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
                            Task {
                                await engine.seek(to: target)
                            }
                        }
                )
            }
            .frame(height: 24)
            .accessibilityElement()
            .accessibilityLabel("Playback Position")
            .accessibilityValue("\(PlayerTimeFormatter.formatTimestamp(displayedElapsed)) of \(PlayerTimeFormatter.formatTimestamp(engine.duration))")

            HStack {
                Text(PlayerTimeFormatter.formatTimestamp(displayedElapsed))
                Spacer()
                Text(PlayerTimeFormatter.formatRemaining(displayedElapsed, duration: engine.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(themeEngine.foregroundSecondary)
        }
    }

    // MARK: - Transport Controls

    private var transportControls: some View {
        HStack(spacing: 28) {
            Button {
                engine.queue.toggleShuffle()
            } label: {
                Image(systemName: "shuffle")
                    .font(.title3)
                    .foregroundStyle(
                        engine.queue.isShuffled
                            ? themeEngine.surfaceAccentColor
                            : themeEngine.foregroundSecondary
                    )
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel(engine.queue.isShuffled ? "Shuffle On" : "Shuffle Off")

            Button {
                Task { await engine.skipToPrevious() }
            } label: {
                Image(systemName: "backward.fill")
                    .font(.title)
                    .foregroundStyle(themeEngine.foregroundPrimary)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Previous Track")

            Button {
                engine.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(themeEngine.foregroundPrimary)
                        .frame(width: 68, height: 68)
                    Image(systemName: isPlayingOrBuffering ? "pause.fill" : "play.fill")
                        .font(.title.weight(.bold))
                        .foregroundStyle(themeEngine.primaryColor)
                        .offset(x: isPlayingOrBuffering ? 0 : 2)
                }
            }
            .accessibilityLabel(isPlayingOrBuffering ? "Pause" : "Play")

            Button {
                Task { await engine.skipToNext() }
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title)
                    .foregroundStyle(themeEngine.foregroundPrimary)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Next Track")

            Button {
                engine.queue.cycleRepeatMode()
            } label: {
                Image(systemName: engine.queue.repeatMode == .one ? "repeat.1" : "repeat")
                    .font(.title3)
                    .foregroundStyle(
                        engine.queue.repeatMode != .off
                            ? themeEngine.surfaceAccentColor
                            : themeEngine.foregroundSecondary
                    )
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel("Repeat Mode: \(engine.queue.repeatMode.rawValue)")
        }
    }

    // MARK: - Configurable Bottom Action Row

    @ViewBuilder
    private func bottomActionRow(for track: Track) -> some View {
        HStack(spacing: 0) {
            ForEach(enabledActions) { action in
                actionButton(for: action, track: track)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private func actionButton(for action: NowPlayingAction, track: Track) -> some View {
        switch action {
        case .queue:
            Button {
                isShowingQueueSheet = true
            } label: {
                actionLabel(icon: action.systemImage, title: action.title, isActive: false)
            }

        case .lyrics:
            Button {
                isShowingLyricsSheet = true
            } label: {
                actionLabel(icon: action.systemImage, title: action.title, isActive: isShowingLyricsOverlay)
            }

        case .equalizer:
            Button {
                isShowingEQSheet = true
            } label: {
                actionLabel(
                    icon: action.systemImage,
                    title: action.title,
                    isActive: engine.equalizer.isEnabled || engine.replayGainConfig.mode != .off
                )
            }

        case .offlineCache:
            Button {
                onToggleOfflineCache?(track)
            } label: {
                actionLabel(
                    icon: track.isOfflineAvailable ? "arrow.down.circle.fill" : action.systemImage,
                    title: track.isOfflineAvailable ? "Cached" : action.title,
                    isActive: track.isOfflineAvailable
                )
            }

        case .favorite:
            Button {
                onToggleFavorite?(track)
            } label: {
                actionLabel(
                    icon: track.isFavorite ? "heart.fill" : action.systemImage,
                    title: action.title,
                    isActive: track.isFavorite
                )
            }

        case .sleepTimer:
            Menu {
                Button("15 Minutes") { startSleepTimer(minutes: 15) }
                Button("30 Minutes") { startSleepTimer(minutes: 30) }
                Button("45 Minutes") { startSleepTimer(minutes: 45) }
                Button("60 Minutes") { startSleepTimer(minutes: 60) }
                Button("End of Current Track") {
                    cancelSleepTimer()
                    sleepAfterCurrentTrack = true
                    sleepTimerRemaining = max(1, engine.duration - engine.elapsedTime)
                }
                if sleepTimerRemaining != nil || sleepAfterCurrentTrack {
                    Divider()
                    Button("Cancel Sleep Timer", role: .destructive) {
                        cancelSleepTimer()
                    }
                }
            } label: {
                let timerTitle = sleepTimerRemaining.map { PlayerTimeFormatter.formatTimestamp($0) } ?? action.title
                actionLabel(
                    icon: action.systemImage,
                    title: timerTitle,
                    isActive: sleepTimerRemaining != nil || sleepAfterCurrentTrack
                )
            }
        }
    }

    private func actionLabel(icon: String, title: String, isActive: Bool) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.body)
            Text(title)
                .font(.caption2)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .foregroundStyle(isActive ? themeEngine.surfaceAccentColor : themeEngine.foregroundSecondary)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    // MARK: - Action Row Configuration Sheet

    private var actionConfigurationSheet: some View {
        NavigationStack {
            List {
                Section("Visible Bottom Actions") {
                    ForEach(NowPlayingAction.allCases) { action in
                        let isSelected = enabledActions.contains(action)
                        Toggle(isOn: Binding(
                            get: { isSelected },
                            set: { shouldEnable in
                                var current = enabledActions
                                if shouldEnable {
                                    if !current.contains(action) {
                                        current.append(action)
                                    }
                                } else if current.count > 1 {
                                    current.removeAll { $0 == action }
                                }
                                enabledActionsStorage = current.map(\.rawValue).joined(separator: ",")
                            }
                        )) {
                            Label(action.title, systemImage: action.systemImage)
                        }
                    }
                }
            }
            .navigationTitle("Customize Actions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        isShowingActionConfigSheet = false
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Helpers

    private func loadHighResArtworkAndTheme() async {
        guard let track = engine.currentTrack else {
            highResArtwork = nil
            themeEngine.resetToDefault()
            return
        }

        let cacheKey = track.artworkHash ?? track.id.uuidString
        guard let url = artworkURLProvider?(track) else {
            highResArtwork = nil
            themeEngine.resetToDefault()
            return
        }

        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return UIImage(data: data)
        }.value

        guard !Task.isCancelled else { return }
        highResArtwork = image
        themeEngine.updateTheme(from: image, cacheKey: cacheKey)
    }

    private func startSleepTimer(minutes: Int) {
        cancelSleepTimer()
        let totalSeconds = TimeInterval(minutes * 60)
        sleepTimerRemaining = totalSeconds
        sleepTimerTask = Task {
            while let remaining = sleepTimerRemaining, remaining > 0, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                if let current = sleepTimerRemaining {
                    let next = current - 1
                    sleepTimerRemaining = next > 0 ? next : nil
                    if next <= 0 {
                        engine.pause()
                    }
                }
            }
        }
    }

    private func cancelSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerRemaining = nil
        sleepAfterCurrentTrack = false
    }
}
