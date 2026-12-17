import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import VisionKit
import AVFoundation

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
        }
    }
}

// MARK: - 曲库

struct LibraryView: View {
    @EnvironmentObject private var library: ScoreLibrary
    @State private var importing = false
    @State private var showShare = false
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
                        ShareLink(item: score.url) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        .tint(.gray)
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet { library.delete(library.scores[index]) }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("曲库")
            .navigationDestination(for: StoredScore.self) { score in
                ScoreDetailView(score: score)
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showShare = true
                    } label: {
                        Label("共享曲库", systemImage: "person.2.wave.2")
                            .labelStyle(.iconOnly)
                            .font(.subheadline)
                    }
                    .accessibilityLabel("共享曲库")
                    Button {
                        importing = true
                    } label: {
                        Label("导入", systemImage: "square.and.arrow.down")
                            .labelStyle(.iconOnly)
                            .font(.subheadline)
                    }
                    .accessibilityLabel("导入")
                }
            }
            .sheet(isPresented: $showShare) {
                LibraryShareView()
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
                ScoreCorrectionView(xml: document.musicXML,
                                    title: document.title,
                                    reviewMeasures: ScoreReviewAnalyzer.review(document: document)) { xml in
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
    @State private var reviewMeasures: [MeasureReview]

    init(document: ScoreDocument) {
        self.document = document
        let practiceEngine = PracticeEngine(score: document)
        _engine = StateObject(wrappedValue: practiceEngine)
        _instrument = State(initialValue: practiceEngine.instrument)
        _reviewMeasures = State(initialValue: ScoreReviewAnalyzer.review(document: document))
    }

    var body: some View {
        VStack(spacing: 0) {
            if !reviewMeasures.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(reviewNoticeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.1))
            }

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
                    Picker("练习声部", selection: Binding(
                        get: { engine.selectedOptionID },
                        set: { id in
                            engine.setOption(id)
                            instrument = engine.instrument
                        }
                    )) {
                        ForEach(engine.partOptions) { option in
                            Text(option.isPolyphonic ? "\(option.title)（含多音）" : option.title)
                                .tag(option.id)
                        }
                    }
                    Divider()
                    Picker("跟练模式", selection: Binding(
                        get: { engine.practiceMode },
                        set: { engine.setMode($0) }
                    )) {
                        ForEach(PracticeMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Divider()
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
            syncCursorToTarget()
        }
        .onDisappear {
            if engine.isRunning {
                engine.stop()
            }
        }
        .sheet(isPresented: $showReport) {
            if let report = engine.report {
                ReportView(report: report,
                           onClose: { showReport = false },
                           onLocate: { measure in
                               showReport = false
                               let index = max(0, measure - 1)
                               renderer.setCursor(color: "#0FDC78")
                               renderer.followCursor(measure: index, beat: 0)
                           })
            }
        }
    }

    private var reviewNoticeText: String {
        let titles = reviewMeasures.prefix(4).map { $0.title }.joined(separator: "、")
        let suffix = reviewMeasures.count > 4 ? " 等 \(reviewMeasures.count) 处" : ""
        return "启发式核对建议（非模型置信度）：\(titles)\(suffix) 可能在拍数或音域上需确认，可在曲库「校正乐谱」查看"
    }

    /// 光标逐音跟随当前目标（小节 + 拍点），并让对应音符发光
    private func syncCursorToTarget() {
        guard let target = engine.currentTarget else { return }
        let measure = max(0, target.measure - 1)
        renderer.setCursor(color: "#0FDC78")
        renderer.followCursor(measure: measure, beat: target.beat)
        renderer.highlight(measure: measure, beat: target.beat)
    }

    private var statusPanel: some View {
        VStack(spacing: 12) {
            HStack {
                Text("\(engine.partName) · \(engine.progressText)")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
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

            if engine.instrument == .piano {
                switch engine.polyphonicStatus {
                case .preparing:
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在准备复音模型：准备完成前先按单音模式检测…")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                case .active:
                    Text("钢琴已启用 Basic Pitch 复音识别：和弦按同时发声判定，可提示漏音与左右手不同步")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .monoFallback(let reason):
                    Text("当前为单音模式（\(reason)）：已自动回退到 YIN 单音检测，和弦仅校验主要音并排除统计")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .notPrepared:
                    Text("钢琴将优先使用 Basic Pitch 复音识别；模型不可用时会自动回退到单音模式")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if engine.practiceMode == .streaming {
                Text("流式跟拍：不停顿连续拉完整段，光标自动跟随，结束后看全局报告")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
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

                    if engine.practiceMode == .waitForNote {
                        Button {
                            engine.skipCurrent()
                        } label: {
                            Label("跳过", systemImage: "forward.fill")
                        }
                        .buttonStyle(.bordered)

                        if engine.lastAutoJumpFrom != nil {
                            Button {
                                engine.undoAutoJump()
                            } label: {
                                Label("撤回", systemImage: "arrow.uturn.backward")
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                        }

                        if engine.currentIndex > 0 {
                            Button {
                                engine.previousTarget()
                            } label: {
                                Image(systemName: "backward.end.fill")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("回到上一音")
                        }
                    }
                } else {
                    if engine.report != nil {
                        Button {
                            showReport = true
                        } label: {
                            Label("报告", systemImage: "doc.text")
                        }
                        .buttonStyle(.bordered)
                    }
                    Button {
                        engine.start()
                        syncCursorToTarget()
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
                Text(engine.practiceMode == .streaming
                     ? "正在跟拍中，连续\(engine.instrument == .cello ? "拉" : "弹")下去即可…"
                     : "在等你\(engine.instrument == .cello ? "拉" : "弹")下一个音…")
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

            if engine.instrument == .cello {
                Text("安静环境、靠近麦克风收音更准；置信度不足时会提示“无法可靠判断”，不会直接判错")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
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
    var onLocate: ((Int) -> Void)? = nil
    @StateObject private var player = ReportAudioPlayer()

    var body: some View {
        NavigationStack {
            List {
                Section("本轮概览") {
                    HStack {
                        Text("综合参考分")
                        Spacer()
                        Text("\(report.score)")
                            .font(.title2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text("总分只是粗略参考，不代表教学结论；请结合下面的分项指标与具体错处看。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if report.chordTargetCount > 0 {
                        Text(report.polyphonicVerified
                             ? "本轮含 \(report.chordTargetCount) 个多音/和弦目标：已用 Basic Pitch 复音识别按同时发声校验并计入统计。"
                             : "本轮含 \(report.chordTargetCount) 个多音/和弦目标：当前单音检测仅校验主要音，已从错音与完整度统计中排除。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("错音与漏音") {
                    metricRow("音准（按谱面对齐）", report.pitchAccuracy)
                    HStack(spacing: 12) {
                        countChip("错音", report.wrongPitchCount, .red)
                        countChip("未弹全", report.partialCount, .orange)
                        countChip("漏音", report.missedCount, .red)
                        countChip("多余", report.extraCount, .secondary)
                    }
                }

                Section("起音与音准") {
                    if let intonation = report.intonationAccuracy {
                        metricRow("音分达标率（|偏差|≤20¢）", intonation)
                    } else {
                        Text("当前模式不统计音分（大提琴模式会统计起音与稳定段的音准）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !report.intonationProfile.isEmpty {
                    Section("分弦音准画像") {
                        ForEach(report.intonationProfile) { item in
                            HStack {
                                Text(item.label)
                                Spacer()
                                Text(String(format: "%+.0f¢", item.medianCents))
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(abs(item.medianCents) > PracticeEngine.intonationToleranceCents ? .orange : .green)
                                Text("(\(item.count) 音)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(item.advice)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("节拍与速度") {
                    if let deviation = report.averageRhythmDeviationBeats {
                        HStack {
                            Text("平均节拍偏差")
                            Spacer()
                            Text(String(format: "%.2f 拍", deviation))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(deviation >= PracticeEngine.rhythmToleranceBeats ? .orange : .green)
                        }
                    }
                    metricRow("节拍稳定度", report.rhythmAccuracy)
                    if !report.tempoDrift.isEmpty, let baseline = report.baselineBPM {
                        Text(String(format: "整体平均约 %.0f BPM，以下小节明显偏离：", baseline))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(report.tempoDrift) { point in
                            Text(String(format: "第 %d 小节约 %.0f BPM", point.measure, point.bpm))
                                .font(.caption)
                        }
                    }
                }

                Section("时值保持") {
                    if let durationAccuracy = report.durationAccuracy {
                        metricRow("保持达标率（≥期望 60%）", durationAccuracy)
                    } else if report.polyphonicVerified {
                        Text("复音模式（Basic Pitch）暂不统计时值保持；仅单音/大提琴模式统计时值保持。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("仅单音/大提琴模式统计时值保持；本轮缺少完整的收音时长数据（需要等音自然结束或换音）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let url = report.recordingURL, !measureStarts.isEmpty {
                    Section("按小节回放录音") {
                        ForEach(measureStarts, id: \.measure) { entry in
                            HStack {
                                Text("第 \(entry.measure) 小节")
                                    .font(.subheadline)
                                Spacer()
                                Button {
                                    player.toggle(url: url, itemID: "measure-\(entry.measure)",
                                                 startTime: max(0, entry.time - 0.4))
                                } label: {
                                    Image(systemName: player.playingID == "measure-\(entry.measure)" ? "stop.circle.fill" : "play.circle")
                                        .font(.title3)
                                }
                                .buttonStyle(.borderless)
                                if let onLocate {
                                    Button {
                                        onLocate(entry.measure)
                                    } label: {
                                        Image(systemName: "scope")
                                            .font(.body)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }

                let problems = report.results.filter { item in
                    if item.isChordTarget && !report.polyphonicVerified { return false }
                    if item.verdict != .correct { return true }
                    if let cents = item.cents, abs(cents) > PracticeEngine.intonationToleranceCents { return true }
                    if let error = item.rhythmErrorBeats, abs(error) >= PracticeEngine.rhythmToleranceBeats { return true }
                    if !item.suggestions.isEmpty { return true }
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
                                    Spacer()
                                    if let url = report.recordingURL, let time = item.time, time >= 0 {
                                        Button {
                                            player.toggle(url: url, itemID: item.id.uuidString,
                                                         startTime: max(0, time - 3.5))
                                        } label: {
                                            Image(systemName: player.playingID == item.id.uuidString ? "stop.circle.fill" : "play.circle")
                                                .font(.title3)
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                    if let onLocate, item.measure > 0 {
                                        Button {
                                            player.stop()
                                            onLocate(item.measure)
                                        } label: {
                                            Image(systemName: "scope")
                                                .font(.body)
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                }
                                let tags = issueTags(for: item)
                                if !tags.isEmpty {
                                    Text(tags.joined(separator: " · "))
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .padding(.leading, 82)
                                }
                                ForEach(item.suggestions, id: \.self) { suggestion in
                                    Text("· \(suggestion)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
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
                    Button("完成") {
                        player.stop()
                        onClose()
                    }
                }
            }
            .onDisappear { player.stop() }
        }
    }

    /// 每个小节第一次出现的时间点，用于按小节回放
    private var measureStarts: [(measure: Int, time: TimeInterval)] {
        var earliest: [Int: TimeInterval] = [:]
        for item in report.results {
            guard item.measure > 0, let time = item.time else { continue }
            if let existing = earliest[item.measure] {
                earliest[item.measure] = min(existing, time)
            } else {
                earliest[item.measure] = time
            }
        }
        return earliest.map { (measure: $0.key, time: $0.value) }.sorted { $0.measure < $1.measure }
    }

    private func countChip(_ title: String, _ value: Int, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(value)")
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .foregroundStyle(value == 0 ? Color.secondary : color)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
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

/// 报告页的录音回放器：点某条问题直接从该处前几秒开始播放
final class ReportAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingID: String?
    private var player: AVAudioPlayer?

    func toggle(url: URL, itemID: String, startTime: TimeInterval) {
        if playingID == itemID {
            stop()
            return
        }
        stop()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer.delegate = self
            audioPlayer.currentTime = min(max(0, startTime), max(0, audioPlayer.duration - 0.1))
            audioPlayer.play()
            player = audioPlayer
            playingID = itemID
        } catch {
            stop()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingID = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.playingID = nil
            self?.player = nil
        }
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
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var pickedPages: [PickedPage] = []
    @State private var showPageReview = false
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
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("识谱")
            .sheet(isPresented: $showCamera) {
                DocumentScanner { image in
                    showCamera = false
                    if let image {
                        recognize(pages: [PickedPage(image: image.normalizedUp())],
                                  correctDocuments: false)
                    }
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showPageReview, onDismiss: { pickedPages = [] }) {
                PhotoPagesReviewView(pages: pickedPages) { pages in
                    recognize(pages: pages, correctDocuments: true)
                }
            }
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                loadPhotoPages(items)
            }
            .alert("识谱失败", isPresented: Binding(get: { errorMessage != nil },
                                                    set: { if !$0 { errorMessage = nil } })) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .sheet(isPresented: $showCorrection) {
                if let outcome {
                    ScoreCorrectionView(xml: outcome.document.musicXML,
                                        title: outcome.document.title,
                                        reviewMeasures: outcome.reviewMeasures) { xml in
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

            PhotosPicker(selection: $photoItems, maxSelectionCount: 20, matching: .images) {
                Label("从相册选照片（可多张）", systemImage: "photo.on.rectangle.angled")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)

            Text("在本机离线识别，首次使用会自动下载约 140MB 的识别模型；多张照片会按预览中的顺序合并成一首曲子")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.top, 12)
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

            if !outcome.reviewMeasures.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("启发式校对建议（非模型置信度）", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("去校对") { showCorrection = true }
                            .font(.caption)
                    }
                    ForEach(outcome.reviewMeasures.prefix(8)) { item in
                        Text("\(item.title)：\(item.reasons.joined(separator: "；"))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if outcome.reviewMeasures.count > 8 {
                        Text("…等共 \(outcome.reviewMeasures.count) 处")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))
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
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func saveRecognition() {
        guard let outcome else { return }
        let title = saveName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let xml = MusicXMLTitle.setting(title, in: outcome.document.musicXML)
        guard let saved = library.save(xml: xml, title: title) else { return }
        savedScore = saved
        if let document = MusicXMLParser.parse(xml) {
            self.outcome = RecognitionOutcome(document: document, warnings: outcome.warnings,
                                              reviewMeasures: ScoreReviewAnalyzer.review(document: document))
        }
    }

    private func applyCorrection(_ xml: String) {
        guard let document = MusicXMLParser.parse(xml) else { return }
        outcome = RecognitionOutcome(document: document, warnings: outcome?.warnings ?? [],
                                     reviewMeasures: ScoreReviewAnalyzer.review(document: document))
        renderer.load(xml)
        if let existing = savedScore {
            library.update(existing, xml: xml)
            savedScore = library.scores.first { $0.id == existing.id } ?? existing
        }
    }

    private func loadPhotoPages(_ items: [PhotosPickerItem]) {
        isWorking = true
        outcome = nil
        savedScore = nil
        progressText = "正在读取所选照片…"
        Task {
            var pages: [PickedPage] = []
            for item in items {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: data) else { continue }
                pages.append(PickedPage(image: Self.preparedPageImage(image)))
            }
            await MainActor.run {
                photoItems = []
                isWorking = false
                if pages.isEmpty {
                    errorMessage = "无法读取所选照片，请重新选择，或改用“拍摄乐谱”"
                } else {
                    pickedPages = pages
                    showPageReview = true
                }
            }
        }
    }

    /// 相册照片先按最长边缩放，避免多张原图同时驻留内存；3000px 对印刷乐谱识别足够
    private static func preparedPageImage(_ image: UIImage, maxDimension: CGFloat = 3000) -> UIImage {
        let source = image.normalizedUp()
        let longest = max(source.size.width, source.size.height)
        guard longest > maxDimension else { return source }
        let scale = maxDimension / longest
        let size = CGSize(width: (source.size.width * scale).rounded(),
                          height: (source.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            source.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    private func recognize(pages: [PickedPage], correctDocuments: Bool) {
        guard !pages.isEmpty, !isWorking else { return }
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

            var images: [UIImage] = []
            for (index, page) in pages.enumerated() {
                if correctDocuments {
                    await MainActor.run {
                        progressText = "正在校正第 \(index + 1)/\(pages.count) 张照片…"
                    }
                    let prepared = await Task.detached(priority: .userInitiated) {
                        DocumentCorrector.corrected(page.image)
                    }.value
                    images.append(prepared)
                } else {
                    images.append(page.image)
                }
            }

            await MainActor.run { progressText = "正在识谱…" }
            do {
                let result = try await processor.process(images: images) { index, total in
                    guard total > 1 else { return }
                    Task { @MainActor in
                        progressText = "正在识谱（第 \(index + 1)/\(total) 页）…"
                    }
                } onStage: { stage in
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
                        var warnings = result.summary.split(separator: "\n").map(String.init)
                        if images.count > 1 {
                            // 多页时跳过空白/封面页要明确告诉用户，避免以为整份都识别了
                            let detectedPages = Set(result.parsedStaves.map(\.pageIndex))
                            let missing = (0..<images.count).filter { !detectedPages.contains($0) }
                            if !missing.isEmpty {
                                let list = missing.map { String($0 + 1) }.joined(separator: "、")
                                warnings.insert("第 \(list) 页未检测到五线谱，已跳过", at: 0)
                            }
                        }
                        outcome = RecognitionOutcome(
                            document: document,
                            warnings: warnings,
                            reviewMeasures: ScoreReviewAnalyzer.review(document: document)
                        )
                    } else if result.parsedStaves.isEmpty {
                        errorMessage = images.count > 1
                            ? "没有检测到五线谱：这 \(images.count) 张照片里都没有可识别的五线谱或音符，请确认拍的是清晰、正对镜头的印刷乐谱。"
                            : "没有检测到五线谱：请确认照片是清晰、正对镜头的印刷乐谱，而不是封面、文字页或生活照。"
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

// MARK: - 相册多页预览与排序

struct PickedPage: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// 从相册选择多张照片后的预览/排序页：轻点看大图，右上角“排序”后可拖动调整顺序
struct PhotoPagesReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var pages: [PickedPage]
    @State private var previewPage: PickedPage?
    @State private var editMode: EditMode = .inactive
    private let onConfirm: ([PickedPage]) -> Void

    init(pages: [PickedPage], onConfirm: @escaping ([PickedPage]) -> Void) {
        _pages = State(initialValue: pages)
        self.onConfirm = onConfirm
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(pages.enumerated()), id: \.element.id) { index, page in
                    Button {
                        previewPage = page
                    } label: {
                        HStack(spacing: 12) {
                            Image(uiImage: page.image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 56, height: 76)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 4) {
                                Text("第 \(index + 1) 页")
                                    .font(.subheadline.weight(.medium))
                                Text("轻点预览大图，识谱时按此顺序拼接")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(.plain)
                }
                .onMove { pages.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { pages.remove(atOffsets: $0) }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("预览与排序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button(editMode == .active ? "完成" : "排序") {
                        withAnimation {
                            editMode = editMode == .active ? .inactive : .active
                        }
                    }
                    Button("开始识谱") {
                        onConfirm(pages)
                        dismiss()
                    }
                    .disabled(pages.isEmpty)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text("共 \(pages.count) 张照片；顺序即识别与拼接顺序，删除可去掉误选的照片")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(.bar)
            }
            .fullScreenCover(item: $previewPage) { page in
                ZStack {
                    Color.black.ignoresSafeArea()
                    Image(uiImage: page.image)
                        .resizable()
                        .scaledToFit()
                }
                .onTapGesture { previewPage = nil }
                .overlay(alignment: .topTrailing) {
                    Button {
                        previewPage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding()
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
