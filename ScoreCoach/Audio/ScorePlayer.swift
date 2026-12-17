import AVFoundation
import Foundation

/// 实时钢琴音色合成器：加法合成 + 逐谐波衰减，由 AVAudioSourceNode 在音频线程调用
final class PianoSynth: @unchecked Sendable {

    struct Event {
        let startSample: Int64
        let gateSamples: Int64
        let frequency: Double
        let amplitude: Float
    }

    struct Click {
        let sample: Int64
        let accent: Bool
    }

    private final class Voice {
        let frequency: Double
        let sampleRate: Double
        let gateSamples: Int
        let lifeSamples: Int
        let amplitude: Float
        let partialCount: Int
        let baseDecay: Double
        let inharmonicity = 0.0007
        var phase: Double = 0
        var age: Int = 0
        var alive = true

        init(event: Event, sampleRate: Double) {
            self.sampleRate = sampleRate
            self.frequency = event.frequency
            self.gateSamples = Int(event.gateSamples)
            self.lifeSamples = Int(event.gateSamples) + Int(sampleRate * 0.45)
            self.amplitude = event.amplitude
            let byNyquist = Int((sampleRate * 0.42 / max(1, event.frequency)).rounded(.down))
            self.partialCount = max(1, min(8, byNyquist))
            self.baseDecay = 0.45 + event.frequency / 520.0
        }

        func nextSample() -> Float {
            guard age < lifeSamples else {
                alive = false
                return 0
            }

            let t = Double(age) / sampleRate
            let attack = min(1.0, Double(age) / max(1.0, sampleRate * 0.004))
            var release = 1.0
            if age > gateSamples {
                release = exp(-Double(age - gateSamples) / max(1.0, sampleRate * 0.10))
            }

            var sum = 0.0
            for n in 1...partialCount {
                let dn = Double(n)
                let stretch = dn * (1.0 + inharmonicity * dn * dn).squareRoot()
                let weight = 1.0 / pow(dn, 1.25)
                let decay = exp(-t * baseDecay * (1.0 + 0.22 * (dn - 1.0)))
                sum += weight * decay * sin(phase * stretch)
            }
            phase += 2.0 * Double.pi * frequency / sampleRate
            age += 1
            return Float(sum * attack * release) * amplitude
        }
    }

    private let lock = NSLock()
    private let sampleRate: Double
    private var events: [Event] = []
    private var nextEventIndex = 0
    private var voices: [Voice] = []
    private var clicks: [Click] = []
    private var nextClickIndex = 0
    private var clickRemaining = 0
    private var clickAge = 0
    private var clickAccent = false
    private var clickPhase = 0.0
    private var samplePosition: Int64 = 0
    private var active = false

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    func load(events: [Event]) {
        lock.lock()
        defer { lock.unlock() }
        self.events = events.sorted { $0.startSample < $1.startSample }
        nextEventIndex = 0
        voices.removeAll()
        clicks = []
        nextClickIndex = 0
        clickRemaining = 0
        samplePosition = 0
        active = false
    }

    /// 设置节拍器点击事件，不打断正在播放的音符
    func setClicks(_ clicks: [Click]) {
        lock.lock()
        defer { lock.unlock() }
        self.clicks = clicks.sorted { $0.sample < $1.sample }
        nextClickIndex = self.clicks.firstIndex { $0.sample >= samplePosition } ?? self.clicks.count
        clickRemaining = 0
    }

    func start() {
        lock.lock()
        active = true
        lock.unlock()
    }

    func restart() {
        lock.lock()
        nextEventIndex = 0
        nextClickIndex = 0
        clickRemaining = 0
        voices.removeAll()
        samplePosition = 0
        active = false
        lock.unlock()
    }

    func reset() {
        lock.lock()
        nextEventIndex = 0
        nextClickIndex = 0
        clickRemaining = 0
        voices.removeAll()
        samplePosition = 0
        active = false
        lock.unlock()
    }

    /// 跳到指定秒数继续播放，用于拖动位置或调速后继续保持进度
    func seek(to time: Double) {
        lock.lock()
        defer { lock.unlock() }
        let target = max(0, Int64((time * sampleRate).rounded()))
        samplePosition = target
        voices.removeAll()
        nextEventIndex = events.firstIndex { $0.startSample >= target } ?? events.count
        nextClickIndex = clicks.firstIndex { $0.sample >= target } ?? clicks.count
        clickRemaining = 0
        active = false
    }

