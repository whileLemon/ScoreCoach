import Foundation
import SwiftUI

// MARK: - 目标与结果

struct PracticeTarget: Identifiable {
    var id: Int
    var pitches: [Int]
    var onset: Double
    var measure: Int
    var duration: Double = 1
}

struct ObservedGroup {
    var time: TimeInterval
    var pitches: [Int]
}

enum NoteVerdict {
    case correct
    case partial
    case wrong
    case missed
    case extra
}

struct NoteResult: Identifiable {
    var id = UUID()
    var measure: Int
    var expected: [Int]
    var played: [Int]
    var verdict: NoteVerdict
}

struct PracticeReport {
    var score: Int
    var pitchAccuracy: Double
    var rhythmAccuracy: Double
    var completeness: Double
    var results: [NoteResult]
    var extraCount: Int

    static let empty = PracticeReport(score: 0, pitchAccuracy: 0, rhythmAccuracy: 0,
                                      completeness: 0, results: [], extraCount: 0)
}

enum FeedbackState {
    case idle
    case listening
    case correct
    case wrong(String)
    case finished
}

// MARK: - 陪练引擎

@MainActor
final class PracticeEngine: ObservableObject {

    let targets: [PracticeTarget]
    let partName: String

    @Published private(set) var isRunning = false
    @Published private(set) var currentIndex = 0
    @Published private(set) var feedback: FeedbackState = .idle
    @Published private(set) var report: PracticeReport?
    @Published private(set) var liveLevel: Float = 0
    @Published private(set) var liveMIDI: Int?
    @Published private(set) var hitPitches: Set<Int> = []
    @Published private(set) var wrongCount = 0

    private let audio = AudioPipeline()
    private var observed: [(midi: Int, start: TimeInterval)] = []
    private var sessionStart: TimeInterval = 0
    private var lastWrongAt: TimeInterval = 0
    private var metronomeEnabled = false
    private var metronomeBPM = 80.0

    /// 开关节拍器
    func setMetronome(_ enabled: Bool) {
        metronomeEnabled = enabled
        audio.setMetronome(enabled: enabled, bpm: metronomeBPM)
    }

    /// 调整节拍器速度
    func setMetronomeTempo(_ bpm: Double) {
        metronomeBPM = min(160, max(40, bpm.rounded()))
        audio.setMetronome(enabled: metronomeEnabled, bpm: metronomeBPM)
    }

    init(score: ScoreDocument) {
        let part = score.primaryPart
        self.partName = part?.name ?? "乐器"
        self.targets = Self.buildTargets(from: part)
    }

    var currentTarget: PracticeTarget? {
        targets.indices.contains(currentIndex) ? targets[currentIndex] : nil
    }

    var progressText: String {
        guard !targets.isEmpty else { return "没有可练习的音符" }
        let measure = currentTarget?.measure ?? targets.last?.measure ?? 1
        return "第 \(measure) 小节 · \(min(currentIndex + 1, targets.count))/\(targets.count) 音"
    }

    // MARK: 开始 / 结束

    func start() {
        guard !isRunning, !targets.isEmpty else { return }
        observed.removeAll()
        currentIndex = 0
        hitPitches = []
        wrongCount = 0
        report = nil
        feedback = .listening
        sessionStart = ProcessInfo.processInfo.systemUptime

        audio.onNoteStart = { [weak self] midi, time in
            Task { @MainActor in self?.handleNote(midi: midi, at: time) }
        }
        audio.onNoteEnd = { _, _, _ in }

        do {
            audio.setMetronome(enabled: metronomeEnabled, bpm: metronomeBPM)
            try audio.start()
            isRunning = true
            startLevelPolling()
        } catch {
            feedback = .wrong("麦克风启动失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        guard isRunning else { return }
        audio.stop()
        isRunning = false
        levelTask?.cancel()
        liveLevel = 0
        feedback = .finished
        report = Self.grade(targets: targets, observed: observed)
    }

    private var levelTask: Task<Void, Never>?
    private func startLevelPolling() {
        levelTask?.cancel()
        levelTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard let self else { return }
                self.liveLevel = self.audio.level
                self.liveMIDI = self.audio.currentMIDI
            }
        }
    }

