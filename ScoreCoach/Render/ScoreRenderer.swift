import SwiftUI
import WebKit

/// 点中谱面音符后回调的信息（小节从 0 开始，beat 以四分音符为单位）
struct NoteTapInfo {
    let measureIndex: Int
    let beat: Double
    let midiHint: Int?
    let pitchText: String?
}

/// 负责把 MusicXML 交给 WKWebView 里的 OpenSheetMusicDisplay 渲染，并提供光标与点击命中能力。
final class ScoreRenderer: ObservableObject {
    @Published var isReady = false
    @Published var renderError: String?

    weak var webView: WKWebView?
    /// 谱面缩放比例，越小一屏能看到的行数越多
    let zoom: Double
    /// 是否在谱面顶部绘制标题（界面上已有标题栏，默认不重复画）
    let drawTitle: Bool
    /// 是否开启点击谱面音符回传
    var onNoteTap: ((NoteTapInfo) -> Void)?
    /// 点选失败时回传原因，便于界面提示
    var onTapMiss: ((String) -> Void)?
    private var pendingXML: String?
    private var pendingMeasure: Int?
    private var pendingFollow: (measure: Int, beat: Double)?
    private var cursorColorHex: String?
    private var tapEnabled = false
    private var savedOffset: CGPoint?
    private var pageLoaded = false

    init(zoom: Double = 0.65, drawTitle: Bool = false) {
        self.zoom = zoom
        self.drawTitle = drawTitle
    }

    func load(_ xml: String) {
        pendingXML = xml
        isReady = false
        guard let webView, pageLoaded else { return }
        savedOffset = webView.scrollView.contentOffset
        evaluateRender(xml, in: webView)
    }

    /// 光标移动到指定小节（0 开始）
    func focus(measure index: Int) {
        pendingMeasure = index
        guard let webView, isReady else { return }
        webView.evaluateJavaScript("gotoMeasure(\(index));scrollToCursor();", completionHandler: nil)
    }

    /// 光标跟随到小节内的具体拍点（beat 以四分音符为单位）
    func followCursor(measure index: Int, beat: Double) {
        pendingFollow = (index, beat)
        guard let webView, isReady else { return }
        let beatLiteral = String(format: "%.3f", beat)
        webView.evaluateJavaScript("followCursor(\(index), \(beatLiteral));", completionHandler: nil)
    }

    func setCursor(color hex: String) {
        cursorColorHex = hex
        webView?.evaluateJavaScript("setCursorColor('\(hex)');", completionHandler: nil)
    }

    func clearCursor() {
        webView?.evaluateJavaScript("hideCursor();", completionHandler: nil)
    }

    /// 让当前正在播放的音符发光（不影响光标位置）
    func highlight(measure index: Int, beat: Double) {
        guard let webView, isReady else { return }
        let beatLiteral = String(format: "%.3f", beat)
        webView.evaluateJavaScript("highlightBeat(\(index), \(beatLiteral));", completionHandler: nil)
    }

    func clearHighlight() {
        webView?.evaluateJavaScript("clearNoteGlow();", completionHandler: nil)
    }

    func setTapDetection(_ enabled: Bool) {
        tapEnabled = enabled
        webView?.evaluateJavaScript("setTapDetection(\(enabled ? "true" : "false"));", completionHandler: nil)
    }

    fileprivate func attach(_ webView: WKWebView) {
        self.webView = webView
    }

    fileprivate func handlePageLoaded() {
        pageLoaded = true
        if let xml = pendingXML, let webView {
            evaluateRender(xml, in: webView)
        }
    }

