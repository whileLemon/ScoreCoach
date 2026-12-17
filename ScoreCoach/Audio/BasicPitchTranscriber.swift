import Foundation
import CoreML

/// Basic Pitch（spotify/basic-pitch）ONNX→Core ML 模型的端上封装：
/// 输入 22050Hz 原始音频窗口（43844 采样 ≈ 1.99s），输出 172 帧的 onset / note 后验概率。
/// 按滑动窗口持续推理，把每帧同时出现的音高作为一个复音起音事件抛给上层。
struct PolyphonicOnset {
    let time: TimeInterval
    let pitches: [Int]
}

final class BasicPitchTranscriber {

    static let sampleRate: Double = 22050
    static let windowSamples = 43844
    static let frameStride = 256
    static let frameCount = 172
    /// 约 0.21s 推理一次，兼顾流畅度与真机负载
    static let stepSamples = 4608
    /// 右侧未来上下文保护区（约 70ms）：窗口最右边缘的帧先不发射，等下次推理有完整上下文再判定
    static let rightContextSamples = 6 * frameStride
    static let onsetThreshold: Float = 0.45
    static let frameThreshold: Float = 0.25

    /// 在后台推理线程回调；调用方自行切回主线程
    var onOnset: ((PolyphonicOnset) -> Void)?
    /// 运行中加载/推理失败时回调一次（在主线程），调用方应回退到单音检测
    var onFailure: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.lemon.ScoreCoach.basicpitch", qos: .userInitiated)
    private var model: MLModel?
    private var modelFailure: String?
    private var selfCheckPassed = false
    private var didNotifyFailure = false

    /// 当前缓冲里保留的音频；samples[0] 对应全局第 bufferBaseSample 个采样
    private var samples: [Float] = []
    /// 全局偏移：samples[0] 对应的绝对采样序号（裁剪旧缓冲后递增）
    private var bufferBaseSample = 0
    /// 已采集的绝对采样总数（单调递增）
    private var totalSamples = 0
    private var lastInferenceSample = 0
    private var lastProcessedFrameSample = -1
    private var lastOnsetByMidi: [Int: Int] = [:]

    // 线性重采样状态（设备采样率 → 22050）
    private var resamplePosition: Double = 0
    private var previousInputSample: Float = 0

    static var isModelBundled: Bool {
        Bundle.main.url(forResource: "nmp", withExtension: "mlmodelc") != nil
            || Bundle.main.url(forResource: "nmp", withExtension: "mlpackage") != nil
    }

