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

    @State private var isAutoScrollEnabled = true
    @State private var userScrolledWorkItem: Task<Void, Never>?

    public init(
        engine: AudioPlayerEngine,
        themeEngine: SymfoniumThemeEngine,
        lyrics: ParsedLyrics?,
        isLoading: Bool = false,
        isEmbeddedOverlay: Bool = false
    ) {
        self.engine = engine
        self.themeEngine = themeEngine
        self.lyrics = lyrics
        self.isLoading = isLoading
        self.isEmbeddedOverlay = isEmbeddedOverlay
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
                        themeEngine.backgroundGradient
                            .ignoresSafeArea()
                        lyricsContent
                    }
                    .navigationTitle("Lyrics")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbarColorScheme(.dark, for: .navigationBar)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Done") {
                                dismiss()
                            }
                            .foregroundStyle(themeEngine.foregroundPrimary)
                        }
                        if let lyrics {
                            ToolbarItem(placement: .topBarTrailing) {
                                Text(sourceLabel(lyrics.source))
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(themeEngine.pillBackgroundColor)
                                    .foregroundStyle(themeEngine.foregroundPrimary)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
                .preferredColorScheme(.dark)
            }
        }
    }

    @ViewBuilder
    private var lyricsContent: some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                    .tint(themeEngine.foregroundPrimary)
                Text("Loading lyrics...")
                    .font(.subheadline)
                    .foregroundStyle(themeEngine.foregroundSecondary)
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
                        userScrolledWorkItem?.cancel()
                    } label: {
                        Label("Sync Lyrics", systemImage: "arrow.up.and.down.text.horizontal")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial)
                            .foregroundStyle(themeEngine.foregroundPrimary)
                            .clipShape(Capsule())
                            .shadow(radius: 6)
                    }
                    .padding(.bottom, 16)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
        } else {
            ContentUnavailableView {
                Label("No Lyrics Available", systemImage: "quote.bubble")
                    .foregroundStyle(themeEngine.foregroundPrimary)
            } description: {
                Text("Neither embedded lyrics nor a matching .lrc / .txt sidecar file was found.")
                    .foregroundStyle(themeEngine.foregroundSecondary)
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
                                ? themeEngine.surfaceAccentColor
                                : themeEngine.foregroundSecondary.opacity(0.6)
                        )
                }

                Text(displayText)
                    .font(isActive ? .title3.weight(.bold) : .body.weight(.medium))
                    .foregroundStyle(
                        isActive
                            ? themeEngine.foregroundPrimary
                            : themeEngine.foregroundSecondary.opacity(isSynced ? 0.68 : 0.92)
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
                ? "\(displayText), at \(PlayerTimeFormatter.formatTimestamp(line.timestamp))"
                : displayText
        )
        .accessibilityHint(isSynced ? "Double tap to seek to this lyric" : "")
    }

    private func pauseAutoScrollTemporarily() {
        isAutoScrollEnabled = false
        userScrolledWorkItem?.cancel()
        userScrolledWorkItem = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            isAutoScrollEnabled = true
        }
    }

    private func sourceLabel(_ source: LyricSource) -> String {
        switch source {
        case .embedded: return "Embedded"
        case .lrcSidecar: return ".LRC"
        case .txtSidecar: return ".TXT"
        }
    }
}
