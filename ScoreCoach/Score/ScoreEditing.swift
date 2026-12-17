import SwiftUI

// MARK: - MusicXML 树解析

extension XMLNode {
    /// 把 MusicXML 文本解析成可编辑的元素树，保留原有小节、符杠、连线等结构。
    static func parse(_ xml: String) -> XMLNode? {
        guard let data = xml.data(using: .utf8) else { return nil }
        let delegate = MusicXMLTreeParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { return nil }
        return delegate.root
    }
}

private final class MusicXMLTreeParser: NSObject, XMLParserDelegate {
    var root: XMLNode?
    private var stack: [XMLNode] = []
    private var buffer = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let node = XMLNode(elementName)
        for (key, value) in attributeDict {
            node.setAttribute(key, value)
        }
        if let parent = stack.last {
            parent.addChild(node)
        } else {
            root = node
        }
        stack.append(node)
        buffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        guard let node = stack.popLast() else { return }
        let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            node.value = value
        }
        buffer = ""
    }
}

// MARK: - 修改乐曲名

enum MusicXMLTitle {
    /// 改写 MusicXML 里的标题，用于曲库重命名。
    static func setting(_ title: String, in xml: String) -> String {
        guard let root = XMLNode.parse(xml) else { return xml }
        if let work = root.children(named: "work").first {
            if let node = work.children(named: "work-title").first {
                node.value = title
            } else {
                work.addChild(XMLNode("work-title", value: title))
            }
        } else if let node = root.children(named: "movement-title").first {
            node.value = title
        } else {
            let work = XMLNode("work")
            work.addChild(XMLNode("work-title", value: title))
            root.children.insert(work, at: 0)
        }
        return root.xmlString()
    }
}

private extension XMLNode {
    func deepCopy() -> XMLNode {
        let copy = XMLNode(name, value: value)
        copy.attributes = attributes
        copy.children = children.map { $0.deepCopy() }
        return copy
    }
}

// MARK: - 校正数据模型

struct EditableNote: Identifiable, Equatable {
    let id: UUID
    var isRest: Bool
    var midi: Int?
    var duration: Double   // 四分音符为单位
    var onset: Double      // 小节内起始位置，四分音符为单位
    var isChord: Bool
    var staff: Int
    var voice: Int
}

struct EditableMeasure: Identifiable {
    let id: UUID
    let number: String
    var notes: [EditableNote]
}

struct EditableNoteLocation {
    let measureIndex: Int
    let measureNumber: String
    let beat: Double
}

@MainActor
final class ScoreEditingModel: ObservableObject {

    @Published private(set) var measures: [EditableMeasure] = []
    /// 每次改动自增，供界面刷新预览
    @Published private(set) var revision = 0
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    let fifths: Int

    private var root: XMLNode
    private var partNode: XMLNode?
    private var divisions: Double
    private var measureNodes: [UUID: XMLNode] = [:]
    private var noteNodes: [UUID: XMLNode] = [:]
    private var undoStack: [String] = []
    private var redoStack: [String] = []

    init(xml: String) {
        guard let root = XMLNode.parse(xml),
              let part = root.children(named: "part").first else {
            self.root = XMLNode("score-partwise")
            self.partNode = nil
            self.divisions = 1
            self.fifths = 0
            return
        }

        let divValue = Self.firstValue(in: root, named: "divisions").flatMap(Double.init) ?? 1
        self.root = root
        self.partNode = part
        self.divisions = divValue > 0 ? divValue : 1
        self.fifths = Self.firstValue(in: root, named: "fifths").flatMap(Int.init) ?? 0
        self.measures = buildMeasures()
    }

    var xml: String { root.xmlString() }

    func note(_ id: UUID) -> EditableNote? {
        for measure in measures {
            if let found = measure.notes.first(where: { $0.id == id }) { return found }
        }
        return nil
    }

    func noteName(for note: EditableNote) -> String {
        guard !note.isRest, let midi = note.midi else { return "休止" }
        return MusicXMLWriter.noteName(midi: midi, fifths: fifths)
    }

    func noteLocation(_ id: UUID) -> EditableNoteLocation? {
        for (index, measure) in measures.enumerated() {
            if let note = measure.notes.first(where: { $0.id == id }) {
                return EditableNoteLocation(measureIndex: index, measureNumber: measure.number, beat: note.onset)
            }
        }
        return nil
    }