    // MARK: 实时判定

    private func handleNote(midi: Int, at time: TimeInterval) {
        guard isRunning else { return }
        observed.append((midi, time))

        guard let target = currentTarget else { return }

        if target.pitches.contains(midi) {
            hitPitches.insert(midi)
            if Set(target.pitches).isSubset(of: hitPitches) {
                feedback = .correct
                hitPitches = []
                advance()
            } else {
                feedback = .correct
            }
        } else {
            wrongCount += 1
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastWrongAt > 0.35 {
                lastWrongAt = now
                let expected = target.pitches.map { Self.name($0) }.joined(separator: " ")
                feedback = .wrong("期望 \(expected)，听到 \(Self.name(midi))")
            }
        }
    }

    private func advance() {
        if currentIndex + 1 >= targets.count {
            stop()
        } else {
            currentIndex += 1
        }
    }

    func skipCurrent() {
        guard isRunning else { return }
        hitPitches = []
        advance()
        if feedback.isFinished { return }
        feedback = .listening
    }

    // MARK: 构图练习目标

    static func buildTargets(from part: ScorePart?) -> [PracticeTarget] {
        guard let part else { return [] }
        let notes = part.mergedNotes().filter { !$0.isRest }.sorted {
            if abs($0.onset - $1.onset) < 0.001 { return $0.midi < $1.midi }
            return $0.onset < $1.onset
        }

        var targets: [PracticeTarget] = []
        var index = 0
        while index < notes.count {
            let onset = notes[index].onset
            var pitches: [Int] = []
            var measure = notes[index].measureIndex + 1
            var duration = notes[index].duration
            var cursor = index
            while cursor < notes.count, abs(notes[cursor].onset - onset) < 0.02 {
                pitches.append(notes[cursor].midi)
                measure = notes[cursor].measureIndex + 1
                duration = max(duration, notes[cursor].duration)
                cursor += 1
            }
            targets.append(PracticeTarget(id: targets.count, pitches: pitches.sorted(),
                                          onset: onset, measure: measure, duration: duration))
            index = cursor
        }
        return targets
    }

    // MARK: 打分

    static func grade(targets: [PracticeTarget], observed: [(midi: Int, start: TimeInterval)]) -> PracticeReport {
        guard !targets.isEmpty else { return .empty }

        let groups = cluster(observed)
        let alignment = align(targets: targets, observed: groups)

        var results: [NoteResult] = []
        var pitchScore = 0.0
        var timingPairs: [(expected: Double, actual: Double)] = []
        var matchedCount = 0
        var extraCount = 0

        for item in alignment {
            switch item {
            case .matched(let targetIndex, let observedIndex):
                let target = targets[targetIndex]
                let group = groups[observedIndex]
                matchedCount += 1
                let distance = pitchDistance(target.pitches, group.pitches)
                pitchScore += max(0, 1 - distance)
                timingPairs.append((target.onset, group.time))
                let verdict: NoteVerdict = distance < 0.01 ? .correct : (distance < 0.6 ? .partial : .wrong)
                results.append(NoteResult(measure: target.measure,
                                          expected: target.pitches,
                                          played: group.pitches,
                                          verdict: verdict))
            case .missed(let targetIndex):
                let target = targets[targetIndex]
                results.append(NoteResult(measure: target.measure,
                                          expected: target.pitches,
                                          played: [],
                                          verdict: .missed))
            case .extra(let observedIndex):
                extraCount += 1
                let group = groups[observedIndex]
                results.append(NoteResult(measure: 0, expected: [], played: group.pitches, verdict: .extra))
            }
        }

        let pitchAccuracy = pitchScore / Double(targets.count)
        let completeness = Double(matchedCount) / Double(targets.count)
        let rhythmAccuracy = rhythmScore(pairs: timingPairs)

        let score = Int((100 * (0.6 * pitchAccuracy + 0.25 * rhythmAccuracy + 0.15 * completeness)).rounded())
        return PracticeReport(score: max(0, min(100, score)),
                              pitchAccuracy: pitchAccuracy,
                              rhythmAccuracy: rhythmAccuracy,
                              completeness: completeness,
                              results: results,
                              extraCount: extraCount)
    }

