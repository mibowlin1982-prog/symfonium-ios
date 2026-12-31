import AudioEngine
import AVFoundation
import SwiftUI

/// 播放設定 (matches screenshot `media_1798677309301_981ee51c.jpg`).
public struct PlaybackSettingsView: View {
    @Environment(AppEnvironment.self) private var env

    @AppStorage(SettingsKeys.replayGainMode) private var replayGainMode = "track"
    @AppStorage(SettingsKeys.eqEnabled) private var eqEnabled = false
    @AppStorage(SettingsKeys.gaplessEnabled) private var gaplessEnabled = true
    @AppStorage(SettingsKeys.crossfadeSeconds) private var crossfadeSeconds = 0.0
    @AppStorage(SettingsKeys.audioFocusBehavior) private var audioFocus = "pause"

    @State private var showHelp = false

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("播放設定")

                SettingsCardSection {
                    NavigationLink {
                        OutputSettingsSubView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "headphones",
                            title: "輸出設定",
                            trailingText: currentRouteName,
                            isFirst: true
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        PlaybackCoreSubView(eqEnabled: $eqEnabled)
                    } label: {
                        SettingsNavRowLabel(
                            icon: "slider.horizontal.3",
                            title: "播放",
                            trailingText: eqEnabled ? "EQ 已開啟" : "標準"
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        AutoActionsSubView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "sparkles.rectangle.stack",
                            title: "自動操作"
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        DecodingTranscodingSubView(replayGainMode: $replayGainMode)
                    } label: {
                        SettingsNavRowLabel(
                            icon: "waveform.and.magnifyingglass",
                            title: "解碼與轉碼",
                            trailingText: replayGainLabel
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        TransitionsSubView(
                            gaplessEnabled: $gaplessEnabled,
                            crossfadeSeconds: $crossfadeSeconds
                        )
                    } label: {
                        SettingsNavRowLabel(
                            icon: "square.split.2x1",
                            title: "轉場",
                            trailingText: crossfadeSeconds > 0
                                ? "淡入淡出 \(Int(crossfadeSeconds)) 秒"
                                : (gaplessEnabled ? "無縫播放" : "關閉")
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        AudioFocusSubView(audioFocus: $audioFocus)
                    } label: {
                        SettingsNavRowLabel(
                            icon: "pause.circle",
                            title: "音訊焦點",
                            trailingText: audioFocus == "duck" ? "降低音量" : "暫停"
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        HeadsetButtonsSubView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "airpodspro",
                            title: "耳機按鈕"
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        NotificationButtonsSubView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "bell",
                            title: "通知/媒體工作階段按鈕"
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        PlaybackAdvancedSubView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "square.grid.2x2",
                            title: "進階設定",
                            isLast: true
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showHelp = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(SettingsPalette.primaryText)
                }
            }
        }
        .sheet(isPresented: $showHelp) {
            SettingsHelpSheet(
                title: "播放設定說明",
                items: [
                    ("ReplayGain 與 EQ", "在此調整的 ReplayGain 模式、前級增益與 10 段均衡器開關會立即套用至音訊播放引擎。"),
                    ("無縫播放與轉場", "支援整張專輯連續無縫播放；開啟淡入淡出時會依設定秒數平滑切換曲目。"),
                    ("音訊輸出", "目前音訊輸出裝置與取樣率狀態來自 iOS AVAudioSession。")
                ]
            )
        }
    }

    private var currentRouteName: String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.first?.portName ?? "本機"
    }

    private var replayGainLabel: String {
        switch replayGainMode {
        case "off": return "ReplayGain 關閉"
        case "album": return "專輯增益"
        default: return "單曲增益"
        }
    }
}

// MARK: - Sub-Pages

private struct OutputSettingsSubView: View {
    @Environment(AppEnvironment.self) private var env
    @AppStorage(SettingsKeys.outputBitPerfectHint) private var bitPerfectHint = true
    @AppStorage(SettingsKeys.outputSampleRateMode) private var sampleRateMode = "auto"

    @State private var routeSummary: String = "檢查中…"
    @State private var activeSampleRate: Double = 44_100

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("輸出設定")

                SettingsCardSection("目前音訊裝置") {
                    SettingsNavRowLabel(
                        icon: "airplayaudio",
                        title: routeSummary,
                        subtitle: "目前取樣率：\(Int(activeSampleRate)) Hz",
                        isFirst: true,
                        isLast: true,
                        showChevron: false
                    )
                }

