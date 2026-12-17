import AVFoundation
import Foundation

/// 采集麦克风、做单音音高检测，并把连续的音频帧切成一个个音符事件
final class AudioPipeline: ObservableObject {

    @Published private(set) var isRunning = false
    @Published private(set) var level: Float = 0
    @Published private(set) var currentMIDI: Int?
    @Published private(set) var currentCents: Double?

    /// 降采样后的单声道音频流（供 Basic Pitch 复音识别使用）
    var onDownsampled: (([Float], Double) -> Void)?

    /// 检测到一个稳定的音开始时回调（MIDI 音高、音分偏差、相对开始的秒数、检测置信度 clarity）
    var onNoteStart: ((Int, Double, TimeInterval, Double) -> Void)?
    /// 持续发声时每帧回调（MIDI 音高、音分偏差、相对开始的秒数）
    var onPitchUpdate: ((Int, Double, TimeInterval) -> Void)?
    /// 音结束时回调
    var onNoteEnd: ((Int, TimeInterval, TimeInterval) -> Void)?

    private let engine = AVAudioEngine()
    private let analysisWindow = 2048
    private let hop = 1024

    private let metronome = MetronomeSynth()
    private var metronomeNode: AVAudioSourceNode?
    private var metronomeEnabled = false
    private var metronomeBPM = 80.0
    private var metronomeBeatsPerBar = 4

    private var pending: [Float] = []
    private var sampleRate: Double = 44100
    private var downFactor: Int = 1
    private var downRate: Double = 22050
    private var samplesConsumed: Int = 0

    private var candidateMIDI: Int?
    private var candidateFrames = 0
    private var candidateStart: TimeInterval = 0
    private var candidateCents: Double = 0
    private var candidateCentsList: [Double] = []
    private var candidateClarity: Double = 0
    private var activeNote: (midi: Int, start: TimeInterval)?

    // 起音（onset）检测：自适应噪声底 + 快起慢落包络，识别同音高重新起音（换弓 / 再次按键）
    private var envelope: Float = 0
    private var noiseFloor: Float = 0.004
    private var lastOnsetTime: TimeInterval = -10
    private var onsetPending = false
    private var onsetPendingTime: TimeInterval = -10
    private var quietFrames = 0

    // 跟练录音
    private var pendingRecordingURL: URL?
    private var recordFile: AVAudioFile?
    private(set) var lastRecordingURL: URL?

    /// 指定下一次 start() 时把麦克风采集写入本地文件（线性 PCM，.caf/.wav 均可）
    func setRecordingDestination(_ url: URL?) {
        pendingRecordingURL = url
    }

    private let minFrequency: Double = 60      // 大提琴最低音 C2 约 65Hz，留一点余量
    private let maxFrequency: Double = 1200

    // MARK: - 生命周期

    func start() throws {
        guard !isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)
        try session.setPreferredSampleRate(44100)
        try session.setPreferredIOBufferDuration(0.02)

        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        sampleRate = format.sampleRate > 0 ? format.sampleRate : 44100
        downFactor = max(1, Int((sampleRate / 22050).rounded()))
        downRate = sampleRate / Double(downFactor)
        pending.removeAll()
        samplesConsumed = 0
        candidateMIDI = nil
        candidateCentsList.removeAll()
        activeNote = nil
        envelope = 0
        noiseFloor = 0.004
        lastOnsetTime = -10
        onsetPending = false
        onsetPendingTime = -10
        quietFrames = 0

