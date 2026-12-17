import Foundation

// MARK: - 基础模型

struct TimeSignature: Equatable, Codable, Hashable {
    var beats: Int
    var beatType: Int

    static let common = TimeSignature(beats: 4, beatType: 4)

    /// 一个小节的长度，单位是四分音符
    var quarterLength: Double {
        guard beatType > 0 else { return 4 }
        return Double(beats) * 4.0 / Double(beatType)
    }

    var display: String { "\(beats)/\(beatType)" }

    init(beats: Int, beatType: Int) {
        self.beats = beats
        self.beatType = beatType
    }

    init?(text: String) {
        let parts = text.split(separator: "/")
        guard parts.count == 2,
              let b = Int(parts[0].trimmingCharacters(in: .whitespaces)),
              let t = Int(parts[1].trimmingCharacters(in: .whitespaces)),
              b > 0, t > 0 else { return nil }
        self.beats = b
        self.beatType = t
    }
}

enum ClefSign: String, Codable {
    case treble = "G"
    case bass = "F"
    case alto = "C"
    case percussion = "percussion"

    /// 五线谱最下面一条线的音高（MIDI），用于把线位置换算成音高
    var bottomLineMIDI: Int {
        switch self {
        case .treble: return 64   // E4
        case .bass: return 43     // G2
        case .alto: return 60     // C4
        case .percussion: return 60
        }
    }

    var displayName: String {
        switch self {
        case .treble: return "高音谱号"
        case .bass: return "低音谱号"
        case .alto: return "中音谱号"
        case .percussion: return "打击乐谱号"
        }
    }

    var clefLine: Int {
        switch self {
        case .treble: return 2
        case .bass: return 4
        case .alto: return 3
        case .percussion: return 3
        }
    }
}

/// 一个音（或休止）。onset / duration 都以四分音符为单位，方便统一计算。
struct ScoreNote: Equatable {
    var midi: Int = -1          // 休止符为 -1
    var onset: Double = 0
    var duration: Double = 0
    var voice: Int = 1
    var staff: Int = 1
    var measureIndex: Int = 0
    var tieStart: Bool = false
    var tieStop: Bool = false
    var isUncertain: Bool = false

    var isRest: Bool { midi < 0 }
}

struct MeasureInfo: Equatable {
    var index: Int
    var number: String
    var onset: Double
    var duration: Double
    var time: TimeSignature
}

struct ScorePart: Identifiable {
    var id = UUID()
    var name: String
    var staves: Int = 1
    var clef: ClefSign = .treble
    var notes: [ScoreNote] = []
    var measures: [MeasureInfo] = []

    /// 合并连音线后的音（连音线连接的音视为一个持续音）
    func mergedNotes() -> [ScoreNote] {
        var out: [ScoreNote] = []
        var openIndexByPitch: [Int: Int] = [:]

        for note in notes where !note.isRest {
            if note.tieStop, let idx = openIndexByPitch[note.midi] {
                out[idx].duration += note.duration
                if !note.tieStart { openIndexByPitch.removeValue(forKey: note.midi) }
                continue
            }
            var copy = note
            copy.tieStop = false
            out.append(copy)
            let newIndex = out.count - 1
            if note.tieStart {
                openIndexByPitch[note.midi] = newIndex
            }
        }
        return out
    }
}

struct ScoreDocument {
    var title: String
    var composer: String
    var parts: [ScorePart]
    var musicXML: String

    var primaryPart: ScorePart? { parts.first }
    var measureCount: Int { parts.first?.measures.count ?? 0 }

    var allNotes: [ScoreNote] { parts.flatMap { $0.notes } }
}

// MARK: - MusicXML 解析

final class MusicXMLParser: NSObject, XMLParserDelegate {

    static func parse(_ xml: String) -> ScoreDocument? {
        guard let data = xml.data(using: .utf8) else { return nil }
        let delegate = MusicXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { return nil }
        return delegate.finish(xml: xml)
    }

    private var title = ""
    private var composer = ""
    private var parts: [ScorePart] = []

    // 全局谱面信息
    private var divisions: Double = 1
    private var time = TimeSignature.common
    private var fifths = 0
    private var clef: ClefSign = .treble
    private var staves = 1

    // 当前声部
    private var inPart = false
    private var partNames: [String] = []
    private var partName = ""
    private var partNotes: [ScoreNote] = []
    private var partMeasures: [MeasureInfo] = []
    private var cursor: Double = 0
    private var measureStart: Double = 0
    private var measureIndex = -1
    private var measureNumber = ""
    private var lastNoteOnset: Double?

    // 当前音符
    private var inNote = false
    private var noteStep = ""
    private var noteAlter = 0
    private var noteOctave = 4
    private var noteDuration: Double = 0
    private var noteVoice = 1
    private var noteStaff = 1
    private var noteIsRest = false
    private var noteIsChord = false
    private var noteTieStart = false
    private var noteTieStop = false

