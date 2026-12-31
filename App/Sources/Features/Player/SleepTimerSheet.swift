import AudioEngine
import Foundation
import Observation
import SwiftUI

/// Observable sleep timer supporting fixed minute countdowns and "end of current track".
@MainActor
@Observable
public final class SleepTimerController {
    public private(set) var remainingSeconds: TimeInterval?
    public private(set) var stopAtEndOfTrack: Bool = false

    private var timerTask: Task<Void, Never>?

    public init() {}

    public var isActive: Bool {
        remainingSeconds != nil || stopAtEndOfTrack
    }

    public var badgeText: String? {
        if stopAtEndOfTrack {
            return "曲末"
        }
        if let remainingSeconds {
            return PlayerTimeFormatter.formatTimestamp(remainingSeconds)
        }
        return nil
    }

    public func start(minutes: Int, engine: AudioPlayerEngine) {
        cancel()
        let totalSeconds = max(60, TimeInterval(minutes * 60))
        remainingSeconds = totalSeconds
        stopAtEndOfTrack = false

        timerTask = Task { [weak self, weak engine] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                guard let current = self.remainingSeconds else { return }
                let next = current - 1
                if next <= 0 {
                    self.remainingSeconds = nil
                    self.timerTask = nil
                    engine?.pause()
                    return
                }
                self.remainingSeconds = next
            }
        }
    }

    public func armEndOfTrack(remainingDuration: TimeInterval) {
        cancel()
        stopAtEndOfTrack = true
        remainingSeconds = max(1, remainingDuration)
    }

    public func handleTrackDidChange(oldID: UUID?, newID: UUID?, engine: AudioPlayerEngine) {
        guard stopAtEndOfTrack, oldID != nil, oldID != newID else { return }
        cancel()
        engine.pause()
    }

    public func cancel() {
        timerTask?.cancel()
        timerTask = nil
        remainingSeconds = nil
        stopAtEndOfTrack = false
    }
}

/// Dedicated sleep timer picker sheet styled to match the warm Now Playing palette.
public struct SleepTimerSheet: View {
    @Environment(\.dismiss) private var dismiss

    public var controller: SleepTimerController
    public var engine: AudioPlayerEngine
    public var palette: PlayerWarmPalette

    @State private var customMinutes: Double = 25

    private let presets: [Int] = [5, 10, 15, 30, 45, 60]

    public init(
        controller: SleepTimerController,
        engine: AudioPlayerEngine,
        palette: PlayerWarmPalette = .default
    ) {
        self.controller = controller
        self.engine = engine
        self.palette = palette
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                palette.backgroundGradient
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 20) {
                        if controller.isActive {
                            activeBanner
                        }

                        presetGrid

                        endOfTrackCard

                        customDurationCard

                        if controller.isActive {
                            Button(role: .destructive) {
                                controller.cancel()
                                dismiss()
                            } label: {
                                Label("取消睡眠計時器", systemImage: "xmark.circle.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                    .background(Color.red.opacity(0.12))
                                    .foregroundStyle(.red)
                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                        }
                    }
                    .padding(20)
                }
            }
            .navigationTitle("睡眠計時器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var activeBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "moon.zzz.fill")
                .font(.title3)
                .foregroundStyle(palette.accent.swiftUIColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.stopAtEndOfTrack ? "將於目前曲目結束後暫停" : "計時器運作中")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                if let remaining = controller.remainingSeconds {
                    Text("剩餘 \(PlayerTimeFormatter.formatTimestamp(remaining))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.inkSecondary.swiftUIColor)
                }
            }
            Spacer()
        }
        .padding(16)
        .background(palette.surfacePill.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var presetGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("快速設定")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.inkSecondary.swiftUIColor)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(presets, id: \.self) { minutes in
                    Button {
                        controller.start(minutes: minutes, engine: engine)
                        dismiss()
                    } label: {
                        VStack(spacing: 2) {
                            Text("\(minutes)")
                                .font(.title3.weight(.bold).monospacedDigit())
                            Text("分鐘")
                                .font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(palette.surfacePill.swiftUIColor)
                        .foregroundStyle(palette.inkPrimary.swiftUIColor)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var endOfTrackCard: some View {
        Button {
            let remaining = max(1, engine.duration - engine.elapsedTime)
            controller.armEndOfTrack(remainingDuration: remaining)
            dismiss()
        } label: {
            HStack {
                Image(systemName: "music.note.list")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(palette.accent.swiftUIColor)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("目前曲目結束後")
                        .font(.body.weight(.medium))
                        .foregroundStyle(palette.inkPrimary.swiftUIColor)
                    Text("播完這首歌後自動暫停")
                        .font(.caption)
                        .foregroundStyle(palette.inkSecondary.swiftUIColor)
                }
                Spacer()
                if controller.stopAtEndOfTrack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(palette.accent.swiftUIColor)
                }
            }
            .padding(16)
            .background(palette.surfacePill.swiftUIColor)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var customDurationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("自訂時間")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                Spacer()
                Text("\(Int(customMinutes)) 分鐘")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(palette.accent.swiftUIColor)
            }

            Slider(value: $customMinutes, in: 1...120, step: 1)
                .tint(palette.accent.swiftUIColor)

            Button {
                controller.start(minutes: Int(customMinutes), engine: engine)
                dismiss()
            } label: {
                Text("開始計時（\(Int(customMinutes)) 分鐘）")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(palette.accent.swiftUIColor)
                    .foregroundStyle(palette.inkOnAccent.swiftUIColor)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(palette.surfacePill.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
