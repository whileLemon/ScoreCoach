//
//  调音器数据模型，参考并简化自 ZenTuner（MIT License，见 ZenTuner-LICENSE.txt）
//  https://github.com/jpsim/ZenTuner
//

import Foundation
import SwiftUI

// MARK: - 频率与音分

struct Frequency: Equatable, Comparable, ExpressibleByFloatLiteral {
    private(set) var hertz: Double

    init(hertz: Double) {
        self.hertz = hertz
    }

    init(floatLiteral value: Double) {
        self.hertz = value
    }

    /// 与另一个频率的音分差
    func distance(to frequency: Frequency) -> MusicalDistance {
        MusicalDistance(cents: Float(1200.0 * log2(frequency.hertz / hertz)))
    }

    func shifted(byOctaves octaves: Int) -> Frequency {
        guard octaves != 0 else { return self }
        return Frequency(hertz: hertz * pow(2.0, Double(octaves)))
    }

    func adding(_ distance: MusicalDistance) -> Frequency {
        Frequency(hertz: hertz * pow(2.0, Double(distance.cents) / 1200.0))
    }

    static func < (lhs: Frequency, rhs: Frequency) -> Bool {
        lhs.hertz < rhs.hertz
    }

    var formatted: String {
        String(format: "%.1f Hz", hertz)
    }
}

extension Frequency {
    /// 两个频率之间的音分差
    struct MusicalDistance: Hashable {
        let cents: Float

        /// 人耳大约能分辨 5–6 音分的差距
        var isPerceptible: Bool { abs(cents) > 6 }
        var isFlat: Bool { cents < 0 }
        var isSharp: Bool { cents > 0 }

        static var octave: MusicalDistance { MusicalDistance(cents: 1200) }
    }
}

// MARK: - 十二平均律音名

enum ScaleNote: Int, CaseIterable, Identifiable {
    case C, CSharp_DFlat, D, DSharp_EFlat, E, F, FSharp_GFlat, G, GSharp_AFlat, A, ASharp_BFlat, B

    var id: Int { rawValue }

    struct Match: Hashable {
        let note: ScaleNote
        let octave: Int
        let distance: Frequency.MusicalDistance

        var frequency: Frequency { note.frequency.shifted(byOctaves: octave) }
    }

    /// 找到最接近指定频率的音名与八度（A4 = 440 Hz）
    static func closestNote(to frequency: Frequency) -> Match {
        guard frequency.hertz > 0 else {
            return Match(note: .A, octave: 4, distance: Frequency.MusicalDistance(cents: 0))
        }
        let midi = 69.0 + 12.0 * log2(frequency.hertz / 440.0)
        let rounded = Int(midi.rounded())
        let index = ((rounded % 12) + 12) % 12
        let note = ScaleNote(rawValue: index) ?? .A
        let octave = rounded / 12 - 1
        let distance = note.frequency.shifted(byOctaves: octave).distance(to: frequency)
        return Match(note: note, octave: octave, distance: distance)
    }

    /// 升号与降号两种写法
    var names: [String] {
        switch self {
        case .C:            return ["C"]
        case .CSharp_DFlat: return ["C♯", "D♭"]
        case .D:            return ["D"]
        case .DSharp_EFlat: return ["D♯", "E♭"]
        case .E:            return ["E"]
        case .F:            return ["F"]
        case .FSharp_GFlat: return ["F♯", "G♭"]
        case .G:            return ["G"]
        case .GSharp_AFlat: return ["G♯", "A♭"]
        case .A:            return ["A"]
        case .ASharp_BFlat: return ["A♯", "B♭"]
        case .B:            return ["B"]
        }
    }

    /// 标准音高下第 0 八度的频率（A4 = 440 Hz）
    var frequency: Frequency {
        switch self {
        case .C:            return 16.35160
        case .CSharp_DFlat: return 17.32391
        case .D:            return 18.35405
        case .DSharp_EFlat: return 19.44544
        case .E:            return 20.60172
        case .F:            return 21.82676
        case .FSharp_GFlat: return 23.12465
        case .G:            return 24.49971
        case .GSharp_AFlat: return 25.95654
        case .A:            return 27.5
        case .ASharp_BFlat: return 29.13524
        case .B:            return 30.86771
        }
    }
}

enum ModifierPreference: Int {
    case preferSharps, preferFlats

    var toggled: ModifierPreference {
        self == .preferSharps ? .preferFlats : .preferSharps
    }
}

extension Color {
    static var inTuneGreen: Color { .green }
    static var outOfTuneOrange: Color { .orange }
}