        if let url = pendingRecordingURL {
            try? FileManager.default.removeItem(at: url)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: max(1, Int(format.channelCount)),
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
            recordFile = try? AVAudioFile(forWriting: url,
                                          settings: settings,
                                          commonFormat: .pcmFormatFloat32,
                                          interleaved: false)
        } else {
            recordFile = nil
        }
        lastRecordingURL = nil

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.handle(buffer: buffer)
        }
        setupMetronomeOutput()
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    /// 停止采集；若停止时仍有未结束的音，返回该音的 (midi, start, end) 供上层同步补齐时长
    @discardableResult
    func stop() -> (midi: Int, start: TimeInterval, end: TimeInterval)? {
        guard isRunning else { return nil }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        metronome.reset()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        var endedNote: (midi: Int, start: TimeInterval, end: TimeInterval)?
        if let note = activeNote {
            endedNote = (note.midi, note.start, currentTime)
            onNoteEnd?(note.midi, note.start, currentTime)
        }
        activeNote = nil
        if recordFile != nil {
            lastRecordingURL = pendingRecordingURL
        }
        recordFile = nil
        pendingRecordingURL = nil
        isRunning = false
        DispatchQueue.main.async {
            self.level = 0
            self.currentMIDI = nil
            self.currentCents = nil
        }
        return endedNote
    }

    /// 跟练节拍器：与麦克风采集共用同一个音频引擎输出
    func setMetronome(enabled: Bool, bpm: Double, beatsPerBar: Int = 4) {
        metronomeEnabled = enabled
        metronomeBPM = bpm
        metronomeBeatsPerBar = max(1, beatsPerBar)
        metronome.configure(enabled: enabled, bpm: bpm, beatsPerBar: metronomeBeatsPerBar, sampleRate: sampleRate)
    }

    private func setupMetronomeOutput() {
        if let existing = metronomeNode {
            engine.detach(existing)
            metronomeNode = nil
        }
        guard let outputFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return }
        let synth = metronome
        let node = AVAudioSourceNode(format: outputFormat) { _, _, frameCount, audioBufferList -> OSStatus in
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
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: outputFormat)
        metronomeNode = node
        metronome.reset()
        metronome.configure(enabled: metronomeEnabled, bpm: metronomeBPM, beatsPerBar: metronomeBeatsPerBar, sampleRate: sampleRate)
    }

    private var currentTime: TimeInterval {
        Double(samplesConsumed) / sampleRate
    }

    // MARK: - 处理

    private func handle(buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }

        var mono = [Float](repeating: 0, count: count)
        let channels = Int(buffer.format.channelCount)
        if channels <= 1 {
            for i in 0..<count { mono[i] = channel[i] }
        } else if let second = buffer.floatChannelData?[1] {
            for i in 0..<count { mono[i] = (channel[i] + second[i]) * 0.5 }
        } else {
            for i in 0..<count { mono[i] = channel[i] }
        }

        samplesConsumed += count
        if let file = recordFile {
            try? file.write(from: buffer)
        }
        let rms = mono.reduce(Float(0)) { $0 + $1 * $1 } / Float(count)
        let level = sqrt(max(rms, 0))
        DispatchQueue.main.async { self.level = min(1, level * 6) }

        // 降采样，降低 YIN 的计算量
        if downFactor > 1 {
            var down: [Float] = []
            down.reserveCapacity(count / downFactor)
            var i = 0
            while i + downFactor <= count {
                var sum: Float = 0
                for k in 0..<downFactor { sum += mono[i + k] }
                down.append(sum / Float(downFactor))
                i += downFactor
            }
            pending.append(contentsOf: down)
            onDownsampled?(down, downRate)
        } else {
            pending.append(contentsOf: mono)
            onDownsampled?(mono, downRate)
        }

        while pending.count >= analysisWindow {
            let frame = Array(pending.prefix(analysisWindow))
            pending.removeFirst(hop)

            let frameStart = currentTime - Double(pending.count) / downRate
            let frameEnergy = frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame.count)
            let frameRMS = sqrt(max(0, frameEnergy))
            let detection = YIN.detect(frame, sampleRate: downRate,
                                       minFrequency: minFrequency,
                                       maxFrequency: maxFrequency,
                                       threshold: 0.16, tolerance: 0.85)
            process(detection: detection, at: max(0, frameStart), rms: frameRMS)
        }
    }

    /// 更新自适应包络并返回「这一帧是否像起音」。噪声底随环境缓慢跟随，不再依赖固定响度阈值。
    private func advanceEnvelope(rms: Float) -> Bool {
        if rms < noiseFloor + 0.006 {
            noiseFloor += (rms - noiseFloor) * 0.06
        }
        noiseFloor = min(max(noiseFloor, 0.0015), 0.03)

        let decayed = envelope * 0.78   // 每帧约 46ms，快起慢落
        let threshold = max(decayed * 1.4 + 0.002, noiseFloor * 2.0)
        let rise = rms - decayed
        let candidate = rms > 0.005
            && rms > threshold
            && rise > max(0.002, noiseFloor * 0.5)
        envelope = max(rms, decayed)
        return candidate
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private func endActiveNote(at time: TimeInterval) {
        candidateMIDI = nil
        candidateFrames = 0
        candidateCentsList.removeAll()
        guard let note = activeNote else { return }
        activeNote = nil
        DispatchQueue.main.async {
            self.currentMIDI = nil
            self.currentCents = nil
        }
        onNoteEnd?(note.midi, note.start, time)
    }

    private func process(detection: YIN.Detection?, at time: TimeInterval, rms: Float) {
        // 包络每帧都更新，但起音候选要等有效音高帧才「消费」，避免敲击瞬间 YIN 失败把起音空耗掉
        let candidateOnset = advanceEnvelope(rms: rms)

        if candidateOnset, time - lastOnsetTime > 0.07 {
            onsetPending = true
            onsetPendingTime = time
            lastOnsetTime = time
        }

        guard let detection else {
            quietFrames = 0
            endActiveNote(at: time)
            return
        }

        // 极低能量的残留噪声：连续两帧才判定为收音结束，避免抖动切音
        if rms < 0.005 {
            quietFrames += 1
            if quietFrames >= 2 { endActiveNote(at: time) }
            return
        }
        quietFrames = 0

        DispatchQueue.main.async {
            self.currentMIDI = detection.midi
            self.currentCents = detection.cents
        }
        onPitchUpdate?(detection.midi, detection.cents, time)

        var onset = false
        if onsetPending {
            if time - onsetPendingTime <= 0.16 { onset = true }
            onsetPending = false
        }

        // 同音高持续期间检测到新的起音：立即切分并重新触发，不再等 3 帧
        if onset, let note = activeNote, note.midi == detection.midi {
            activeNote = nil
            onNoteEnd?(note.midi, note.start, time)
            activeNote = (detection.midi, time)
            candidateMIDI = detection.midi
            candidateFrames = 3
            candidateStart = time
            candidateCents = detection.cents
            candidateCentsList = [detection.cents]
            candidateClarity = detection.clarity
            onNoteStart?(detection.midi, detection.cents, time, detection.clarity)
            return
        }

        if let candidate = candidateMIDI, candidate == detection.midi {
            candidateFrames += 1
            candidateCentsList.append(detection.cents)
            candidateCents = Self.median(candidateCentsList)
            candidateClarity = detection.clarity
            if candidateFrames == 3, activeNote == nil {
                activeNote = (detection.midi, candidateStart)
                onNoteStart?(detection.midi, candidateCents, candidateStart, candidateClarity)
            }
        } else {
            if let note = activeNote, note.midi != detection.midi {
                activeNote = nil
                onNoteEnd?(note.midi, note.start, time)
            }
            if candidateMIDI != detection.midi {
                candidateMIDI = detection.midi
                candidateFrames = 1
                candidateStart = time
                candidateCents = detection.cents
                candidateCentsList = [detection.cents]
                candidateClarity = detection.clarity
            }
        }
    }
}