    private static func rhythmScore(pairs: [(expected: Double, actual: Double)]) -> Double {
        guard pairs.count >= 3 else { return pairs.isEmpty ? 0 : 0.7 }

        // 用中位数估计“演奏时间 / 谱面位置”的斜率，容忍整体速度差异
        var ratios: [Double] = []
        for pair in pairs where pair.expected > 0.5 {
            ratios.append(pair.actual / pair.expected)
        }
        ratios.sort()
        let slope = ratios.isEmpty ? 0.5 : ratios[ratios.count / 2]
        guard slope > 0.01 else { return 0 }

        var total = 0.0
        for pair in pairs {
            let predicted = pair.expected * slope
            let errorInBeats = abs(pair.actual - predicted) / slope
            total += max(0, 1 - errorInBeats / 0.75)
        }
        return total / Double(pairs.count)
    }

    private static func cluster(_ observed: [(midi: Int, start: TimeInterval)]) -> [ObservedGroup] {
        guard !observed.isEmpty else { return [] }
        let sorted = observed.sorted { $0.start < $1.start }
        var groups: [ObservedGroup] = []
        var current = ObservedGroup(time: sorted[0].start, pitches: [sorted[0].midi])

        for item in sorted.dropFirst() {
            if item.start - current.time < 0.16 {
                if !current.pitches.contains(item.midi) { current.pitches.append(item.midi) }
            } else {
                groups.append(current)
                current = ObservedGroup(time: item.start, pitches: [item.midi])
            }
        }
        groups.append(current)
        return groups
    }

    // MARK: 对齐（Needleman-Wunsch）

    enum AlignmentItem {
        case matched(Int, Int)
        case missed(Int)
        case extra(Int)
    }

    static func align(targets: [PracticeTarget], observed: [ObservedGroup]) -> [AlignmentItem] {
        let n = targets.count
        let m = observed.count
        guard n > 0 else { return (0..<m).map { .extra($0) } }
        guard m > 0 else { return (0..<n).map { .missed($0) } }

        let matchCost: (Int, Int) -> Double = { i, j in
            pitchDistance(targets[i].pitches, observed[j].pitches)
        }
        let gapTarget = 1.0
        let gapObserved = 1.25

        var dp = [[Double]](repeating: [Double](repeating: 0, count: m + 1), count: n + 1)
        for i in 1...n { dp[i][0] = dp[i - 1][0] + gapTarget }
        for j in 1...m { dp[0][j] = dp[0][j - 1] + gapObserved }

        for i in 1...n {
            for j in 1...m {
                let diag = dp[i - 1][j - 1] + matchCost(i - 1, j - 1)
                let up = dp[i - 1][j] + gapTarget
                let left = dp[i][j - 1] + gapObserved
                dp[i][j] = min(diag, min(up, left))
            }
        }

        var items: [AlignmentItem] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            if i > 0, j > 0 {
                let diag = dp[i - 1][j - 1] + matchCost(i - 1, j - 1)
                if abs(dp[i][j] - diag) < 1e-9 {
                    items.append(.matched(i - 1, j - 1))
                    i -= 1; j -= 1
                    continue
                }
            }
            if i > 0, abs(dp[i][j] - (dp[i - 1][j] + gapTarget)) < 1e-9 {
                items.append(.missed(i - 1))
                i -= 1
            } else if j > 0 {
                items.append(.extra(j - 1))
                j -= 1
            } else {
                break
            }
        }
        return items.reversed()
    }

    static func pitchDistance(_ expected: [Int], _ played: [Int]) -> Double {
        guard !expected.isEmpty else { return 1 }
        guard !played.isEmpty else { return 1 }
        var total = 0.0
        for pitch in expected {
            let nearest = played.map { abs($0 - pitch) }.min() ?? 12
            total += min(Double(nearest), 6) / 6
        }
        let missing = Double(max(0, expected.count - played.count)) * 0.15
        return min(1.5, total / Double(expected.count) + missing)
    }

    static func name(_ midi: Int) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let pc = ((midi % 12) + 12) % 12
        return "\(names[pc])\(midi / 12 - 1)"
    }
}

extension FeedbackState {
    var isFinished: Bool {
        if case .finished = self { return true }
        return false
    }
}
