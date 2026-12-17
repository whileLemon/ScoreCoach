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

/// 跟练模式：等待模式（弹对才前进） / 流式跟拍模式（不停顿连续演奏，光标自动跟随）
enum PracticeMode: String, CaseIterable, Identifiable {
    case waitForNote
    case streaming

    var id: String { rawValue }

    var title: String {
        switch self {
        case .waitForNote: return "等待模式"
        case .streaming: return "流式跟拍"
        }
    }
}

// MARK: - 目标与结果

/// 可选练习声部：某个 Part 的某个谱表 / 某个 voice（单谱表、单 voice 则对应字段为 nil）
struct PracticePartOption: Identifiable, Equatable {
    let id: Int
    let partIndex: Int
    let staff: Int?
    let voice: Int?
    let title: String
    /// 该选项是否包含多音/和弦（单一旋律声部为 false）
    let isPolyphonic: Bool
}

struct PracticeTarget: Identifiable {
    var id: Int
    var pitches: [Int]
    /// 全曲范围的四分音符位置
    var onset: Double
    /// 小节内的四分音符位置（用于光标逐音跟随）
    var beat: Double = 0
    var measure: Int
    var duration: Double = 1
    /// 该小节的调号（升号为正、降号为负）
    var fifths: Int = 0
    /// 目标来源：声部序号、谱表、声部编号
    var partIndex: Int = 0
    var staff: Int = 1
    var voice: Int = 1
    /// 每个音高来自哪个谱表（用于报告“左手/右手漏音、哪只手慢”）
    var staffByPitch: [Int: Int] = [:]

    var isChord: Bool { pitches.count > 1 }
}

/// 跟练过程中采集到的一次发音事件
struct PracticeObserved {
    var midi: Int
    /// 起音时的音分偏差
    var cents: Double
    var start: TimeInterval
    var duration: TimeInterval? = nil
    /// 起音后采集到的音分样本（用于揉弦/稳定段统计）
    var centsSamples: [Double] = []
    /// 8ms 之后稳定发声段的音分样本，音准统计优先使用它
    var stableCentsSamples: [Double] = []
    /// 起音偏了、随后滑准的音分（识别 scooping）
    var scoopingCents: Double? = nil

    /// 用稳定段中位数抑制揉弦与起弓瞬态；样本不足时退回起音段
    var effectiveCents: Double {
        if stableCentsSamples.count >= 3 {
            let sorted = stableCentsSamples.sorted()
            return sorted[sorted.count / 2]
        }
        guard centsSamples.count >= 3 else { return cents }
        let sorted = centsSamples.sorted()
        return sorted[sorted.count / 2]
    }
}

struct ObservedGroup {
    var time: TimeInterval
    var pitches: [Int]
    var cents: [Int: Double] = [:]
    var scooping: [Int: Double] = [:]
    var duration: TimeInterval? = nil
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
    /// 录音回放定位（相对本轮开始）
    var time: TimeInterval? = nil
    /// 实际保持的拍数（有收音数据时）
    var actualDurationBeats: Double? = nil
    /// 由离线分析给出的诊断建议（调号遗漏、滑音、时值不足等）
    var suggestions: [String] = []
    /// 多音/和弦目标：单音检测无法完整校验，不计入准确率与完整度
    var isChordTarget: Bool = false
}

/// 按弦统计的音准画像
struct IntonationProfile: Identifiable {
    var id: String { label }
    let label: String
    let medianCents: Double
    let count: Int

    var advice: String {
        let amount = Int(abs(medianCents).rounded())
        if amount < 8 { return "基本准" }
        return medianCents > 0 ? "整体偏高 +\(amount)¢" : "整体偏低 -\(amount)¢"
    }
}

/// 局部速度漂移点
struct TempoDriftPoint: Identifiable {
    var id: Int { measure }
    let measure: Int
    let bpm: Double
}

struct PracticeReport {
    var score: Int
    var pitchAccuracy: Double
    var rhythmAccuracy: Double
    var completeness: Double
    var results: [NoteResult]
    var extraCount: Int
    var intonationAccuracy: Double? = nil
    var intonationProfile: [IntonationProfile] = []
    var tempoDrift: [TempoDriftPoint] = []
    var baselineBPM: Double? = nil
    var recordingURL: URL? = nil
    /// 平均节拍偏差（拍）
    var averageRhythmDeviationBeats: Double? = nil
    /// 时值保持达标率（需要 onNoteEnd 收音时长数据）
    var durationAccuracy: Double? = nil
    /// 本轮多音/和弦目标数量
    var chordTargetCount: Int = 0
    /// 是否启用了 Basic Pitch 复音识别（启用后和弦目标按真实同时发声计入统计）
    var polyphonicVerified: Bool = false

    static let empty = PracticeReport(score: 0, pitchAccuracy: 0, rhythmAccuracy: 0,
                                      completeness: 0, results: [], extraCount: 0)

    var missedCount: Int {
        results.filter { (!$0.isChordTarget || polyphonicVerified) && $0.verdict == .missed }.count
    }
    var wrongPitchCount: Int {
        results.filter { (!$0.isChordTarget || polyphonicVerified) && $0.verdict == .wrong }.count
    }
    var partialCount: Int {
        results.filter { (!$0.isChordTarget || polyphonicVerified) && $0.verdict == .partial }.count
    }
}

enum FeedbackState {
    case idle
    case listening
    case correct
    case warning(String)
    case wrong(String)
    case finished
}

/// 钢琴复音识别状态：只有模型实际加载成功并完成一次推理自检才算 active
enum PolyphonicStatus: Equatable {
    /// 尚未开始，未做加载/推理自检
    case notPrepared
    /// 正在后台加载模型并做推理自检（期间先按单音模式检测）
    case preparing
    /// Basic Pitch 模型已成功加载并通过推理自检
    case active
    /// Basic Pitch 不可用，已回退到 YIN 单音检测（附带原因）
    case monoFallback(String)
}

// MARK: - 陪练引擎

@MainActor
final class PracticeEngine: ObservableObject {

    static let intonationToleranceCents = 20.0
    static let rhythmToleranceBeats = 0.45
    /// YIN 检测置信度低于该值时视为「无法可靠判断」，不直接判错
    static let minimumClarity = 0.5

    let partOptions: [PracticePartOption]
    private let parts: [ScorePart]
    @Published private(set) var targets: [PracticeTarget]
    @Published private(set) var partName: String
    @Published private(set) var selectedOptionID: Int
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
    /// 自动向前跟谱后记录的跳转前位置，用于一键撤回
    @Published private(set) var lastAutoJumpFrom: Int?
    @Published private(set) var practiceMode: PracticeMode = .waitForNote
    @Published private(set) var polyphonicEnabled = false
    @Published private(set) var polyphonicStatus: PolyphonicStatus = .notPrepared

