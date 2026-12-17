//
//  独立节拍器引擎，调度结构参考并简化自 Metro Mate（MIT License，见 MetroMate-LICENSE.txt）
//  https://github.com/alexfriedl/metro-mate-ios
//  点击采样来自 Metro Mate 的 CC0 公共领域音色
//

import AVFoundation
import Combine
import QuartzCore

// MARK: - 音色

enum MetronomeSound: String, CaseIterable, Identifiable, Codable {
    case woodblock
    case claves
    case cowbell
    case clean

    var id: String { rawValue }

    var title: String {
        switch self {
        case .woodblock: return "木质"
        case .claves: return "击木"
        case .cowbell: return "铃鼓"
        case .clean: return "纯音"
        }
    }

    /// 重音与普通拍两层点击音色
    func buffers(format: AVAudioFormat) -> (accent: AVAudioPCMBuffer, normal: AVAudioPCMBuffer) {
        switch self {
        case .clean:
            return (ClickSynth.beep(frequency: 1760, gain: 0.95, format: format),
                    ClickSynth.beep(frequency: 1320, gain: 0.7, format: format))
        case .woodblock:
            return ClickSynth.pair(accent: "woodblock-accent", accentGain: 1.0,
                                   normal: "woodblock", normalGain: 0.78,
                                   format: format)
        case .claves:
            return ClickSynth.pair(accent: "claves-accent", accentGain: 1.0,
                                   normal: "claves", normalGain: 0.7,
                                   format: format)
        case .cowbell:
            return ClickSynth.pair(accent: "cowbell-accent", accentGain: 0.85,
                                   normal: "cowbell", normalGain: 0.7,
                                   format: format)
        }
    }
}

private enum ClickSynth {
    static func pair(accent: String, accentGain: Float,
                     normal: String, normalGain: Float,
                     format: AVAudioFormat) -> (accent: AVAudioPCMBuffer, normal: AVAudioPCMBuffer) {
        if let a = sample(accent, gain: accentGain, format: format),
           let n = sample(normal, gain: normalGain, format: format) {
            return (a, n)
        }
        return MetronomeSound.clean.buffers(format: format)
    }

    static func sample(_ name: String, gain: Float, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "wav")
            ?? Bundle.main.url(forResource: name, withExtension: "wav", subdirectory: "Sounds")
            ?? Bundle.main.url(forResource: name, withExtension: "wav", subdirectory: "Resources/Sounds"),
              let buffer = decode(url, to: format) else { return nil }
        return scaled(buffer, gain: gain)
    }

    static func decode(_ url: URL, to format: AVAudioFormat, maxSeconds: Double = 2) -> AVAudioPCMBuffer? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let frames = AVAudioFrameCount(min(Double(file.length), maxSeconds * file.processingFormat.sampleRate))
        guard frames > 0,
              let source = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
              (try? file.read(into: source, frameCount: frames)) != nil else { return nil }
        if source.format == format { return source }
        guard let converter = AVAudioConverter(from: source.format, to: format) else { return nil }
        let capacity = AVAudioFrameCount(Double(source.frameLength) * format.sampleRate / source.format.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .endOfStream
                return nil
            }
            fed = true
            status.pointee = .haveData
            return source
        }
        return error == nil ? output : nil
    }

    static func scaled(_ buffer: AVAudioPCMBuffer, gain: Float) -> AVAudioPCMBuffer {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let src = buffer.floatChannelData, let dst = copy.floatChannelData else { return buffer }
        copy.frameLength = buffer.frameLength
        for channel in 0..<Int(buffer.format.channelCount) {
            for frame in 0..<Int(buffer.frameLength) {
                dst[channel][frame] = src[channel][frame] * gain
            }
        }
        return copy
    }

    static func render(seconds: Double, format: AVAudioFormat, sample: (Double) -> Double) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * seconds)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
        }
        buffer.frameLength = frames
        var mono = [Float](repeating: 0, count: Int(frames))
        for frame in 0..<Int(frames) {
            mono[frame] = Float(sample(Double(frame) / format.sampleRate))
        }
        let fade = min(64, mono.count)
        if fade > 0 {
            for i in 0..<fade {
                mono[mono.count - 1 - i] *= Float(i) / Float(fade)
            }
        }
        for channel in 0..<Int(format.channelCount) {
            guard let data = buffer.floatChannelData?[channel] else { continue }
            mono.withUnsafeBufferPointer { data.update(from: $0.baseAddress!, count: mono.count) }
        }
        return buffer
    }

    static func beep(frequency: Double, gain: Double, format: AVAudioFormat) -> AVAudioPCMBuffer {
        render(seconds: 0.06, format: format) { t in
            let attack = min(1, t / 0.0008)
            let tone = sin(2 * .pi * frequency * t) + 0.12 * sin(4 * .pi * frequency * t)
            return tone * attack * exp(-t / 0.010) * gain * 0.8
        }
    }
}