    fileprivate func handleRenderReady() {
        isReady = true
        if let offset = savedOffset, let webView {
            savedOffset = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                webView.scrollView.setContentOffset(offset, animated: false)
            }
        }
        if let follow = pendingFollow {
            followCursor(measure: follow.measure, beat: follow.beat)
        } else if let index = pendingMeasure {
            webView?.evaluateJavaScript("gotoMeasure(\(index));scrollToCursor();", completionHandler: nil)
        }
    }

    fileprivate func handleRenderError(_ message: String) {
        renderError = message
        isReady = false
    }

    fileprivate func handleNoteTap(_ body: [String: Any]) {
        if let message = body["message"] as? String {
            DispatchQueue.main.async { [weak self] in
                self?.onTapMiss?(message)
            }
            return
        }
        guard let measure = body["measureIndex"] as? Int,
              let beat = body["beat"] as? Double else { return }
        let midi = body["midi"] as? Int
        let pitchText = body["pitchText"] as? String
        let info = NoteTapInfo(measureIndex: measure, beat: beat, midiHint: midi, pitchText: pitchText)
        DispatchQueue.main.async { [weak self] in
            self?.onNoteTap?(info)
        }
    }

    fileprivate func evaluateRender(_ xml: String, in webView: WKWebView) {
        guard let literal = Self.javaScriptLiteral(xml) else { return }
        let zoomLiteral = String(format: "%.2f", zoom)
        let titleLiteral = drawTitle ? "true" : "false"
        let colorLiteral = cursorColorHex.map { "'\($0)'" } ?? "null"
        let tapLiteral = tapEnabled ? "true" : "false"
        webView.evaluateJavaScript("renderScore(\(literal), \(zoomLiteral), \(titleLiteral), \(colorLiteral), \(tapLiteral));",
                                   completionHandler: nil)
    }

    static func javaScriptLiteral(_ string: String) -> String? {
        guard let data = try? JSONEncoder().encode(string) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

struct ScoreWebView: UIViewRepresentable {
    @ObservedObject var renderer: ScoreRenderer

    func makeCoordinator() -> Coordinator { Coordinator(renderer: renderer) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.userContentController.add(context.coordinator, name: "bridge")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false

        renderer.attach(webView)
        webView.navigationDelegate = context.coordinator

        if let htmlURL = ScoreWebAssets.prepare() {
            webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
        } else {
            renderer.handleRenderError("缺少渲染资源")
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        private let renderer: ScoreRenderer
        init(renderer: ScoreRenderer) { self.renderer = renderer }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            renderer.handlePageLoaded()
        }

        func userContentController(_ controller: WKUserContentController,
                                  didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let kind = body["kind"] as? String else { return }
            switch kind {
            case "rendered":
                DispatchQueue.main.async { self.renderer.handleRenderReady() }
            case "error":
                let text = body["message"] as? String ?? "未知渲染错误"
                DispatchQueue.main.async { self.renderer.handleRenderError(text) }
            case "noteTap", "noteTapMiss":
                self.renderer.handleNoteTap(body)
            default:
                break
            }
        }
    }
}

/// 把 OSMD 的预构建 JS 与页面模板写到缓存目录，供 WKWebView 以 file URL 加载。
enum ScoreWebAssets {

    static func prepare() -> URL? {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("ScoreWeb", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let jsURL = dir.appendingPathComponent("opensheetmusicdisplay.min.js")
        if !fm.fileExists(atPath: jsURL.path) {
            guard let source = Bundle.main.url(forResource: "opensheetmusicdisplay.min", withExtension: "js") else {
                return nil
            }
            try? fm.copyItem(at: source, to: jsURL)
        }

        let htmlURL = dir.appendingPathComponent("index.html")
        try? pageHTML.write(to: htmlURL, atomically: true, encoding: .utf8)
        return htmlURL
    }

    private static let pageHTML = """
    <!DOCTYPE html>
    <html>
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
    <style>
      html, body { margin: 0; padding: 0; background: transparent; }
      #page { background: #ffffff; border-radius: 12px; padding: 8px 4px 16px 4px; }
      #score { width: 100%; }
      #error { display: none; padding: 16px; font: 14px -apple-system, "PingFang SC"; color: #b3261e; }
    </style>
    </head>
    <body>
    <div id="page"><div id="score"></div><div id="error"></div></div>
    <script src="opensheetmusicdisplay.min.js"></script>
    <script>
    var osmd = null;
    var noteTapEnabled = false;
    var highlightMeasures = [];
    var glowingNotes = [];

    function post(kind, payload) {
      try {
        window.webkit.messageHandlers.bridge.postMessage(Object.assign({kind: kind}, payload || {}));
      } catch (e) {}
    }

    function showError(message) {
      var el = document.getElementById('error');
      el.style.display = 'block';
      el.textContent = message;
      post('error', {message: String(message)});
    }

    function renderScore(xml, zoom, drawTitle, cursorColor, tapEnabled) {
      try {
        var host = document.getElementById('score');
        host.innerHTML = '';
        document.getElementById('error').style.display = 'none';
        highlightMeasures = [];
        glowingNotes = [];
        noteTapEnabled = !!tapEnabled;
        osmd = new opensheetmusicdisplay.OpenSheetMusicDisplay(host, {
          autoResize: true,
          backend: 'svg',
          drawingParameters: 'compacttight',
          drawTitle: !!drawTitle,
          drawComposer: false,
          drawPartNames: false,
          followCursor: false
        });
        osmd.Zoom = (typeof zoom === 'number' && zoom > 0.1) ? zoom : 1.0;
        osmd.load(xml).then(function () {
          osmd.render();
          buildHighlightIndex();
          try {
            osmd.cursor.reset();
            if (cursorColor && osmd.cursor) { osmd.cursor.cursorOptions.color = cursorColor; }
            if (osmd.cursor.update) { osmd.cursor.update(); }
            osmd.cursor.show();
          } catch (e) {}
          post('rendered', {measures: (osmd.Sheet && osmd.Sheet.SourceMeasures) ? osmd.Sheet.SourceMeasures.length : 0});
        }).catch(function (err) {
          showError('谱面解析失败：' + err);
        });
      } catch (err) {
        showError(String(err));
      }
    }

    function gotoMeasure(index) {
      if (!osmd || !osmd.cursor || !osmd.cursor.iterator) { return; }
      try {
        osmd.cursor.reset();
        var guard = 0;
        while (osmd.cursor.iterator.CurrentMeasureIndex < index && guard < 6000) {
          osmd.cursor.next();
          guard++;
        }
        osmd.cursor.show();
      } catch (e) {}
    }

    function cursorBeat() {
      try {
        var it = osmd.cursor.iterator;
        if (it && it.CurrentRelativeInMeasureTimestamp) {
          return it.CurrentRelativeInMeasureTimestamp.RealValue * 4;
        }
      } catch (e) {}
      return 0;
    }

    function followCursor(measure, beat) {
      if (!osmd || !osmd.cursor || !osmd.cursor.iterator) { return; }
      try {
        var it = osmd.cursor.iterator;
        var curM = it.CurrentMeasureIndex;
        var curB = cursorBeat();
        if (measure < curM || (measure === curM && beat < curB - 0.01)) {
          osmd.cursor.reset();
        }
        var guard = 0;
        while (!it.EndReached && guard < 6000) {
          curM = it.CurrentMeasureIndex;
          curB = cursorBeat();
          if (curM > measure || (curM === measure && curB >= beat - 0.01)) { break; }
          osmd.cursor.next();
          guard++;
        }
        osmd.cursor.show();
        if (beat <= 0.001) { scrollToCursor(); }
      } catch (e) {}
    }

    function setCursorColor(hex) {
      if (!osmd || !osmd.cursor) { return; }
      try {
        osmd.cursor.cursorOptions.color = hex;
        if (osmd.cursor.update) { osmd.cursor.update(); }
        osmd.cursor.show();
      } catch (e) {}
    }

    function hideCursor() {
      try { osmd.cursor.hide(); } catch (e) {}
    }

    function scrollToCursor() {
      try {
        var el = osmd.cursor.cursorElement;
        if (el && el.scrollIntoView) { el.scrollIntoView({block: 'center'}); }
      } catch (e) {}
    }

    function buildHighlightIndex() {
      highlightMeasures = [];
      try {
        var gs = osmd && osmd.GraphicSheet;
        if (!gs || !gs.measureList) { return; }
        for (var i = 0; i < gs.measureList.length; i++) {
          var bucket = [];
          var staffMeasures = gs.measureList[i] || [];
          for (var s = 0; s < staffMeasures.length; s++) {
            var gm = staffMeasures[s];
            if (!gm || !gm.staffEntries) { continue; }
            for (var e = 0; e < gm.staffEntries.length; e++) {
              var se = gm.staffEntries[e];
              var beat = se.relInMeasureTimestamp ? se.relInMeasureTimestamp.RealValue * 4 : 0;
              var notes = [];
              var voiceEntries = se.graphicalVoiceEntries || [];
              for (var v = 0; v < voiceEntries.length; v++) {
                var gnotes = voiceEntries[v].notes || [];
                for (var n = 0; n < gnotes.length; n++) {
                  var gn = gnotes[n];
                  if (gn.sourceNote && typeof gn.sourceNote.isRest === 'function' && gn.sourceNote.isRest()) { continue; }
                  notes.push(gn);
                }
              }
              if (notes.length > 0) { bucket.push({beat: beat, notes: notes}); }
            }
          }
          highlightMeasures.push(bucket);
        }
      } catch (e) {}
    }

    function glowElementsForNote(note) {
      var els = [];
      function add(el) {
        if (el && el.style && els.indexOf(el) < 0) { els.push(el); }
      }
      try {
        if (note.getVFNoteSVG) { add(note.getVFNoteSVG()); }
        if (note.getNoteheadSVGs) {
          var heads = note.getNoteheadSVGs() || [];
          for (var i = 0; i < heads.length; i++) { add(heads[i]); }
        }
        if (note.getStemSVG) { add(note.getStemSVG()); }
        if (note.getFlagSVG) { add(note.getFlagSVG()); }
      } catch (e) {}
      if (els.length === 0) {
        try {
          var id = note.getSVGId ? note.getSVGId() : null;
          if (id) {
            var el = document.getElementById(id) || document.getElementById('vf-' + id);
            if (el) { add(el); }
          }
        } catch (e2) {}
      }
      return els;
    }

    function clearNoteGlow() {
      for (var i = 0; i < glowingNotes.length; i++) {
        var note = glowingNotes[i];
        try {
          if (note.setColor) { note.setColor('#000000', {applyToBeams: false}); }
          var els = glowElementsForNote(note);
          for (var j = 0; j < els.length; j++) { els[j].style.filter = ''; }
        } catch (e) {}
      }
      glowingNotes = [];
    }

    function highlightBeat(measureIndex, beat) {
      clearNoteGlow();
      if (!highlightMeasures || measureIndex < 0 || measureIndex >= highlightMeasures.length) { return; }
      var entries = highlightMeasures[measureIndex];
      if (!entries || entries.length === 0) { return; }
      // 找到与当前拍最接近的时间差，然后把同一时刻的所有发声音符都收集起来：
      // 多谱表（钢琴左右手）与同谱表多声部同时发声时都要一起亮，而不是只亮其中一个声部。
      var bestDiff = 999;
      for (var i = 0; i < entries.length; i++) {
        var diff = Math.abs(entries[i].beat - beat);
        if (diff < bestDiff) { bestDiff = diff; }
      }
      if (bestDiff > 0.08) { return; }
      var targets = [];
      for (var e = 0; e < entries.length; e++) {
        if (Math.abs(entries[e].beat - beat) > 0.08) { continue; }
        var notesAtBeat = entries[e].notes || [];
        for (var n = 0; n < notesAtBeat.length; n++) {
          if (targets.indexOf(notesAtBeat[n]) < 0) { targets.push(notesAtBeat[n]); }
        }
      }
      var glowing = [];
      for (var k = 0; k < targets.length; k++) {
        var note = targets[k];
        try {
          if (note.setColor) { note.setColor('#FF6D00', {applyToBeams: false}); }
          var els = glowElementsForNote(note);
          for (var j = 0; j < els.length; j++) {
            els[j].style.filter = 'drop-shadow(0 0 2px #FFD54F) drop-shadow(0 0 5px #FF9800)';
          }
          glowing.push(note);
        } catch (e) {}
      }
      glowingNotes = glowing;
    }

    function setTapDetection(enabled) {
      noteTapEnabled = !!enabled;
    }

    function tapMiss(message) {
      post('noteTapMiss', {message: String(message)});
    }

    function handleTapPoint(x, y) {
      if (!noteTapEnabled) { tapMiss('点选未启用'); return; }
      if (!osmd || !osmd.GraphicSheet) { tapMiss('谱面还没准备好'); return; }
      try {
        var gs = osmd.GraphicSheet;
        if (typeof gs.GetNearestNote !== 'function' || typeof gs.domToSvg !== 'function') {
          tapMiss('当前渲染库不支持点选');
          return;
        }
        var svgPoint = gs.domToSvg({x: x, y: y});
        var point = gs.svgToOsmd(svgPoint);
        var gNote = gs.GetNearestNote(point);
        if (!gNote) { tapMiss('没点中音符，请点音符头部'); return; }

        var voiceEntry = gNote.parentVoiceEntry || gNote.ParentVoiceEntry;
        var staffEntry = gNote.parentStaffEntry || gNote.ParentStaffEntry ||
          (voiceEntry && (voiceEntry.parentStaffEntry || voiceEntry.ParentStaffEntry));
        if (!staffEntry) { tapMiss('没有找到音符所属声部'); return; }
        var gMeasure = staffEntry.parentMeasure || staffEntry.ParentMeasure;
        if (!gMeasure) { tapMiss('没有找到音符所属小节'); return; }
        var measureIndex = -1;
        for (var i = 0; i < gs.measureList.length; i++) {
          if (gs.measureList[i] && gs.measureList[i].indexOf(gMeasure) >= 0) { measureIndex = i; break; }
        }
        if (measureIndex < 0) { tapMiss('没有找到小节序号'); return; }

        var rel = 0;
        if (staffEntry.relInMeasureTimestamp) {
          rel = staffEntry.relInMeasureTimestamp.RealValue * 4;
        }

        var source = gNote.sourceNote || gNote.SourceNote;
        var midi = null;
        var pitchText = null;
        var pitch = source ? (source.Pitch || source.pitch) : null;
        if (pitch) {
          try {
            pitchText = pitch.ToStringShort(0);
          } catch (e0) {}
          try {
            var f = pitch.Frequency;
            if (f && f > 20) {
              midi = Math.round(69 + 12 * Math.log(f / 440) / Math.LN2);
            }
          } catch (e1) {}
        }

        post('noteTap', {measureIndex: measureIndex, beat: rel, midi: midi, pitchText: pitchText});
      } catch (e) {
        tapMiss('点选出错：' + e);
      }
    }

    var tapStartPoint = null;
    var lastTapHandledAt = 0;

    document.addEventListener('touchstart', function (ev) {
      if (ev.touches && ev.touches.length === 1) {
        tapStartPoint = {x: ev.touches[0].clientX, y: ev.touches[0].clientY, t: Date.now()};
      } else {
        tapStartPoint = null;
      }
    }, {passive: true});

    document.addEventListener('touchend', function (ev) {
      if (!tapStartPoint || !ev.changedTouches || ev.changedTouches.length === 0) {
        tapStartPoint = null;
        return;
      }
      var touch = ev.changedTouches[0];
      var dx = touch.clientX - tapStartPoint.x;
      var dy = touch.clientY - tapStartPoint.y;
      var elapsed = Date.now() - tapStartPoint.t;
      tapStartPoint = null;
      if (Math.sqrt(dx * dx + dy * dy) < 14 && elapsed < 600) {
        lastTapHandledAt = Date.now();
        handleTapPoint(touch.clientX, touch.clientY);
      }
    }, false);

    document.addEventListener('click', function (ev) {
      if (Date.now() - lastTapHandledAt < 500) { return; }
      handleTapPoint(ev.clientX, ev.clientY);
    }, false);
    </script>
    </body>
    </html>
    """
}
