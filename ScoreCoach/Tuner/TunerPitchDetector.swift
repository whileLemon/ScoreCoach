//
//  麦克风音高检测，参考并简化自 ZenTuner（MIT License，见 ZenTuner-LICENSE.txt）
//  使用 ZenPTrack 算法做音高追踪
//

import AVFoundation
import Combine

/// 单线程内维护 ZenPTrack 状态，避免音频线程与主线程竞争
final class TunerPitchAnalyzer: @unchecked Sendable {
    private var tracker: TunerPitchTracker

    init(sampleRate: Double) {
        tracker = TunerPitchTracker(sampleRate: sampleRate)
    }

    func pitch(from buffer: AVAudioPCMBuffer) -> Double? {
        tracker.pitch(from: buffer)
    }
}

struct TunerPitchTracker {
    static let defaultBufferSize: UInt32 = 4096

    private var ptrack: ZenPTrack

    init(sampleRate: Double, bufferSize: UInt32 = TunerPitchTracker.defaultBufferSize, peakCount: Int = 20) {
        ptrack = ZenPTrack(sampleRate: sampleRate, hopSize: Double(bufferSize), peakCount: peakCount)
    }

    mutating func pitch(from buffer: AVAudioPCMBuffer, amplitudeThreshold: Double = 0.08) -> Double? {
        guard let channels = buffer.floatChannelData else { return nil }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return nil }

        var pitch = 0.0
        var amplitude = 0.0
        let data = channels[0]
        for index in 0..<count {
            ptrack.compute(bufferValue: data[index], pitch: &pitch, amplitude: &amplitude)
        }

        if amplitude > amplitudeThreshold, pitch > 16, pitch < 5000 {
            return pitch
        }
        return nil
    }
}

/// 校准音/标准音播放：带柔和起落包络的持续音。
/// 低音（大提琴 C2/G2 等）在手机扬声器上几乎放不出来，所以按基频叠加足够多的泛音，并给足响度。
final class TunerToneSynth: @unchecked Sendable {
    private let lock = NSLock()
    private let sampleRate: Double
    private var frequency: Double = 440
    private var weights: [Double] = [1]
    private var targetAmplitude: Float = 0
    private var currentAmplitude: Float = 0
    private var phase: Double = 0

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    func play(frequency: Double, amplitude: Float = 0.9) {
        lock.lock()
        if targetAmplitude <= 0.0001 {
            phase = 0
        }
        self.frequency = max(20, frequency)
        // 叠加直到 4.5kHz 的丰富谐波（近似锯齿波），让手机扬声器对低音弦也能有足够响度和亮度
        let maxHarmonics = max(1, min(64, Int(4500.0 / self.frequency)))
        var raw: [Double] = []
        var squareSum = 0.0
        for n in 1...maxHarmonics {
            let weight = pow(1.0 / Double(n), 0.9)
            raw.append(weight)
            squareSum += weight * weight
        }
        // 按均方根归一化：RMS 拉满，再在渲染端做软限幅避免削波
        let norm = 1.0 / max(1e-9, (squareSum / 2.0).squareRoot())
        weights = raw.map { $0 * norm }
        targetAmplitude = amplitude
        lock.unlock()
    }

    func stop() {
        lock.lock()
        targetAmplitude = 0
        lock.unlock()
    }

    func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        lock.lock()
        defer { lock.unlock() }
        guard targetAmplitude > 0 || currentAmplitude > 0.0001 else {
            for frame in 0..<frames {
                left[frame] = 0
                right[frame] = 0
            }
            return
        }
        let step = 2.0 * Double.pi * frequency / sampleRate
        let harmonics = weights
        for frame in 0..<frames {
            currentAmplitude += (targetAmplitude - currentAmplitude) * 0.004
            var tone = 0.0
            for (index, weight) in harmonics.enumerated() {
                tone += weight * sin(Double(index + 1) * phase)
            }
            // 软限幅：在接近满幅的同时保持听感不刺耳
            let shaped = tanh(tone * 0.95)
            let value = Float(shaped) * currentAmplitude
            left[frame] = value
            right[frame] = value
            phase += step
            if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
        }
    }
}

@MainActor
final class TunerPitchDetector: ObservableObject {
    @Published var pitch: Double = 440
    @Published var didReceiveAudio = false
    @Published var isRunning = false
    @Published var isTonePlaying = false
    @Published var errorMessage: String?
    @Published var showMicrophoneAccessAlert = false

    private let engine = AVAudioEngine()
    private var analyzer: TunerPitchAnalyzer?
    private var tapInstalled = false
    private var isStarting = false
    private var toneSynth: TunerToneSynth?
    private var toneNode: AVAudioSourceNode?
    private var toneStopTask: Task<Void, Never>?

    func start() {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        Task {
            await activate()
            isStarting = false
        }
    }

    func stop() {
        guard isRunning || tapInstalled else { return }
        stopTone()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        analyzer = nil
        isRunning = false
        didReceiveAudio = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 播放标准音 / 空弦校准音，持续 duration 秒后自动停止
    func playTone(frequency: Double, duration: Double = 4.0) {
        guard isRunning else { return }
        toneStopTask?.cancel()
        toneSynth?.play(frequency: frequency)
        isTonePlaying = true
        toneStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.stopTone()
        }
    }

    func stopTone() {
        toneStopTask?.cancel()
        toneStopTask = nil
        toneSynth?.stop()
        if isTonePlaying { isTonePlaying = false }
    }

    private func activate() async {
        let granted = await Self.requestPermission()
        guard granted else {
            showMicrophoneAccessAlert = true
            return
        }
        do {
            try configureSession()
            try installTapIfNeeded()
            installToneOutputIfNeeded()
            try engine.start()
            isRunning = true
            errorMessage = nil
        } catch {
            errorMessage = "无法启动麦克风：\(error.localizedDescription)"
        }
    }

    private func installToneOutputIfNeeded() {
        guard toneNode == nil else { return }
        let rate = engine.inputNode.outputFormat(forBus: 0).sampleRate
        let sampleRate = rate > 0 ? rate : 44100
        let synth = TunerToneSynth(sampleRate: sampleRate)
        toneSynth = synth
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return }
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
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        toneNode = node
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // 使用 .playAndRecord 以兼容 iOS 对输入引擎的要求，输出保持静音
        // 使用 .default 模式而不是 .measurement：输出响度正常（测量模式会明显压低外放）
        try session.setCategory(.playAndRecord,
                                mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setPreferredIOBufferDuration(0.005)
        try session.setActive(true)
    }

    private func installTapIfNeeded() throws {
        guard !tapInstalled else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            throw NSError(domain: "Tuner", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "当前没有可用的麦克风输入"])
        }
        let localAnalyzer = TunerPitchAnalyzer(sampleRate: format.sampleRate)
        analyzer = localAnalyzer

        input.installTap(onBus: 0,
                         bufferSize: TunerPitchTracker.defaultBufferSize,
                         format: format) { [weak self] buffer, _ in
            let detected = localAnalyzer.pitch(from: buffer)
            DispatchQueue.main.async {
                guard let self, self.isRunning else { return }
                if detected != nil {
                    self.didReceiveAudio = true
                }
                if let detected {
                    self.pitch = detected
                }
            }
        }
        tapInstalled = true
    }

    private static func requestPermission() async -> Bool {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                return true
            case .denied:
                return false
            case .undetermined:
                return await AVAudioApplication.requestRecordPermission()
            @unknown default:
                return false
            }
        } else {
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }
}