// MARK: - 节拍模式

struct MetronomePattern: Equatable {
    var bpm: Double = 80
    var beatsPerBar: Int = 4
    var subdivision: Int = 1
    var accentFirstBeat: Bool = true

    var interval: Double {
        let safeBPM = min(300, max(30, bpm))
        return 60.0 / safeBPM / Double(max(1, subdivision))
    }

    var stepsPerBar: Int { max(1, beatsPerBar) * max(1, subdivision) }
}

struct MetronomeBeat {
    let hostTime: CFTimeInterval
    let beatIndex: Int
    let isAccent: Bool
    let isMainBeat: Bool
    let serial: Int
}

// MARK: - 音频调度

/// 采样级精确的节拍器：点击缓冲提前排在音频时间线上，不依赖主线程定时器
final class MetronomeEngine: ObservableObject {
    var onBeat: ((MetronomeBeat) -> Void)?
    var onStartFailed: (() -> Void)?

    private enum ClickKind: Int {
        case accent = 0, normal = 1, soft = 2
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let previewPlayer = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "scorecoach.metronome", qos: .userInteractive)
    private let format: AVAudioFormat
    private let lookahead: Double = 0.12
    private let startLead: Double = 0.04

    // 以下状态只在 queue 上读写
    private var pattern = MetronomePattern()
    private var accentBuffer: AVAudioPCMBuffer
    private var normalBuffer: AVAudioPCMBuffer
    private var softBuffer: AVAudioPCMBuffer
    private var timer: DispatchSourceTimer?
    private var nextBeatSample: Double = 0
    private var nextBeatIndex = 0
    private var audibleSerial = 0
    private var generation = 0
    private var isRunning = false
    private var lastSoundAt: CFTimeInterval = 0
    private var trimCache: [Int: AVAudioPCMBuffer] = [:]
    private var configObserver: NSObjectProtocol?

