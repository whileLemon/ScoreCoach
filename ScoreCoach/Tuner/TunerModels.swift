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
        var referenceA4: Double = 440

        var frequency: Frequency {
            ScaleNote.standardFrequency(midi: ScaleNote.midi(note: note, octave: octave),
                                        referenceA4: referenceA4)
        }
    }

    static let defaultReferenceA4 = 440.0
    static let referenceRange = 415.0...466.0

    static func midi(note: ScaleNote, octave: Int) -> Int {
        (octave + 1) * 12 + note.rawValue
    }

    /// 某个 MIDI 音高在指定基准音（A4）下的频率
    static func standardFrequency(midi: Int, referenceA4: Double = defaultReferenceA4) -> Frequency {
        Frequency(hertz: referenceA4 * pow(2.0, Double(midi - 69) / 12.0))
    }

    /// 找到最接近指定频率的音名与八度（默认 A4 = 440 Hz，可指定其他基准音）
    static func closestNote(to frequency: Frequency, referenceA4: Double = defaultReferenceA4) -> Match {
        guard frequency.hertz > 0 else {
            return Match(note: .A, octave: 4,
                         distance: Frequency.MusicalDistance(cents: 0),
                         referenceA4: referenceA4)
        }
        let midi = 69.0 + 12.0 * log2(frequency.hertz / referenceA4)
        let rounded = Int(midi.rounded())
        let index = ((rounded % 12) + 12) % 12
        let note = ScaleNote(rawValue: index) ?? .A
        let octave = Int(floor(Double(rounded) / 12.0)) - 1
        let expected = standardFrequency(midi: rounded, referenceA4: referenceA4)
        let distance = expected.distance(to: frequency)
        return Match(note: note, octave: octave, distance: distance, referenceA4: referenceA4)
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

/// 大提琴四根空弦，用于播放校准音
enum CelloString: String, CaseIterable, Identifiable {
    case c2, g2, d3, a3

    var id: String { rawValue }

    var midi: Int {
        switch self {
        case .c2: return 36
        case .g2: return 43
        case .d3: return 50
        case .a3: return 57
        }
    }

    var name: String {
        switch self {
        case .c2: return "C2"
        case .g2: return "G2"
        case .d3: return "D3"
        case .a3: return "A3"
        }
    }

    var stringTitle: String {
        switch self {
        case .c2: return "C 弦"
        case .g2: return "G 弦"
        case .d3: return "D 弦"
        case .a3: return "A 弦"
        }
    }

    func frequency(referenceA4: Double) -> Frequency {
        ScaleNote.standardFrequency(midi: midi, referenceA4: referenceA4)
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