    var currentTime: Double {
        lock.lock()
        defer { lock.unlock() }
        return Double(samplePosition) / sampleRate
    }

    func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        lock.lock()
        defer { lock.unlock() }

        guard active else {
            for frame in 0..<frames {
                left[frame] = 0
                right[frame] = 0
            }
            return
        }

        for frame in 0..<frames {
            let position = samplePosition
            while nextEventIndex < events.count, events[nextEventIndex].startSample <= position {
                voices.append(Voice(event: events[nextEventIndex], sampleRate: sampleRate))
                nextEventIndex += 1
            }

            while nextClickIndex < clicks.count, clicks[nextClickIndex].sample <= position {
                clickRemaining = Int(sampleRate * 0.05)
                clickAge = 0
                clickPhase = 0
                clickAccent = clicks[nextClickIndex].accent
                nextClickIndex += 1
            }
            var click: Float = 0
            if clickRemaining > 0 {
                let t = Double(clickAge) / sampleRate
                let frequency = clickAccent ? 1760.0 : 1050.0
                let envelope = exp(-t * 110.0)
                let tone = sin(clickPhase) + 0.35 * sin(clickPhase * 2.0)
                click = Float(tone * envelope) * (clickAccent ? 0.30 : 0.19)
                clickPhase += 2.0 * Double.pi * frequency / sampleRate
                clickAge += 1
                clickRemaining -= 1
            }

            var mix: Float = 0
            var index = voices.count - 1
            while index >= 0 {
                let voice = voices[index]
                mix += voice.nextSample()
                if !voice.alive {
                    voices.remove(at: index)
                }
                index -= 1
            }

            let output = tanhf(mix + click)
            left[frame] = output
            right[frame] = output
            samplePosition += 1
        }
    }
}

// MARK: - 乐曲播放器

@MainActor
final class ScorePlayer: ObservableObject {

    @Published private(set) var isPlaying = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var currentMeasureIndex = 0
    @Published private(set) var currentBeatInMeasure: Double = 0
    /// 每次光标位置变化自增，方便 SwiftUI 监听
    @Published private(set) var cursorTick = 0
    @Published private(set) var bpm: Double = 80
    @Published private(set) var metronomeEnabled = false
    @Published private(set) var errorMessage: String?

    private let leadIn = 0.15
    private let sampleRate: Double = 44100

    private let engine = AVAudioEngine()
    private let synth: PianoSynth
    private let format: AVAudioFormat?
    private var sourceNode: AVAudioSourceNode?
    private var score: ScoreDocument?
    private var timeline: [(time: Double, measureIndex: Int, beat: Double)] = []
    private var totalDuration: Double = 0
    private var progressTask: Task<Void, Never>?
    private var atEnd = false
    private var hasScore = false