// MARK: - YIN 音高检测

enum YIN {

    struct Detection {
        var midi: Int
        var frequency: Double
        var clarity: Double
        var cents: Double
    }

    static func detect(_ buffer: [Float], sampleRate: Double,
                       minFrequency: Double, maxFrequency: Double,
                       threshold: Double, tolerance: Double) -> Detection? {
        let maxLag = Int(sampleRate / minFrequency)
        let minLag = max(2, Int(sampleRate / maxFrequency))
        guard maxLag + 2 < buffer.count, maxLag > minLag else { return nil }

        let windowSize = buffer.count - maxLag
        var difference = [Double](repeating: 0, count: maxLag + 1)

        buffer.withUnsafeBufferPointer { pointer in
            for tau in 1...maxLag {
                var sum: Double = 0
                var i = 0
                while i < windowSize {
                    let delta = Double(pointer[i] - pointer[i + tau])
                    sum += delta * delta
                    i += 1
                }
                difference[tau] = sum
            }
        }

        var normalized = [Double](repeating: 1, count: maxLag + 1)
        var running: Double = 0
        for tau in 1...maxLag {
            running += difference[tau]
            if running > 0 {
                normalized[tau] = difference[tau] * Double(tau) / running
            }
        }

        var bestLag = -1
        var tau = minLag
        while tau <= maxLag {
            if normalized[tau] < threshold {
                while tau + 1 <= maxLag, normalized[tau + 1] < normalized[tau] {
                    tau += 1
                }
                bestLag = tau
                break
            }
            tau += 1
        }

        if bestLag <= 0 {
            // 没有明显周期，但允许在容差范围内退一步取最小值
            var minimum = Double.greatestFiniteMagnitude
            var lag = minLag
            var index = -1
            while lag <= maxLag {
                if normalized[lag] < minimum {
                    minimum = normalized[lag]
                    index = lag
                }
                lag += 1
            }
            guard index > 0, minimum < tolerance else { return nil }
            bestLag = index
        }

        // 抛物线插值，提高低音区的精度
        var refined = Double(bestLag)
        if bestLag > 1, bestLag < maxLag {
            let y0 = normalized[bestLag - 1]
            let y1 = normalized[bestLag]
            let y2 = normalized[bestLag + 1]
            let denominator = 2 * (2 * y1 - y2 - y0)
            if abs(denominator) > 1e-9 {
                let shift = (y2 - y0) / denominator
                if abs(shift) < 1 { refined += shift }
            }
        }

        let frequency = sampleRate / refined
        guard frequency >= minFrequency * 0.97, frequency <= maxFrequency * 1.03 else { return nil }

        let midi = 69 + 12 * log2(frequency / 440)
        let rounded = Int(midi.rounded())
        let cents = (midi - Double(rounded)) * 100
        let clarity = max(0, 1 - normalized[bestLag])
        return Detection(midi: rounded, frequency: frequency, clarity: clarity, cents: cents)
    }
}