    /// 把谱面上点中的位置换算成本地可编辑音符
    func noteID(atMeasure index: Int, beat: Double, midiHint: Int?, pitchText: String?) -> UUID? {
        guard index >= 0, index < measures.count else { return nil }
        let notes = measures[index].notes
        guard !notes.isEmpty else { return nil }

        let parsedHint = midiHint ?? pitchText.flatMap { Self.midi(fromPitchText: $0) }
        var candidates = notes.filter { abs($0.onset - beat) < 0.06 }
        if candidates.isEmpty {
            guard let nearest = notes.min(by: { abs($0.onset - beat) < abs($1.onset - beat) }),
                  abs(nearest.onset - beat) < 1.0 else { return nil }
            candidates = [nearest]
        }
        if let hint = parsedHint {
            if let exact = candidates.first(where: { !$0.isRest && $0.midi == hint }) {
                return exact.id
            }
            if let closest = candidates.filter({ !$0.isRest && $0.midi != nil }).min(by: {
                abs(($0.midi ?? 0) - hint) < abs(($1.midi ?? 0) - hint)
            }) {
                return closest.id
            }
        }
        if let rest = candidates.first(where: { $0.isRest }), candidates.count == 1 {
            return rest.id
        }
        return candidates.first?.id
    }

    func nextNoteID(after id: UUID) -> UUID? {
        let all = measures.flatMap { $0.notes }
        guard let index = all.firstIndex(where: { $0.id == id }), index + 1 < all.count else { return nil }
        return all[index + 1].id
    }

    func previousNoteID(before id: UUID) -> UUID? {
        let all = measures.flatMap { $0.notes }
        guard let index = all.firstIndex(where: { $0.id == id }), index > 0 else { return nil }
        return all[index - 1].id
    }

    // MARK: 编辑操作

    func setRest(_ id: UUID, _ isRest: Bool) {
        guard let node = noteNodes[id], let current = note(id) else { return }
        if isRest == current.isRest { return }
        recordUndo()
        if isRest {
            Self.replacePitch(in: node, withRest: true, midi: nil, fifths: fifths)
        } else {
            Self.replacePitch(in: node, withRest: false, midi: current.midi ?? 60, fifths: fifths)
        }
        reload(id)
    }

    func transpose(_ id: UUID, semitones: Int) {
        guard let node = noteNodes[id], let current = note(id), !current.isRest else { return }
        let midi = max(0, min(127, (current.midi ?? 60) + semitones))
        guard midi != current.midi else { return }
        recordUndo()
        Self.replacePitch(in: node, withRest: false, midi: midi, fifths: fifths)
        reload(id)
    }

    func setDuration(_ id: UUID, to duration: Double) {
        guard let node = noteNodes[id], let current = note(id) else { return }
        guard abs(current.duration - duration) > 0.001 else { return }
        recordUndo()
        Self.applyDuration(duration, to: node, divisions: divisions)
        reload(id)
    }

    // MARK: 拆分 / 合并音符

    /// 可拆分成哪些份数（只列出每份都能表示成正常时值的选项）
    func splitOptions(for id: UUID) -> [Int] {
        guard let note = note(id), !note.isChord, note.duration > 0.05 else { return [] }
        return [2, 3, 4].filter { count in
            let part = note.duration / Double(count)
            return MusicXMLWriter.typeAndDots(for: part) != nil
        }
    }

    /// 把一个音拆成等长的多个音，返回第二个音的 id 方便直接接着改
    @discardableResult
    func splitNote(_ id: UUID, into parts: Int) -> UUID? {
        guard parts >= 2,
              let note = note(id), !note.isChord,
              let node = noteNodes[id],
              let located = locate(id),
              let measureNode = measureNodes[measures[located.measureIndex].id],
              let nodeIndex = measureNode.children.firstIndex(where: { $0 === node }) else { return nil }
        let partDuration = note.duration / Double(parts)
        guard MusicXMLWriter.typeAndDots(for: partDuration) != nil else { return nil }

        recordUndo()
        Self.applyDuration(partDuration, to: node, divisions: divisions)
        var insertAt = nodeIndex + 1
        for _ in 1..<parts {
            let copy = node.deepCopy()
            copy.children.removeAll { ["tie", "notations"].contains($0.name) }
            measureNode.children.insert(copy, at: insertAt)
            insertAt += 1
        }
        rebuildMeasures()
        guard located.measureIndex < measures.count,
              located.noteIndex + 1 < measures[located.measureIndex].notes.count else { return nil }
        return measures[located.measureIndex].notes[located.noteIndex + 1].id
    }

    /// 是否能把当前音与紧邻的下一个音合并成一个更长时值的音
    func canMergeWithNext(_ id: UUID) -> Bool {
        mergeContext(for: id) != nil
    }