    private let audio = AudioPipeline()
    private let transcriber = BasicPitchTranscriber()
    /// 用于作废过期的异步模型准备回调（停止/切换乐器后忽略旧回调）
    private var polyphonicPrepID = UUID()
    private var polyphonicSuggestions: [(time: TimeInterval, text: String)] = []
    private var chordBufferTargetIndex: Int?
    private var chordBufferPitches: Set<Int> = []
    private var chordBufferFirstTime: TimeInterval?
    private var chordBufferStaffTimes: [Int: TimeInterval] = [:]
    private var chordFlushTask: Task<Void, Never>?
    /// 流式模式下用于合并同一时间窗复音起音的状态（用于左右手滞后统计）
    private var streamingBufferPitches: Set<Int> = []
    private var streamingBufferFirstTime: TimeInterval?
    private var streamingBufferPitchTimes: [Int: TimeInterval] = [:]
    private var streamingBufferTask: Task<Void, Never>?
    private var lastHandLagTargetIndex: Int?

    private var observed: [PracticeObserved] = []
    private var sessionStart: TimeInterval = 0
    private var lastWrongAt: TimeInterval = 0
    private var metronomeEnabled = false
    private var metronomeBPM = 80.0
    private var recordingURL: URL?

    // 节奏判定：已接受音符的时间与谱面位置
    private var acceptedPairs: [(expected: Double, actual: TimeInterval)] = []
    private var lastAcceptedAt: TimeInterval?
    private var lastAcceptedOnset: Double?
    private var rhythmHintTask: Task<Void, Never>?

    init(score: ScoreDocument) {
        let parts = score.parts
        let options = Self.makeOptions(from: parts)
        let defaultInstrument: PracticeInstrument
        let defaultOption: PracticePartOption
        if let celloPartIndex = parts.firstIndex(where: { PracticeInstrument.suggested(partName: $0.name) == .cello }) {
            defaultInstrument = .cello
            let celloOptions = options.filter { $0.partIndex == celloPartIndex }
            // 优先 voice 1 / 单声部选项（通常为旋律），避免默认落到包含多声部的全谱
            defaultOption = celloOptions.first(where: { $0.staff == nil && $0.voice != nil })
                ?? celloOptions.first(where: { $0.voice != nil })
                ?? celloOptions.first
                ?? options[0]
        } else {
            defaultInstrument = .piano
            defaultOption = options[0]
        }
        self.parts = parts
        self.partOptions = options
        self.instrument = defaultInstrument
        self.selectedOptionID = defaultOption.id
        self.partName = defaultOption.title
        self.targets = Self.buildTargets(parts: parts, option: defaultOption,
                                         monophonic: defaultInstrument == .cello)
    }

    /// 列出可练习的声部/谱表/voice：合奏谱可先选大提琴或钢琴；多 voice 时拆成独立选项让用户自己选旋律
    static func makeOptions(from parts: [ScorePart]) -> [PracticePartOption] {
        var options: [PracticePartOption] = []

        func appendOptions(partIndex: Int, staff: Int?, scopeTitle: String, notes: [ScoreNote]) {
            let voices = Array(Set(notes.map { $0.voice })).sorted()
            if voices.count > 1 {
                for voice in voices {
                    let voiceNotes = notes.filter { $0.voice == voice }
                    options.append(PracticePartOption(id: options.count, partIndex: partIndex,
                                                      staff: staff, voice: voice,
                                                      title: "\(scopeTitle) · 声部 \(voice)",
                                                      isPolyphonic: hasSimultaneousPitches(voiceNotes)))
                }
            } else {
                options.append(PracticePartOption(id: options.count, partIndex: partIndex,
                                                  staff: staff, voice: voices.first,
                                                  title: scopeTitle,
                                                  isPolyphonic: hasSimultaneousPitches(notes)))
            }
        }

        for (partIndex, part) in parts.enumerated() {
            let baseName = part.name.isEmpty ? "声部 \(partIndex + 1)" : part.name
            let pitchedNotes = part.notes.filter { !$0.isRest }
            if part.staves > 1 {
                for staff in 1...part.staves {
                    let suffix: String
                    switch (part.staves, staff) {
                    case (2, 1): suffix = "上谱表"
                    case (2, 2): suffix = "下谱表"
                    default: suffix = "谱表 \(staff)"
                    }
                    let staffNotes = pitchedNotes.filter { $0.staff == staff }
                    appendOptions(partIndex: partIndex, staff: staff,
                                  scopeTitle: "\(baseName) · \(suffix)", notes: staffNotes)
                }
                appendOptions(partIndex: partIndex, staff: nil,
                              scopeTitle: "\(baseName) · 全谱", notes: pitchedNotes)
            } else {
                appendOptions(partIndex: partIndex, staff: nil,
                              scopeTitle: baseName, notes: pitchedNotes)
            }
        }
        if options.isEmpty {
            options.append(PracticePartOption(id: 0, partIndex: 0, staff: nil, voice: nil,
                                              title: "乐器", isPolyphonic: false))
        }
        return options
    }

    private static func hasSimultaneousPitches(_ notes: [ScoreNote]) -> Bool {
        var byOnset: [Int: Set<Int>] = [:]
        for note in notes {
            let key = Int((note.onset * 50).rounded())
            byOnset[key, default: []].insert(note.midi)
        }
        return byOnset.values.contains { $0.count > 1 }
    }

    /// 选择练习声部/谱表（开始时不可切换）
    func setOption(_ id: Int) {
        guard !isRunning, let option = partOptions.first(where: { $0.id == id }) else { return }
        selectedOptionID = id
        partName = option.title
        if parts.indices.contains(option.partIndex) {
            instrument = PracticeInstrument.suggested(partName: parts[option.partIndex].name)
        }
        targets = Self.buildTargets(parts: parts, option: option, monophonic: instrument == .cello)
        currentIndex = 0
        lastAutoJumpFrom = nil
        report = nil
        feedback = .idle
        polyphonicEnabled = false
        polyphonicStatus = .notPrepared
    }

    /// 切换跟练模式（开始时不可切换）
    func setMode(_ newValue: PracticeMode) {
        guard !isRunning else { return }
        practiceMode = newValue
        currentIndex = 0
        lastAutoJumpFrom = nil
        hitPitches = []
        report = nil
        feedback = .idle
    }

