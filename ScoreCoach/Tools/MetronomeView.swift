//
//  独立节拍器界面，交互参考 Metro Mate（MIT License，见 MetroMate-LICENSE.txt）
//  视觉按 Apple HIG 打磨：系统组件 + 语义色 + 动态字体，配色沿用系统蓝 + 橙色
//

import SwiftUI
import UIKit

struct MetronomeView: View {
    @StateObject private var engine = MetronomeEngine()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var bpmFontSize: CGFloat = 76
    @ScaledMetric(relativeTo: .largeTitle) private var bpmFieldWidth: CGFloat = 156

    @AppStorage("metronomeBpm") private var bpm: Double = 80
    @AppStorage("metronomeBeatsPerBar") private var beatsPerBar: Int = 4
    @AppStorage("metronomeSubdivision") private var subdivision: Int = 1
    @AppStorage("metronomeAccentFirst") private var accentFirst: Bool = true
    @AppStorage("metronomeSound") private var soundRaw: String = MetronomeSound.woodblock.rawValue
    @AppStorage("metronomeVolume") private var volume: Double = 0.8

    @State private var isRunning = false
    @State private var currentBeat = 0
    @State private var startFailedMessage: String?
    @State private var tapTimes: [CFTimeInterval] = []
    @State private var tapHint = "连点几下可测速度"
    @State private var bpmText = "80"
    @FocusState private var bpmFocused: Bool

    private var sound: MetronomeSound {
        MetronomeSound(rawValue: soundRaw) ?? .woodblock
    }