    /// 把当前音和下一个音合并，保留前一个音的音高
    @discardableResult
    func mergeWithNext(_ id: UUID) -> UUID? {
        guard let context = mergeContext(for: id) else { return nil }
        recordUndo()
        Self.applyDuration(context.totalDuration, to: context.node, divisions: divisions)
        if let measureNode = measureNodes[measures[context.measureIndex].id],
           let nextIndex = measureNode.children.firstIndex(where: { $0 === context.nextNode }) {
            measureNode.children.remove(at: nextIndex)
        }
        rebuildMeasures()
        guard context.measureIndex < measures.count,
              context.noteIndex < measures[context.measureIndex].notes.count else { return nil }
        return measures[context.measureIndex].notes[context.noteIndex].id
    }

    private func mergeContext(for id: UUID) -> (measureIndex: Int, noteIndex: Int, node: XMLNode, nextNode: XMLNode, totalDuration: Double)? {
        guard let located = locate(id),
              let current = note(id), !current.isChord,
              let node = noteNodes[id] else { return nil }
        let notes = measures[located.measureIndex].notes
        let nextIndex = located.noteIndex + 1
        guard nextIndex < notes.count else { return nil }
        let next = notes[nextIndex]
        guard !next.isChord,
              current.staff == next.staff,
              current.voice == next.voice,
              current.isRest == next.isRest,
              current.isRest || current.midi == next.midi,
              let nextNode = noteNodes[next.id],
              abs(next.onset - (current.onset + current.duration)) < 0.02 else { return nil }
        let total = current.duration + next.duration
        guard MusicXMLWriter.typeAndDots(for: total) != nil else { return nil }
        return (located.measureIndex, located.noteIndex, node, nextNode, total)
    }

    // MARK: 同拍和弦（同一拍多个音）

    func canAddChordNote(after id: UUID) -> Bool {
        guard let note = note(id) else { return false }
        return !note.isRest && note.midi != nil
    }

    /// 在同一拍上追加一个和弦音（默认高一个大三度），返回新音符的 id
    @discardableResult
    func addChordNote(after id: UUID) -> UUID? {
        guard let note = note(id), !note.isRest, let midi = note.midi,
              let node = noteNodes[id],
              let located = locate(id),
              let measureNode = measureNodes[measures[located.measureIndex].id],
              let nodeIndex = measureNode.children.firstIndex(where: { $0 === node }) else { return nil }

        recordUndo()
        let newMidi = midi + 4 <= 127 ? midi + 4 : midi - 4
        let copy = node.deepCopy()
        copy.children.removeAll { ["chord", "tie", "notations"].contains($0.name) }
        Self.replacePitch(in: copy, withRest: false, midi: newMidi, fifths: fifths)
        copy.children.insert(XMLNode("chord"), at: 0)

        // 插到同拍和弦组的最后，确保 <chord/> 序列连续
        var lastIndex = nodeIndex
        var next = lastIndex + 1
        while next < measureNode.children.count {
            let child = measureNode.children[next]
            guard child.name == "note", child.children(named: "chord").first != nil else { break }
            lastIndex = next
            next += 1
        }
        let insertPosition = lastIndex + 1
        let notesBefore = measureNode.children[..<insertPosition].filter { $0.name == "note" }.count
        measureNode.children.insert(copy, at: insertPosition)

        rebuildMeasures()
        guard located.measureIndex < measures.count,
              notesBefore < measures[located.measureIndex].notes.count else { return nil }
        return measures[located.measureIndex].notes[notesBefore].id
    }

    /// 同一拍上是否有多个音可以合并成一个
    func canMergeChord(at id: UUID) -> Bool {
        guard let note = note(id), !note.isRest else { return false }
        return (chordGroup(for: id)?.count ?? 0) > 1
    }

    /// 把同一拍的多个音合并成一个音，保留当前选中音的音高
    @discardableResult
    func mergeChord(at id: UUID) -> UUID? {
        guard let current = note(id), !current.isRest, let midi = current.midi,
              let located = locate(id),
              let group = chordGroup(for: id), group.count > 1,
              let measureNode = measureNodes[measures[located.measureIndex].id] else { return nil }
        let rootNode = group[0]
        guard let rootIndex = measureNode.children.firstIndex(where: { $0 === rootNode }) else { return nil }
        let notesBefore = measureNode.children[..<rootIndex].filter { $0.name == "note" }.count

        recordUndo()
        Self.replacePitch(in: rootNode, withRest: false, midi: midi, fifths: fifths)
        for node in group.dropFirst() {
            measureNode.children.removeAll { $0 === node }
        }
        rebuildMeasures()
        guard located.measureIndex < measures.count,
              notesBefore < measures[located.measureIndex].notes.count else { return nil }
        return measures[located.measureIndex].notes[notesBefore].id
    }