    /// 切换跟练乐器（开始时不可切换）；大提琴自动切到单音旋律目标
    func setInstrument(_ newValue: PracticeInstrument) {
        guard !isRunning else { return }
        instrument = newValue
        if let option = partOptions.first(where: { $0.id == selectedOptionID }) {
            targets = Self.buildTargets(parts: parts, option: option, monophonic: newValue == .cello)
        }
        currentIndex = 0
        lastAutoJumpFrom = nil
        report = nil
        feedback = .idle
        polyphonicEnabled = false
        polyphonicStatus = .notPrepared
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

    var currentOption: PracticePartOption? {
        partOptions.first { $0.id == selectedOptionID }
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
        lastAutoJumpFrom = nil
        hitPitches = []
        wrongCount = 0
        intonationErrorCount = 0
        report = nil
        feedback = .listening
        acceptedPairs.removeAll()
        lastAcceptedAt = nil
        lastAcceptedOnset = nil
        rhythmHintTask?.cancel()
        rhythmHint = nil
        liveCents = nil
        sessionStart = ProcessInfo.processInfo.systemUptime
        polyphonicSuggestions.removeAll()
        chordFlushTask?.cancel()
        chordFlushTask = nil
        chordBufferTargetIndex = nil
        chordBufferPitches = []
        chordBufferFirstTime = nil
        chordBufferStaffTimes = [:]
        clearStreamingOnsetBuffer()
        lastHandLagTargetIndex = nil

        // 钢琴优先走 Basic Pitch 复音识别；只有模型成功加载并通过推理自检才启用，
        // 任何失败都明确回退到 YIN 单音检测，避免钢琴跟练完全没反应。
        // 模型准备放在后台队列执行，不阻塞开始按钮；准备期间先按单音模式检测。
        transcriber.onOnset = nil
        transcriber.onFailure = nil
        audio.onDownsampled = nil
        let prepID = UUID()
        polyphonicPrepID = prepID
        if instrument == .piano {
            transcriber.reset()
            if transcriber.isReady {
                enablePolyphony()
            } else {
                polyphonicEnabled = false
                polyphonicStatus = .preparing
                transcriber.prepareAsync { [weak self] failure in
                    guard let self else { return }
                    guard self.polyphonicPrepID == prepID, self.isRunning,
                          self.instrument == .piano else { return }
                    if let failure {
                        self.audio.onDownsampled = nil
                        self.transcriber.onOnset = nil
                        self.transcriber.onFailure = nil
                        self.polyphonicEnabled = false
                        self.polyphonicStatus = .monoFallback(failure)
                    } else {
                        self.enablePolyphony()
                        self.showRhythmHint("Basic Pitch 复音识别已就绪")
                    }
                }
                // 准备期间也持续缓冲音频，模型就绪后立即开始复音推理
                audio.onDownsampled = { [weak self] samples, rate in
                    self?.transcriber.append(samples, rate: rate)
                }
            }
        } else {
            polyphonicEnabled = false
            polyphonicStatus = .notPrepared
        }

        // 同步录音，供赛后按错处回放
        let recordDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PracticeRecordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: recordDirectory, withIntermediateDirectories: true)
        let url = recordDirectory.appendingPathComponent("session-latest.caf")
        recordingURL = url
        audio.setRecordingDestination(url)

        audio.onNoteStart = { [weak self] midi, cents, time, clarity in
            Task { @MainActor in
                self?.handleNote(midi: midi, cents: cents, clarity: clarity, at: time)
            }
        }
        audio.onPitchUpdate = { [weak self] midi, cents, time in
            Task { @MainActor in self?.handlePitchUpdate(midi: midi, cents: cents, at: time) }
        }
        audio.onNoteEnd = { [weak self] midi, startTime, endTime in
            Task { @MainActor in
                self?.handleNoteEnd(midi: midi, start: startTime, end: endTime)
            }
        }

        do {
            audio.setMetronome(enabled: metronomeEnabled, bpm: metronomeBPM)
            try audio.start()
            isRunning = true
            startLevelPolling()
        } catch {
            audio.setRecordingDestination(nil)
            recordingURL = nil
            feedback = .wrong("麦克风启动失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        guard isRunning else { return }
        let pendingEnd = audio.stop()
        audio.onDownsampled = nil
        polyphonicPrepID = UUID()
        isRunning = false
        levelTask?.cancel()
        liveLevel = 0
        liveCents = nil
        rhythmHintTask?.cancel()
        rhythmHintTask = nil
        rhythmHint = nil
        chordFlushTask?.cancel()
        chordFlushTask = nil
        chordBufferTargetIndex = nil
        chordBufferPitches = []
        chordBufferFirstTime = nil
        chordBufferStaffTimes = [:]
        clearStreamingOnsetBuffer()
        transcriber.onOnset = nil
        transcriber.onFailure = nil
        transcriber.reset()
        feedback = .finished
        // 停止时仍按住/正在响的最后一个音：在 grade 前同步补写时长，避免等 onNoteEnd 的下一次主线程调度
        if let pendingEnd {
            handleNoteEnd(midi: pendingEnd.midi, start: pendingEnd.start, end: pendingEnd.end)
        }
        let url = recordingURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        recordingURL = nil
        report = Self.grade(targets: targets, observed: observed,
                            checkIntonation: instrument == .cello,
                            recordingURL: url,
                            polyphonicVerified: polyphonicEnabled,
                            extraSuggestions: polyphonicSuggestions)
        polyphonicEnabled = false
        if polyphonicStatus == .preparing {
            polyphonicStatus = .notPrepared
        }
    }

    /// 启用 Basic Pitch 复音识别：挂上起音回调、运行期失败回调与音频流
    private func enablePolyphony() {
        polyphonicEnabled = true
        polyphonicStatus = .active
        transcriber.onOnset = { [weak self] onset in
            Task { @MainActor in self?.handlePolyphonicOnset(onset) }
        }
        transcriber.onFailure = { [weak self] reason in
            Task { @MainActor in self?.fallBackToMonophonic(reason) }
        }
        audio.onDownsampled = { [weak self] samples, rate in
            self?.transcriber.append(samples, rate: rate)
        }
    }

    /// Basic Pitch 运行中失败：立即切回 YIN 单音检测，并让界面明确显示当前为单音模式
    private func fallBackToMonophonic(_ reason: String) {
        guard isRunning, polyphonicEnabled else { return }
        polyphonicEnabled = false
        polyphonicStatus = .monoFallback(reason)
        audio.onDownsampled = nil
        transcriber.onOnset = nil
        transcriber.onFailure = nil
        chordFlushTask?.cancel()
        chordFlushTask = nil
        chordBufferTargetIndex = nil
        chordBufferPitches = []
        chordBufferFirstTime = nil
        chordBufferStaffTimes = [:]
        clearStreamingOnsetBuffer()
        hitPitches = []
        feedback = .listening
        showRhythmHint("Basic Pitch 不可用（\(reason)），已切回单音模式")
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

    private func handleNote(midi: Int, cents: Double, clarity: Double, at time: TimeInterval) {
        guard isRunning else { return }
        // 钢琴模式下由 Basic Pitch 复音事件统一处理，避免 YIN 单音结果重复判定
        guard !polyphonicEnabled else { return }
        // 置信度不足时不判对也不判错，避免把环境噪声/弱音误判成错音
        guard clarity >= Self.minimumClarity else {
            feedback = .warning("收音不够清晰，无法可靠判断；请靠近麦克风或在安静环境重试")
            return
        }
        observed.append(PracticeObserved(midi: midi, cents: cents, start: time))

        // 流式跟拍：不等待、不打断，只记录并让光标跟随
        if practiceMode == .streaming {
            updateStreamingFollow(pitches: [midi], at: time)
            return
        }

        guard let target = currentTarget else { return }

        // 实时乐谱跟随：只有时间窗口、连续音符与音高同时满足时才向前跟 1~2 个目标
        var matchedIndex: Int? = target.pitches.contains(midi) ? currentIndex : nil
        if matchedIndex == nil {
            matchedIndex = allowedLookaheadMatch(midi: midi, at: time)
        }

        guard let index = matchedIndex else {
            wrongCount += 1
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastWrongAt > 0.35 {
                lastWrongAt = now
                let expected = target.pitches.map { Self.name($0) }.joined(separator: " ")
                feedback = .wrong("错音：期望 \(expected)，听到 \(Self.name(midi))")
            }
            return
        }

        if index != currentIndex {
            lastAutoJumpFrom = currentIndex
            currentIndex = index
            hitPitches = []
            let matched = targets[index]
            showRhythmHint("已自动跟到第 \(matched.measure) 小节（可在下方撤回跳转）")
        }

        let matchedTarget = targets[index]
        let offPitch = instrument == .cello && abs(cents) > Self.intonationToleranceCents
        acceptNote(midi: midi, cents: cents, at: time, target: matchedTarget)
        if offPitch {
            // 起音就偏了：记录「起音偏高/偏低」并保留提示，但立即放行，不鼓励靠滑音找音
            recordIntonationIssue(midi: midi, cents: cents)
        }
    }

    // MARK: 钢琴复音（Basic Pitch）

    private func handlePolyphonicOnset(_ onset: PolyphonicOnset) {
        guard isRunning, polyphonicEnabled else { return }
        for midi in onset.pitches {
            observed.append(PracticeObserved(midi: midi, cents: 0, start: onset.time))
        }

        if practiceMode == .streaming {
            // 同一时间窗的复音起音先合并，再交给流式跟谱；同时保留每个音的起音时间用于左右手滞后统计
            for pitch in onset.pitches {
                streamingBufferPitches.insert(pitch)
                if streamingBufferPitchTimes[pitch] == nil {
                    streamingBufferPitchTimes[pitch] = onset.time
                }
            }
            if streamingBufferFirstTime == nil { streamingBufferFirstTime = onset.time }
            if streamingBufferTask == nil {
                streamingBufferTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        self?.flushStreamingOnsets()
                    }
                }
            }
            return
        }

        guard let target = currentTarget else { return }

        // 单音目标：命中任意一个即算通过；都未命中则提示错音
        if !target.isChord {
            let matched = target.pitches.filter { onset.pitches.contains($0) }
            guard !matched.isEmpty else {
                wrongCount += 1
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastWrongAt > 0.35 {
                    lastWrongAt = now
                    let expected = target.pitches.map { Self.name($0) }.joined(separator: " ")
                    let heard = onset.pitches.map { Self.name($0) }.joined(separator: " ")
                    feedback = .wrong("错音：期望 \(expected)，听到 \(heard)")
                }
                return
            }
            var staffTimes: [Int: TimeInterval] = [:]
            for pitch in matched { staffTimes[pitch] = onset.time }
            acceptPolyphonicTarget(target, played: matched, at: onset.time, staffTimes: staffTimes)
            return
        }

        // 和弦目标：0.18s 时间窗内累计同时起音的各音，再判定漏音 / 双手不同步
        let matched = target.pitches.filter { onset.pitches.contains($0) }
        guard !matched.isEmpty else {
            wrongCount += 1
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastWrongAt > 0.35 {
                lastWrongAt = now
                let expected = target.pitches.map { Self.name($0) }.joined(separator: " ")
                let heard = onset.pitches.map { Self.name($0) }.joined(separator: " ")
                feedback = .wrong("听到 \(heard)，期望和弦 \(expected)")
            }
            return
        }

        if chordBufferTargetIndex != currentIndex {
            chordBufferTargetIndex = currentIndex
            chordBufferPitches = []
            chordBufferFirstTime = nil
            chordBufferStaffTimes = [:]
        }
        if chordBufferFirstTime == nil { chordBufferFirstTime = onset.time }
        for pitch in matched {
            chordBufferPitches.insert(pitch)
            if chordBufferStaffTimes[pitch] == nil { chordBufferStaffTimes[pitch] = onset.time }
        }

        let accumulated = chordBufferPitches
        if target.pitches.allSatisfy({ accumulated.contains($0) }) {
            flushChord(target)
        } else if chordFlushTask == nil {
            chordFlushTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.isRunning, let current = self.currentTarget else { return }
                    self.flushChord(current)
                }
            }
        }
    }

    private func flushChord(_ target: PracticeTarget) {
        chordFlushTask?.cancel()
        chordFlushTask = nil
        guard chordBufferTargetIndex == currentIndex, !chordBufferPitches.isEmpty else { return }
        let played = target.pitches.filter { chordBufferPitches.contains($0) }
        let firstTime = chordBufferFirstTime ?? ProcessInfo.processInfo.systemUptime
        let staffTimes = chordBufferStaffTimes
        chordBufferTargetIndex = nil
        chordBufferPitches = []
        chordBufferFirstTime = nil
        chordBufferStaffTimes = [:]
        acceptPolyphonicTarget(target, played: played, at: firstTime, staffTimes: staffTimes)
    }

    private func acceptPolyphonicTarget(_ target: PracticeTarget, played: [Int],
                                        at time: TimeInterval, staffTimes: [Int: TimeInterval]) {
        let missing = target.pitches.filter { !played.contains($0) }
        var suggestions: [String] = []
        if !missing.isEmpty {
            let missingNames = missing.map { pitch -> String in
                let staff = target.staffByPitch[pitch]
                let hand = staff.map { handName(staff: $0) } ?? ""
                return hand.isEmpty ? Self.name(pitch) : "\(Self.name(pitch))（\(hand)）"
            }.joined(separator: "、")
            let expected = target.pitches.map { Self.name($0) }.joined(separator: " ")
            feedback = .warning("和弦漏了 \(missingNames)（谱面应 \(expected)）")
            suggestions.append("和弦漏了 \(missingNames)")
        } else {
            feedback = .correct
        }

        // 双手同步：同一和弦中不同谱表的最早起音时间差
        var earliestByStaff: [Int: TimeInterval] = [:]
        for pitch in played {
            let staff = target.staffByPitch[pitch] ?? target.staff
            let onset = staffTimes[pitch] ?? time
            if let existing = earliestByStaff[staff] {
                earliestByStaff[staff] = min(existing, onset)
            } else {
                earliestByStaff[staff] = onset
            }
        }
        if earliestByStaff.count >= 2,
           let slowStaff = earliestByStaff.max(by: { $0.value < $1.value })?.key,
           let fastStaff = earliestByStaff.min(by: { $0.value < $1.value })?.key,
           let slowTime = earliestByStaff[slowStaff],
           let fastTime = earliestByStaff[fastStaff] {
            let lagMs = Int(((slowTime - fastTime) * 1000).rounded())
            if lagMs >= 50 {
                let text = "\(handName(staff: slowStaff))比\(handName(staff: fastStaff))慢约 \(lagMs) ms"
                suggestions.append(text)
                if case .correct = feedback {
                    feedback = .warning(text)
                }
            }
        }

        if !suggestions.isEmpty {
            polyphonicSuggestions.append((time, suggestions.joined(separator: "；")))
        }
        if let hint = evaluateRhythm(for: target, at: time) {
            showRhythmHint(hint)
        }
        acceptedPairs.append((expected: target.onset, actual: time))
        lastAcceptedAt = time
        lastAcceptedOnset = target.onset
        hitPitches = []
        advance()
    }

    private func handName(staff: Int) -> String {
        switch staff {
        case 1: return "右手/上谱表"
        case 2: return "左手/下谱表"
        default: return "谱表 \(staff)"
        }
    }

    private func clearStreamingOnsetBuffer() {
        streamingBufferTask?.cancel()
        streamingBufferTask = nil
        streamingBufferPitches = []
        streamingBufferFirstTime = nil
        streamingBufferPitchTimes = [:]
    }

    /// 流式模式下把同一时间窗内累积的复音起音合并后交给跟谱匹配
    private func flushStreamingOnsets() {
        streamingBufferTask?.cancel()
        streamingBufferTask = nil
        guard practiceMode == .streaming, !streamingBufferPitches.isEmpty else {
            streamingBufferPitches = []
            streamingBufferFirstTime = nil
            streamingBufferPitchTimes = [:]
            return
        }
        let pitches = Array(streamingBufferPitches).sorted()
        let firstTime = streamingBufferFirstTime ?? ProcessInfo.processInfo.systemUptime
        let pitchTimes = streamingBufferPitchTimes
        streamingBufferPitches = []
        streamingBufferFirstTime = nil
        streamingBufferPitchTimes = [:]
        updateStreamingFollow(pitches: pitches, at: firstTime, pitchTimes: pitchTimes)
    }

    // MARK: 流式跟拍（连续演奏，不停顿等待）

    /// 流式模式下的速度参考：开了节拍器用节拍器速度，否则用已匹配音符估计的自适应速度
    private var streamingSecondsPerQuarter: Double? {
        if metronomeEnabled { return 60.0 / metronomeBPM }
        return adaptiveSecondsPerQuarter
    }

    /// 轻量在线跟谱：不打断演奏，但光标只在音高与时间都吻合时才前移。
    /// - 有速度参考时：在当前目标之后的小窗口内寻找音高相交且演奏间隔与谱面节拍吻合的目标；
    ///   时间不吻合就不猜测跳转，只在当前目标音高命中时前移并重新校准时间锚点。
    /// - 没有速度参考或停顿过久时：只做最多跨 2 个目标的保守匹配，避免重复音/同音旋律跳错。
    private func updateStreamingFollow(pitches: [Int], at time: TimeInterval,
                                       pitchTimes: [Int: TimeInterval] = [:]) {
        guard practiceMode == .streaming, !targets.isEmpty else { return }
        let pitchSet = Set(pitches)

        if let lastAt = lastAcceptedAt, let lastOnset = lastAcceptedOnset,
           let secondsPerQuarter = streamingSecondsPerQuarter {
            let actualElapsed = time - lastAt
            if actualElapsed >= 0.08, actualElapsed <= 6 {
                let windowEnd = min(targets.count - 1, currentIndex + 12)
                if currentIndex <= windowEnd {
                    for candidate in currentIndex...windowEnd {
                        let target = targets[candidate]
                        guard !pitchSet.isDisjoint(with: target.pitches) else { continue }
                        let expectedElapsed = (target.onset - lastOnset) * secondsPerQuarter
                        guard expectedElapsed > 0.05 else { continue }
                        let tolerance = max(0.45, expectedElapsed * 0.4)
                        if abs(actualElapsed - expectedElapsed) <= tolerance {
                            commitStreamingMatch(at: candidate, time: time, pitchTimes: pitchTimes)
                            return
                        }
                    }
                }
                // 时间不吻合：保持光标不跳转；仅当当前目标本身命中时前移，并把时间锚点重新对准当前演奏
                if !pitchSet.isDisjoint(with: targets[currentIndex].pitches) {
                    commitStreamingMatch(at: currentIndex, time: time, pitchTimes: pitchTimes)
                } else {
                    feedback = .listening
                }
                return
            }
        }

        // 无速度参考或停顿过久：只做小范围保守匹配
        let lookaheadEnd = min(targets.count - 1, currentIndex + 2)
        if let found = (currentIndex...lookaheadEnd).first(where: { !pitchSet.isDisjoint(with: targets[$0].pitches) }) {
            if let lastAt = lastAcceptedAt, time - lastAt > 6 {
                acceptedPairs.removeAll()
            }
            commitStreamingMatch(at: found, time: time, pitchTimes: pitchTimes)
        } else {
            feedback = .listening
        }
    }

    private func commitStreamingMatch(at index: Int, time: TimeInterval,
                                      pitchTimes: [Int: TimeInterval]) {
        let target = targets[index]
        acceptedPairs.append((expected: target.onset, actual: time))
        lastAcceptedAt = time
        lastAcceptedOnset = target.onset
        currentIndex = min(index + 1, targets.count - 1)
        feedback = .correct
        recordStreamingHandLag(for: target, targetIndex: index, at: time, pitchTimes: pitchTimes)
    }

    /// 流式模式下匹配成功时，用同一时间窗内各音的起音时间统计左右手滞后，写入报告建议
    private func recordStreamingHandLag(for target: PracticeTarget, targetIndex: Int,
                                       at time: TimeInterval, pitchTimes: [Int: TimeInterval]) {
        guard lastHandLagTargetIndex != targetIndex, target.pitches.count >= 2, !pitchTimes.isEmpty else { return }
        var earliestByStaff: [Int: TimeInterval] = [:]
        var earliestOnset: TimeInterval?
        for pitch in target.pitches {
            guard let onset = pitchTimes[pitch], abs(onset - time) <= 0.30 else { continue }
            let staff = target.staffByPitch[pitch] ?? target.staff
            earliestByStaff[staff] = min(earliestByStaff[staff] ?? onset, onset)
            earliestOnset = min(earliestOnset ?? onset, onset)
        }
        guard earliestByStaff.count >= 2,
              let slowStaff = earliestByStaff.max(by: { $0.value < $1.value })?.key,
              let fastStaff = earliestByStaff.min(by: { $0.value < $1.value })?.key,
              let slowTime = earliestByStaff[slowStaff],
              let fastTime = earliestByStaff[fastStaff] else { return }
        let lagMs = Int(((slowTime - fastTime) * 1000).rounded())
        guard lagMs >= 50 else { return }
        lastHandLagTargetIndex = targetIndex
        let text = "\(handName(staff: slowStaff))比\(handName(staff: fastStaff))慢约 \(lagMs) ms"
        polyphonicSuggestions.append((earliestOnset ?? time, text))
    }

    /// 限制式前瞻匹配：仅在已有速度参考、时间吻合、中间目标时间连续且只需跨 1~2 个目标时允许跳转，
    /// 避免遇到重复音、八度或相近旋律时跳到错误位置。
    private func allowedLookaheadMatch(midi: Int, at time: TimeInterval) -> Int? {
        guard let lastAt = lastAcceptedAt, let lastOnset = lastAcceptedOnset else { return nil }
        let secondsPerQuarter: Double
        if metronomeEnabled {
            secondsPerQuarter = 60.0 / metronomeBPM
        } else if let adaptive = adaptiveSecondsPerQuarter {
            secondsPerQuarter = adaptive
        } else {
            return nil
        }
        guard secondsPerQuarter > 0.05 else { return nil }
        let actualElapsed = time - lastAt
        guard actualElapsed > 0.08, actualElapsed < 6 else { return nil }

        let lookaheadEnd = min(targets.count - 1, currentIndex + 2)
        guard currentIndex < lookaheadEnd else { return nil }

        for candidate in (currentIndex + 1)...lookaheadEnd {
            let candidateTarget = targets[candidate]
            guard candidateTarget.pitches.contains(midi) else { continue }

            // 被跳过的目标之间必须时间连续（相邻目标间隔不超过 2 拍）
            var previousOnset = lastOnset
            var continuous = true
            for skipped in currentIndex..<candidate {
                let gap = targets[skipped].onset - previousOnset
                if gap > 2.0 {
                    continuous = false
                    break
                }
                previousOnset = targets[skipped].onset
            }
            guard continuous else { continue }

            let expectedElapsed = (candidateTarget.onset - lastOnset) * secondsPerQuarter
            guard expectedElapsed > 0.05 else { continue }
            let tolerance = max(0.45, expectedElapsed * 0.4)
            if abs(actualElapsed - expectedElapsed) <= tolerance {
                return candidate
            }
        }
        return nil
    }

    /// 撤回最近一次自动跟谱跳转，回到跳转前的目标
    func undoAutoJump() {
        guard isRunning, let from = lastAutoJumpFrom, targets.indices.contains(from) else { return }
        currentIndex = from
        lastAutoJumpFrom = nil
        hitPitches = []
        // 回退刚接受的那次跳转记录，避免节奏统计把跳转音算进去
        while let last = acceptedPairs.last, last.expected > targets[from].onset {
            acceptedPairs.removeLast()
        }
        lastAcceptedAt = acceptedPairs.last?.actual
        lastAcceptedOnset = acceptedPairs.last?.expected
        feedback = .listening
        showRhythmHint("已撤回跳转，回到第 \(targets[from].measure) 小节")
    }

    /// 手动回到上一个目标，便于错位后重新定位
    func previousTarget() {
        guard isRunning, currentIndex > 0 else { return }
        currentIndex -= 1
        lastAutoJumpFrom = nil
        hitPitches = []
        feedback = .listening
        showRhythmHint("已回到第 \(targets[currentIndex].measure) 小节")
    }

    private func recordIntonationIssue(midi: Int, cents: Double) {
        // 每个偏音都提示并计数，不再节流，避免第二个偏音被吞掉后只剩绿色「对」
        intonationErrorCount += 1
        lastWrongAt = ProcessInfo.processInfo.systemUptime
        let amount = Int(abs(cents).rounded())
        let direction = cents > 0 ? "偏高" : "偏低"
        let hint = cents > 0 ? "请往低调一点后重新起音" : "请往高调一点后重新起音"
        feedback = .warning("\(Self.name(midi)) \(direction) \(cents > 0 ? "+" : "-")\(amount) 音分，\(hint)")
    }

    /// 持续发声时采集音分样本，并识别「起音偏了随后滑准」的 scooping
    private func handlePitchUpdate(midi: Int, cents: Double, at time: TimeInterval) {
        guard isRunning else { return }
        guard let index = observed.indices.last, observed[index].midi == midi else { return }
        let elapsed = time - observed[index].start
        guard elapsed >= 0, elapsed <= 0.8 else { return }
        observed[index].centsSamples.append(cents)
        // 80ms 之后的稳定发声段单独记录，音准结论以稳定段中位数为准，避免起弓瞬态主导
        if elapsed >= 0.08 {
            observed[index].stableCentsSamples.append(cents)
        }
        if observed[index].scoopingCents == nil,
           abs(observed[index].cents) > Self.intonationToleranceCents,
           abs(cents) <= Self.intonationToleranceCents,
           abs(cents - observed[index].cents) >= 12 {
            observed[index].scoopingCents = observed[index].cents
        }
    }

    private func handleNoteEnd(midi: Int, start: TimeInterval, end: TimeInterval) {
        guard let index = observed.lastIndex(where: { $0.midi == midi && abs($0.start - start) < 0.001 }) else { return }
        if observed[index].duration == nil {
            observed[index].duration = max(0, end - start)
        }
    }

    private func acceptNote(midi: Int, cents: Double, at time: TimeInterval, target: PracticeTarget) {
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
        } else if target.pitches.count > 1 {
            // 单音检测无法同时确认和弦各音：不冒充「对」，明确告诉用户只校验到了主要音
            let expected = target.pitches.map { Self.name($0) }.joined(separator: " ")
            feedback = .warning("已识别到 \(Self.name(midi))；多音目标 \(expected) 暂只校验主要音")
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
        lastAutoJumpFrom = nil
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

    /// 未开节拍器时根据已经弹过的音估计速度（秒/四分音符）；用相对第一音的差值自动抵消起拍延迟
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

    /// 按选定的声部/谱表构建目标。
    /// - monophonic = true（大提琴）：只取主声部，同一时刻只保留一个音，保证单音旋律跟练。
    /// - monophonic = false（钢琴）：保留同拍和弦，多音目标在实时判定中只校验主要音并在报告如实标注。
    static func buildTargets(parts: [ScorePart], option: PracticePartOption?, monophonic: Bool) -> [PracticeTarget] {
        guard let option, parts.indices.contains(option.partIndex) else { return [] }
        let part = parts[option.partIndex]
        var notes = part.mergedNotes().filter { !$0.isRest }
        if let staff = option.staff {
            notes = notes.filter { $0.staff == staff }
        }
        if let voice = option.voice {
            notes = notes.filter { $0.voice == voice }
        } else if monophonic {
            // 兜底：优先 MusicXML 约定 voice 1（通常是旋律），而不是音符数量最多的声部
            let voices = Set(notes.map { $0.voice }).sorted()
            if let primaryVoice = voices.first {
                notes = notes.filter { $0.voice == primaryVoice }
            }
        }
        notes.sort {
            if abs($0.onset - $1.onset) < 0.001 { return $0.midi < $1.midi }
            return $0.onset < $1.onset
        }

        var measureByIndex: [Int: MeasureInfo] = [:]
        for measure in part.measures {
            measureByIndex[measure.index] = measure
        }

        var targets: [PracticeTarget] = []
        var index = 0
        while index < notes.count {
            let onset = notes[index].onset
            var sameOnset: [ScoreNote] = []
            var cursor = index
            while cursor < notes.count, abs(notes[cursor].onset - onset) < 0.02 {
                sameOnset.append(notes[cursor])
                cursor += 1
            }

            let chosen: ScoreNote
            let pitches: [Int]
            if monophonic {
                // 同一时刻有多个音时取最长音，其次取较高音
                chosen = sameOnset.sorted {
                    if abs($0.duration - $1.duration) > 0.01 { return $0.duration > $1.duration }
                    return $0.midi > $1.midi
                }[0]
                pitches = [chosen.midi]
            } else {
                chosen = sameOnset[0]
                var unique: [Int] = []
                for note in sameOnset where !unique.contains(note.midi) {
                    unique.append(note.midi)
                }
                pitches = unique.sorted()
            }

            let duration = sameOnset.map { $0.duration }.max() ?? chosen.duration
            let measureIndex = chosen.measureIndex
            let info = measureByIndex[measureIndex]
            let beat = max(0, onset - (info?.onset ?? 0))
            var staffMap: [Int: Int] = [:]
            for note in sameOnset where staffMap[note.midi] == nil {
                staffMap[note.midi] = note.staff
            }
            targets.append(PracticeTarget(id: targets.count, pitches: pitches,
                                          onset: onset, beat: beat, measure: measureIndex + 1,
                                          duration: duration, fifths: info?.fifths ?? 0,
                                          partIndex: option.partIndex,
                                          staff: chosen.staff, voice: chosen.voice,
                                          staffByPitch: staffMap))
            index = cursor
        }
        return targets
    }

    // MARK: 打分

    static func grade(targets: [PracticeTarget],
                      observed: [PracticeObserved],
                      checkIntonation: Bool = false,
                      recordingURL: URL? = nil,
                      polyphonicVerified: Bool = false,
                      extraSuggestions: [(time: TimeInterval, text: String)] = []) -> PracticeReport {
        guard !targets.isEmpty else { return .empty }

        let groups = cluster(observed)
        let alignment = align(targets: targets, observed: groups)

        var timingPairs: [(expected: Double, actual: Double)] = []
        for item in alignment {
            if case .matched(let targetIndex, let observedIndex) = item {
                timingPairs.append((targets[targetIndex].onset, groups[observedIndex].time))
            }
        }
        let fit = tempoFit(for: timingPairs)

        var results: [NoteResult] = []
        var pitchScore = 0.0
        var matchedCount = 0
        var extraCount = 0
        var centCount = 0
        var inTuneCount = 0
        var durationMeasured = 0
        var durationOK = 0

        // 音准画像 / 局部速度原始样本
        var centsByString: [String: [Double]] = [:]
        var localBPMByMeasure: [Int: [Double]] = [:]
        var matchedTimeline: [(measure: Int, expected: Double, actual: Double)] = []

        for item in alignment {
            switch item {
            case .matched(let targetIndex, let observedIndex):
                let target = targets[targetIndex]
                let group = groups[observedIndex]
                let isChord = target.isChord
                let scored = !isChord || polyphonicVerified
                let distance = pitchDistance(target.pitches, group.pitches)
                let verdict: NoteVerdict = scored
                    ? (distance < 0.01 ? .correct : (distance < 0.6 ? .partial : .wrong))
                    : .correct
                if scored {
                    matchedCount += 1
                    pitchScore += max(0, 1 - distance)
                }

                var suggestions: [String] = []
                if polyphonicVerified {
                    for entry in extraSuggestions where abs(entry.time - group.time) < 0.3 {
                        suggestions.append(entry.text)
                    }
                }

                var cents: Double? = nil
                let available = target.pitches.compactMap { group.cents[$0] }
                if !available.isEmpty {
                    let average = available.reduce(0, +) / Double(available.count)
                    cents = average
                    centCount += 1
                    if abs(average) <= intonationToleranceCents { inTuneCount += 1 }
                    for (midi, value) in group.cents where target.pitches.contains(midi) {
                        centsByString[Self.stringLabel(forMIDI: midi), default: []].append(value)
                    }
                }

                // 起音偏了随后滑准（Scooping）
                if let scoop = target.pitches.compactMap({ group.scooping[$0] }).first {
                    let amount = Int(abs(scoop).rounded())
                    suggestions.append(scoop > 0
                        ? "起音偏高 +\(amount) 音分后滑准，建议按实指位直接落弓"
                        : "起音偏低 -\(amount) 音分后滑准，建议按实指位直接落弓")
                }

                // 调号 / 临时升降号遗漏
                if !isChord, verdict != .correct,
                   let hint = accidentalSuggestion(expected: target.pitches, played: group.pitches, fifths: target.fifths) {
                    suggestions.append(hint)
                }

                // 时值保持不足（提前离键 / 换弓）；和弦目标不计入
                var actualDurationBeats: Double? = nil
                if !isChord, let duration = group.duration, let fit, fit.slope > 0.05, target.duration >= 0.9, duration > 0.05 {
                    let beats = duration / fit.slope
                    actualDurationBeats = beats
                    durationMeasured += 1
                    if beats >= target.duration * 0.6 { durationOK += 1 }
                    if beats < target.duration * 0.55 {
                        suggestions.append(String(format: "只保持了 %.1f 拍（应约 %.1f 拍），注意别提前离键或换弓",
                                                  beats, target.duration))
                    }
                }

                var rhythmError: Double? = nil
                if let fit, fit.slope > 0.01 {
                    let predicted = fit.intercept + target.onset * fit.slope
                    rhythmError = (group.time - predicted) / fit.slope
                }

                matchedTimeline.append((target.measure, target.onset, group.time))
                results.append(NoteResult(measure: target.measure,
                                          expected: target.pitches,
                                          played: group.pitches,
                                          verdict: verdict,
                                          rhythmErrorBeats: rhythmError,
                                          cents: cents,
                                          time: group.time,
                                          actualDurationBeats: actualDurationBeats,
                                          suggestions: suggestions,
                                          isChordTarget: isChord))
            case .missed(let targetIndex):
                let target = targets[targetIndex]
                results.append(NoteResult(measure: target.measure,
                                          expected: target.pitches,
                                          played: [],
                                          verdict: .missed,
                                          isChordTarget: target.isChord))
            case .extra(let observedIndex):
                extraCount += 1
                let group = groups[observedIndex]
                results.append(NoteResult(measure: 0, expected: [], played: group.pitches,
                                          verdict: .extra, time: group.time))
            }
        }

        // 局部速度漂移：相邻匹配音之间的即时 BPM，按小节取中位数
        let sortedTimeline = matchedTimeline.sorted { $0.actual < $1.actual }
        if sortedTimeline.count >= 2 {
            for index in 1..<sortedTimeline.count {
                let previous = sortedTimeline[index - 1]
                let current = sortedTimeline[index]
                let expectedDelta = current.expected - previous.expected
                let actualDelta = current.actual - previous.actual
                guard expectedDelta > 0.4, expectedDelta < 8, actualDelta > 0.08 else { continue }
                let localSlope = actualDelta / expectedDelta
                guard localSlope > 0.05, localSlope < 6 else { continue }
                localBPMByMeasure[current.measure, default: []].append(60.0 / localSlope)
            }
        }

        var drift: [TempoDriftPoint] = []
        let baselineBPM = fit.map { 60.0 / $0.slope }
        if let baselineBPM, baselineBPM > 20 {
            for (measure, values) in localBPMByMeasure where values.count >= 2 {
                let sorted = values.sorted()
                let median = sorted[sorted.count / 2]
                if abs(median - baselineBPM) / baselineBPM >= 0.15 {
                    drift.append(TempoDriftPoint(measure: measure, bpm: median))
                }
            }
            drift.sort { $0.measure < $1.measure }
        }

        // 分弦音准画像
        var profile: [IntonationProfile] = []
        if checkIntonation {
            for (label, values) in centsByString where !values.isEmpty {
                let sorted = values.sorted()
                profile.append(IntonationProfile(label: label,
                                                 medianCents: sorted[sorted.count / 2],
                                                 count: values.count))
            }
            let stringOrder = ["C 弦", "G 弦", "D 弦", "A 弦"]
            profile.sort { (stringOrder.firstIndex(of: $0.label) ?? 9) < (stringOrder.firstIndex(of: $1.label) ?? 9) }
        }

        // 未启用复音识别时，多音/和弦目标不计入音准与完成度统计（单音检测只能校验主要音）
        let scoredTargetCount = polyphonicVerified ? targets.count : targets.filter { !$0.isChord }.count
        let pitchAccuracy = scoredTargetCount > 0 ? pitchScore / Double(scoredTargetCount) : 0
        let completeness = scoredTargetCount > 0 ? Double(matchedCount) / Double(scoredTargetCount) : 0
        let rhythmAccuracy = rhythmScore(pairs: timingPairs, fit: fit)
        let intonationAccuracy: Double? = (checkIntonation && centCount > 0)
            ? Double(inTuneCount) / Double(centCount)
            : nil
        let rhythmDeviations = results.compactMap { $0.rhythmErrorBeats }.map { abs($0) }
        let averageRhythmDeviation: Double? = rhythmDeviations.isEmpty
            ? nil
            : rhythmDeviations.reduce(0, +) / Double(rhythmDeviations.count)
        let durationAccuracy: Double? = durationMeasured > 0
            ? Double(durationOK) / Double(durationMeasured)
            : nil

        let score = Int((100 * (0.6 * pitchAccuracy + 0.25 * rhythmAccuracy + 0.15 * completeness)).rounded())
        return PracticeReport(score: max(0, min(100, score)),
                              pitchAccuracy: pitchAccuracy,
                              rhythmAccuracy: rhythmAccuracy,
                              completeness: completeness,
                              results: results,
                              extraCount: extraCount,
                              intonationAccuracy: intonationAccuracy,
                              intonationProfile: profile,
                              tempoDrift: drift,
                              baselineBPM: baselineBPM,
                              recordingURL: recordingURL,
                              averageRhythmDeviationBeats: averageRhythmDeviation,
                              durationAccuracy: durationAccuracy,
                              chordTargetCount: targets.filter { $0.isChord }.count,
                              polyphonicVerified: polyphonicVerified)
    }

    /// 带截距的鲁棒线性拟合：t_actual = slope * beat + intercept
    /// slope 为每个四分音符的秒数，intercept 为用户按下开始后的起拍准备延迟 t0。
    static func tempoFit(for pairs: [(expected: Double, actual: Double)]) -> (slope: Double, intercept: Double)? {
        guard !pairs.isEmpty else { return nil }
        var slopes: [Double] = []
        if pairs.count >= 2 {
            for i in 0..<pairs.count {
                for j in (i + 1)..<pairs.count {
                    let de = pairs[j].expected - pairs[i].expected
                    guard abs(de) > 0.75 else { continue }
                    let da = pairs[j].actual - pairs[i].actual
                    guard da > 0.02 else { continue }
                    let slope = da / de
                    if slope > 0.08, slope < 6 { slopes.append(slope) }
                }
            }
        }
        var slope: Double
        if slopes.isEmpty {
            var ratios = pairs.filter { $0.expected > 0.5 }.map { $0.actual / $0.expected }
            guard !ratios.isEmpty else { return nil }
            ratios.sort()
            slope = ratios[ratios.count / 2]
        } else {
            slopes.sort()
            slope = slopes[slopes.count / 2]
        }
        guard slope > 0.05 else { return nil }
        var intercepts = pairs.map { $0.actual - slope * $0.expected }
        intercepts.sort()
        let intercept = intercepts[intercepts.count / 2]
        return (slope, intercept)
    }

    private static func rhythmScore(pairs: [(expected: Double, actual: Double)],
                                    fit: (slope: Double, intercept: Double)?) -> Double {
        guard pairs.count >= 3 else { return pairs.isEmpty ? 0 : 0.7 }
        guard let fit, fit.slope > 0.01 else { return 0 }

        var total = 0.0
        for pair in pairs {
            let predicted = fit.intercept + pair.expected * fit.slope
            let errorInBeats = abs(pair.actual - predicted) / fit.slope
            total += max(0, 1 - errorInBeats / 0.75)
        }
        return total / Double(pairs.count)
    }

    private static func cluster(_ observed: [PracticeObserved]) -> [ObservedGroup] {
        guard !observed.isEmpty else { return [] }
        let sorted = observed.sorted { $0.start < $1.start }
        var groups: [ObservedGroup] = []
        var current = ObservedGroup(time: sorted[0].start, pitches: [sorted[0].midi])
        current.cents[sorted[0].midi] = sorted[0].effectiveCents
        if let scoop = sorted[0].scoopingCents { current.scooping[sorted[0].midi] = scoop }
        if let duration = sorted[0].duration { current.duration = duration }

        for item in sorted.dropFirst() {
            if item.start - current.time < 0.16 {
                if !current.pitches.contains(item.midi) {
                    current.pitches.append(item.midi)
                    current.cents[item.midi] = item.effectiveCents
                    if let scoop = item.scoopingCents { current.scooping[item.midi] = scoop }
                }
                if let duration = item.duration {
                    current.duration = max(current.duration ?? 0, duration)
                }
            } else {
                groups.append(current)
                current = ObservedGroup(time: item.start, pitches: [item.midi])
                current.cents[item.midi] = item.effectiveCents
                if let scoop = item.scoopingCents { current.scooping[item.midi] = scoop }
                if let duration = item.duration { current.duration = duration }
            }
        }
        groups.append(current)
        return groups
    }

    // MARK: 诊断辅助

    private static let sharpOrder = [5, 0, 7, 2, 9, 4, 11]   // F C G D A E B
    private static let flatOrder = [11, 4, 9, 2, 7, 0, 5]    // B E A D G C F
    private static let blackKeys: Set<Int> = [1, 3, 6, 8, 10]

    /// 调号里被升高/降低的自然音级：pc -> +1（升）/ -1（降）
    private static func keyAlterations(fifths: Int) -> [Int: Int] {
        var map: [Int: Int] = [:]
        if fifths > 0 {
            for pc in sharpOrder.prefix(min(7, fifths)) { map[pc] = 1 }
        } else if fifths < 0 {
            for pc in flatOrder.prefix(min(7, -fifths)) { map[pc] = -1 }
        }
        return map
    }

    private static func accidentalSuggestion(expected: [Int], played: [Int], fifths: Int) -> String? {
        let keyAlter = keyAlterations(fifths: fifths)
        for e in expected {
            let ePC = ((e % 12) + 12) % 12
            let eBlack = blackKeys.contains(ePC)
            for p in played where abs(p - e) == 1 {
                let pPC = ((p % 12) + 12) % 12
                let pBlack = blackKeys.contains(pPC)
                let eName = MusicXMLWriter.noteName(midi: e, fifths: fifths)
                let pName = MusicXMLWriter.noteName(midi: p, fifths: fifths)
                if !eBlack, pBlack {
                    // 谱面是白键、实际奏成相邻黑键：漏还原记号或临时升降号
                    if let alter = keyAlter[ePC] {
                        return "把 \(eName) 奏成了 \(pName)，注意还原记号（调号中这个音应\(alter > 0 ? "升高" : "降低")）"
                    }
                    return "把 \(eName) 奏成了 \(pName)，注意临时\(p > e ? "升" : "降")号"
                }
                if eBlack, !pBlack {
                    // 谱面是黑键、实际奏成相邻白键：调号升降号或临时升降号漏看
                    let playedLower = p == e - 1
                    if let alter = keyAlter[pPC],
                       (alter == 1 && playedLower) || (alter == -1 && !playedLower) {
                        return "把 \(eName) 奏成了 \(pName)，注意调号中的\(alter == 1 ? "升" : "降")号"
                    }
                    return "把 \(eName) 奏成了 \(pName)，注意临时\(playedLower ? "升" : "降")号"
                }
            }
        }
        return nil
    }

    private static func stringLabel(forMIDI midi: Int) -> String {
        if midi < 43 { return "C 弦" }
        if midi < 50 { return "G 弦" }
        if midi < 57 { return "D 弦" }
        return "A 弦"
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
