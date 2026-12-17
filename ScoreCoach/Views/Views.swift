import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import VisionKit

// MARK: - 根视图

struct RootView: View {
    var body: some View {
        TabView {
            ScanView()
                .tabItem { Label("识谱", systemImage: "camera.viewfinder") }
            LibraryView()
                .tabItem { Label("曲库", systemImage: "music.note.list") }
            NavigationStack { MetronomeView() }
                .tabItem { Label("节拍器", systemImage: "metronome") }
            NavigationStack { TunerView() }
                .tabItem { Label("调音器", systemImage: "tuningfork") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
    }
}

// MARK: - 曲库

struct LibraryView: View {
    @EnvironmentObject private var library: ScoreLibrary
    @State private var importing = false
    @State private var errorMessage: String?
    @State private var renamingScore: StoredScore?
    @State private var renameText = ""

    var body: some View {
        NavigationStack {
            List {
                if library.scores.isEmpty {
                    ContentUnavailableView("还没有乐谱",
                                           systemImage: "music.note.list",
                                           description: Text("从“识谱”拍一张，或导入 MusicXML"))
                }
                ForEach(library.scores) { score in
                    NavigationLink(value: score) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(score.title).font(.headline)
                            Text("\(score.measureCount) 小节 · \(score.noteCount) 个音")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            library.delete(score)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            renameText = score.title
                            renamingScore = score
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet { library.delete(library.scores[index]) }
                }
            }
            .navigationTitle("曲库")
            .navigationDestination(for: StoredScore.self) { score in
                ScoreDetailView(score: score)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        importing = true
                    } label: {
                        Label("导入", systemImage: "square.and.arrow.down")
                    }
                }
            }
            .fileImporter(isPresented: $importing,
                          allowedContentTypes: [UTType(filenameExtension: "musicxml") ?? .xml, .xml],
                          allowsMultipleSelection: false) { result in
                handleImport(result)
            }
            .alert("导入失败", isPresented: Binding(get: { errorMessage != nil },
                                                    set: { if !$0 { errorMessage = nil } })) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .alert("重命名", isPresented: Binding(get: { renamingScore != nil },
                                                 set: { if !$0 { renamingScore = nil } })) {
                TextField("乐曲名", text: $renameText)
                Button("取消", role: .cancel) { renamingScore = nil }
                Button("保存") {
                    if let score = renamingScore {
                        library.rename(score, to: renameText)
                    }
                    renamingScore = nil
                }
            } message: {
                Text("输入新的乐曲名")
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                guard let xml = String(data: data, encoding: .utf8) else {
                    errorMessage = "文件不是 UTF-8 编码的 MusicXML"
                    return
                }
                guard MusicXMLParser.parse(xml) != nil else {
                    errorMessage = "这个文件解析不出乐谱结构"
                    return
                }
                library.save(xml: xml, title: url.deletingPathExtension().lastPathComponent)
            } catch {
                errorMessage = error.localizedDescription
            }
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - 乐谱详情

struct ScoreDetailView: View {
    let score: StoredScore
    @EnvironmentObject private var library: ScoreLibrary
    @StateObject private var renderer = ScoreRenderer()
    @StateObject private var player = ScorePlayer()
    @State private var document: ScoreDocument?
    @State private var showCorrection = false
    @State private var renaming = false
    @State private var renameText = ""
    @State private var tempo: Double = 80
    @State private var metronomeOn = false

    var body: some View {
        VStack(spacing: 0) {
            if let document {
                ScoreWebView(renderer: renderer)
                    .onAppear { renderer.load(document.musicXML) }
                VStack(spacing: 10) {
                    playbackPanel
                    NavigationLink {
                        PracticeView(document: document)
                    } label: {
                        Label("开始跟练", systemImage: "waveform")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            } else {
                ProgressView("正在读取乐谱…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(score.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showCorrection = true
                    } label: {
                        Label("校正乐谱", systemImage: "pencil")
                    }
                    .disabled(document == nil)
                    Button {
                        renameText = score.title
                        renaming = true
                    } label: {
                        Label("重命名", systemImage: "text.cursor")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear {
            if document == nil {
                document = library.document(for: score)
                if let document { player.load(document) }
            }
        }
        .onDisappear {
            player.stop()
            renderer.clearHighlight()
        }
        .onChange(of: player.currentMeasureIndex) { _, index in
            guard player.isPlaying || player.progress > 0 else { return }
            renderer.focus(measure: max(0, index))
            renderer.setCursor(color: "#0FDC78")
        }
        .onChange(of: player.cursorTick) { _, _ in
            guard player.isPlaying || player.progress > 0 else { return }
            renderer.highlight(measure: max(0, player.currentMeasureIndex),
                               beat: player.currentBeatInMeasure)
        }
        .onChange(of: player.bpm) { _, newValue in
            tempo = newValue
        }
        .sheet(isPresented: $showCorrection) {
            if let document {
                ScoreCorrectionView(xml: document.musicXML, title: document.title) { xml in
                    applyCorrection(xml)
                }
            }
        }
        .alert("重命名", isPresented: $renaming) {
            TextField("乐曲名", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") {
                library.rename(score, to: renameText)
            }
        } message: {
            Text("输入新的乐曲名，返回曲库后生效")
        }
    }

    private var playbackPanel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    if player.isPlaying {
                        player.pause()
                    } else {
                        player.play()
                        renderer.setCursor(color: "#0FDC78")
                        renderer.focus(measure: max(0, player.currentMeasureIndex))
                        renderer.highlight(measure: max(0, player.currentMeasureIndex),
                                           beat: player.currentBeatInMeasure)
                    }
                } label: {
                    Label(player.isPlaying ? "暂停" : "播放",
                          systemImage: player.isPlaying ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                if player.isPlaying || player.progress > 0 {
                    Button {
                        player.stop()
                        renderer.clearCursor()
                        renderer.clearHighlight()
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                }

                Button {
                    metronomeOn.toggle()
                    player.setMetronome(metronomeOn)
                } label: {
                    Label(metronomeOn ? "节拍器 开" : "节拍器", systemImage: "metronome")
                }
                .buttonStyle(.bordered)
                .tint(metronomeOn ? .accentColor : .gray)
            }

            HStack(spacing: 8) {
                Text("速度")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $tempo, in: 40...160, step: 5) { editing in
                    if !editing {
                        player.setTempo(tempo)
                    }
                }
                Text("\(Int(tempo)) BPM")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 58, alignment: .trailing)
            }

            if player.isPlaying || player.progress > 0 {
                VStack(spacing: 4) {
                    ProgressView(value: min(1, max(0, player.progress)))
                    HStack {
                        Text("钢琴音色 · 第 \(player.currentMeasureIndex + 1) 小节")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((player.progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let message = player.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func applyCorrection(_ xml: String) {
        library.update(score, xml: xml)
        guard let updated = MusicXMLParser.parse(xml) else { return }
        document = updated
        renderer.load(xml)
        player.load(updated)
    }
}

// MARK: - 跟练

struct PracticeView: View {
    let document: ScoreDocument
    @StateObject private var renderer = ScoreRenderer()
    @StateObject private var engine: PracticeEngine
    @State private var instrument: PracticeInstrument
    @State private var showReport = false
    @State private var metronomeOn = false
    @State private var metronomeTempo: Double = 80

    init(document: ScoreDocument) {
        self.document = document
        let practiceEngine = PracticeEngine(score: document)
        _engine = StateObject(wrappedValue: practiceEngine)
        _instrument = State(initialValue: practiceEngine.instrument)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScoreWebView(renderer: renderer)
                .frame(maxHeight: .infinity)
                .onAppear { renderer.load(document.musicXML) }

            statusPanel
        }
        .navigationTitle("跟练")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("跟练乐器", selection: $instrument) {
                        ForEach(PracticeInstrument.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                } label: {
                    Label(instrument == .cello ? "大提琴" : "钢琴", systemImage: "music.note")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(engine.isRunning)
            }
        }
        .onChange(of: instrument) { _, newValue in
            engine.setInstrument(newValue)
        }
        .onChange(of: engine.currentIndex) { _, _ in
            if let target = engine.currentTarget {
                renderer.focus(measure: max(0, target.measure - 1))
                renderer.setCursor(color: "#0FDC78")
            }
        }
        .onDisappear {
            if engine.isRunning {
                engine.stop()
            }
        }
        .sheet(isPresented: $showReport) {
            if let report = engine.report {
                ReportView(report: report, onClose: { showReport = false })
            }
        }
    }

    private var statusPanel: some View {
        VStack(spacing: 12) {
            HStack {
                Text(engine.progressText)
                    .font(.subheadline.weight(.medium))
                Spacer()
                if engine.instrument == .cello {
                    Text("音准 \(engine.intonationErrorCount)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("错 \(engine.wrongCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            feedbackView

            LevelMeter(level: engine.liveLevel, midi: engine.liveMIDI,
                       cents: engine.instrument == .cello ? engine.liveCents : nil)

            HStack(spacing: 10) {
                Button {
                    metronomeOn.toggle()
                    engine.setMetronome(metronomeOn)
                } label: {
                    Label(metronomeOn ? "节拍器 开" : "节拍器", systemImage: "metronome")
                }
                .buttonStyle(.bordered)
                .tint(metronomeOn ? .accentColor : .gray)

                if metronomeOn {
                    Slider(value: $metronomeTempo, in: 40...160, step: 5) { editing in
                        if !editing {
                            engine.setMetronomeTempo(metronomeTempo)
                        }
                    }
                    Text("\(Int(metronomeTempo)) BPM")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 58, alignment: .trailing)
                }
            }

            HStack(spacing: 12) {
                if engine.isRunning {
                    Button(role: .destructive) {
                        engine.stop()
                        showReport = true
                    } label: {
                        Label("结束", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        engine.skipCurrent()
                    } label: {
                        Label("跳过", systemImage: "forward.fill")
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        engine.start()
                        renderer.focus(measure: 0)
                    } label: {
                        Label("开始演奏", systemImage: "mic.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding()
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var feedbackView: some View {
        VStack(spacing: 4) {
            switch engine.feedback {
            case .idle:
                Text(engine.instrument == .cello
                     ? "戴上耳机，点开始后跟着谱子拉，音高和音准都要对才前进"
                     : "戴上耳机，点开始后跟着谱子弹，弹对才前进")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .listening:
                Text("在等你\(engine.instrument == .cello ? "拉" : "弹")下一个音…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .correct:
                Text("对")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.green)
            case .warning(let text):
                Text(text)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            case .wrong(let text):
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            case .finished:
                Text("本轮结束，可以看报告或重来")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let hint = engine.rhythmHint {
                Text(hint)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
            }
        }
    }
}

struct LevelMeter: View {
    let level: Float
    let midi: Int?
    var cents: Double? = nil

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(2, proxy.size.width * CGFloat(min(1, level))))
                }
            }
            .frame(height: 8)

            Text(midi.map { PracticeEngine.name($0) } ?? "—")
                .font(.system(.caption, design: .monospaced))
                .frame(width: 44, alignment: .trailing)

            if let cents {
                let inTune = abs(cents) <= PracticeEngine.intonationToleranceCents
                Text(String(format: "%+.0f¢", cents))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(inTune ? .green : .orange)
                    .frame(width: 46, alignment: .trailing)
            }
        }
    }
}

// MARK: - 报告

struct ReportView: View {
    let report: PracticeReport
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("\(report.score)")
                            .font(.system(size: 56, weight: .bold, design: .rounded))
                        Text("分")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("拆解") {
                    metricRow("音准", report.pitchAccuracy)
                    if let intonation = report.intonationAccuracy {
                        metricRow("音分", intonation)
                    }
                    metricRow("节奏", report.rhythmAccuracy)
                    metricRow("完整度", report.completeness)
                    HStack {
                        Text("多余音符")
                        Spacer()
                        Text("\(report.extraCount)").foregroundStyle(.secondary)
                    }
                }

                let problems = report.results.filter { item in
                    if item.verdict != .correct { return true }
                    if let cents = item.cents, abs(cents) > PracticeEngine.intonationToleranceCents { return true }
                    if let error = item.rhythmErrorBeats, abs(error) >= PracticeEngine.rhythmToleranceBeats { return true }
                    return false
                }
                Section("需要再看的地方") {
                    if problems.isEmpty {
                        Text("没有明显问题").foregroundStyle(.secondary)
                    } else {
                        ForEach(problems.prefix(40)) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Text(item.measure > 0 ? "第 \(item.measure) 小节" : "多余")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 74, alignment: .leading)
                                    Text(item.expected.map { PracticeEngine.name($0) }.joined(separator: " "))
                                        .font(.system(.caption, design: .monospaced))
                                    Image(systemName: "arrow.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    Text(item.played.isEmpty ? "未弹" : item.played.map { PracticeEngine.name($0) }.joined(separator: " "))
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(item.verdict == .missed ? .red : .orange)
                                }
                                let tags = issueTags(for: item)
                                if !tags.isEmpty {
                                    Text(tags.joined(separator: " · "))
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .padding(.leading, 82)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("本轮报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { onClose() }
                }
            }
        }
    }

    private func metricRow(_ title: String, _ value: Double) -> some View {
        HStack {
            Text(title)
            Spacer()
            ProgressView(value: max(0, min(1, value)))
                .frame(width: 120)
            Text("\(Int((value * 100).rounded()))%")
                .font(.system(.caption, design: .monospaced))
                .frame(width: 44, alignment: .trailing)
        }
    }

    private func issueTags(for item: NoteResult) -> [String] {
        var tags: [String] = []
        switch item.verdict {
        case .wrong: tags.append("错音")
        case .missed: tags.append("漏弹")
        case .extra: tags.append("多余")
        case .partial: tags.append("未弹全")
        case .correct: break
        }
        if let cents = item.cents, abs(cents) > PracticeEngine.intonationToleranceCents {
            tags.append(String(format: "音准%@ %.0f 音分", cents > 0 ? "偏高" : "偏低", abs(cents)))
        }
        if let error = item.rhythmErrorBeats, abs(error) >= PracticeEngine.rhythmToleranceBeats {
            tags.append(String(format: "节奏%@约 %.1f 拍", error > 0 ? "偏慢" : "偏快", abs(error)))
        }
        return tags
    }
}

// MARK: - 识谱

struct ScanView: View {
    @EnvironmentObject private var library: ScoreLibrary
    @StateObject private var settings = SettingsStore.shared
    @StateObject private var renderer = ScoreRenderer()
    @State private var modelStore = ModelStore()
    private let processor = OMRProcessor()

    @State private var showCamera = false
    @State private var photoItem: PhotosPickerItem?
    @State private var isWorking = false
    @State private var progressText = ""
    @State private var outcome: RecognitionOutcome?
    @State private var errorMessage: String?
    @State private var savedScore: StoredScore?
    @State private var showCorrection = false
    @State private var showSavePrompt = false
    @State private var saveName = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if isWorking {
                        VStack(spacing: 8) {
                            if case .downloading(let progress, let label) = modelStore.state {
                                ProgressView(value: progress)
                                    .frame(width: 220)
                                Text("\(label) \(Int((progress * 100).rounded()))%")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            } else {
                                ProgressView()
                                Text(progressText).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                    }

                    if let outcome {
                        resultSection(outcome)
                    } else if !isWorking {
                        introSection
                    }
                }
                .padding()
            }
            .navigationTitle("识谱")
            .sheet(isPresented: $showCamera) {
                DocumentScanner { image in
                    showCamera = false
                    if let image { recognize(image) }
                }
                .ignoresSafeArea()
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task {
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self),
                              let image = UIImage(data: data) else {
                            errorMessage = "无法读取这张照片，请重新选择，或改用“拍摄乐谱”"
                            photoItem = nil
                            return
                        }
                        recognize(image)
                    } catch {
                        errorMessage = "读取照片失败：\(error.localizedDescription)"
                    }
                    photoItem = nil
                }
            }
            .alert("识谱失败", isPresented: Binding(get: { errorMessage != nil },
                                                    set: { if !$0 { errorMessage = nil } })) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .sheet(isPresented: $showCorrection) {
                if let outcome {
                    ScoreCorrectionView(xml: outcome.document.musicXML, title: outcome.document.title) { xml in
                        applyCorrection(xml)
                    }
                }
            }
            .alert("保存到曲库", isPresented: $showSavePrompt) {
                TextField("乐曲名", text: $saveName)
                Button("取消", role: .cancel) { saveName = "" }
                Button("保存") { saveRecognition() }
                    .disabled(saveName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("请输入这首曲子的名称")
            }
        }
    }

    private var introSection: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text.viewfinder")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("拍一页印刷乐谱，整页识别成可跟练的谱子")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            Button {
                showCamera = true
            } label: {
                Label("拍摄乐谱", systemImage: "camera.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            PhotosPicker(selection: $photoItem, matching: .images) {
                Label("从相册选一张", systemImage: "photo")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)

            Text("在本机离线识别，首次使用会自动下载约 140MB 的识别模型")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 24)
    }

    private func resultSection(_ outcome: RecognitionOutcome) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("识别结果")
                    .font(.headline)
                Spacer()
                Text("\(outcome.document.measureCount) 小节")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ScoreWebView(renderer: renderer)
                .frame(height: 400)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .onAppear { renderer.load(outcome.document.musicXML) }

            if !outcome.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("需要留意").font(.footnote.weight(.semibold))
                    ForEach(Array(outcome.warnings.prefix(8).enumerated()), id: \.offset) { _, warning in
                        Text("· \(warning)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button {
                saveName = ""
                showSavePrompt = true
            } label: {
                Label("保存到曲库", systemImage: "tray.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(savedScore != nil)

            HStack(spacing: 12) {
                Button {
                    showCorrection = true
                } label: {
                    Label("校正乐谱", systemImage: "pencil")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    self.outcome = nil
                    savedScore = nil
                    renderer.load("")
                } label: {
                    Label("重拍", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            if let savedScore {
                NavigationLink {
                    PracticeView(document: outcome.document)
                } label: {
                    Label("直接开始跟练「\(savedScore.title)」", systemImage: "waveform")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func saveRecognition() {
        guard let outcome else { return }
        let title = saveName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let xml = MusicXMLTitle.setting(title, in: outcome.document.musicXML)
        guard let saved = library.save(xml: xml, title: title) else { return }
        savedScore = saved
        if let document = MusicXMLParser.parse(xml) {
            self.outcome = RecognitionOutcome(document: document, warnings: outcome.warnings)
        }
    }

    private func applyCorrection(_ xml: String) {
        guard let document = MusicXMLParser.parse(xml) else { return }
        outcome = RecognitionOutcome(document: document, warnings: outcome?.warnings ?? [])
        renderer.load(xml)
        if let existing = savedScore {
            library.update(existing, xml: xml)
            savedScore = library.scores.first { $0.id == existing.id } ?? existing
        }
    }

    private func recognize(_ image: UIImage) {
        guard !isWorking else { return }
        isWorking = true
        outcome = nil
        savedScore = nil
        progressText = "准备识别模型…"

        Task {
            await modelStore.prepareModelsIfNeeded()
            if case .failed(let message) = modelStore.state {
                await MainActor.run {
                    errorMessage = "识别模型下载失败：\(message)"
                    isWorking = false
                }
                return
            }

            await MainActor.run { progressText = "正在识谱…" }
            do {
                let result = try await processor.process(image: image.normalizedUp()) { stage in
                    let text: String
                    switch stage {
                    case .preprocessing: text = "正在预处理照片…"
                    case .segmentation: text = "正在分析谱面结构…"
                    case .staffDetection: text = "正在检测五线谱…"
                    case .symbolRecognition: text = "正在识别音符…"
                    case .musicXML: text = "正在生成乐谱…"
                    }
                    Task { @MainActor in progressText = text }
                }
                await MainActor.run {
                    if let xml = result.musicXML, let document = MusicXMLParser.parse(xml) {
                        outcome = RecognitionOutcome(
                            document: document,
                            warnings: result.summary.split(separator: "\n").map(String.init)
                        )
                    } else {
                        errorMessage = result.summary.isEmpty ? "没有从照片里识别出乐谱" : result.summary
                    }
                    isWorking = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isWorking = false
                }
            }
        }
    }
}

// MARK: - 相机扫描

struct DocumentScanner: UIViewControllerRepresentable {
    let onFinish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let onFinish: (UIImage?) -> Void
        init(onFinish: @escaping (UIImage?) -> Void) { self.onFinish = onFinish }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController,
                                         didFinishWith scan: VNDocumentCameraScan) {
            onFinish(scan.pageCount > 0 ? scan.imageOfPage(at: 0) : nil)
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            onFinish(nil)
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController,
                                         didFailWithError error: Error) {
            onFinish(nil)
        }
    }
}

// MARK: - 设置

struct SettingsView: View {
    @StateObject private var settings = SettingsStore.shared
    @State private var revealing = false
    @State private var testing = false
    @State private var testMessage: String?
    @State private var testSucceeded = false

    var body: some View {
        NavigationStack {
            Form {
                Section("识谱模型") {
                    Picker("服务商", selection: $settings.provider) {
                        ForEach(OMRProvider.allCases) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("Base URL", text: $settings.baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("模型名", text: $settings.model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        if revealing {
                            TextField("API Key", text: $settings.apiKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField("API Key", text: $settings.apiKey)
                        }
                        Button {
                            revealing.toggle()
                        } label: {
                            Image(systemName: revealing ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        runConnectionTest()
                    } label: {
                        HStack(spacing: 8) {
                            if testing {
                                ProgressView()
                            }
                            Text(testing ? "正在测试连接…" : "测试连接")
                        }
                    }
                    .disabled(testing || !settings.omrConfig.isConfigured)

                    if !settings.omrConfig.isConfigured {
                        Text("请先填写 API Key")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }

                    if let testMessage {
                        Text(testMessage)
                            .font(.footnote)
                            .foregroundStyle(testSucceeded ? .green : .red)
                            .textSelection(.enabled)
                    }

                    Button("恢复该服务商的默认地址和模型") {
                        settings.resetToDefaults()
                        testMessage = nil
                    }
                    .font(.footnote)
                }

                Section("说明") {
                    Text("当前识谱使用手机本机的 homr 引擎离线完成，不联网、不需要 API Key。上方的模型配置仅保留给后续 NAS / 大模型方案，目前未参与识别。")
                        .font(.footnote)
                    Text("识别永远不是 100%，识别完成后可以在“校正乐谱”里逐个修正音高和时值，或把多余的音改为休止符。")
                        .font(.footnote)
                    Text("API Key 存在系统钥匙串里，不会写进代码仓库。")
                        .font(.footnote)
                }

                Section("跟练") {
                    Text("当前版本用单音音高检测：大提琴、单声部旋律可靠；钢琴和弦只能识别到最突出的音，暂不作为评分依据。")
                        .font(.footnote)
                }
            }
            .navigationTitle("设置")
            .onChange(of: settings.provider) { _, _ in
                testMessage = nil
                revealing = false
            }
        }
    }

    private func runConnectionTest() {
        guard !testing else { return }
        testing = true
        testMessage = nil
        let config = settings.omrConfig
        Task {
            do {
                let message = try await LLMScoreRecognizer(config: config).testConnection()
                await MainActor.run {
                    testSucceeded = true
                    testMessage = message
                    testing = false
                }
            } catch {
                await MainActor.run {
                    testSucceeded = false
                    testMessage = error.localizedDescription
                    testing = false
                }
            }
        }
    }
}