    init(sound: MetronomeSound = .woodblock) {
        format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let voices = sound.buffers(format: format)
        accentBuffer = voices.accent
        normalBuffer = voices.normal
        softBuffer = ClickSynth.scaled(voices.normal, gain: 0.5)

        engine.attach(player)
        engine.attach(previewPlayer)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.connect(previewPlayer, to: engine.mainMixerNode, format: format)
        engine.prepare()

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.handleConfigurationChange() }
        }
    }

    deinit {
        timer?.cancel()
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
    }

    // MARK: 对外控制

    func start(pattern: MetronomePattern, sound: MetronomeSound, volume: Float) {
        let voices = sound.buffers(format: format)
        let soft = ClickSynth.scaled(voices.normal, gain: 0.5)
        queue.async { [self] in
            self.pattern = pattern
            accentBuffer = voices.accent
            normalBuffer = voices.normal
            softBuffer = soft
            trimCache.removeAll()
            engine.mainMixerNode.outputVolume = volume
            startTransport()
        }
    }

    func stop() {
        queue.async { [self] in
            isRunning = false
            generation += 1
            timer?.cancel()
            timer = nil
            player.stop()
            lastSoundAt = CACurrentMediaTime()
            scheduleIdlePause()
        }
    }

    func update(_ pattern: MetronomePattern) {
        queue.async { [self] in
            if Int(pattern.interval * format.sampleRate) != Int(self.pattern.interval * format.sampleRate) {
                trimCache.removeAll()
            }
            self.pattern = pattern
        }
    }

    func setSound(_ sound: MetronomeSound) {
        let voices = sound.buffers(format: format)
        let soft = ClickSynth.scaled(voices.normal, gain: 0.5)
        queue.async { [self] in
            accentBuffer = voices.accent
            normalBuffer = voices.normal
            softBuffer = soft
            trimCache.removeAll()
        }
    }

    func setVolume(_ volume: Float) {
        engine.mainMixerNode.outputVolume = volume
    }

    /// 试听当前音色（不影响正在运行的节拍）
    func preview(sound: MetronomeSound) {
        let voices = sound.buffers(format: format)
        let soft = ClickSynth.scaled(voices.normal, gain: 0.5)
        let accent = voices.accent
        queue.async { [self] in
            accentBuffer = accent
            normalBuffer = voices.normal
            softBuffer = soft
            trimCache.removeAll()
            guard ensureEngineRunning() else { return }
            previewPlayer.stop()
            previewPlayer.scheduleBuffer(accent, at: nil, options: .interrupts, completionHandler: nil)
            previewPlayer.play()
            lastSoundAt = CACurrentMediaTime()
            scheduleIdlePause()
        }
    }

    /// Tap Tempo 的点击反馈
    func tap() {
        queue.async { [self] in
            guard ensureEngineRunning() else { return }
            previewPlayer.stop()
            previewPlayer.scheduleBuffer(normalBuffer, at: nil, options: .interrupts, completionHandler: nil)
            previewPlayer.play()
            lastSoundAt = CACurrentMediaTime()
            scheduleIdlePause()
        }
    }

    // MARK: 调度

    private func startTransport() {
        guard ensureEngineRunning() else {
            isRunning = false
            generation += 1
            timer?.cancel()
            timer = nil
            DispatchQueue.main.async { [weak self] in self?.onStartFailed?() }
            return
        }
        generation += 1
        isRunning = true
        timer?.cancel()
        previewPlayer.stop()
        player.stop()
        player.play()
        nextBeatSample = startLead * format.sampleRate
        nextBeatIndex = 0
        audibleSerial = 0
        scheduleAhead()

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
        source.setEventHandler { [weak self] in self?.scheduleAhead() }
        source.resume()
        timer = source
    }

    private func scheduleAhead() {
        guard isRunning else { return }
        let sampleRate = format.sampleRate
        let current = Double(currentPlayerSample())
        let horizon = current + lookahead * sampleRate
        let latency = engine.outputNode.presentationLatency
        let stepSamples = pattern.interval * sampleRate

        // 主线程卡顿后跳过已经错过的拍，避免补发一串点击
        while nextBeatSample < current {
            nextBeatSample += stepSamples
            nextBeatIndex += 1
        }

        while nextBeatSample < horizon {
            let stepsPerBar = max(1, pattern.stepsPerBar)
            let subdivision = max(1, pattern.subdivision)
            let step = nextBeatIndex % stepsPerBar
            let isMainBeat = step % subdivision == 0
            let beatIndex = step / subdivision
            let accent = pattern.accentFirstBeat && step == 0
            let kind: ClickKind = accent ? .accent : (isMainBeat ? .normal : .soft)

            let sampleTime = AVAudioFramePosition(nextBeatSample.rounded())
            let when = AVAudioTime(sampleTime: sampleTime, atRate: sampleRate)
            audibleSerial += 1
            player.scheduleBuffer(clickBuffer(kind: kind), at: when, options: [], completionHandler: nil)

            let renderHost: CFTimeInterval
            if let nodeTime = player.nodeTime(forPlayerTime: when), nodeTime.isHostTimeValid {
                renderHost = AVAudioTime.seconds(forHostTime: nodeTime.hostTime)
            } else {
                renderHost = CACurrentMediaTime() + (nextBeatSample - current) / sampleRate
            }
            let event = MetronomeBeat(hostTime: renderHost + latency,
                                      beatIndex: beatIndex,
                                      isAccent: accent,
                                      isMainBeat: isMainBeat,
                                      serial: audibleSerial)
            dispatchBeatCallback(event)

            nextBeatSample += stepSamples
            nextBeatIndex += 1
        }
        lastSoundAt = CACurrentMediaTime()
    }

    private func currentPlayerSample() -> AVAudioFramePosition {
        guard let nodeTime = player.lastRenderTime, nodeTime.isSampleTimeValid,
              let playerTime = player.playerTime(forNodeTime: nodeTime) else { return 0 }
        return max(playerTime.sampleTime, 0)
    }

    private func dispatchBeatCallback(_ event: MetronomeBeat) {
        let token = generation
        let delay = max(0, event.hostTime - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, token == self.generation else { return }
            self.onBeat?(event)
        }
    }

    private func clickBuffer(kind: ClickKind) -> AVAudioPCMBuffer {
        let source: AVAudioPCMBuffer
        switch kind {
        case .accent: source = accentBuffer
        case .normal: source = normalBuffer
        case .soft: source = softBuffer
        }
        let limit = AVAudioFrameCount(max(256, pattern.interval * format.sampleRate * 0.92))
        if source.frameLength <= limit { return source }
        if let cached = trimCache[kind.rawValue] { return cached }

        guard let trimmed = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: limit),
              let src = source.floatChannelData, let dst = trimmed.floatChannelData else { return source }
        trimmed.frameLength = limit
        let fade = min(Int(limit), 256)
        for channel in 0..<Int(source.format.channelCount) {
            for frame in 0..<Int(limit) {
                let tail = Int(limit) - frame
                let gain: Float = tail < fade ? Float(tail) / Float(fade) : 1
                dst[channel][frame] = src[channel][frame] * gain
            }
        }
        trimCache[kind.rawValue] = trimmed
        return trimmed
    }

    // MARK: 引擎生命周期

    private func ensureEngineRunning() -> Bool {
        if engine.isRunning { return true }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            try engine.start()
            return true
        } catch {
            return false
        }
    }

    private func scheduleIdlePause() {
        queue.asyncAfter(deadline: .now() + 3) { [self] in
            guard !isRunning, CACurrentMediaTime() - lastSoundAt >= 2.5, engine.isRunning else { return }
            previewPlayer.stop()
            engine.pause()
        }
    }

    private func handleConfigurationChange() {
        if isRunning {
            startTransport()
        }
    }
}