    private func chordGroup(for id: UUID) -> [XMLNode]? {
        guard let node = noteNodes[id],
              let located = locate(id),
              let measureNode = measureNodes[measures[located.measureIndex].id],
              let nodeIndex = measureNode.children.firstIndex(where: { $0 === node }),
              node.name == "note" else { return nil }

        // 向前找到和弦根音
        var rootIndex = nodeIndex
        while rootIndex > 0 {
            let current = measureNode.children[rootIndex]
            guard current.children(named: "chord").first != nil else { break }
            let previous = measureNode.children[rootIndex - 1]
            guard previous.name == "note" else { break }
            rootIndex -= 1
        }
        let root = measureNode.children[rootIndex]
        guard root.name == "note", root.children(named: "chord").first == nil else { return nil }

        var group: [XMLNode] = [root]
        var next = rootIndex + 1
        while next < measureNode.children.count {
            let child = measureNode.children[next]
            guard child.name == "note", child.children(named: "chord").first != nil else { break }
            group.append(child)
            next += 1
        }
        return group
    }

    private func locate(_ id: UUID) -> (measureIndex: Int, noteIndex: Int)? {
        for (measureIndex, measure) in measures.enumerated() {
            if let noteIndex = measure.notes.firstIndex(where: { $0.id == id }) {
                return (measureIndex, noteIndex)
            }
        }
        return nil
    }

    func addNote(to measureID: UUID) {
        guard let measureNode = measureNodes[measureID],
              let measureIndex = measures.firstIndex(where: { $0.id == measureID }) else { return }
        recordUndo()

        let lastNote = measureNode.children(named: "note").last
        let voice = lastNote?.children(named: "voice").first?.value ?? "1"
        let staff = lastNote?.children(named: "staff").first?.value

        let noteNode = XMLNode("note")
        Self.replacePitch(in: noteNode, withRest: false, midi: 60, fifths: fifths)
        Self.applyDuration(1.0, to: noteNode, divisions: divisions)
        let voiceNode = XMLNode("voice", value: voice)
        if let typeIndex = noteNode.children.firstIndex(where: { $0.name == "type" }) {
            noteNode.children.insert(voiceNode, at: typeIndex)
        } else {
            noteNode.addChild(voiceNode)
        }
        if let staff {
            noteNode.addChild(XMLNode("staff", value: staff))
        }

        if let lastNote, let lastIndex = measureNode.children.firstIndex(where: { $0 === lastNote }) {
            measureNode.children.insert(noteNode, at: lastIndex + 1)
        } else {
            measureNode.addChild(noteNode)
        }

        let id = UUID()
        noteNodes[id] = noteNode
        var editable = Self.editableNote(id: id, node: noteNode, divisions: divisions)
        if let lastExisting = measures[measureIndex].notes.last {
            editable.onset = lastExisting.onset + (lastExisting.isChord ? 0 : lastExisting.duration)
        }
        measures[measureIndex].notes.append(editable)
        revision += 1
    }

    // MARK: 小节线

    /// 是否可以在该音符之后插入小节线（后面还有音符/休止符才需要拆）
    func canSplit(after id: UUID) -> Bool {
        guard let node = noteNodes[id],
              let measureID = measureID(containing: id),
              let measureNode = measureNodes[measureID],
              let noteIndex = measureNode.children.firstIndex(where: { $0 === node }) else {
            return false
        }
        let splitIndex = chordEndIndex(in: measureNode, after: noteIndex)
        guard splitIndex + 1 < measureNode.children.count else { return false }
        return measureNode.children[(splitIndex + 1)...].contains { $0.name == "note" }
    }

    /// 在该音符（含其和弦音）之后拆出新的小节，用来补齐漏识别的小节线
    func splitMeasure(after id: UUID) {
        guard let node = noteNodes[id],
              let measureID = measureID(containing: id),
              let measureNode = measureNodes[measureID],
              let noteIndex = measureNode.children.firstIndex(where: { $0 === node }),
              let partNode,
              let measureChildIndex = partNode.children.firstIndex(where: { $0 === measureNode }) else {
            return
        }
        let splitIndex = chordEndIndex(in: measureNode, after: noteIndex)
        guard splitIndex + 1 < measureNode.children.count else { return }
        let remaining = Array(measureNode.children[(splitIndex + 1)...])
        guard remaining.contains(where: { $0.name == "note" }) else { return }

        recordUndo()
        let newMeasure = XMLNode("measure")
        measureNode.children.removeSubrange((splitIndex + 1)...)
        newMeasure.children = remaining
        partNode.children.insert(newMeasure, at: measureChildIndex + 1)
        rebuildMeasures()
    }