    private var pendingDuration: Double = 0
    private var text = ""
    private var currentElement = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        text = ""

        switch elementName {
        case "part":
            inPart = true
            partName = parts.count < partNames.count ? partNames[parts.count] : ""
            partNotes = []
            partMeasures = []
            cursor = 0
            measureIndex = -1
            lastNoteOnset = nil
        case "measure":
            measureIndex += 1
            measureNumber = attributeDict["number"] ?? "\(measureIndex + 1)"
            measureStart = cursor
            lastNoteOnset = nil
        case "attributes":
            break
        case "note":
            inNote = true
            noteStep = ""
            noteAlter = 0
            noteOctave = 4
            noteDuration = 0
            noteVoice = 1
            noteStaff = 1
            noteIsRest = false
            noteIsChord = false
            noteTieStart = false
            noteTieStop = false
        case "rest":
            noteIsRest = true
        case "chord":
            noteIsChord = true
        case "tie":
            switch attributeDict["type"] {
            case "start": noteTieStart = true
            case "stop": noteTieStop = true
            default: break
            }
        case "tied":
            switch attributeDict["type"] {
            case "start": noteTieStart = true
            case "stop": noteTieStop = true
            default: break
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)

        switch elementName {
        case "work-title", "movement-title":
            if title.isEmpty { title = value }
        case "creator":
            if composer.isEmpty { composer = value }
        case "part-name":
            if inPart {
                if partName.isEmpty { partName = value }
            } else if !value.isEmpty {
                partNames.append(value)
            }
        case "divisions":
            if let d = Double(value), d > 0 { divisions = d }
        case "fifths":
            if let v = Int(value) { fifths = v }
        case "beats":
            if let v = Int(value) { time.beats = v }
        case "beat-type":
            if let v = Int(value) { time.beatType = v }
        case "sign":
            switch value.uppercased() {
            case "G": clef = .treble
            case "F": clef = .bass
            case "C": clef = .alto
            case "PERCUSSION": clef = .percussion
            default: break
            }
        case "staves":
            if let v = Int(value) { staves = max(1, v) }
        case "step":
            noteStep = value.uppercased()
        case "alter":
            noteAlter = Int(Double(value) ?? 0)
        case "octave":
            noteOctave = Int(value) ?? 4
        case "duration":
            if inNote { noteDuration = Double(value) ?? 0 }
            else { pendingDuration = Double(value) ?? 0 }
        case "voice":
            noteVoice = Int(value) ?? 1
        case "staff":
            noteStaff = Int(value) ?? 1
        case "backup":
            cursor -= pendingDuration
            pendingDuration = 0
        case "forward":
            cursor += pendingDuration
            pendingDuration = 0
        case "note":
            finishNote()
            inNote = false
        case "measure":
            appendMeasure()
        case "part":
            finishPart()
            inPart = false
            _ = partName
        default:
            break
        }

        text = ""
        currentElement = ""
    }

    private func finishNote() {
        guard inPart else { return }
        let durQuarters = divisions > 0 ? noteDuration / divisions : 0
        let onsetTicks: Double
        if noteIsChord, let last = lastNoteOnset {
            onsetTicks = last
        } else {
            onsetTicks = cursor
            cursor += noteDuration
            lastNoteOnset = onsetTicks
        }

        var midi = -1
        if !noteIsRest, !noteStep.isEmpty {
            midi = Self.midi(step: noteStep, alter: noteAlter, octave: noteOctave)
        }

        partNotes.append(ScoreNote(
            midi: midi,
            onset: divisions > 0 ? onsetTicks / divisions : 0,
            duration: max(0, durQuarters),
            voice: noteVoice,
            staff: noteStaff,
            measureIndex: max(0, measureIndex),
            tieStart: noteTieStart,
            tieStop: noteTieStop
        ))
    }

    private func appendMeasure() {
        guard inPart else { return }
        partMeasures.append(MeasureInfo(
            index: max(0, measureIndex),
            number: measureNumber.isEmpty ? "\(measureIndex + 1)" : measureNumber,
            onset: divisions > 0 ? measureStart / divisions : 0,
            duration: time.quarterLength,
            time: time
        ))
    }

    private func finishPart() {
        if partMeasures.isEmpty, !partNotes.isEmpty {
            partMeasures.append(MeasureInfo(index: 0, number: "1", onset: 0,
                                            duration: time.quarterLength, time: time))
        }
        let part = ScorePart(name: partName.isEmpty ? "Part" : partName,
                             staves: staves, clef: clef,
                             notes: partNotes, measures: partMeasures)
        parts.append(part)
    }