                SettingsCardSection("音訊品質與取樣率") {
                    SettingsToggleRow(
                        icon: "hifispeaker",
                        title: "優先維持原始無損輸出",
                        subtitle: "搭配外接 USB DAC 或有線耳機時保留原始解析度",
                        isOn: $bitPerfectHint,
                        isFirst: true
                    )

                    SettingsRowContainer(isLast: true) {
                        HStack {
                            SettingsLeadingIcon("waveform")
                            Text("取樣率策略")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("取樣率策略", selection: $sampleRateMode) {
                                Text("自動跟隨").tag("auto")
                                Text("44.1 kHz").tag("44100")
                                Text("48 kHz").tag("48000")
                                Text("96 kHz").tag("96000")
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let session = AVAudioSession.sharedInstance()
            let output = session.currentRoute.outputs.first
            routeSummary = output?.portName ?? "iPhone 揚聲器"
            activeSampleRate = session.sampleRate
        }
    }
}

private struct PlaybackCoreSubView: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var eqEnabled: Bool

    @AppStorage(SettingsKeys.defaultPlaybackSpeed) private var defaultSpeed = 1.0
    @AppStorage(SettingsKeys.skipIntervalSeconds) private var skipInterval = 15
    @AppStorage(SettingsKeys.autoResumeOnLaunch) private var autoResume = false
    @AppStorage(SettingsKeys.rememberTrackPosition) private var rememberPosition = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("播放")

                SettingsCardSection("均衡器 (10 段 EQ)") {
                    SettingsToggleRow(
                        icon: "slider.vertical.3",
                        title: "啟用均衡器",
                        subtitle: "即時套用至 AudioPlayerEngine",
                        isOn: Binding(
                            get: { eqEnabled },
                            set: { newValue in
                                eqEnabled = newValue
                                env.playerEngine.equalizer.setEnabled(newValue)
                            }
                        ),
                        isFirst: true
                    )

                    SettingsRowContainer(isLast: true) {
                        HStack {
                            SettingsLeadingIcon("music.quarternote.3")
                            Text("EQ 預設")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Menu {
                                ForEach(env.playerEngine.equalizer.allPresets) { preset in
                                    Button(preset.name) {
                                        env.playerEngine.equalizer.applyPreset(preset)
                                        eqEnabled = true
                                        env.playerEngine.equalizer.setEnabled(true)
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(currentPresetName)
                                        .font(.subheadline.weight(.medium))
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption)
                                }
                                .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                        }
                    }
                }

                SettingsCardSection("一般播放行為") {
                    SettingsRowContainer(isFirst: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                SettingsLeadingIcon("speedometer")
                                Text("預設播放速度")
                                    .font(.system(size: 16, weight: .medium))
                                Spacer()
                                Text(String(format: "%.2gx", defaultSpeed))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                            Slider(value: $defaultSpeed, in: 0.5...2.0, step: 0.25)
                                .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsRowContainer {
                        HStack {
                            SettingsLeadingIcon("goforward")
                            Text("快轉 / 倒退秒數")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("秒數", selection: $skipInterval) {
                                Text("10 秒").tag(10)
                                Text("15 秒").tag(15)
                                Text("30 秒").tag(30)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 170)
                        }
                    }

                    SettingsToggleRow(
                        icon: "arrow.clockwise.circle",
                        title: "啟動時自動繼續播放",
                        isOn: $autoResume
                    )
                    SettingsToggleRow(
                        icon: "bookmark",
                        title: "記住曲目播放進度",
                        subtitle: "適合長篇有聲書與現場錄音",
                        isOn: $rememberPosition,
                        isLast: true
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            eqEnabled = env.playerEngine.equalizer.isEnabled
        }
    }

    private var currentPresetName: String {
        let activeID = env.playerEngine.equalizer.activePresetID
        return env.playerEngine.equalizer.allPresets.first(where: { $0.id == activeID })?.name ?? "自訂"
    }
}

private struct AutoActionsSubView: View {
    @AppStorage(SettingsKeys.resumeOnHeadsetConnect) private var resumeOnHeadset = false
    @AppStorage(SettingsKeys.pauseOnRouteDisconnect) private var pauseOnDisconnect = true
    @AppStorage(SettingsKeys.defaultSleepMinutes) private var defaultSleepMinutes = 30

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("自動操作")

                SettingsCardSection("裝置連線事件") {
                    SettingsToggleRow(
                        icon: "headphones.circle",
                        title: "連接藍牙 / 耳機時自動播放",
                        isOn: $resumeOnHeadset,
                        isFirst: true
                    )
                    SettingsToggleRow(
                        icon: "cable.connector.slash",
                        title: "拔除耳機或斷線時自動暫停",
                        isOn: $pauseOnDisconnect
                    )
                    SettingsRowContainer(isLast: true) {
                        HStack {
                            SettingsLeadingIcon("moon.zzz")
                            Text("預設睡眠計時器")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("分鐘", selection: $defaultSleepMinutes) {
                                Text("15 分").tag(15)
                                Text("30 分").tag(30)
                                Text("45 分").tag(45)
                                Text("60 分").tag(60)
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DecodingTranscodingSubView: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var replayGainMode: String

    @AppStorage(SettingsKeys.preferLocalCache) private var preferLocalCache = true
    @AppStorage(SettingsKeys.transcodingMode) private var transcodingMode = "original"
    @AppStorage(SettingsKeys.hardwareDecoding) private var hardwareDecoding = true
    @AppStorage(SettingsKeys.replayGainPreampDB) private var replayGainPreamp = 0.0
    @AppStorage(SettingsKeys.replayGainFallbackDB) private var replayGainFallback = 0.0
    @AppStorage(SettingsKeys.replayGainPreventClip) private var preventClipping = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("解碼與轉碼")

                SettingsCardSection("ReplayGain 響度平衡", footer: "即時套用至播放引擎的 ReplayGain 混音節點。") {
                    SettingsRowContainer(isFirst: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("增益模式")
                                .font(.system(size: 16, weight: .medium))
                            Picker("增益模式", selection: $replayGainMode) {
                                Text("關閉").tag("off")
                                Text("單曲").tag("track")
                                Text("專輯").tag("album")
                            }
                            .pickerStyle(.segmented)
                        }
                    }

                    SettingsRowContainer {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("前級增益 (Preamp)")
                                    .font(.system(size: 15.5, weight: .medium))
                                Spacer()
                                Text(String(format: "%+.1f dB", replayGainPreamp))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                            Slider(value: $replayGainPreamp, in: -12...12, step: 0.5)
                                .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsRowContainer {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("無標籤預設增益")
                                    .font(.system(size: 15.5, weight: .medium))
                                Spacer()
                                Text(String(format: "%+.1f dB", replayGainFallback))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                            Slider(value: $replayGainFallback, in: -12...6, step: 0.5)
                                .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsToggleRow(
                        icon: "shield.lefthalf.filled",
                        title: "防止破音 (峰值限制)",
                        isOn: $preventClipping,
                        isLast: true
                    )
                }

                SettingsCardSection("解碼策略") {
                    SettingsToggleRow(
                        icon: "internaldrive",
                        title: "優先使用本機離線快取",
                        subtitle: "若已快取則直接由 SFBAudioEngine 本機解碼",
                        isOn: $preferLocalCache,
                        isFirst: true
                    )
                    SettingsToggleRow(
                        icon: "cpu",
                        title: "啟用硬體輔助解碼",
                        isOn: $hardwareDecoding
                    )
                    SettingsRowContainer(isLast: true) {
                        HStack {
                            SettingsLeadingIcon("waveform.badge.mic")
                            Text("串流轉碼")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("串流轉碼", selection: $transcodingMode) {
                                Text("原始無損").tag("original")
                                Text("高音質").tag("high")
                                Text("省流量").tag("balanced")
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: replayGainMode) { _, _ in applyReplayGain() }
        .onChange(of: replayGainPreamp) { _, _ in applyReplayGain() }
        .onChange(of: replayGainFallback) { _, _ in applyReplayGain() }
        .onChange(of: preventClipping) { _, _ in applyReplayGain() }
    }

    private func applyReplayGain() {
        let mode: ReplayGainMode
        switch replayGainMode {
        case "off": mode = .off
        case "album": mode = .album
        default: mode = .track
        }
        env.playerEngine.replayGainConfig = ReplayGainConfiguration(
            mode: mode,
            preampDB: replayGainPreamp,
            fallbackGainDB: replayGainFallback,
            preventClipping: preventClipping
        )
    }
}

private struct TransitionsSubView: View {
    @Binding var gaplessEnabled: Bool
    @Binding var crossfadeSeconds: Double
    @AppStorage(SettingsKeys.fadeOnPauseResume) private var fadeOnPauseResume = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("轉場")

                SettingsCardSection("曲目銜接") {
                    SettingsToggleRow(
                        icon: "infinity",
                        title: "無縫播放 (Gapless)",
                        subtitle: "自動預先緩衝下一首，消除專輯曲目間空白",
                        isOn: $gaplessEnabled,
                        isFirst: true
                    )

                    SettingsRowContainer {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                SettingsLeadingIcon("circle.lefthalf.filled")
                                Text("交叉淡入淡出 (Crossfade)")
                                    .font(.system(size: 16, weight: .medium))
                                Spacer()
                                Text(crossfadeSeconds == 0 ? "關閉" : "\(Int(crossfadeSeconds)) 秒")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                            Slider(value: $crossfadeSeconds, in: 0...12, step: 1)
                                .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsToggleRow(
                        icon: "speaker.wave.2",
                        title: "暫停與繼續時平滑淡出/淡入",
                        isOn: $fadeOnPauseResume,
                        isLast: true
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AudioFocusSubView: View {
    @Binding var audioFocus: String
    @AppStorage(SettingsKeys.mixWithOtherAudio) private var mixWithOthers = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("音訊焦點")

                SettingsCardSection("中斷處理") {
                    SettingsRowContainer(isFirst: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("收到系統提示音或導航語音時")
                                .font(.system(size: 16, weight: .medium))
                            Picker("中斷行為", selection: $audioFocus) {
                                Text("暫停播放").tag("pause")
                                Text("降低音量").tag("duck")
                            }
                            .pickerStyle(.segmented)
                        }
                    }

                    SettingsToggleRow(
                        icon: "square.stack.3d.down.right",
                        title: "允許與其他 App 混音",
                        isOn: $mixWithOthers,
                        isLast: true
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct HeadsetButtonsSubView: View {
    @AppStorage(SettingsKeys.headsetDoubleClick) private var doubleClick = "next"
    @AppStorage(SettingsKeys.headsetTripleClick) private var tripleClick = "previous"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("耳機按鈕")

                SettingsCardSection("按鍵動作對應") {
                    SettingsRowContainer(isFirst: true) {
                        HStack {
                            SettingsLeadingIcon("hand.tap")
                            Text("按兩下")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("按兩下", selection: $doubleClick) {
                                Text("下一首").tag("next")
                                Text("快轉 15 秒").tag("skipForward")
                                Text("加入最愛").tag("favorite")
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsRowContainer(isLast: true) {
                        HStack {
                            SettingsLeadingIcon("hand.tap.fill")
                            Text("按三下")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("按三下", selection: $tripleClick) {
                                Text("上一首").tag("previous")
                                Text("倒退 15 秒").tag("skipBack")
                                Text("切換隨機").tag("shuffle")
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NotificationButtonsSubView: View {
    @AppStorage(SettingsKeys.lockScreenExtraButton) private var extraButton = "favorite"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("鎖定畫面與通知按鈕")

                SettingsCardSection("媒體控制中心額外按鈕") {
                    SettingsRowContainer(isFirst: true, isLast: true) {
                        HStack {
                            SettingsLeadingIcon("lock.rectangle")
                            Text("額外控制動作")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("額外動作", selection: $extraButton) {
                                Text("最愛愛心").tag("favorite")
                                Text("隨機播放").tag("shuffle")
                                Text("重複模式").tag("repeat")
                                Text("快轉 15 秒").tag("skip15")
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct PlaybackAdvancedSubView: View {
    @AppStorage(SettingsKeys.streamChunkKB) private var streamChunkKB = 256
    @AppStorage(SettingsKeys.prebufferSeconds) private var prebufferSeconds = 8.0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("播放進階設定")

                SettingsCardSection("遠端串流緩衝") {
                    SettingsRowContainer(isFirst: true) {
                        HStack {
                            SettingsLeadingIcon("arrow.down.left.arrow.up.right")
                            Text("每次讀取區塊大小")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("區塊大小", selection: $streamChunkKB) {
                                Text("128 KB").tag(128)
                                Text("256 KB").tag(256)
                                Text("512 KB").tag(512)
                                Text("1 MB").tag(1024)
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsRowContainer(isLast: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                SettingsLeadingIcon("clock.arrow.circlepath")
                                Text("下一首預緩衝觸發時間")
                                    .font(.system(size: 16, weight: .medium))
                                Spacer()
                                Text("結束前 \(Int(prebufferSeconds)) 秒")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                            Slider(value: $prebufferSeconds, in: 3...20, step: 1)
                                .tint(SettingsPalette.primaryAccent)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}