    private func chordEndIndex(in measureNode: XMLNode, after noteIndex: Int) -> Int {
        var index = noteIndex
        var next = index + 1
        while next < measureNode.children.count {
            let child = measureNode.children[next]
            guard child.name == "note", child.children(named: "chord").first != nil else { break }
            index = next
            next += 1
        }
        return index
    }

    private func measureID(containing noteID: UUID) -> UUID? {
        for measure in measures where measure.notes.contains(where: { $0.id == noteID }) {
            return measure.id
        }
        return nil
    }

    // MARK: 撤销 / 重做

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(root.xmlString())
        restore(previous)
        refreshHistory()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(root.xmlString())
        restore(next)
        refreshHistory()
    }

    private func recordUndo() {
        undoStack.append(root.xmlString())
        if undoStack.count > 40 { undoStack.removeFirst() }
        redoStack.removeAll()
        refreshHistory()
    }

    private func refreshHistory() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    private func restore(_ xml: String) {
        guard let newRoot = XMLNode.parse(xml),
              let part = newRoot.children(named: "part").first else { return }
        root = newRoot
        partNode = part
        let divValue = Self.firstValue(in: newRoot, named: "divisions").flatMap(Double.init) ?? divisions
        divisions = divValue > 0 ? divValue : 1
        measureNodes.removeAll()
        noteNodes.removeAll()
        measures = buildMeasures()
        revision += 1
    }

    // MARK: 建索引

    private func buildMeasures() -> [EditableMeasure] {
        guard let partNode else { return [] }
        measureNodes.removeAll()
        noteNodes.removeAll()
        var built: [EditableMeasure] = []
        for (index, measureNode) in partNode.children(named: "measure").enumerated() {
            let measureID = UUID()
            measureNodes[measureID] = measureNode
            let number = measureNode.attribute("number") ?? "\(index + 1)"
            built.append(EditableMeasure(id: measureID, number: number, notes: readNotes(in: measureNode)))
        }
        return built
    }

    private func readNotes(in measureNode: XMLNode) -> [EditableNote] {
        var cursor = 0.0
        var lastOnset = 0.0
        var result: [EditableNote] = []
        for child in measureNode.children {
            switch child.name {
            case "backup":
                let raw = child.children(named: "duration").first?.value.flatMap(Double.init) ?? 0
                cursor = max(0, cursor - raw / divisions)
            case "forward":
                let raw = child.children(named: "duration").first?.value.flatMap(Double.init) ?? 0
                cursor += raw / divisions
            case "note":
                let isChord = child.children(named: "chord").first != nil
                let onset = isChord ? lastOnset : cursor
                let raw = child.children(named: "duration").first?.value.flatMap(Double.init) ?? 0
                let duration = raw / divisions
                if !isChord {
                    lastOnset = onset
                    cursor += duration
                }
                let id = UUID()
                noteNodes[id] = child
                var note = Self.editableNote(id: id, node: child, divisions: divisions)
                note.onset = onset
                result.append(note)
            default:
                break
            }
        }
        return result
    }

    private func rebuildMeasures() {
        guard let partNode else {
            measures = []
            return
        }
        for (index, measureNode) in partNode.children(named: "measure").enumerated() {
            measureNode.setAttribute("number", "\(index + 1)")
        }
        measures = buildMeasures()
        revision += 1
    }

    // MARK: 内部工具

    private func reload(_ id: UUID) {
        guard let node = noteNodes[id] else { return }
        var fresh = Self.editableNote(id: id, node: node, divisions: divisions)
        for m in measures.indices {
            if let n = measures[m].notes.firstIndex(where: { $0.id == id }) {
                fresh.onset = measures[m].notes[n].onset
                measures[m].notes[n] = fresh
                break
            }
        }
        revision += 1
    }

    private static func editableNote(id: UUID, node: XMLNode, divisions: Double) -> EditableNote {
        let hasPitch = node.children(named: "pitch").first != nil
        let isRest = node.children(named: "rest").first != nil || !hasPitch
        let midi = isRest ? nil : midi(from: node)
        let rawDuration = node.children(named: "duration").first?.value.flatMap(Double.init) ?? 0
        let duration = divisions > 0 ? rawDuration / divisions : 0
        let isChord = node.children(named: "chord").first != nil
        let staff = node.children(named: "staff").first?.value.flatMap(Int.init) ?? 1
        let voice = node.children(named: "voice").first?.value.flatMap(Int.init) ?? 1
        return EditableNote(id: id,
                            isRest: isRest || midi == nil,
                            midi: midi,
                            duration: duration,
                            onset: 0,
                            isChord: isChord,
                            staff: staff,
                            voice: voice)
    }

    private static func midi(from note: XMLNode) -> Int? {
        guard let pitch = note.children(named: "pitch").first,
              let step = pitch.children(named: "step").first?.value else { return nil }
        let alter = pitch.children(named: "alter").first?.value.flatMap(Int.init) ?? 0
        let octave = pitch.children(named: "octave").first?.value.flatMap(Int.init) ?? 4
        return MusicXMLParser.midi(step: step, alter: alter, octave: octave)
    }

    static func midi(fromPitchText text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, let last = trimmed.last, let octave = Int(String(last)) else {
            return nil
        }
        let step = String(first)
        var alter = 0
        for char in trimmed.dropFirst().dropLast() {
            if char == "#" { alter += 1 }
            else if char == "b" || char == "♭" { alter -= 1 }
        }
        return MusicXMLParser.midi(step: step, alter: alter, octave: octave)
    }

    private static func replacePitch(in note: XMLNode, withRest: Bool, midi: Int?, fifths: Int) {
        note.children.removeAll { $0.name == "pitch" || $0.name == "rest" }
        let replacement: XMLNode
        if withRest || midi == nil {
            replacement = XMLNode("rest")
        } else {
            let (step, alter, octave) = MusicXMLWriter.spell(midi: midi!, fifths: fifths)
            let pitch = XMLNode("pitch")
            pitch.addChild(XMLNode("step", value: step))
            if alter != 0 {
                pitch.addChild(XMLNode("alter", value: alter))
            }
            pitch.addChild(XMLNode("octave", value: octave))
            replacement = pitch
        }
        let index = insertionIndexForPitch(in: note)
        note.children.insert(replacement, at: min(index, note.children.count))
    }

    private static func insertionIndexForPitch(in note: XMLNode) -> Int {
        let leading: Set<String> = ["grace", "cue", "chord"]
        var index = 0
        while index < note.children.count, leading.contains(note.children[index].name) {
            index += 1
        }
        return index
    }

    private static func applyDuration(_ duration: Double, to note: XMLNode, divisions: Double) {
        let ticks = max(1, Int((duration * divisions).rounded()))
        if let existing = note.children(named: "duration").first {
            existing.value = String(ticks)
        } else {
            let pitchIndex = note.children.firstIndex { $0.name == "pitch" || $0.name == "rest" }
            let index = pitchIndex.map { $0 + 1 } ?? insertionIndexForPitch(in: note)
            note.children.insert(XMLNode("duration", value: ticks), at: min(index, note.children.count))
        }

        note.children.removeAll { ["type", "dot", "time-modification"].contains($0.name) }
        guard let (type, dots) = MusicXMLWriter.typeAndDots(for: duration) else { return }
        var nodes: [XMLNode] = [XMLNode("type", value: type)]
        for _ in 0..<dots {
            nodes.append(XMLNode("dot"))
        }
        let trailing: Set<String> = ["accidental", "stem", "notehead", "staff", "beam", "notations", "lyric", "play", "listen"]
        let insertAt = note.children.firstIndex { trailing.contains($0.name) } ?? note.children.count
        note.children.insert(contentsOf: nodes, at: insertAt)
    }

    private static func firstValue(in node: XMLNode, named name: String) -> String? {
        if node.name == name, let value = node.value { return value }
        for child in node.children {
            if let found = firstValue(in: child, named: name) { return found }
        }
        return nil
    }
}