    private func finish(xml: String) -> ScoreDocument? {
        guard !parts.isEmpty else { return nil }
        return ScoreDocument(title: title.isEmpty ? "未命名乐谱" : title,
                             composer: composer,
                             parts: parts,
                             musicXML: xml)
    }

    static func midi(step: String, alter: Int, octave: Int) -> Int {
        let base: Int
        switch step.uppercased() {
        case "C": base = 0
        case "D": base = 2
        case "E": base = 4
        case "F": base = 5
        case "G": base = 7
        case "A": base = 9
        case "B": base = 11
        default: base = 0
        }
        return (octave + 1) * 12 + base + alter
    }
}

// MARK: - MusicXML 生成（用于 LLM 识谱结果落地）

enum MusicXMLWriter {

    struct Note: Equatable {
        var midi: Int = -1
        var duration: Double = 1
        var isRest: Bool { midi < 0 }
        var isChord = false
        var voice = 1
    }

    static func document(title: String,
                         partName: String,
                         clef: ClefSign,
                         fifths: Int,
                         time: TimeSignature,
                         measures: [[Note]]) -> String {
        let divisions = 48
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE score-partwise PUBLIC "-//Recordare//DTD MusicXML 3.1 Partwise//EN" "http://www.musicxml.org/dtds/partwise.dtd">
        <score-partwise version="3.1">
          <work><work-title>\(escape(title))</work-title></work>
          <part-list>
            <score-part id="P1"><part-name>\(escape(partName))</part-name></score-part>
          </part-list>
          <part id="P1">

        """

        for (index, measure) in measures.enumerated() {
            xml += "    <measure number=\"\(index + 1)\">\n"
            if index == 0 {
                xml += """
                      <attributes>
                        <divisions>\(divisions)</divisions>
                        <key><fifths>\(fifths)</fifths></key>
                        <time><beats>\(time.beats)</beats><beat-type>\(time.beatType)</beat-type></time>
                        <clef><sign>\(clef.rawValue)</sign><line>\(clef.clefLine)</line></clef>
                      </attributes>

                """
            }
            for note in measure {
                xml += noteXML(note, divisions: divisions, fifths: fifths)
            }
            xml += "    </measure>\n"
        }

        xml += """
          </part>
        </score-partwise>

        """
        return xml
    }

    private static func noteXML(_ note: Note, divisions: Int, fifths: Int) -> String {
        let duration = max(1, Int((note.duration * Double(divisions)).rounded()))
        var out = "      <note>\n"
        if note.isChord { out += "        <chord/>\n" }
        if note.isRest {
            out += "        <rest/>\n"
        } else {
            let (step, alter, octave) = spell(midi: note.midi, fifths: fifths)
            out += "        <pitch><step>\(step)</step>"
            if alter != 0 { out += "<alter>\(alter)</alter>" }
            out += "<octave>\(octave)</octave></pitch>\n"
        }
        out += "        <duration>\(duration)</duration>\n"
        if let (type, dots) = typeAndDots(for: note.duration) {
            out += "        <type>\(type)</type>\n"
            for _ in 0..<dots { out += "        <dot/>\n" }
        }
        out += "        <voice>\(note.voice)</voice>\n"
        out += "      </note>\n"
        return out
    }

    static func typeAndDots(for duration: Double) -> (String, Int)? {
        let table: [(Double, String, Int)] = [
            (4.0, "whole", 0),
            (3.0, "half", 1),
            (2.0, "half", 0),
            (1.5, "quarter", 1),
            (1.0, "quarter", 0),
            (0.75, "eighth", 1),
            (0.5, "eighth", 0),
            (0.375, "16th", 1),
            (0.25, "16th", 0),
            (0.1875, "32nd", 1),
            (0.125, "32nd", 0)
        ]
        for (value, type, dots) in table where abs(value - duration) < 0.01 {
            return (type, dots)
        }
        return nil
    }

    /// 把 MIDI 音高拼成可读名称，例如 C4、Bb3
    static func noteName(midi: Int, fifths: Int) -> String {
        let (step, alter, octave) = spell(midi: midi, fifths: fifths)
        let accidental: String
        if alter > 0 { accidental = String(repeating: "#", count: alter) }
        else if alter < 0 { accidental = String(repeating: "b", count: -alter) }
        else { accidental = "" }
        return "\(step)\(accidental)\(octave)"
    }

    static func spell(midi: Int, fifths: Int) -> (String, Int, Int) {
        let sharpNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let flatNames = ["C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B"]
        let names = fifths < 0 ? flatNames : sharpNames
        let pc = ((midi % 12) + 12) % 12
        let octave = midi / 12 - 1
        let name = names[pc]
        if name.count > 1 {
            return (String(name.prefix(1)), name.hasSuffix("#") ? 1 : -1, octave)
        }
        return (name, 0, octave)
    }

    private static func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
