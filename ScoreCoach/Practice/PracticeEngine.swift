import Foundation
import SwiftUI

// MARK: - 跟练乐器

enum PracticeInstrument: String, CaseIterable, Identifiable {
    case piano
    case cello

    var id: String { rawValue }

    var title: String {
        switch self {
        case .piano: return "钢琴"
        case .cello: return "大提琴（音准）"
        }
    }

    /// 根据谱面声部名称猜测乐器
    static func suggested(partName: String) -> PracticeInstrument {
        let name = partName.lowercased()
        if name.contains("cello") || name.contains("violoncello") || name.contains("大提琴") {
            return .cello
        }
        return .piano
    }
}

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
    var cents: [Int: Double] = [:]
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
    var rhythmErrorBeats: Double? = nil
    var cents: Double? = nil
}

struct PracticeReport {
    var score: Int
    var pitchAccuracy: Double
    var rhythmAccuracy: Double
    var completeness: Double
    var results: [NoteResult]
    var extraCount: Int
    var intonationAccuracy: Double? = nil

    static let empty = PracticeReport(score: 0, pitchAccuracy: 0, rhythmAccuracy: 0,
                                      completeness: 0, results: [], extraCount: 0)
}

enum FeedbackState {
    case idle
    case listening
    case correct
    case warning(String)
    case wrong(String)
    case finished
}

// MARK: - 陪练引擎

@MainActor
final class PracticeEngine: ObservableObject {

    static let intonationToleranceCents = 20.0
    static let rhythmToleranceBeats = 0.45

    let targets: [PracticeTarget]
    let partName: String
    private(set) var instrument: PracticeInstrument

    @Published private(set) var isRunning = false
    @Published private(set) var currentIndex = 0
    @Published private(set) var feedback: FeedbackState = .idle
    @Published private(set) var report: PracticeReport?
    @Published private(set) var liveLevel: Float = 0
    @Published private(set) var liveMIDI: Int?
    @Published private(set) var liveCents: Double?
    @Published private(set) var rhythmHint: String?
    @Published private(set) var hitPitches: Set<Int> = []
    @Published private(set) var wrongCount = 0
    @Published private(set) var intonationErrorCount = 0

    private let audio = AudioPipeline()

    private struct ObservedNote {
        let midi: Int
        var cents: Double
        let start: TimeInterval
    }

    private var observed: [ObservedNote] = []
    private var sessionStart: TimeInterval = 0
    private var lastWrongAt: TimeInterval = 0
    private var metronomeEnabled = false
    private var metronomeBPM = 80.0

    // 大提琴音准：音高正确但音分超限时，等待用户把音调准
    private var awaitingInTuneMIDI: Int?
    // 节奏判定：已接受音符的时间与谱面位置
    private var acceptedPairs: [(expected: Double, actual: TimeInterval)] = []
    private var lastAcceptedAt: TimeInterval?
    private var lastAcceptedOnset: Double?
    private var rhythmHintTask: Task<Void, Never>?

    init(score: ScoreDocument) {
        let part = score.primaryPart
        let name = part?.name ?? "乐器"
        self.partName = name
        self.targets = Self.buildTargets(from: part)
        self.instrument = PracticeInstrument.suggested(partName: name)
    }

    /// 切换跟练乐器（开始时不可切换）
    func setInstrument(_ newValue: PracticeInstrument) {
        guard !isRunning else { return }
        instrument = newValue
    }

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
        intonationErrorCount = 0
        report = nil
        feedback = .listening
        awaitingInTuneMIDI = nil
        acceptedPairs.removeAll()
        lastAcceptedAt = nil
        lastAcceptedOnset = nil
        rhythmHintTask?.cancel()
        rhythmHint = nil
        liveCents = nil
        sessionStart = ProcessInfo.processInfo.systemUptime