    init() {
        let sampleRate = 44100.0
        let synth = PianoSynth(sampleRate: sampleRate)
        self.synth = synth

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            self.format = nil
            return
        }
        self.format = format

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let frames = Int(frameCount)
            guard let first = buffers.first, let leftData = first.mData else { return noErr }
            let left = leftData.assumingMemoryBound(to: Float.self)
            if buffers.count > 1, let rightData = buffers[1].mData {
                let right = rightData.assumingMemoryBound(to: Float.self)
                synth.render(frames: frames, left: left, right: right)
            } else {
                synth.render(frames: frames, left: left, right: left)
            }
            return noErr
        }
        self.sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.9
    }

    // MARK: 装载

    func load(_ score: ScoreDocument) {
        self.score = score
        bpm = 80
        rebuild(startingQuarter: 0, keepPlaying: false)
    }

    /// 调整播放速度（BPM），尽量保持当前播放位置
    func setTempo(_ value: Double) {
        let clamped = min(160, max(40, value.rounded()))
        guard abs(clamped - bpm) >= 0.5 else { return }

        let oldSPQ = 60.0 / bpm
        let currentQuarter: Double
        if isPlaying || (progress > 0 && !atEnd) {
            currentQuarter = max(0, (synth.currentTime - leadIn) / oldSPQ)
        } else {
            currentQuarter = 0
        }
        let wasPlaying = isPlaying
        bpm = clamped
        rebuild(startingQuarter: currentQuarter, keepPlaying: wasPlaying)
    }

    private func rebuild(startingQuarter: Double, keepPlaying: Bool) {
        progressTask?.cancel()
        if engine.isRunning {
            engine.stop()
        }
        isPlaying = false

        guard let score, sourceNode != nil, let part = score.primaryPart else {
            hasScore = false
            return
        }

        let spq = 60.0 / bpm
        let notes = part.mergedNotes().filter { !$0.isRest && $0.midi >= 0 }

        var events: [PianoSynth.Event] = []
        var timelineMap: [String: (time: Double, measureIndex: Int, beat: Double)] = [:]
        var maxEnd = 0.0

        for note in notes {
            let start = leadIn + note.onset * spq
            let duration = max(0.08, note.duration * spq * 0.92)
            let frequency = 440.0 * pow(2.0, Double(note.midi - 69) / 12.0)
            let startSample = Int64((start * sampleRate).rounded())
            let gateSamples = Int64((duration * sampleRate).rounded())
            events.append(PianoSynth.Event(startSample: startSample,
                                           gateSamples: gateSamples,
                                           frequency: frequency,
                                           amplitude: 0.085))
            maxEnd = max(maxEnd, start + duration)

            let measureOnset = part.measures.indices.contains(note.measureIndex) ? part.measures[note.measureIndex].onset : 0
            let beat = max(0, note.onset - measureOnset)
            let key = "\(note.measureIndex)-\(Int((beat * 100).rounded()))"
            if timelineMap[key] == nil {
                timelineMap[key] = (start, note.measureIndex, beat)
            }
        }

        timeline = timelineMap.values.sorted { $0.time < $1.time }.map { $0 }
        totalDuration = maxEnd + 0.55
        hasScore = !events.isEmpty
        synth.load(events: events)
        synth.setClicks(metronomeEnabled ? buildClicks(for: part, spq: spq) : [])

        let targetTime = leadIn + startingQuarter * spq
        if targetTime > 0.005 {
            synth.seek(to: targetTime)
        }
        progress = totalDuration > 0 ? min(1, max(0, targetTime / totalDuration)) : 0
        atEnd = false
        updateCursor(at: min(targetTime, totalDuration))

        if keepPlaying && hasScore {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                engine.prepare()
                try engine.start()
                synth.start()
                isPlaying = true
                errorMessage = nil
                startProgressUpdates()
            } catch {
                errorMessage = "播放失败：\(error.localizedDescription)"
                isPlaying = false
            }
        }
    }

    /// 开关节拍器：每小节第一拍用更高、更响的点击区分
    func setMetronome(_ enabled: Bool) {
        guard enabled != metronomeEnabled else { return }
        metronomeEnabled = enabled
        guard let score, let part = score.primaryPart else { return }
        let spq = 60.0 / bpm
        synth.setClicks(enabled ? buildClicks(for: part, spq: spq) : [])
    }

    private func buildClicks(for part: ScorePart, spq: Double) -> [PianoSynth.Click] {
        var clicks: [PianoSynth.Click] = []
        for measure in part.measures {
            let beats = max(1, measure.time.beats)
            let beatUnit = 4.0 / Double(max(1, measure.time.beatType))
            for beat in 0..<beats {
                let position = measure.onset + Double(beat) * beatUnit
                let time = leadIn + position * spq
                clicks.append(PianoSynth.Click(sample: Int64((time * sampleRate).rounded()),
                                               accent: beat == 0))
            }
        }
        return clicks
    }

    // MARK: 播放控制

    func play() {
        guard hasScore else { return }
        if atEnd {
            synth.restart()
            progress = 0
            atEnd = false
            updateCursor(at: 0)
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            synth.start()
            isPlaying = true
            errorMessage = nil
            startProgressUpdates()
        } catch {
            errorMessage = "播放失败：\(error.localizedDescription)"
        }
    }

    func pause() {
        guard isPlaying else { return }
        engine.pause()
        isPlaying = false
        progressTask?.cancel()
    }

    func stop() {
        progressTask?.cancel()
        if engine.isRunning {
            engine.stop()
        }
        synth.reset()
        isPlaying = false
        progress = 0
        atEnd = false
        updateCursor(at: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: 进度

    private func startProgressUpdates() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000)
                guard let self else { return }
                self.updateProgress()
            }
        }
    }

    private func updateProgress() {
        guard isPlaying else { return }
        let time = synth.currentTime
        if totalDuration > 0 {
            progress = min(1, max(0, time / totalDuration))
        }
        updateCursor(at: time)
        if time >= totalDuration {
            finish()
        }
    }

    private func updateCursor(at time: Double) {
        guard let first = timeline.first else { return }
        var entry = first
        for item in timeline where item.time <= time + 0.02 {
            entry = item
        }
        if entry.measureIndex != currentMeasureIndex || abs(entry.beat - currentBeatInMeasure) > 0.001 {
            currentMeasureIndex = entry.measureIndex
            currentBeatInMeasure = entry.beat
            cursorTick += 1
        }
    }

    private func finish() {
        progressTask?.cancel()
        if engine.isRunning {
            engine.stop()
        }
        isPlaying = false
        progress = 1
        atEnd = true
        updateCursor(at: totalDuration)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - 跟练循环节拍器

/// 跟练时持续发出节拍点击，第一拍与其余拍音色不同
final class MetronomeSynth: @unchecked Sendable {
    private let lock = NSLock()
    private var sampleRate: Double = 44100
    private var enabled = false
    private var intervalSamples: Int64 = 33075
    private var beatsPerBar = 4
    private var samplePosition: Int64 = 0
    private var nextClickSample: Int64 = 0
    private var beatCounter = 0
    private var clickRemaining = 0
    private var clickAge = 0
    private var clickAccent = false
    private var clickPhase = 0.0

    func configure(enabled: Bool, bpm: Double, beatsPerBar: Int, sampleRate: Double) {
        lock.lock()
        defer { lock.unlock() }
        self.sampleRate = sampleRate
        self.beatsPerBar = max(1, beatsPerBar)
        let safeBPM = min(200, max(30, bpm))
        let interval = max(1, Int64((sampleRate * 60.0 / safeBPM).rounded()))
        let tempoChanged = interval != intervalSamples
        intervalSamples = interval
        if !enabled {
            self.enabled = false
            clickRemaining = 0
            return
        }
        if !self.enabled || tempoChanged {
            nextClickSample = samplePosition
            beatCounter = 0
        }
        self.enabled = true
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        samplePosition = 0
        nextClickSample = 0
        beatCounter = 0
        clickRemaining = 0
    }

    func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else {
            for frame in 0..<frames {
                left[frame] = 0
                right[frame] = 0
            }
            return
        }

        for frame in 0..<frames {
            let position = samplePosition
            if position >= nextClickSample {
                clickRemaining = Int(sampleRate * 0.05)
                clickAge = 0
                clickPhase = 0
                clickAccent = (beatCounter % beatsPerBar == 0)
                beatCounter += 1
                nextClickSample = position + intervalSamples
            }
            var output: Float = 0
            if clickRemaining > 0 {
                let t = Double(clickAge) / sampleRate
                let frequency = clickAccent ? 1760.0 : 1050.0
                let envelope = exp(-t * 110.0)
                let tone = sin(clickPhase) + 0.35 * sin(clickPhase * 2.0)
                output = Float(tone * envelope) * (clickAccent ? 0.30 : 0.19)
                clickPhase += 2.0 * Double.pi * frequency / sampleRate
                clickAge += 1
                clickRemaining -= 1
            }
            let clamped = tanhf(output)
            left[frame] = clamped
            right[frame] = clamped
            samplePosition += 1
        }
    }
}