// MARK: - 校正界面

struct DurationOption: Identifiable {
    let value: Double
    let label: String
    let short: String

    var id: Double { value }

    static let all: [DurationOption] = [
        .init(value: 4, label: "全音符", short: "全"),
        .init(value: 3, label: "附点二分音符", short: "附点二分"),
        .init(value: 2, label: "二分音符", short: "二分"),
        .init(value: 1.5, label: "附点四分音符", short: "附点四分"),
        .init(value: 1, label: "四分音符", short: "四分"),
        .init(value: 0.75, label: "附点八分音符", short: "附点八分"),
        .init(value: 0.5, label: "八分音符", short: "八分"),
        .init(value: 0.375, label: "附点十六分音符", short: "附点十六分"),
        .init(value: 0.25, label: "十六分音符", short: "十六分")
    ]

    static func shortLabel(for value: Double) -> String {
        if let match = all.first(where: { abs($0.value - value) < 0.01 }) {
            return match.short
        }
        return String(format: "%.2f拍", value)
    }
}

struct ScoreCorrectionView: View {
    enum CorrectionMode: String, CaseIterable, Identifiable {
        case edit = "修改音符"
        case barline = "加小节线"
        var id: String { rawValue }
    }

    let title: String
    let reviewMeasures: [MeasureReview]
    let onApply: (String) -> Void

