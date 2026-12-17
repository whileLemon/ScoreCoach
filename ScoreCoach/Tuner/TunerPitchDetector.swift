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

@MainActor
final class TunerPitchDetector: ObservableObject {
    @Published var pitch: Double = 440
    @Published var didReceiveAudio = false
    @Published var isRunning = false
    @Published var errorMessage: String?
    @Published var showMicrophoneAccessAlert = false

    private let engine = AVAudioEngine()
    private var analyzer: TunerPitchAnalyzer?
    private var tapInstalled = false
    private var isStarting = false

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

    private func activate() async {
        let granted = await Self.requestPermission()
        guard granted else {
            showMicrophoneAccessAlert = true
            return
        }
        do {
            try configureSession()
            try installTapIfNeeded()
            try engine.start()
            isRunning = true
            errorMessage = nil
        } catch {
            errorMessage = "无法启动麦克风：\(error.localizedDescription)"
        }
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // 使用 .playAndRecord 以兼容 iOS 对输入引擎的要求，输出保持静音
        try session.setCategory(.playAndRecord,
                                mode: .measurement,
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
