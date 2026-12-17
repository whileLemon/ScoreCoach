//
//  调音器界面，布局参考 ZenTuner（MIT License，见 ZenTuner-LICENSE.txt）
//

import SwiftUI

struct TunerView: View {
    @StateObject private var detector = TunerPitchDetector()
    @AppStorage("tunerModifierPreference") private var modifierRaw = ModifierPreference.preferSharps.rawValue
    @AppStorage("tunerReferenceA4") private var referenceA4: Double = ScaleNote.defaultReferenceA4
    @State private var modifierPreference: ModifierPreference = .preferSharps
    @State private var activeToneID: String?

    private var match: ScaleNote.Match {
        ScaleNote.closestNote(to: Frequency(hertz: detector.pitch), referenceA4: referenceA4)
    }

    private var referenceHz: Int { Int(referenceA4.rounded()) }

    private var preferredName: String {
        switch modifierPreference {
        case .preferSharps: return match.note.names.first ?? ""
        case .preferFlats: return match.note.names.last ?? ""
        }
    }

    private var noteLetter: String {
        String(preferredName.prefix(1))
    }

    private var noteModifier: String? {
        preferredName.count > 1 ? String(preferredName.suffix(1)) : nil
    }

    private var isInTune: Bool { !match.distance.isPerceptible }

    private var noteColor: Color {
        guard detector.didReceiveAudio else { return .secondary }
        return isInTune ? .inTuneGreen : .outOfTuneOrange
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 14) {
                    Spacer(minLength: 8)

                    if !detector.didReceiveAudio {
                        Text(detector.isRunning ? "正在聆听，请拨动琴弦或发声" : "正在准备麦克风…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    // 大号音名
                    HStack(alignment: .lastTextBaseline, spacing: 2) {
                        Text(noteLetter)
                            .font(.system(size: 120, weight: .bold, design: .rounded))
                            .foregroundStyle(noteColor)
                        if let noteModifier {
                            Text(noteModifier)
                                .font(.system(size: 44, weight: .semibold, design: .rounded))
                                .foregroundStyle(noteColor)
                                .offset(y: -48)
                        }
                        Text("\(match.octave)")
                            .font(.system(size: 36, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        modifierPreference = modifierPreference.toggled
                    }
                    .animation(.easeInOut(duration: 0.15), value: match)

                    Text(match.frequency.formatted)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Text(centsLabel)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(noteColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(noteColor.opacity(0.12), in: Capsule())

                    tickBar
                        .padding(.top, 8)

                    Spacer(minLength: 8)

                    if let error = detector.errorMessage {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }

                    bottomControls
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
                .frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("调音器")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            modifierPreference = ModifierPreference(rawValue: modifierRaw) ?? .preferSharps
            detector.start()
        }
        .onDisappear {
            detector.stop()
            activeToneID = nil
        }
        .onChange(of: modifierPreference) { _, newValue in
            modifierRaw = newValue.rawValue
        }
        .onChange(of: detector.isTonePlaying) { _, playing in
            if !playing { activeToneID = nil }
        }
        .alert("需要麦克风权限", isPresented: $detector.showMicrophoneAccessAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请到系统设置 → 隐私与安全性 → 麦克风，允许“弦谱”使用麦克风。")
        }
    }

    // MARK: - 底部控制

    private var bottomControls: some View {
        VStack(spacing: 12) {
            referenceControl

            toneCard

            Button {
                modifierPreference = modifierPreference.toggled
            } label: {
                Label(modifierPreference == .preferSharps ? "当前显示升号，点此切换降号" : "当前显示降号，点此切换升号",
                      systemImage: "arrow.left.arrow.right")
                    .font(.footnote)
            }
            .buttonStyle(.bordered)
        }
    }

    private var referenceControl: some View {
        HStack(spacing: 12) {
            referenceButton("minus", label: "基准音降 1 Hz") {
                adjustReference(by: -1)
            }

            VStack(spacing: 1) {
                Text("基准音")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("A4 = \(referenceHz) Hz")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            }
            .frame(minWidth: 120)

            referenceButton("plus", label: "基准音升 1 Hz") {
                adjustReference(by: 1)
            }
        }
    }

    private func referenceButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.footnote.weight(.bold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func adjustReference(by delta: Double) {
        let range = ScaleNote.referenceRange
        let updated = min(range.upperBound, max(range.lowerBound, referenceA4 + delta))
        referenceA4 = updated
        if activeToneID == "A4" {
            detector.playTone(frequency: updated, duration: 4.0)
        }
    }

    private var toneCard: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                toneButton(id: "A4",
                           title: "A4",
                           subtitle: "标准音",
                           frequency: referenceA4,
                           tint: .orange)
                ForEach(CelloString.allCases) { string in
                    toneButton(id: string.rawValue,
                               title: string.name,
                               subtitle: string.stringTitle,
                               frequency: string.frequency(referenceA4: referenceA4).hertz,
                               tint: .accentColor)
                }
            }

            Text("点击播放校准音：标准音 / 大提琴空弦")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func toneButton(id: String, title: String, subtitle: String,
                            frequency: Double, tint: Color) -> some View {
        let active = activeToneID == id
        return Button {
            toggleTone(id: id, frequency: frequency)
        } label: {
            VStack(spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                Text(subtitle)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .opacity(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
        }
        .buttonStyle(.bordered)
        .tint(active ? tint : (tint == .orange ? Color.orange.opacity(0.75) : .gray))
        .accessibilityLabel("\(subtitle) \(title)")
        .accessibilityValue(active ? "正在播放" : "未播放")
    }

    private func toggleTone(id: String, frequency: Double) {
        if activeToneID == id {
            detector.stopTone()
            activeToneID = nil
        } else {
            detector.playTone(frequency: frequency, duration: 4.0)
            activeToneID = id
        }
    }

    private var centsLabel: String {
        guard detector.didReceiveAudio else { return "— 音分" }
        let cents = Int(match.distance.cents.rounded())
        if abs(cents) <= 6 { return "音准 · \(cents >= 0 ? "+" : "")\(cents) 音分" }
        return "\(match.distance.isFlat ? "偏低" : "偏高") \(cents >= 0 ? "+" : "")\(cents) 音分"
    }

    private var tickBar: some View {
        GeometryReader { proxy in
            let clamped = max(-50, min(50, Double(match.distance.cents)))
            let width = max(1, proxy.size.width)
            ZStack {
                HStack(spacing: 0) {
                    ForEach(0..<25, id: \.self) { index in
                        Rectangle()
                            .fill(index == 12 ? Color.primary.opacity(0.7) : Color.secondary.opacity(0.5))
                            .frame(width: index == 12 ? 2 : 1, height: tickHeight(index))
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(maxHeight: .infinity)

                VStack(spacing: 4) {
                    Rectangle()
                        .fill(noteColor)
                        .frame(width: 4, height: 84)
                        .clipShape(Capsule())
                        .shadow(color: noteColor.opacity(0.5), radius: 4)
                    Text("\(Int(match.distance.cents.rounded()))¢")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .offset(x: (width / 2) * CGFloat(clamped / 50))
                .animation(.easeOut(duration: 0.18), value: match.distance.cents)
            }
        }
        .frame(height: 114)
    }

    private func tickHeight(_ index: Int) -> CGFloat {
        switch index {
        case 12: return 92
        case 7, 17: return 60
        default: return 38
        }
    }
}