    @StateObject private var model: ScoreEditingModel
    @StateObject private var renderer: ScoreRenderer
    @StateObject private var preview = NotePreviewPlayer()
    @Environment(\.dismiss) private var dismiss
    @State private var selectedNoteID: UUID?
    @State private var mode: CorrectionMode = .edit
    @State private var hint: String?
    @State private var didAppear = false

    init(xml: String, title: String, reviewMeasures: [MeasureReview] = [],
         onApply: @escaping (String) -> Void) {
        self.title = title
        self.reviewMeasures = reviewMeasures
        self.onApply = onApply
        _model = StateObject(wrappedValue: ScoreEditingModel(xml: xml))
        _renderer = StateObject(wrappedValue: ScoreRenderer(zoom: 0.7))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("模式", selection: $mode) {
                    ForEach(CorrectionMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if !reviewMeasures.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Text("启发式建议（非置信度）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(reviewMeasures) { item in
                                Button {
                                    renderer.followCursor(measure: max(0, item.measure - 1), beat: 0)
                                    hint = "\(item.title)：\(item.reasons.joined(separator: "；"))"
                                } label: {
                                    Text(item.title)
                                        .font(.caption.weight(item.severity >= 2 ? .semibold : .regular))
                                }
                                .buttonStyle(.bordered)
                                .tint(item.severity >= 2 ? .orange : .secondary)
                                .controlSize(.small)
                            }
                        }
                        .padding(.horizontal)
                    }
                    .padding(.bottom, 6)
                }

                ScoreWebView(renderer: renderer)
                    .background(Color.white)
                    .onAppear {
                        guard !didAppear else { return }
                        didAppear = true
                        renderer.onNoteTap = { info in handleTap(info) }
                        renderer.onTapMiss = { message in
                            hint = message
                        }
                        renderer.setTapDetection(true)
                        renderer.setCursor(color: "#0FDC78")
                        renderer.load(model.xml)
                    }
                    .onDisappear {
                        renderer.setTapDetection(false)
                        renderer.onNoteTap = nil
                        renderer.onTapMiss = nil
                        preview.stop()
                    }

