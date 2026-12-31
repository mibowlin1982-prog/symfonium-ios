import AudioEngine
import Core
import Indexer
import SwiftUI

/// Synced `.lrc` and plain-text lyrics viewer with auto-scroll and tap-to-seek.
public struct LyricsView: View {
    @Environment(\.dismiss) private var dismiss

    public var engine: AudioPlayerEngine
    public var themeEngine: SymfoniumThemeEngine
    public var lyrics: ParsedLyrics?
    public var isLoading: Bool
    public var isEmbeddedOverlay: Bool
    public var warmPalette: PlayerWarmPalette?

    @State private var isAutoScrollEnabled = true
    @State private var userScrolledTask: Task<Void, Never>?

    public init(
        engine: AudioPlayerEngine,
        themeEngine: SymfoniumThemeEngine,
        lyrics: ParsedLyrics?,
        isLoading: Bool = false,
        isEmbeddedOverlay: Bool = false,
        warmPalette: PlayerWarmPalette? = nil
    ) {
        self.engine = engine
        self.themeEngine = themeEngine
        self.lyrics = lyrics
        self.isLoading = isLoading
        self.isEmbeddedOverlay = isEmbeddedOverlay
        self.warmPalette = warmPalette
    }

    private var palette: PlayerWarmPalette {
        warmPalette ?? PlayerWarmPalette.fromThemeEngine(themeEngine)
    }

    private var activeLineID: UUID? {
        guard let lyrics, lyrics.isSynced, !lyrics.lines.isEmpty else { return nil }
        let current = engine.elapsedTime
        var matched: LyricLine?
        for line in lyrics.lines {
            if line.timestamp <= current + 0.15 {
                matched = line
            } else {
                break
            }
        }
        return matched?.id ?? lyrics.lines.first?.id
    }

    public var body: some View {
        Group {
            if isEmbeddedOverlay {
                lyricsContent
            } else {
                NavigationStack {
                    ZStack {
                        palette.backgroundGradient
                            .ignoresSafeArea()
                        lyricsContent
                    }
                    .navigationTitle("歌詞")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("完成") {
                                dismiss()
                            }
                            .foregroundStyle(palette.inkPrimary.swiftUIColor)
                        }
                        if let lyrics {
                            ToolbarItem(placement: .topBarTrailing) {
                                Text(sourceLabel(lyrics.source))
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(palette.surfacePill.swiftUIColor)
                                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var lyricsContent: some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                    .tint(palette.accent.swiftUIColor)
                Text("載入歌詞中…")
                    .font(.subheadline)
                    .foregroundStyle(palette.inkSecondary.swiftUIColor)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let lyrics, !lyrics.lines.isEmpty {
            ZStack(alignment: .bottom) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(lyrics.lines) { line in
                                lyricLineRow(line: line, isSynced: lyrics.isSynced)
                                    .id(line.id)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, isEmbeddedOverlay ? 24 : 36)
                    }
                    .simultaneousGesture(
                        DragGesture().onChanged { _ in
                            if lyrics.isSynced {
                                pauseAutoScrollTemporarily()
                            }
                        }
                    )
                    .onChange(of: activeLineID) { _, newID in
                        guard isAutoScrollEnabled, let newID else { return }
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                    .onAppear {
                        if let activeLineID {
                            proxy.scrollTo(activeLineID, anchor: .center)
                        }
                    }
                }

                if lyrics.isSynced && !isAutoScrollEnabled {
                    Button {
                        isAutoScrollEnabled = true
                        userScrolledTask?.cancel()
                    } label: {
                        Label("同步歌詞", systemImage: "arrow.up.and.down.text.horizontal")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(palette.surfacePill.swiftUIColor.opacity(0.95))
                            .foregroundStyle(palette.inkPrimary.swiftUIColor)
                            .clipShape(Capsule())
                            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    }
                    .padding(.bottom, 16)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
        } else {
            ContentUnavailableView {
                Label("沒有歌詞", systemImage: "quote.bubble")
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
            } description: {
                Text("找不到內嵌歌詞或同名的 .lrc / .txt 歌詞檔。")
                    .foregroundStyle(palette.inkSecondary.swiftUIColor)
            }
        }
    }

    @ViewBuilder
    private func lyricLineRow(line: LyricLine, isSynced: Bool) -> some View {
        let isActive = isSynced && line.id == activeLineID
        let displayText = line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "♪" : line.text

        Button {
            guard isSynced else { return }
            isAutoScrollEnabled = true
            Task {
                await engine.seek(to: line.timestamp)
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if isSynced {
                    Text(PlayerTimeFormatter.formatTimestamp(line.timestamp))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(
                            isActive
                                ? palette.accent.swiftUIColor
                                : palette.inkSecondary.swiftUIColor.opacity(0.6)
                        )
                }

                Text(displayText)
                    .font(isActive ? .title3.weight(.bold) : .body.weight(.medium))
                    .foregroundStyle(
                        isActive
                            ? palette.inkPrimary.swiftUIColor
                            : palette.inkSecondary.swiftUIColor.opacity(isSynced ? 0.65 : 0.90)
                    )
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isSynced)
        .accessibilityLabel(
            isSynced
                ? "\(displayText)，\(PlayerTimeFormatter.formatTimestamp(line.timestamp))"
                : displayText
        )
        .accessibilityHint(isSynced ? "點兩下跳轉至此句歌詞" : "")
    }

    private func pauseAutoScrollTemporarily() {
        isAutoScrollEnabled = false
        userScrolledTask?.cancel()
        userScrolledTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            isAutoScrollEnabled = true
        }
    }

    private func sourceLabel(_ source: LyricSource) -> String {
        switch source {
        case .embedded: return "內嵌歌詞"
        case .lrcSidecar: return ".LRC"
        case .txtSidecar: return ".TXT"
        }
    }
}