// MARK: - 单音试听

/// 校正时点一下音符即时发声，用来确认音高
@MainActor
final class NotePreviewPlayer: ObservableObject {
    private let engine = AVAudioEngine()
    private let synth = PianoSynth(sampleRate: 44100)
    private var sourceNode: AVAudioSourceNode?
    private let format: AVAudioFormat?

    init() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) else {
            self.format = nil
            return
        }
        self.format = format
        let synth = self.synth
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let frames = Int(frameCount)
            guard let first = buffers.first, let leftData = first.mData else { return noErr }
            let left = leftData.assumingMemoryBound(to: Float.self)
            if buffers.count > 1, let rightData = buffers[1].mData {
                let right = rightData.assumingMemoryBound(to: Float.self)
                synth.render(frames: frames, left: left, right: right)
            } else {
                synth.render(frames: frames, left: left, right: left)
            }
            return noErr
        }
        self.sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.8
    }

    func play(midi: Int, duration: Double) {
        guard sourceNode != nil else { return }
        let frequency = 440.0 * pow(2.0, Double(midi - 69) / 12.0)
        synth.load(events: [PianoSynth.Event(startSample: 0,
                                             gateSamples: Int64(duration * 44100),
                                             frequency: frequency,
                                             amplitude: 0.085)])
        synth.start()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
        } catch {
            return
        }
    }

    func stop() {
        synth.reset()
        if engine.isRunning {
            engine.stop()
        }
    }
}
