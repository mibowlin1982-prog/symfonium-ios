import AudioEngine
import SwiftUI

/// 10-band Parametric Equalizer (`EqualizerProcessor`) and ReplayGain DSP control sheet.
public struct EQSheet: View {
    @Environment(\.dismiss) private var dismiss

    @Bindable public var engine: AudioPlayerEngine
    public var themeEngine: SymfoniumThemeEngine

    @State private var isShowingSavePresetAlert = false
    @State private var newPresetName = ""

    public init(engine: AudioPlayerEngine, themeEngine: SymfoniumThemeEngine) {
        self.engine = engine
        self.themeEngine = themeEngine
    }

    private var eq: EqualizerProcessor {
        engine.equalizer
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                themeEngine.backgroundGradient
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 20) {
                        equalizerHeaderCard
                        presetStrip
                        bandSlidersCard
                        preampCard
                        replayGainCard
                    }
                    .padding()
                }
            }
            .navigationTitle("Equalizer & DSP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .foregroundStyle(themeEngine.foregroundPrimary)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("Reset") {
                        eq.resetToFlat()
                    }
                    .foregroundStyle(themeEngine.surfaceAccentColor)
                }
            }
            .alert("Save EQ Preset", isPresented: $isShowingSavePresetAlert) {
                TextField("Preset Name", text: $newPresetName)
                Button("Save") {
                    eq.saveCustomPreset(name: newPresetName)
                    newPresetName = ""
                }
                Button("Cancel", role: .cancel) {
                    newPresetName = ""
                }
            } message: {
                Text("Save your current 10-band EQ curve and preamp gain.")
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Equalizer Controls

    private var equalizerHeaderCard: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("10-Band Equalizer")
                    .font(.headline)
                    .foregroundStyle(themeEngine.foregroundPrimary)
                Text("31 Hz – 16 kHz Parametric EQ")
                    .font(.caption)
                    .foregroundStyle(themeEngine.foregroundSecondary)
            }
            Spacer()
            Toggle(
                "Enable Equalizer",
                isOn: Binding(
                    get: { eq.isEnabled },
                    set: { eq.setEnabled($0) }
                )
            )
            .labelsHidden()
            .tint(themeEngine.surfaceAccentColor)
        }
        .padding()
        .background(Color.white.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var presetStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Presets")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(themeEngine.foregroundPrimary)
                Spacer()
                Button {
                    isShowingSavePresetAlert = true
                } label: {
                    Label("Save", systemImage: "plus.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(themeEngine.surfaceAccentColor)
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
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    isSelected
                                        ? themeEngine.surfaceAccentColor
                                        : Color.white.opacity(0.10)
                                )
                                .foregroundStyle(
                                    isSelected
                                        ? Color.black
                                        : themeEngine.foregroundPrimary
                                )
                                .clipShape(Capsule())
                        }
                        .contextMenu {
                            if !preset.isBuiltIn {
                                Button(role: .destructive) {
                                    eq.deleteCustomPreset(id: preset.id)
                                } label: {
                                    Label("Delete Preset", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var bandSlidersCard: some View {
        VStack(spacing: 12) {
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(Array(EqualizerProcessor.bandFrequencies.enumerated()), id: \.offset) { index, freq in
                    let gain = eq.bandGainsDB.indices.contains(index) ? eq.bandGainsDB[index] : 0
                    VStack(spacing: 6) {
                        Text(formatGainDB(gain))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(themeEngine.foregroundSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)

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
                            accentColor: themeEngine.surfaceAccentColor
                        )
                        .frame(height: 160)
                        .disabled(!eq.isEnabled)
                        .opacity(eq.isEnabled ? 1.0 : 0.45)

                        Text(formatFrequency(freq))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(themeEngine.foregroundPrimary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding()
        .background(Color.white.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var preampCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Preamp Gain")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(themeEngine.foregroundPrimary)
                Spacer()
                Text(formatGainDB(eq.preampGainDB))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(themeEngine.foregroundSecondary)
            }

            Slider(
                value: Binding(
                    get: { Double(eq.preampGainDB) },
                    set: { eq.setPreampGain(Float($0)) }
                ),
                in: Double(EqualizerProcessor.minGainDB)...Double(EqualizerProcessor.maxGainDB),
                step: 0.5
            )
            .tint(themeEngine.surfaceAccentColor)
            .disabled(!eq.isEnabled)
        }
        .padding()
        .background(Color.white.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - ReplayGain Controls

    private var replayGainCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ReplayGain")
                        .font(.headline)
                        .foregroundStyle(themeEngine.foregroundPrimary)
                    Text("Normalized loudness across albums and tracks")
                        .font(.caption)
                        .foregroundStyle(themeEngine.foregroundSecondary)
                }
                Spacer()
                activeReplayGainBadge
            }

            Picker(
                "ReplayGain Mode",
                selection: Binding(
                    get: { engine.replayGainConfig.mode },
                    set: { engine.replayGainConfig.mode = $0 }
                )
            ) {
                Text("Off").tag(ReplayGainMode.off)
                Text("Track").tag(ReplayGainMode.track)
                Text("Album").tag(ReplayGainMode.album)
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("ReplayGain Preamp")
                        .font(.subheadline)
                        .foregroundStyle(themeEngine.foregroundPrimary)
                    Spacer()
                    Text(String(format: "%+.1f dB", engine.replayGainConfig.preampDB))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(themeEngine.foregroundSecondary)
                }
                Slider(
                    value: Binding(
                        get: { engine.replayGainConfig.preampDB },
                        set: { engine.replayGainConfig.preampDB = $0 }
                    ),
                    in: -12.0...12.0,
                    step: 0.5
                )
                .tint(themeEngine.surfaceAccentColor)
            }

            Toggle(
                "Prevent Clipping (Peak Limiter)",
                isOn: Binding(
                    get: { engine.replayGainConfig.preventClipping },
                    set: { engine.replayGainConfig.preventClipping = $0 }
                )
            )
            .font(.subheadline)
            .foregroundStyle(themeEngine.foregroundPrimary)
            .tint(themeEngine.surfaceAccentColor)
        }
        .padding()
        .background(Color.white.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var activeReplayGainBadge: some View {
        let applied = engine.activeReplayGain.appliedGainDB
        let label = engine.activeReplayGain.wasClipLimited
            ? String(format: "%+.1f dB • Peak Safe", applied)
            : String(format: "%+.1f dB", applied)

        return Text(label)
            .font(.caption2.monospacedDigit().weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(themeEngine.pillBackgroundColor)
            .foregroundStyle(themeEngine.foregroundPrimary)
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
    let accentColor: Color

    var body: some View {
        GeometryReader { geometry in
            let height = max(geometry.size.height, 1)
            let normalized = (value - range.lowerBound) / max(range.upperBound - range.lowerBound, 0.001)
            let thumbY = height * (1.0 - normalized)
            let zeroY = height * 0.5

            ZStack(alignment: .top) {
                Capsule()
                    .fill(Color.white.opacity(0.15))
                    .frame(width: 4)
                    .frame(maxWidth: .infinity)

                // Zero dB tick mark
                Rectangle()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 14, height: 1)
                    .offset(y: zeroY)

                // Active fill from 0 dB to current thumb
                Capsule()
                    .fill(accentColor)
                    .frame(width: 4, height: abs(thumbY - zeroY))
                    .offset(y: min(thumbY, zeroY))

                Circle()
                    .fill(Color.white)
                    .frame(width: 16, height: 16)
                    .shadow(radius: 2)
                    .offset(y: min(max(thumbY - 8, 0), height - 16))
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