    /// 只清空本轮音频缓冲与推理游标，保留已加载的模型和自检结果（避免每轮重复推理）
    func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.samples.removeAll(keepingCapacity: true)
            self.bufferBaseSample = 0
            self.totalSamples = 0
            self.lastInferenceSample = 0
            self.lastProcessedFrameSample = -1
            self.lastOnsetByMidi.removeAll()
            self.resamplePosition = 0
            self.previousInputSample = 0
        }
    }

    /// 模型是否已经加载并通过推理自检
    var isReady: Bool {
        queue.sync { selfCheckPassed && model != nil }
    }

    /// 同步加载模型并跑一次全零输入推理自检（已通过则直接返回，不重复推理）。
    /// 成功返回 nil；失败返回原因。仅当返回 nil 时上层才应启用复音识别，否则回退到 YIN 单音。
    func prepare() -> String? {
        queue.sync { prepareOnQueue() }
    }

    /// 在后台队列加载模型并完成推理自检，完成后在主线程回调（nil 表示可用）
    func prepareAsync(_ completion: @escaping (String?) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            let failure = self.prepareOnQueue()
            DispatchQueue.main.async {
                completion(failure)
            }
        }
    }

    private func prepareOnQueue() -> String? {
        if selfCheckPassed, model != nil { return nil }
        guard let loaded = loadModelIfNeeded() else {
            let reason = Self.isModelBundled ? "Basic Pitch 模型加载失败" : "未找到 Basic Pitch 模型资源"
            modelFailure = reason
            return reason
        }
        do {
            let array = try makeInputArray([Float](repeating: 0, count: Self.windowSamples))
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "input_2": MLFeatureValue(multiArray: array)
            ])
            let output = try loaded.prediction(from: provider)
            guard let onset = output.featureValue(for: "Identity_2")?.multiArrayValue,
                  let note = output.featureValue(for: "Identity_1")?.multiArrayValue,
                  Self.outputStrides(of: onset) != nil,
                  Self.outputStrides(of: note) != nil else {
                let reason = "Basic Pitch 模型输出与预期不符"
                modelFailure = reason
                return reason
            }
            selfCheckPassed = true
            modelFailure = nil
            didNotifyFailure = false
            return nil
        } catch {
            let reason = "Basic Pitch 推理不可用：\(error.localizedDescription)"
            modelFailure = reason
            return reason
        }
    }

    /// 校验输出形状/步长并按实际 strides 计算安全访问范围（真机 ANE/GPU 可能有行填充）
    private static func outputStrides(of array: MLMultiArray) -> (frame: Int, note: Int)? {
        guard array.shape.count == 3,
              array.shape[1].intValue == frameCount,
              array.shape[2].intValue == 88,
              array.strides.count == 3 else { return nil }
        let frameStride = array.strides[1].intValue
        let noteStride = array.strides[2].intValue
        guard frameStride > 0, noteStride > 0 else { return nil }
        let lastIndex = (frameCount - 1) * frameStride + 87 * noteStride
        guard lastIndex < array.count else { return nil }
        return (frameStride, noteStride)
    }

    /// 追加一段设备采样率的单声道音频；内部转到后台队列处理
    func append(_ chunk: [Float], rate: Double) {
        guard !chunk.isEmpty else { return }
        queue.async { [weak self] in
            self?.ingest(chunk, rate: rate)
        }
    }

    private func ingest(_ chunk: [Float], rate: Double) {
        let resampled = resample(chunk, rate: rate)
        guard !resampled.isEmpty else { return }
        samples.append(contentsOf: resampled)
        totalSamples += resampled.count

        let shouldRun = (totalSamples >= Self.stepSamples && lastInferenceSample == 0)
            || (totalSamples - lastInferenceSample >= Self.stepSamples)
        if shouldRun {
            lastInferenceSample = totalSamples
            runInference()
        }
        trimBuffer()
    }

    /// 裁剪已经完全滑出 2 秒窗口的历史采样，避免长曲目内存持续增长
    private func trimBuffer() {
        let keepFrom = max(0, totalSamples - Self.windowSamples - Self.frameStride)
        guard keepFrom > bufferBaseSample, !samples.isEmpty else { return }
        let drop = min(keepFrom - bufferBaseSample, samples.count)
        guard drop >= 4096 || drop == samples.count else { return }
        samples.removeFirst(drop)
        bufferBaseSample += drop
    }

    private func resample(_ input: [Float], rate: Double) -> [Float] {
        guard rate > 0 else { return [] }
        if abs(rate - Self.sampleRate) < 1 { return input }
        let step = rate / Self.sampleRate
        var output: [Float] = []
        output.reserveCapacity(Int(Double(input.count) / step) + 1)
        let lastIndex = input.count - 1
        var position = resamplePosition
        while position < Double(lastIndex) {
            if position < 0 {
                // 上一块末尾与当前块首采样之间插值（resamplePosition 在 [-1, 0)）
                let frac = Float(position + 1)
                let a = previousInputSample
                let b = input[0]
                output.append(a + (b - a) * frac)
            } else {
                let index = Int(position)
                let frac = Float(position - Double(index))
                let a = input[index]
                let b = input[index + 1]
                output.append(a + (b - a) * frac)
            }
            position += step
        }
        resamplePosition = position - Double(input.count)
        previousInputSample = input[lastIndex]
        return output
    }

    private func loadModelIfNeeded() -> MLModel? {
        if let model { return model }

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all

        if let url = Bundle.main.url(forResource: "nmp", withExtension: "mlmodelc") {
            model = try? MLModel(contentsOf: url, configuration: configuration)
        }
        if model == nil, let package = Bundle.main.url(forResource: "nmp", withExtension: "mlpackage") {
            if let compiled = try? MLModel.compileModel(at: package) {
                model = try? MLModel(contentsOf: compiled, configuration: configuration)
            }
        }
        if model == nil,
           let candidates = Bundle.main.urls(forResourcesWithExtension: "mlmodelc", subdirectory: nil),
           let url = candidates.first(where: { $0.lastPathComponent.lowercased().contains("nmp") }) {
            model = try? MLModel(contentsOf: url, configuration: configuration)
        }
        return model
    }

    private func makeInputArray(_ input: [Float]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: Self.windowSamples), 1],
                                     dataType: .float32)
        let rowStride = array.strides[1].intValue
        let colStride = array.strides[2].intValue
        guard rowStride > 0, colStride >= 0 else { return array }
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        for i in 0..<Self.windowSamples {
            pointer[i * rowStride] = input[i]
        }
        return array
    }

    private func reportFailure(_ message: String) {
        guard !didNotifyFailure else { return }
        didNotifyFailure = true
        selfCheckPassed = false
        modelFailure = message
        let callback = onFailure
        DispatchQueue.main.async {
            callback?(message)
        }
    }

    private func runInference() {
        guard let model else {
            reportFailure(modelFailure ?? "Basic Pitch 模型尚未就绪")
            return
        }
        guard totalSamples > 0 else { return }

        // 窗口起点对齐到 256 采样的整数倍，保证全局帧网格稳定不抖动
        let rawStart = totalSamples - Self.windowSamples
        let absStart = Int(floor(Double(rawStart) / Double(Self.frameStride))) * Self.frameStride

        var input = [Float](repeating: 0, count: Self.windowSamples)
        for i in 0..<Self.windowSamples {
            let globalIndex = absStart + i
            guard globalIndex >= bufferBaseSample, globalIndex < totalSamples else { continue }
            let index = globalIndex - bufferBaseSample
            if index >= 0, index < samples.count {
                input[i] = samples[index]
            }
        }

        let output: MLFeatureProvider
        do {
            let array = try makeInputArray(input)
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "input_2": MLFeatureValue(multiArray: array)
            ])
            output = try model.prediction(from: provider)
        } catch {
            reportFailure("Basic Pitch 推理失败：\(error.localizedDescription)")
            return
        }
        guard let onsetArray = output.featureValue(for: "Identity_2")?.multiArrayValue,
              let noteArray = output.featureValue(for: "Identity_1")?.multiArrayValue,
              let onsetStrides = Self.outputStrides(of: onsetArray),
              let noteStrides = Self.outputStrides(of: noteArray) else {
            reportFailure("Basic Pitch 输出格式异常")
            return
        }

        // 按 MLMultiArray 实际 strides 读取，兼容真机 ANE/GPU 返回的行对齐填充
        let onsetFrameStride = onsetStrides.frame
        let onsetNoteStride = onsetStrides.note
        let noteFrameStride = noteStrides.frame
        let noteNoteStride = noteStrides.note
        let onsetPtr = onsetArray.dataPointer.bindMemory(to: Float.self, capacity: onsetArray.count)
        let notePtr = noteArray.dataPointer.bindMemory(to: Float.self, capacity: noteArray.count)

        // 右侧留出上下文保护区：最靠右的帧等下一次推理有完整未来上下文再判定
        let emitLimit = totalSamples - Self.rightContextSamples
        for frame in 0..<Self.frameCount {
            let frameSample = absStart + frame * Self.frameStride
            if frameSample < 0 || frameSample <= lastProcessedFrameSample || frameSample > emitLimit {
                continue
            }
            let onsetBase = frame * onsetFrameStride
            let onsetPrevBase = (frame - 1) * onsetFrameStride
            let onsetNextBase = (frame + 1) * onsetFrameStride
            let noteBase = frame * noteFrameStride
            var pitches: [Int] = []
            for note in 0..<88 {
                let onsetValue = onsetPtr[onsetBase + note * onsetNoteStride]
                guard onsetValue >= Self.onsetThreshold else { continue }
                let noteValue = notePtr[noteBase + note * noteNoteStride]
                guard noteValue >= Self.frameThreshold else { continue }
                let previous = frame > 0 ? onsetPtr[onsetPrevBase + note * onsetNoteStride] : 0
                let next = frame + 1 < Self.frameCount ? onsetPtr[onsetNextBase + note * onsetNoteStride] : 0
                guard onsetValue >= previous, onsetValue >= next else { continue }
                let midi = 21 + note
                if let last = lastOnsetByMidi[midi], frameSample - last < 6 * Self.frameStride {
                    continue
                }
                pitches.append(midi)
            }
            if !pitches.isEmpty {
                for midi in pitches {
                    lastOnsetByMidi[midi] = frameSample
                }
                let onset = PolyphonicOnset(time: Double(frameSample) / Self.sampleRate,
                                            pitches: pitches.sorted())
                if let onOnset {
                    DispatchQueue.main.async {
                        onOnset(onset)
                    }
                }
            }
        }

        // 仅把已发射到的最后一帧标记为已处理，右侧保护区的帧留给下次推理
        if emitLimit >= absStart {
            let lastEligibleFrame = min(Self.frameCount - 1, (emitLimit - absStart) / Self.frameStride)
            if lastEligibleFrame >= 0 {
                let lastEligibleSample = absStart + lastEligibleFrame * Self.frameStride
                if lastEligibleSample >= 0 {
                    lastProcessedFrameSample = max(lastProcessedFrameSample, lastEligibleSample)
                }
            }
        }
    }
}