                Divider()
                bottomPanel
            }
            .navigationTitle("校正乐谱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        model.undo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .disabled(!model.canUndo)

                    Button {
                        model.redo()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                    }
                    .disabled(!model.canRedo)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onApply(model.xml)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onChange(of: mode) { _, _ in
                hint = nil
            }
            .onChange(of: model.revision) { _, _ in
                renderer.load(model.xml)
                if let id = selectedNoteID {
                    if model.note(id) == nil {
                        selectedNoteID = nil
                    } else if let location = model.noteLocation(id) {
                        renderer.followCursor(measure: location.measureIndex, beat: location.beat)
                    }
                }
            }
        }
    }

    // MARK: 谱面点击

    private func handleTap(_ info: NoteTapInfo) {
        guard let id = model.noteID(atMeasure: info.measureIndex,
                                    beat: info.beat,
                                    midiHint: info.midiHint,
                                    pitchText: info.pitchText) else {
            hint = "没能在这一位置找到音符，请再点准一些"
            return
        }

        switch mode {
        case .edit:
            select(id)
        case .barline:
            if model.canSplit(after: id) {
                model.splitMeasure(after: id)
                selectedNoteID = nil
                hint = "已在小节 \(info.measureIndex + 1) 中插入小节线"
            } else {
                hint = "这个音后面没有音了，不需要再拆小节"
            }
        }
    }

    private func select(_ id: UUID?) {
        selectedNoteID = id
        hint = nil
        guard let id, let location = model.noteLocation(id) else { return }
        renderer.followCursor(measure: location.measureIndex, beat: location.beat)
        audition(id)
    }

    private func audition(_ id: UUID) {
        guard let note = model.note(id), !note.isRest, let midi = note.midi else { return }
        preview.play(midi: midi, duration: min(0.55, max(0.18, note.duration * 0.5)))
    }

    // MARK: 底部编辑条

    @ViewBuilder
    private var bottomPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let hint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if mode == .barline {
                Text("点谱面上的音符，会在它后面插入一条小节线")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if let id = selectedNoteID, let note = model.note(id) {
                noteEditor(id: id, note: note)
            } else {
                Text("点谱面上的音符开始校正")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(Color(.systemBackground))
    }

    @ViewBuilder
    private func noteEditor(id: UUID, note: EditableNote) -> some View {
        HStack(spacing: 10) {
            if let location = model.noteLocation(id) {
                Text("第 \(location.measureNumber) 小节")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(model.noteName(for: note))
                .font(.title2.monospaced().weight(.semibold))
            Text(DurationOption.shortLabel(for: note.duration))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                select(model.previousNoteID(before: id))
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.bordered)
            .disabled(model.previousNoteID(before: id) == nil)
            Button {
                select(model.nextNoteID(after: id))
            } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.bordered)
            .disabled(model.nextNoteID(after: id) == nil)
        }

        if note.isRest {
            Button {
                model.setRest(id, false)
                audition(id)
            } label: {
                Label("改为音符 C4", systemImage: "music.note")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        } else {
            HStack(spacing: 8) {
                editButton("−1", systemImage: "minus") {
                    model.transpose(id, semitones: -1)
                    audition(id)
                }
                editButton("+1", systemImage: "plus") {
                    model.transpose(id, semitones: 1)
                    audition(id)
                }
                editButton("−8", systemImage: "arrow.down.to.line") {
                    model.transpose(id, semitones: -12)
                    audition(id)
                }
                editButton("+8", systemImage: "arrow.up.to.line") {
                    model.transpose(id, semitones: 12)
                    audition(id)
                }
                Button {
                    model.setRest(id, true)
                } label: {
                    Image(systemName: "pause")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("改为休止符")
            }
        }

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(DurationOption.all) { option in
                    let selected = abs(note.duration - option.value) < 0.01
                    Button {
                        model.setDuration(id, to: option.value)
                        audition(id)
                    } label: {
                        Text(option.short)
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                selected ? Color.accentColor.opacity(0.22) : Color(.secondarySystemBackground),
                                in: Capsule()
                            )
                            .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        HStack(spacing: 8) {
            Menu {
                ForEach(model.splitOptions(for: id), id: \.self) { count in
                    Button("拆成 \(count) 个音") {
                        if let newID = model.splitNote(id, into: count) {
                            select(newID)
                            hint = "已拆成 \(count) 个音，正在编辑后一个"
                        }
                    }
                }
            } label: {
                Label("拆分", systemImage: "square.split.2x1")
                    .font(.caption)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(model.splitOptions(for: id).isEmpty)

            Button {
                if let mergedID = model.mergeWithNext(id) {
                    select(mergedID)
                    hint = "已与后一个音合并"
                }
            } label: {
                Label("合并后一个", systemImage: "arrow.triangle.merge")
                    .font(.caption)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canMergeWithNext(id))

            Button {
                if model.canSplit(after: id) {
                    model.splitMeasure(after: id)
                    selectedNoteID = nil
                    hint = "已在这个音后面插入小节线"
                }
            } label: {
                Label("加小节线", systemImage: "divide")
                    .font(.caption)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canSplit(after: id))
        }

        if !note.isRest {
            HStack(spacing: 8) {
                Button {
                    if let newID = model.addChordNote(after: id) {
                        select(newID)
                        hint = "已在同一拍添加一个和弦音，用 ±1 / ±8 调音高"
                    }
                } label: {
                    Label("加和弦音", systemImage: "plus.circle")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!model.canAddChordNote(after: id))

                Button {
                    if let mergedID = model.mergeChord(at: id) {
                        select(mergedID)
                        hint = "已把同一拍的多个音合并为一个音"
                    }
                } label: {
                    Label("合并和弦", systemImage: "rectangle.compress.vertical")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!model.canMergeChord(at: id))
            }
        }

        HStack {
            Text("拆分=等分当前音；合并=相邻同音高；和弦=同一拍的多个音")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                select(model.nextNoteID(after: id))
            } label: {
                Label("下一个", systemImage: "arrow.right")
                    .font(.caption)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.nextNoteID(after: id) == nil)
        }
    }

    private func editButton(_ text: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.caption2)
                Text(text)
                    .font(.caption.monospacedDigit())
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }
}
