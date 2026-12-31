import AudioEngine
import SwiftUI

/// 10-band Parametric Equalizer (`EqualizerProcessor`) and ReplayGain DSP control sheet.
public struct EQSheet: View {
    @Environment(\.dismiss) private var dismiss

    @Bindable public var engine: AudioPlayerEngine
    public var themeEngine: SymfoniumThemeEngine
    public var warmPalette: PlayerWarmPalette?

    @State private var isShowingSavePresetAlert = false
    @State private var newPresetName = ""

    public init(
        engine: AudioPlayerEngine,
        themeEngine: SymfoniumThemeEngine,
        warmPalette: PlayerWarmPalette? = nil
    ) {
        self.engine = engine
        self.themeEngine = themeEngine
        self.warmPalette = warmPalette
    }

    private var eq: EqualizerProcessor {
        engine.equalizer
    }

    private var palette: PlayerWarmPalette {
        warmPalette ?? PlayerWarmPalette.fromThemeEngine(themeEngine)
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                palette.backgroundGradient
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 18) {
                        equalizerHeaderCard
                        presetStrip
                        bandSlidersCard
                        preampCard
                        replayGainCard
                    }
                    .padding(16)
                }
            }
            .navigationTitle("等化器與 DSP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") {
                        dismiss()
                    }
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("重設") {
                        eq.resetToFlat()
                    }
                    .foregroundStyle(palette.accent.swiftUIColor)
                }
            }
            .alert("儲存等化器預設", isPresented: $isShowingSavePresetAlert) {
                TextField("預設名稱", text: $newPresetName)
                Button("儲存") {
                    eq.saveCustomPreset(name: newPresetName)
                    newPresetName = ""
                }
                Button("取消", role: .cancel) {
                    newPresetName = ""
                }
            } message: {
                Text("儲存目前的 10 段等化器曲線與前級增益。")
            }
        }
    }

    // MARK: - Equalizer Controls

    private var equalizerHeaderCard: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("10 段等化器")
                    .font(.headline)
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                Text("31 Hz – 16 kHz 參數等化器")
                    .font(.caption)
                    .foregroundStyle(palette.inkSecondary.swiftUIColor)
            }
            Spacer()
            Toggle(
                "啟用等化器",
                isOn: Binding(
                    get: { eq.isEnabled },
                    set: { eq.setEnabled($0) }
                )
            )
            .labelsHidden()
            .tint(palette.accent.swiftUIColor)
        }
        .padding(16)
        .background(palette.surfacePill.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var presetStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("預設曲線")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                Spacer()
                Button {
                    isShowingSavePresetAlert = true
                } label: {
                    Label("儲存", systemImage: "plus.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent.swiftUIColor)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(eq.allPresets) { preset in
                        let isSelected = eq.activePresetID == preset.id
                        Button {
                            eq.applyPreset(preset)
                        } label: {
                            Text(preset.name)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(
                                    isSelected
                                        ? palette.accent.swiftUIColor
                                        : palette.surfacePill.swiftUIColor
                                )
                                .foregroundStyle(
                                    isSelected
                                        ? palette.inkOnAccent.swiftUIColor
                                        : palette.inkPrimary.swiftUIColor
                                )
                                .clipShape(Capsule())
                        }
                        .contextMenu {
                            if !preset.isBuiltIn {
                                Button(role: .destructive) {
                                    eq.deleteCustomPreset(id: preset.id)
                                } label: {
                                    Label("刪除預設", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var bandSlidersCard: some View {
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(Array(EqualizerProcessor.bandFrequencies.enumerated()), id: \.offset) { index, freq in
                let gain = eq.bandGainsDB.indices.contains(index) ? eq.bandGainsDB[index] : 0
                VStack(spacing: 6) {
                    Text(formatGainDB(gain))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(palette.inkSecondary.swiftUIColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)

                    VerticalEQSlider(
                        value: Binding(
                            get: {
                                Double(eq.bandGainsDB.indices.contains(index) ? eq.bandGainsDB[index] : 0)
                            },
                            set: { newValue in
                                eq.setBandGain(at: index, gainDB: Float(newValue))
                            }
                        ),
                        range: Double(EqualizerProcessor.minGainDB)...Double(EqualizerProcessor.maxGainDB),
                        trackColor: palette.accentMuted.swiftUIColor,
                        accentColor: palette.accent.swiftUIColor,
                        thumbColor: palette.inkPrimary.swiftUIColor
                    )
                    .frame(height: 156)
                    .disabled(!eq.isEnabled)
                    .opacity(eq.isEnabled ? 1.0 : 0.45)

                    Text(formatFrequency(freq))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.inkPrimary.swiftUIColor)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 12)
        .background(palette.surfacePill.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var preampCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("前級增益")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                Spacer()
                Text(formatGainDB(eq.preampGainDB) + " dB")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.inkSecondary.swiftUIColor)
            }

            Slider(
                value: Binding(
                    get: { Double(eq.preampGainDB) },
                    set: { eq.setPreampGain(Float($0)) }
                ),
                in: Double(EqualizerProcessor.minGainDB)...Double(EqualizerProcessor.maxGainDB),
                step: 0.5
            )
            .tint(palette.accent.swiftUIColor)
            .disabled(!eq.isEnabled)
        }
        .padding(16)
        .background(palette.surfacePill.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - ReplayGain Controls

    private var replayGainCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ReplayGain 響度標準化")
                        .font(.headline)
                        .foregroundStyle(palette.inkPrimary.swiftUIColor)
                    Text("自動平衡不同專輯與歌曲的音量")
                        .font(.caption)
                        .foregroundStyle(palette.inkSecondary.swiftUIColor)
                }
                Spacer()
                activeReplayGainBadge
            }

            Picker(
                "ReplayGain 模式",
                selection: Binding(
                    get: { engine.replayGainConfig.mode },
                    set: { engine.replayGainConfig.mode = $0 }
                )
            ) {
                Text("關閉").tag(ReplayGainMode.off)
                Text("單曲").tag(ReplayGainMode.track)
                Text("專輯").tag(ReplayGainMode.album)
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("ReplayGain 前級")
                        .font(.subheadline)
                        .foregroundStyle(palette.inkPrimary.swiftUIColor)
                    Spacer()
                    Text(String(format: "%+.1f dB", engine.replayGainConfig.preampDB))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.inkSecondary.swiftUIColor)
                }
                Slider(
                    value: Binding(
                        get: { engine.replayGainConfig.preampDB },
                        set: { engine.replayGainConfig.preampDB = $0 }
                    ),
                    in: -12.0...12.0,
                    step: 0.5
                )
                .tint(palette.accent.swiftUIColor)
            }

            Toggle(
                "防止破音（峰值限制）",
                isOn: Binding(
                    get: { engine.replayGainConfig.preventClipping },
                    set: { engine.replayGainConfig.preventClipping = $0 }
                )
            )
            .font(.subheadline)
            .foregroundStyle(palette.inkPrimary.swiftUIColor)
            .tint(palette.accent.swiftUIColor)
        }
        .padding(16)
        .background(palette.surfacePill.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var activeReplayGainBadge: some View {
        let applied = engine.activeReplayGain.appliedGainDB
        let label = engine.activeReplayGain.wasClipLimited
            ? String(format: "%+.1f dB • 防破音", applied)
            : String(format: "%+.1f dB", applied)

        return Text(label)
            .font(.caption2.monospacedDigit().weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.accent.swiftUIColor.opacity(0.14))
            .foregroundStyle(palette.accent.swiftUIColor)
            .clipShape(Capsule())
    }

    private func formatFrequency(_ hz: Float) -> String {
        if hz >= 1_000 {
            let khz = Int(hz / 1_000)
            return "\(khz)k"
        }
        return "\(Int(hz))"
    }

    private func formatGainDB(_ db: Float) -> String {
        String(format: "%+.0f", db)
    }
}

/// Custom vertical slider for compact 10-band EQ columns.
private struct VerticalEQSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let trackColor: Color
    let accentColor: Color
    let thumbColor: Color

    var body: some View {
        GeometryReader { geometry in
            let height = max(geometry.size.height, 1)
            let normalized = (value - range.lowerBound) / max(range.upperBound - range.lowerBound, 0.001)
            let thumbY = height * (1.0 - normalized)
            let zeroY = height * 0.5

            ZStack(alignment: .top) {
                Capsule()
                    .fill(trackColor)
                    .frame(width: 4)
                    .frame(maxWidth: .infinity)

                Rectangle()
                    .fill(thumbColor.opacity(0.28))
                    .frame(width: 12, height: 1)
                    .offset(y: zeroY)

                Capsule()
                    .fill(accentColor)
                    .frame(width: 4, height: abs(thumbY - zeroY))
                    .offset(y: min(thumbY, zeroY))

                Circle()
                    .fill(thumbColor)
                    .frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                    .offset(y: min(max(thumbY - 7, 0), height - 14))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let clampedY = min(max(gesture.location.y, 0), height)
                        let ratio = 1.0 - (clampedY / height)
                        let raw = range.lowerBound + ratio * (range.upperBound - range.lowerBound)
                        value = (raw * 2).rounded() / 2
                    }
            )
        }
        .accessibilityElement()
        .accessibilityValue(String(format: "%+.1f dB", value))
    }
}
