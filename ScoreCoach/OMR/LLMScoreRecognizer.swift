import Foundation
import UIKit

struct OMRConfig {
    var baseURL: String = "https://api.deepseek.com"
    var apiKey: String = ""
    var model: String = "deepseek-flash"
    var maxTokens: Int = 8192
    var temperature: Double = 0.1
    var provider: OMRProvider = .deepseek

    var isConfigured: Bool { !apiKey.trimmingCharacters(in: .whitespaces).isEmpty }
}

struct RecognitionOutcome {
    var document: ScoreDocument
    var warnings: [String]
    var reviewMeasures: [MeasureReview] = []
}

enum OMRError: LocalizedError {
    case notConfigured
    case noSystemsFound
    case network(String)
    case badResponse(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "还没有填写 API Key"
        case .noSystemsFound: return "没能从照片里找到五线谱，请换个角度重拍"
        case .network(let text): return "网络请求失败：\(text)"
        case .badResponse(let text): return "服务返回异常：\(text)"
        case .decoding(let text): return "识别结果无法解析：\(text)"
        }
    }
}

final class LLMScoreRecognizer {

    private let config: OMRConfig

    init(config: OMRConfig) {
        self.config = config
    }

    // MARK: - 对外入口

    /// 逐行识别整页照片，返回可直接渲染与练习的乐谱
    func recognize(page: UIImage,
                   progress: @escaping (String) -> Void) async throws -> RecognitionOutcome {
        guard config.isConfigured else { throw OMRError.notConfigured }

        progress("正在切分五线谱…")
        let segmentation = await Task.detached(priority: .userInitiated) {
            StaffSegmenter.systemsWithDiagnostics(from: page)
        }.value

        let systems = segmentation.systems
        guard !systems.isEmpty else { throw OMRError.noSystemsFound }
        progress("找到 \(systems.count) 行乐谱，开始逐行识别…")

        var context = SystemContext()
        var allMeasures: [RecognizedMeasure] = []
        var warnings: [String] = []
        if segmentation.usedFallback {
            warnings.append("未稳定检测到五线谱，已按页面内容自动分块，建议核对识别结果")
        }

        var failedCount = 0
        var firstError: Error?

        for system in systems {
            progress("识别第 \(system.index + 1)/\(systems.count) 行…")
            do {
                let result = try await recognizeSystem(system.image, context: context)
                context.update(with: result)

                for measure in result.measures {
                    var copy = measure
                    copy.number = allMeasures.count + 1
                    allMeasures.append(copy)
                }
                warnings.append(contentsOf: result.warnings)
            } catch {
                // 单行失败不影响其他行，整页照常出结果
                failedCount += 1
                if firstError == nil { firstError = error }
                warnings.append("第 \(system.index + 1) 行识别失败：\(error.localizedDescription)")
            }
        }

        if failedCount > 0 {
            warnings.append("共 \(systems.count) 行，其中 \(failedCount) 行没有识别出来")
        }
        warnings.append("整页切出 \(systems.count) 行乐谱，识别出 \(allMeasures.count) 小节")

        guard !allMeasures.isEmpty else {
            throw firstError ?? OMRError.decoding("模型没有返回任何小节")
        }

        let repaired = MeasureValidator.repair(allMeasures, time: context.time)
        warnings.append(contentsOf: repaired.warnings)

        let xml = MusicXMLWriter.document(title: "识别结果",
                                          partName: context.instrumentName,
                                          clef: context.clef ?? .treble,
                                          fifths: context.fifths,
                                          time: context.time,
                                          measures: repaired.measures.map { measure in
            measure.notes.map {
                MusicXMLWriter.Note(midi: $0.midi,
                                    duration: $0.duration,
                                    isChord: $0.isChord,
                                    voice: $0.voice)
            }
        })

        guard let document = MusicXMLParser.parse(xml) else {
            throw OMRError.decoding("生成的 MusicXML 无法解析")
        }

        return RecognitionOutcome(document: document, warnings: warnings)
    }

    // MARK: - 单行识别

