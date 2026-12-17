//
//  调音器界面，布局参考 ZenTuner（MIT License，见 ZenTuner-LICENSE.txt）
//

import SwiftUI

struct TunerView: View {
    @StateObject private var detector = TunerPitchDetector()
    @AppStorage("tunerModifierPreference") private var modifierRaw = ModifierPreference.preferSharps.rawValue
    @State private var modifierPreference: ModifierPreference = .preferSharps

    private var match: ScaleNote.Match {
        ScaleNote.closestNote(to: Frequency(hertz: detector.pitch))
    }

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
        VStack(spacing: 18) {
            Spacer(minLength: 12)

            if !detector.didReceiveAudio {
                Text(detector.isRunning ? "正在聆听，请拨动琴弦或发声" : "正在准备麦克风…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            // 大号音名
            HStack(alignment: .lastTextBaseline, spacing: 2) {
                Text(noteLetter)
                    .font(.system(size: 136, weight: .bold, design: .rounded))
                    .foregroundStyle(noteColor)
                if let noteModifier {
                    Text(noteModifier)
                        .font(.system(size: 48, weight: .semibold, design: .rounded))
                        .foregroundStyle(noteColor)
                        .offset(y: -56)
                }
                Text("\(match.octave)")
                    .font(.system(size: 40, weight: .medium, design: .rounded))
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
                .padding(.top, 18)

            Spacer(minLength: 12)

            if let error = detector.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 10) {
                HStack {
                    Text("基准音")
                    Spacer()
                    Text("A4 = 440 Hz")
                        .monospacedDigit()
                }
                .font(.footnote)
                .foregroundStyle(.secondary)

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
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .navigationTitle("调音器")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            modifierPreference = ModifierPreference(rawValue: modifierRaw) ?? .preferSharps
            detector.start()
        }
        .onDisappear {
            detector.stop()
        }
        .onChange(of: modifierPreference) { _, newValue in
            modifierRaw = newValue.rawValue
        }
        .alert("需要麦克风权限", isPresented: $detector.showMicrophoneAccessAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请到系统设置 → 隐私与安全性 → 麦克风，允许“弦谱”使用麦克风。")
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
                        .frame(width: 4, height: 96)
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
        .frame(height: 132)
    }

    private func tickHeight(_ index: Int) -> CGFloat {
        switch index {
        case 12: return 106
        case 7, 17: return 68
        default: return 42
        }
    }
}