        audio.onNoteStart = { [weak self] midi, cents, time in
            Task { @MainActor in self?.handleNote(midi: midi, cents: cents, at: time) }
        }
        audio.onPitchUpdate = { [weak self] midi, cents, time in
            Task { @MainActor in self?.handlePitchUpdate(midi: midi, cents: cents, at: time) }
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
        liveCents = nil
        awaitingInTuneMIDI = nil
        rhythmHintTask?.cancel()
        rhythmHintTask = nil
        rhythmHint = nil
        feedback = .finished
        let observedTuples = observed.map { (midi: $0.midi, cents: $0.cents, start: $0.start) }
        report = Self.grade(targets: targets, observed: observedTuples,
                            checkIntonation: instrument == .cello)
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
                self.liveCents = self.audio.currentCents
            }
        }
    }

    // MARK: 实时判定

    private func handleNote(midi: Int, cents: Double, at time: TimeInterval) {
        guard isRunning else { return }
        observed.append(ObservedNote(midi: midi, cents: cents, start: time))
        awaitingInTuneMIDI = nil

        guard let target = currentTarget else { return }

        if target.pitches.contains(midi) {
            if instrument == .cello, abs(cents) > Self.intonationToleranceCents {
                // 音高对了但音不准：等用户调准，通过 handlePitchUpdate 再判定通过
                awaitingInTuneMIDI = midi
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastWrongAt > 0.35 {
                    lastWrongAt = now
                    intonationErrorCount += 1
                    let amount = Int(abs(cents).rounded())
                    feedback = .warning(cents > 0
                        ? "\(Self.name(midi)) 偏高 +\(amount) 音分，请往低调一点"
                        : "\(Self.name(midi)) 偏低 -\(amount) 音分，请往高调一点")
                }
                return
            }
            acceptNote(midi: midi, cents: cents, at: time, target: target)
        } else {
            wrongCount += 1
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastWrongAt > 0.35 {
                lastWrongAt = now
                let expected = target.pitches.map { Self.name($0) }.joined(separator: " ")
                feedback = .wrong("错音：期望 \(expected)，听到 \(Self.name(midi))")
            }
        }
    }

    /// 大提琴模式下持续发声的音准变化：调准后立即通过
    private func handlePitchUpdate(midi: Int, cents: Double, at time: TimeInterval) {
        guard isRunning else { return }
        guard instrument == .cello,
              awaitingInTuneMIDI == midi,
              abs(cents) <= Self.intonationToleranceCents,
              let target = currentTarget,
              target.pitches.contains(midi) else { return }
        if let index = observed.indices.last, observed[index].midi == midi {
            observed[index].cents = cents
        }
        acceptNote(midi: midi, cents: cents, at: time, target: target)
    }

    private func acceptNote(midi: Int, cents: Double, at time: TimeInterval, target: PracticeTarget) {
        awaitingInTuneMIDI = nil
        if let hint = evaluateRhythm(for: target, at: time) {
            showRhythmHint(hint)
        }
        acceptedPairs.append((expected: target.onset, actual: time))
        lastAcceptedAt = time
        lastAcceptedOnset = target.onset

        hitPitches.insert(midi)
        if Set(target.pitches).isSubset(of: hitPitches) {
            feedback = .correct
            hitPitches = []
            advance()
        } else {
            feedback = .correct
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
        awaitingInTuneMIDI = nil
        rhythmHint = nil
        advance()
        if feedback.isFinished { return }
        feedback = .listening
    }

    // MARK: 节奏判定

    private func evaluateRhythm(for target: PracticeTarget, at time: TimeInterval) -> String? {
        guard let lastAt = lastAcceptedAt, let lastOnset = lastAcceptedOnset else { return nil }
        let expectedQuarters = target.onset - lastOnset
        guard expectedQuarters > 0.05 else { return nil }
        let actual = time - lastAt
        // 停顿过久不按节奏问题处理
        guard actual > 0.08, actual < expectedQuarters * 6 + 4 else { return nil }

        let secondsPerQuarter: Double
        if metronomeEnabled {
            secondsPerQuarter = 60.0 / metronomeBPM
        } else if let adaptive = adaptiveSecondsPerQuarter {
            secondsPerQuarter = adaptive
        } else {
            return nil
        }
        guard secondsPerQuarter > 0.05 else { return nil }

        let errorBeats = (actual - expectedQuarters * secondsPerQuarter) / secondsPerQuarter
        guard abs(errorBeats) >= Self.rhythmToleranceBeats else { return nil }
        return errorBeats > 0
            ? "节奏偏慢约 \(String(format: "%.1f", errorBeats)) 拍"
            : "节奏偏快约 \(String(format: "%.1f", -errorBeats)) 拍"
    }

    /// 未开节拍器时根据已经弹过的音估计速度（秒/四分音符）
    private var adaptiveSecondsPerQuarter: Double? {
        guard let first = acceptedPairs.first, acceptedPairs.count >= 3 else { return nil }
        var ratios: [Double] = []
        for pair in acceptedPairs.dropFirst() {
            let expectedDelta = pair.expected - first.expected
            let actualDelta = pair.actual - first.actual
            if expectedDelta > 0.5, actualDelta > 0.05 {
                ratios.append(actualDelta / expectedDelta)
            }
        }
        guard !ratios.isEmpty else { return nil }
        ratios.sort()
        return ratios[ratios.count / 2]
    }

    private func showRhythmHint(_ text: String) {
        rhythmHint = text
        rhythmHintTask?.cancel()
        rhythmHintTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            self?.rhythmHint = nil
        }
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

    static func grade(targets: [PracticeTarget],
                      observed: [(midi: Int, cents: Double, start: TimeInterval)],
                      checkIntonation: Bool = false) -> PracticeReport {
        guard !targets.isEmpty else { return .empty }

        let groups = cluster(observed)
        let alignment = align(targets: targets, observed: groups)

        var timingPairs: [(expected: Double, actual: Double)] = []
        for item in alignment {
            if case .matched(let targetIndex, let observedIndex) = item {
                timingPairs.append((targets[targetIndex].onset, groups[observedIndex].time))
            }
        }
        let slope = tempoSlope(for: timingPairs)

        var results: [NoteResult] = []
        var pitchScore = 0.0
        var matchedCount = 0
        var extraCount = 0
        var centCount = 0
        var inTuneCount = 0

        for item in alignment {
            switch item {
            case .matched(let targetIndex, let observedIndex):
                let target = targets[targetIndex]
                let group = groups[observedIndex]
                matchedCount += 1
                let distance = pitchDistance(target.pitches, group.pitches)
                pitchScore += max(0, 1 - distance)
                let verdict: NoteVerdict = distance < 0.01 ? .correct : (distance < 0.6 ? .partial : .wrong)

                var cents: Double? = nil
                let available = target.pitches.compactMap { group.cents[$0] }
                if !available.isEmpty {
                    let average = available.reduce(0, +) / Double(available.count)
                    cents = average
                    centCount += 1
                    if abs(average) <= intonationToleranceCents { inTuneCount += 1 }
                }

                var rhythmError: Double? = nil
                if let slope, slope > 0.01 {
                    rhythmError = (group.time - target.onset * slope) / slope
                }

                results.append(NoteResult(measure: target.measure,
                                          expected: target.pitches,
                                          played: group.pitches,
                                          verdict: verdict,
                                          rhythmErrorBeats: rhythmError,
                                          cents: cents))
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
        let intonationAccuracy: Double? = (checkIntonation && centCount > 0)
            ? Double(inTuneCount) / Double(centCount)
            : nil

        let score = Int((100 * (0.6 * pitchAccuracy + 0.25 * rhythmAccuracy + 0.15 * completeness)).rounded())
        return PracticeReport(score: max(0, min(100, score)),
                              pitchAccuracy: pitchAccuracy,
                              rhythmAccuracy: rhythmAccuracy,
                              completeness: completeness,
                              results: results,
                              extraCount: extraCount,
                              intonationAccuracy: intonationAccuracy)
    }

    private static func tempoSlope(for pairs: [(expected: Double, actual: Double)]) -> Double? {
        var ratios: [Double] = []
        for pair in pairs where pair.expected > 0.5 {
            ratios.append(pair.actual / pair.expected)
        }
        guard !ratios.isEmpty else { return nil }
        ratios.sort()
        return ratios[ratios.count / 2]
    }

    private static func rhythmScore(pairs: [(expected: Double, actual: Double)]) -> Double {
        guard pairs.count >= 3 else { return pairs.isEmpty ? 0 : 0.7 }
        guard let slope = tempoSlope(for: pairs), slope > 0.01 else { return 0 }

        var total = 0.0
        for pair in pairs {
            let predicted = pair.expected * slope
            let errorInBeats = abs(pair.actual - predicted) / slope
            total += max(0, 1 - errorInBeats / 0.75)
        }
        return total / Double(pairs.count)
    }

    private static func cluster(_ observed: [(midi: Int, cents: Double, start: TimeInterval)]) -> [ObservedGroup] {
        guard !observed.isEmpty else { return [] }
        let sorted = observed.sorted { $0.start < $1.start }
        var groups: [ObservedGroup] = []
        var current = ObservedGroup(time: sorted[0].start,
                                    pitches: [sorted[0].midi],
                                    cents: [sorted[0].midi: sorted[0].cents])

        for item in sorted.dropFirst() {
            if item.start - current.time < 0.16 {
                if !current.pitches.contains(item.midi) {
                    current.pitches.append(item.midi)
                    current.cents[item.midi] = item.cents
                }
            } else {
                groups.append(current)
                current = ObservedGroup(time: item.start,
                                        pitches: [item.midi],
                                        cents: [item.midi: item.cents])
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