    private var pattern: MetronomePattern {
        MetronomePattern(bpm: min(300, max(30, bpm)),
                         beatsPerBar: min(12, max(1, beatsPerBar)),
                         subdivision: min(4, max(1, subdivision)),
                         accentFirstBeat: accentFirst)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                beatDots
                    .padding(.top, 8)

                bpmDisplay

                actionRow

                settingsSections
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.immediately)
        .background(
            Color(.systemGroupedBackground)
                .onTapGesture {
                    if bpmFocused { bpmFocused = false }
                }
        )
        .navigationTitle("节拍器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") {
                    bpmFocused = false
                }
            }
        }
        .onAppear {
            bpmText = String(Int(bpm))
            engine.onBeat = { event in
                guard event.isMainBeat else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.08)) {
                    currentBeat = event.beatIndex
                }
                if event.isAccent {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }
            engine.onStartFailed = {
                isRunning = false
                startFailedMessage = "无法启动音频输出，请检查静音开关或音频路由后重试。"
            }
            engine.setVolume(Float(volume))
        }
        .onDisappear {
            if isRunning {
                engine.stop()
                isRunning = false
            }
        }
        .onChange(of: bpm) { _, newValue in
            if !bpmFocused {
                bpmText = String(Int(newValue))
            }
            if isRunning { engine.update(pattern) }
        }
        .onChange(of: bpmFocused) { _, focused in
            if !focused {
                commitBpmText()
            }
        }
        .onChange(of: bpmText) { _, newValue in
            let digits = String(newValue.filter { $0.isNumber }.prefix(3))
            if digits != newValue {
                bpmText = digits
                return
            }
            if let value = Int(digits), (30...300).contains(value) {
                bpm = Double(value)
            }
        }
        .onChange(of: beatsPerBar) { _, newValue in
            if currentBeat >= newValue { currentBeat = 0 }
            if isRunning { engine.update(pattern) }
        }
        .onChange(of: subdivision) { _, _ in
            if isRunning { engine.update(pattern) }
        }
        .onChange(of: accentFirst) { _, _ in
            if isRunning { engine.update(pattern) }
        }
        .onChange(of: volume) { _, newValue in
            engine.setVolume(Float(newValue))
        }
        .alert("节拍器无法启动", isPresented: Binding(get: { startFailedMessage != nil },
                                                       set: { if !$0 { startFailedMessage = nil } })) {
            Button("好", role: .cancel) { startFailedMessage = nil }
        } message: {
            Text(startFailedMessage ?? "")
        }
    }

    // MARK: - 节拍指示

    private var beatDots: some View {
        HStack(spacing: 12) {
            ForEach(0..<max(1, beatsPerBar), id: \.self) { index in
                let active = isRunning && currentBeat == index
                let isAccentDot = index == 0 && accentFirst
                Circle()
                    .fill(active ? Color.accentColor : Color.secondary.opacity(0.22))
                    .frame(width: isAccentDot ? 16 : 12, height: isAccentDot ? 16 : 12)
                    .overlay {
                        if isAccentDot {
                            Circle()
                                .stroke(Color.orange.opacity(active ? 1 : 0.55), lineWidth: 2)
                                .frame(width: 22, height: 22)
                        }
                    }
                    .scaleEffect(active ? (reduceMotion ? 1.0 : 1.2) : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: active)
            }
        }
        .frame(height: 26)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("节拍指示")
        .accessibilityValue(isRunning ? "第 \(currentBeat + 1) 拍，共 \(max(1, beatsPerBar)) 拍" : "已停止")
    }

    // MARK: - 速度

    private var bpmDisplay: some View {
        VStack(spacing: 6) {
            HStack(alignment: .center, spacing: 18) {
                nudgeButton("minus", label: "速度减一") {
                    bpm = max(30, bpm - 1)
                }

                VStack(spacing: 2) {
                    TextField("", text: $bpmText)
                        .font(.system(size: min(bpmFontSize, 100), weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .keyboardType(.numberPad)
                        .focused($bpmFocused)
                        .submitLabel(.done)
                        .onSubmit { bpmFocused = false }
                        .frame(width: bpmFieldWidth)
                        .accessibilityLabel("速度，每分钟拍数")
                        .accessibilityValue("\(Int(bpm))")

                    if bpmFocused {
                        Button("完成") {
                            bpmFocused = false
                        }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Text("BPM · 点数字可输入")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }

                nudgeButton("plus", label: "速度加一") {
                    bpm = min(300, bpm + 1)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func nudgeButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .background(Color.accentColor.opacity(0.12), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(label)
    }

    private func commitBpmText() {
        let value = Int(bpmText) ?? Int(bpm)
        let clamped = min(300, max(30, value))
        bpm = Double(clamped)
        bpmText = String(clamped)
    }

    private var actionRow: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    toggleRunning()
                } label: {
                    Label(isRunning ? "停止" : "开始",
                          systemImage: isRunning ? "stop.fill" : "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(isRunning ? .red : .accentColor)

                Button {
                    registerTap()
                } label: {
                    Label("Tap", systemImage: "hand.tap.fill")
                        .font(.headline)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityLabel("Tap 测速")
            }

            Text(tapHint)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 设置

    private var settingsSections: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("节拍")
                VStack(spacing: 0) {
                    HStack {
                        Text("每小节拍数")
                            .font(.body)
                        Spacer()
                        Text("\(beatsPerBar) 拍")
                            .font(.body)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Stepper("每小节拍数", value: $beatsPerBar, in: 1...12)
                            .labelsHidden()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    insetDivider

                    VStack(alignment: .leading, spacing: 8) {
                        Text("细分")
                            .font(.body)
                        Picker("细分", selection: $subdivision) {
                            Text("1x").tag(1)
                            Text("2x").tag(2)
                            Text("3x").tag(3)
                            Text("4x").tag(4)
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    insetDivider

                    Toggle("第一拍重音", isOn: $accentFirst)
                        .font(.body)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("声音")
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("点击音色")
                            .font(.body)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(MetronomeSound.allCases) { item in
                                    let selected = item == sound
                                    Button {
                                        soundRaw = item.rawValue
                                        engine.setSound(item)
                                        if !isRunning {
                                            engine.preview(sound: item)
                                        }
                                    } label: {
                                        Text(item.title)
                                            .font(.subheadline.weight(.medium))
                                            .padding(.horizontal, 16)
                                            .padding(.vertical, 9)
                                            .background(
                                                selected ? Color.accentColor : Color(.tertiarySystemFill),
                                                in: Capsule()
                                            )
                                            .foregroundStyle(selected ? Color.white : Color.primary)
                                    }
                                    .buttonStyle(PressableButtonStyle())
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    insetDivider

                    HStack(spacing: 12) {
                        Image(systemName: "speaker.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Slider(value: $volume, in: 0...1)
                            .accessibilityLabel("音量")
                        Image(systemName: "speaker.wave.3.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var insetDivider: some View {
        Divider()
            .padding(.leading, 16)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
    }

    // MARK: - 操作

    private func toggleRunning() {
        if isRunning {
            engine.stop()
            isRunning = false
            currentBeat = 0
        } else {
            currentBeat = 0
            isRunning = true
            engine.start(pattern: pattern, sound: sound, volume: Float(volume))
        }
    }

    private func registerTap() {
        let now = CACurrentMediaTime()
        if let last = tapTimes.last, now - last > 2.0 {
            tapTimes.removeAll()
        }
        tapTimes.append(now)
        if tapTimes.count > 5 {
            tapTimes.removeFirst(tapTimes.count - 5)
        }
        engine.tap()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        guard tapTimes.count >= 2 else {
            tapHint = "继续点，测出稳定速度…"
            return
        }
        var intervals: [Double] = []
        for index in 1..<tapTimes.count {
            intervals.append(tapTimes[index] - tapTimes[index - 1])
        }
        let average = intervals.reduce(0, +) / Double(intervals.count)
        guard average > 0 else { return }
        let newBPM = (60.0 / average).rounded()
        bpm = min(300, max(30, newBPM))
        tapHint = "已测速：\(Int(bpm)) BPM"
    }
}

// MARK: - 按压反馈

private struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