    func recognizeSystem(_ image: UIImage, context: SystemContext) async throws -> SystemResult {
        let jpeg = try Self.jpegData(from: image, maxLongSide: 2000)
        let base64 = jpeg.base64EncodedString()

        var attempt = 0
        var lastError: Error?
        var lastPreview = ""
        var feedback = ""

        while attempt < 2 {
            attempt += 1
            let prompt = Self.prompt(context: context, feedback: feedback)
            do {
                let content = try await send(prompt: prompt, imageBase64: base64)
                lastPreview = Self.preview(content)
                guard let json = Self.extractJSONObject(from: content) else {
                    throw OMRError.decoding("模型没有返回 JSON 对象")
                }
                let parsed = try Self.convert(json: json, fallbackContext: context)
                return parsed
            } catch {
                lastError = error
                feedback = "上一次返回的内容不是可解析的 JSON（\(error.localizedDescription)）。请只返回 JSON 对象本身，不要 Markdown 代码块，不要解释文字。"
            }
        }
        if let omr = lastError as? OMRError, case .decoding = omr {
            throw OMRError.decoding("\(omr.localizedDescription)；模型原文片段：\(lastPreview)")
        }
        throw lastError ?? OMRError.decoding("未知错误")
    }

    private static func preview(_ content: String, limit: Int = 180) -> String {
        let cleaned = content
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(limit))
    }

    // MARK: - 连接测试

    /// 发一条最小的文本请求，验证 Base URL、API Key 和模型名是否可用
    func testConnection() async throws -> String {
        guard config.isConfigured else { throw OMRError.notConfigured }

        let body: [String: Any] = [
            "model": config.model,
            "messages": [["role": "user", "content": "ping"]],
            "stream": false,
            tokenLimitKey: 512
        ]

        let started = Date()
        let json = try await providerPost(body)
        let elapsed = Date().timeIntervalSince(started)

        let reply = Self.messageContent(from: json)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let preview = reply.isEmpty ? " · 返回空内容" : " · 返回：\(reply.prefix(24))"
        return String(format: "连接成功 · %@ · %.2fs%@", config.model, elapsed, preview)
    }

    // MARK: - 网络

    private var tokenLimitKey: String {
        config.provider == .minimaxCN ? "max_completion_tokens" : "max_tokens"
    }

    private func send(prompt: String, imageBase64: String) async throws -> String {
        var body: [String: Any] = [
            "model": config.model,
            "temperature": config.temperature,
            "messages": [
                ["role": "system", "content": Self.systemPrompt],
                ["role": "user", "content": [
                    ["type": "text", "text": prompt],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(imageBase64)"]]
                ]]
            ]
        ]
        body[tokenLimitKey] = config.maxTokens

        if config.provider == .minimaxCN {
            return try content(from: try await providerPost(body))
        }

        // DeepSeek 支持 response_format；个别模型不支持时去掉重试
        do {
            return try await chat(body: body, includeResponseFormat: true)
        } catch let error as OMRError {
            if case .badResponse(let text) = error, text.contains("HTTP 400") {
                return try await chat(body: body, includeResponseFormat: false)
            }
            throw error
        }
    }

    /// MiniMax 各代模型对 thinking 参数要求不同：
    /// M3 默认开启、可传 disabled 关闭；M4 强制思考，传 disabled 会返回 400（错误码 2013）。
    /// 因此先尝试关闭 thinking，被 400 拒绝就去掉该参数并降低 reasoning_effort 重试。
    private func providerPost(_ body: [String: Any]) async throws -> [String: Any] {
        guard config.provider == .minimaxCN else {
            return try await post(body: body)
        }
        var disabled = body
        disabled["thinking"] = ["type": "disabled"]
        do {
            return try await post(body: disabled)
        } catch let error as OMRError {
            guard case .badResponse(let text) = error, text.contains("HTTP 400") else { throw error }
            var retry = body
            retry["reasoning_effort"] = "low"
            return try await post(body: retry)
        }
    }

    private func chat(body: [String: Any], includeResponseFormat: Bool) async throws -> String {
        var payload = body
        if includeResponseFormat {
            payload["response_format"] = ["type": "json_object"]
        }
        let json = try await post(body: payload)
        return try content(from: json)
    }

    private func content(from json: [String: Any]) throws -> String {
        guard let choices = json["choices"] as? [[String: Any]], let first = choices.first else {
            throw OMRError.badResponse("响应结构不符合预期")
        }
        let message = first["message"] as? [String: Any]
        let content = Self.stringContent(from: message?["content"]) ?? first["text"] as? String
        if let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return content
        }

        // 空正文时把 finish_reason、思考内容、token 用量带出来，便于定位是截断还是别的原因
        var details: [String] = []
        let finish = first["finish_reason"] as? String ?? "unknown"
        details.append("finish_reason=\(finish)")
        let reasoning = Self.stringContent(from: message?["reasoning_content"])
            ?? Self.stringContent(from: message?["reasoning"])
        if let reasoning, !reasoning.isEmpty {
            details.append("思考内容 \(reasoning.count) 字：\(Self.preview(reasoning, limit: 80))")
        }
        if let usage = json["usage"] as? [String: Any] {
            if let completion = usage["completion_tokens"] {
                details.append("completion_tokens=\(completion)")
            }
            if let tokenDetails = usage["completion_tokens_details"] as? [String: Any],
               let reasoningTokens = tokenDetails["reasoning_tokens"] {
                details.append("reasoning_tokens=\(reasoningTokens)")
            }
        }
        throw OMRError.badResponse("模型返回了空内容（\(details.joined(separator: "，"))）")
    }

    private func post(body: [String: Any]) async throws -> [String: Any] {
        guard let url = Self.endpointURL(from: config.baseURL) else {
            throw OMRError.network("无效的 Base URL：\(config.baseURL)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError {
            throw OMRError.network(Self.describe(error))
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw OMRError.badResponse(Self.describeHTTP(status: http.statusCode, body: text))
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OMRError.badResponse("响应不是合法 JSON")
        }

        if let base = json["base_resp"] as? [String: Any],
           let code = base["status_code"] as? Int, code != 0 {
            let message = base["status_msg"] as? String ?? ""
            throw OMRError.badResponse("服务返回错误 \(code)：\(message)")
        }

        return json
    }

    private static func endpointURL(from base: String) -> URL? {
        var trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("/chat/completions") { return URL(string: trimmed) }
        return URL(string: trimmed + "/chat/completions")
    }

    private static func messageContent(from json: [String: Any]) -> String? {
        if let choices = json["choices"] as? [[String: Any]] {
            if let message = choices.first?["message"] as? [String: Any],
               let content = stringContent(from: message["content"]) {
                return content
            }
            if let content = choices.first?["text"] as? String {
                return content
            }
        }
        return nil
    }

    /// content 可能是字符串，也可能是 [{"type":"text","text":"..."}] 内容块数组
    private static func stringContent(from value: Any?) -> String? {
        if let text = value as? String { return text }
        if let parts = value as? [[String: Any]] {
            let joined = parts.compactMap { $0["text"] as? String }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    private static func describe(_ error: URLError) -> String {
        switch error.code {
        case .timedOut: return "请求超时，请检查网络连接后重试"
        case .notConnectedToInternet: return "设备没有联网"
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return "无法连接服务器，请检查 Base URL 和网络（\(error.localizedDescription)）"
        case .secureConnectionFailed, .serverCertificateUntrusted:
            return "HTTPS 证书校验失败（\(error.localizedDescription)）"
        default:
            return error.localizedDescription
        }
    }

    private static func describeHTTP(status: Int, body: String) -> String {
        let snippet = body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240)
        switch status {
        case 401:
            return "HTTP 401：API Key 无效或未授权，请检查 Key 是否属于当前服务商 \(snippet)"
        case 403:
            return "HTTP 403：没有权限或额度不足 \(snippet)"
        case 404:
            return "HTTP 404：接口地址或模型名不存在，请检查 Base URL 和模型名 \(snippet)"
        case 429:
            return "HTTP 429：请求过于频繁或额度用尽 \(snippet)"
        default:
            return "HTTP \(status) \(snippet)"
        }
    }

    // MARK: - 提示词

    private static let systemPrompt = """
    You are a meticulous optical music recognition engine. You read a cropped image of ONE printed staff system and output only machine-parsable JSON. You never add commentary.
    """

    private static func prompt(context: SystemContext, feedback: String) -> String {
        var text = """
        Transcribe this single staff system from a printed score.

        Return ONLY a JSON object with this exact shape:
        {"clef":"treble|bass|alto|tenor","key_fifths":0,"time":"4/4","measures":[{"number":1,"notes":[{"pitch":"C4","duration":1.0,"voice":1}]}]}

        Rules:
        - "duration" is measured in quarter-note beats: quarter=1, eighth=0.5, half=2, dotted quarter=1.5, whole=4.
        - Rests use {"rest":true,"duration":x}. Rests count toward the measure total.
        - Notes that sound together (a chord) are separate entries. Mark every note after the first one of the chord with "chord":true, so the chord is not counted twice.
        - Use scientific pitch notation with octave numbers: C4 is middle C. Write accidentals as "F#3" or "Bb2". Never transpose.
        - A measure's total duration must equal the time signature. If a measure is cut off by the image edge, still report the notes you can see.
        - Only transcribe what is visible. Never invent measures, repeats, or notes.
        - If a note is genuinely ambiguous, pick the most likely reading and add "uncertain":true.
        - If the system shows two staves (piano), transcribe both, top staff first, using "voice":1 for the top staff and "voice":2 for the bottom staff.

        """

        if let clef = context.clef {
            text += "Context: previous line used clef \(clef.rawValue), key_fifths \(context.fifths), time \(context.time.display).\n"
        }
        if let lastNotes = context.lastNotes, !lastNotes.isEmpty {
            text += "The previous line ended with these pitches (do not repeat them): \(lastNotes).\n"
        }
        if !feedback.isEmpty {
            text += "\nCorrection: \(feedback)\n"
        }

        return text
    }

    // MARK: - 解码与转换

    private static func convert(json: [String: Any], fallbackContext: SystemContext) throws -> SystemResult {
        var warnings: [String] = []

        let clefText = (firstString(in: json, keys: ["clef", "clef_sign"]) ?? "")
            .uppercased()
            .replacingOccurrences(of: "TREBLE", with: "G")
            .replacingOccurrences(of: "BASS", with: "F")
            .replacingOccurrences(of: "ALTO", with: "C")
            .replacingOccurrences(of: "TENOR", with: "C")
        let clef = ClefSign(rawValue: clefText) ?? fallbackContext.clef ?? .treble
        let fifths = firstInt(in: json, keys: ["key_fifths", "fifths", "key"]) ?? fallbackContext.fifths
        let time = firstString(in: json, keys: ["time", "time_signature", "timeSignature"])
            .flatMap { TimeSignature(text: $0) } ?? fallbackContext.time

        let rawMeasures: [[String: Any]]
        if let list = json["measures"] as? [[String: Any]] {
            rawMeasures = list
        } else if let single = json["measures"] as? [String: Any] {
            rawMeasures = [single]
        } else if let list = json["measure"] as? [[String: Any]] {
            rawMeasures = list
        } else if let nested = nestedMeasures(in: json) {
            rawMeasures = nested
        } else {
            rawMeasures = []
        }

        var measures: [RecognizedMeasure] = []
        for (index, measure) in rawMeasures.enumerated() {
            let number = intValue(measure["number"] ?? measure["no"]) ?? (index + 1)
            let rawNotes: [[String: Any]]
            if let list = measure["notes"] as? [[String: Any]] {
                rawNotes = list
            } else if let single = measure["notes"] as? [String: Any] {
                rawNotes = [single]
            } else {
                rawNotes = []
            }

            var notes: [RecognizedNote] = []
            for note in rawNotes {
                let duration = max(0.0625, parseDuration(note["duration"] ?? note["dur"] ?? note["beats"] ?? note["length"]) ?? 1.0)
                let voice = intValue(note["voice"]) ?? 1
                let uncertain = boolValue(note["uncertain"]) ?? false
                let pitchText = stringValue(note["pitch"] ?? note["note"] ?? note["name"])
                let lowerPitch = pitchText?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                let restFlag = boolValue(note["rest"] ?? note["is_rest"] ?? note["isRest"]) ?? false
                if restFlag || lowerPitch == "rest" || lowerPitch == "r" {
                    notes.append(RecognizedNote(midi: -1, duration: duration,
                                                isChord: false, voice: voice,
                                                uncertain: uncertain))
                    continue
                }
                guard let pitchText, let midi = Self.midi(from: pitchText) else {
                    warnings.append("有音符的音高无法解析：\(pitchText ?? "空")")
                    continue
                }
                let chord = boolValue(note["chord"] ?? note["is_chord"] ?? note["isChord"]) ?? false
                notes.append(RecognizedNote(midi: midi, duration: duration,
                                            isChord: chord, voice: voice,
                                            uncertain: uncertain))
            }
            if notes.isEmpty { continue }
            measures.append(RecognizedMeasure(number: number, notes: notes, time: time))
        }

        if measures.isEmpty {
            throw OMRError.decoding("这一行没有解析出音符")
        }

        let lastPitches = measures.last?.notes.filter { !$0.isRest }.map { Self.pitchName(midi: $0.midi) } ?? []

        return SystemResult(clef: clef, fifths: fifths, time: time,
                            measures: measures, warnings: warnings,
                            trailingPitches: lastPitches.joined(separator: ", "))
    }

    private static func nestedMeasures(in dict: [String: Any]) -> [[String: Any]]? {
        for (_, value) in dict {
            guard let sub = value as? [String: Any] else { continue }
            if let measures = sub["measures"] as? [[String: Any]] { return measures }
            if let nested = nestedMeasures(in: sub) { return nested }
        }
        return nil
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = stringValue(dict[key]) { return value }
        }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String {
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func firstInt(in dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = intValue(dict[key]) { return value }
        }
        return nil
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String {
            switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        }
        return nil
    }

    private static func parseDuration(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        guard let raw = value as? String else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let direct = Double(text) { return direct }

        if text.contains("/") {
            let parts = text.split(separator: "/")
            if parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), b != 0 {
                return a / b
            }
        }

        let dotted = text.contains("dotted") || text.hasSuffix(".")
        let base = text
            .replacingOccurrences(of: "dotted", with: "")
            .replacingOccurrences(of: "note", with: "")
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ". ")))
        let units: [String: Double] = [
            "whole": 4, "semibreve": 4,
            "half": 2, "minim": 2,
            "quarter": 1, "crotchet": 1,
            "eighth": 0.5, "8th": 0.5, "quaver": 0.5,
            "sixteenth": 0.25, "16th": 0.25, "semiquaver": 0.25,
            "thirty-second": 0.125, "32nd": 0.125,
            "breve": 8
        ]
        guard let unit = units[base] else { return nil }
        return dotted ? unit * 1.5 : unit
    }

    static func midi(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return nil }
        let letters: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
        guard let base = letters[Character(first.uppercased())] else { return nil }

        var rest = trimmed.dropFirst()
        var alter = 0
        while let char = rest.first, char == "#" || char == "b" || char == "♯" || char == "♭" {
            alter += (char == "#" || char == "♯") ? 1 : -1
            rest = rest.dropFirst()
        }
        guard let octave = Int(rest.trimmingCharacters(in: .whitespaces)) else { return nil }
        return (octave + 1) * 12 + base + alter
    }

    static func pitchName(midi: Int) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let pc = ((midi % 12) + 12) % 12
        return "\(names[pc])\(midi / 12 - 1)"
    }

    static func extractJSONObject(from content: String) -> [String: Any]? {
        let text = strippedText(from: content)

        func parse(_ candidate: String) -> [String: Any]? {
            guard let data = candidate.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
            if let dict = object as? [String: Any] { return dict }
            if let list = object as? [[String: Any]], let first = list.first { return first }
            if let list = object as? [Any], let first = list.first as? [String: Any] { return first }
            return nil
        }

        var firstDict: [String: Any]?
        if let whole = parse(text) {
            if whole["measures"] != nil { return whole }
            firstDict = whole
        }

        // 正文里混着解释文字或多个 JSON 时，逐个配对花括号找包含 measures 的对象
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            if characters[index] == "{" {
                var depth = 0
                var inString = false
                var escaped = false
                var cursor = index
                var endIndex: Int?
                while cursor < characters.count {
                    let character = characters[cursor]
                    if inString {
                        if escaped { escaped = false }
                        else if character == "\\" { escaped = true }
                        else if character == "\"" { inString = false }
                    } else {
                        if character == "\"" { inString = true }
                        else if character == "{" { depth += 1 }
                        else if character == "}" {
                            depth -= 1
                            if depth == 0 { endIndex = cursor; break }
                        }
                    }
                    cursor += 1
                }
                if let end = endIndex {
                    let snippet = String(characters[index...end])
                    if let dict = parse(snippet) {
                        if dict["measures"] != nil { return dict }
                        if firstDict == nil { firstDict = dict }
                    }
                }
            }
            index += 1
        }
        return firstDict
    }

    private static func strippedText(from content: String) -> String {
        var text = content
        // MiniMax 等推理模型会在正文前输出 <think>…</think>，先去掉
        while let open = text.range(of: "<think>") {
            if let close = text.range(of: "</think>", range: open.upperBound..<text.endIndex) {
                text.removeSubrange(open.lowerBound..<close.upperBound)
            } else {
                text.removeSubrange(open.lowerBound..<text.endIndex)
                break
            }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if let fence = text.range(of: "```", options: .backwards) {
                text = String(text[..<fence.lowerBound])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    static func jpegData(from image: UIImage, maxLongSide: CGFloat) throws -> Data {
        let normalized = image.normalizedUp()
        let longSide = max(normalized.size.width, normalized.size.height)
        let scaled: UIImage
        if longSide > maxLongSide {
            let ratio = maxLongSide / longSide
            let target = CGSize(width: normalized.size.width * ratio,
                                height: normalized.size.height * ratio)
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            scaled = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                normalized.draw(in: CGRect(origin: .zero, size: target))
            }
        } else {
            scaled = normalized
        }
        guard let data = scaled.jpegData(compressionQuality: 0.9) else {
            throw OMRError.decoding("图片编码失败")
        }
        return data
    }
}

// MARK: - 中间结构

struct RecognizedNote {
    var midi: Int
    var duration: Double
    var isChord: Bool
    var voice: Int
    var uncertain: Bool
    var isRest: Bool { midi < 0 }
}

struct RecognizedMeasure {
    var number: Int
    var notes: [RecognizedNote]
    var time: TimeSignature
}

struct SystemResult {
    var clef: ClefSign
    var fifths: Int
    var time: TimeSignature
    var measures: [RecognizedMeasure]
    var warnings: [String]
    var trailingPitches: String
}

struct SystemContext {
    var clef: ClefSign?
    var fifths: Int = 0
    var time: TimeSignature = .common
    var lastNotes: String?
    var instrumentName: String = "Melody"

    mutating func update(with result: SystemResult) {
        clef = result.clef
        fifths = result.fifths
        time = result.time
        lastNotes = result.trailingPitches
        instrumentName = result.clef == .bass ? "Cello" : "Melody"
    }
}

// MARK: - 校验与修复

enum MeasureValidator {

    struct Result {
        var measures: [RecognizedMeasure]
        var warnings: [String]
    }

    static func repair(_ measures: [RecognizedMeasure], time: TimeSignature) -> Result {
        var warnings: [String] = []
        var output: [RecognizedMeasure] = []

        for (index, measure) in measures.enumerated() {
            var notes = measure.notes
            let expected = measure.time.quarterLength
            let total = notes.filter { !$0.isChord }.reduce(0) { $0 + $1.duration }

            if abs(total - expected) > 0.011 {
                let isEdgeMeasure = index == 0 || index == measures.count - 1
                if isEdgeMeasure {
                    warnings.append("第 \(measure.number) 小节可能被裁切（\(fmt(total)) / \(fmt(expected)) 拍）")
                } else if total < expected {
                    let deficit = expected - total
                    notes.append(RecognizedNote(midi: -1, duration: deficit,
                                                isChord: false, voice: 1, uncertain: true))
                    warnings.append("第 \(measure.number) 小节少了 \(fmt(deficit)) 拍，已补休止符")
                } else {
                    warnings.append("第 \(measure.number) 小节多出 \(fmt(total - expected)) 拍，请校对")
                }
            }

            output.append(RecognizedMeasure(number: measure.number, notes: notes, time: measure.time))
        }

        let uncertainCount = output.flatMap { $0.notes }.filter { $0.uncertain }.count
        if uncertainCount > 0 {
            warnings.append("有 \(uncertainCount) 处不确定的音符，建议校对")
        }

        return Result(measures: output, warnings: warnings)
    }

    private static func fmt(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}
