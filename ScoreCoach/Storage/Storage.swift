import Foundation
import Security

// MARK: - 曲库

struct StoredScore: Identifiable, Hashable {
    var id: String
    var title: String
    var composer: String
    var measureCount: Int
    var noteCount: Int
    var createdAt: Date
    var url: URL
}

@MainActor
final class ScoreLibrary: ObservableObject {

    static let shared = ScoreLibrary()

    @Published private(set) var scores: [StoredScore] = []
    @Published var lastError: String?

    private let directory: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        directory = docs.appendingPathComponent("Scores", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        reload()
        if scores.isEmpty {
            installSample()
        }
    }

    func reload() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory,
                                                      includingPropertiesForKeys: [.creationDateKey],
                                                      options: [.skipsHiddenFiles]) else {
            scores = []
            return
        }

        var loaded: [StoredScore] = []
        for url in files where url.pathExtension.lowercased() == "musicxml" || url.pathExtension.lowercased() == "xml" {
            guard let xml = try? String(contentsOf: url, encoding: .utf8),
                  let doc = MusicXMLParser.parse(xml) else { continue }
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            loaded.append(StoredScore(id: url.lastPathComponent,
                                      title: doc.title,
                                      composer: doc.composer,
                                      measureCount: doc.measureCount,
                                      noteCount: doc.allNotes.filter { !$0.isRest }.count,
                                      createdAt: created,
                                      url: url))
        }
        scores = loaded.sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    func save(xml: String, title: String) -> StoredScore? {
        let filename = "\(UUID().uuidString).musicxml"
        let url = directory.appendingPathComponent(filename)
        do {
            try xml.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            lastError = "保存失败：\(error.localizedDescription)"
            return nil
        }
        reload()
        return scores.first { $0.id == filename }
    }

    func update(_ score: StoredScore, xml: String) {
        do {
            try xml.write(to: score.url, atomically: true, encoding: .utf8)
            reload()
        } catch {
            lastError = "保存失败：\(error.localizedDescription)"
        }
    }

    func rename(_ score: StoredScore, to newTitle: String) {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        guard let xml = try? String(contentsOf: score.url, encoding: .utf8) else { return }
        update(score, xml: MusicXMLTitle.setting(title, in: xml))
    }

    func delete(_ score: StoredScore) {
        try? FileManager.default.removeItem(at: score.url)
        reload()
    }

    func document(for score: StoredScore) -> ScoreDocument? {
        guard let xml = try? String(contentsOf: score.url, encoding: .utf8) else { return nil }
        return MusicXMLParser.parse(xml)
    }

    // MARK: 示例谱

    private func installSample() {
        let measures: [[MusicXMLWriter.Note]] = [
            [50, 57, 62, 57].map { .init(midi: $0, duration: 1) },
            [54, 57, 62].map { .init(midi: $0, duration: 1) } + [.init(midi: -1, duration: 1)],
            [52, 57, 61, 57].map { .init(midi: $0, duration: 1) },
            [.init(midi: 50, duration: 2), .init(midi: -1, duration: 1), .init(midi: 45, duration: 1)],
            [59, 62, 66, 62].map { .init(midi: $0, duration: 1) },
            [57, 61, 64, 61].map { .init(midi: $0, duration: 1) },
            [55, 59, 62, 67].map { .init(midi: $0, duration: 1) },
            [.init(midi: 54, duration: 1), .init(midi: 57, duration: 1), .init(midi: 50, duration: 2)]
        ]

        let xml = MusicXMLWriter.document(title: "大提琴练习曲（示例）",
                                          partName: "Cello",
                                          clef: .bass,
                                          fifths: 2,
                                          time: .common,
                                          measures: measures)
        _ = save(xml: xml, title: "大提琴练习曲（示例）")
    }
}

// MARK: - 设置

enum OMRProvider: String, CaseIterable, Identifiable {
    case minimaxCN = "minimax_cn"
    case deepseek = "deepseek"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .minimaxCN: return "MiniMax CN"
        case .deepseek: return "DeepSeek"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .minimaxCN: return "https://api.minimax.cn/v1"
        case .deepseek: return "https://api.deepseek.com"
        }
    }

    var defaultModel: String {
        switch self {
        case .minimaxCN: return "MiniMax-M3"
        case .deepseek: return "deepseek-flash"
        }
    }

    var apiKeyAccount: String {
        switch self {
        case .minimaxCN: return "minimax_cn_api_key"
        case .deepseek: return "deepseek_api_key"
        }
    }

    private var baseURLKey: String { "omr_base_url_\(rawValue)" }
    private var modelKey: String { "omr_model_\(rawValue)" }

    func storedBaseURL() -> String {
        if let value = UserDefaults.standard.string(forKey: baseURLKey), !value.isEmpty { return value }
        if self == .deepseek, let legacy = UserDefaults.standard.string(forKey: "omr_base_url"), !legacy.isEmpty {
            return legacy
        }
        return defaultBaseURL
    }

    func storedModel() -> String {
        if let value = UserDefaults.standard.string(forKey: modelKey), !value.isEmpty { return value }
        if self == .deepseek, let legacy = UserDefaults.standard.string(forKey: "omr_model"), !legacy.isEmpty {
            return legacy
        }
        return defaultModel
    }

    func saveBaseURL(_ value: String) {
        UserDefaults.standard.set(value, forKey: baseURLKey)
    }

    func saveModel(_ value: String) {
        UserDefaults.standard.set(value, forKey: modelKey)
    }
}

@MainActor
final class SettingsStore: ObservableObject {

    static let shared = SettingsStore()

    @Published var provider: OMRProvider {
        didSet {
            guard !isLoading, oldValue != provider else { return }
            UserDefaults.standard.set(provider.rawValue, forKey: "omr_provider")
            loadProvider(provider)
        }
    }
    @Published var apiKey: String {
        didSet {
            guard !isLoading else { return }
            Keychain.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), for: provider.apiKeyAccount)
        }
    }
    @Published var baseURL: String {
        didSet {
            guard !isLoading else { return }
            provider.saveBaseURL(baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
    @Published var model: String {
        didSet {
            guard !isLoading else { return }
            provider.saveModel(model.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private var isLoading = true

    private init() {
        let saved = UserDefaults.standard.string(forKey: "omr_provider")
            .flatMap(OMRProvider.init(rawValue:)) ?? .deepseek
        provider = saved
        apiKey = Keychain.load(saved.apiKeyAccount) ?? ""
        baseURL = saved.storedBaseURL()
        model = saved.storedModel()
        isLoading = false
    }

    private func loadProvider(_ provider: OMRProvider) {
        isLoading = true
        apiKey = Keychain.load(provider.apiKeyAccount) ?? ""
        baseURL = provider.storedBaseURL()
        model = provider.storedModel()
        isLoading = false
    }

    func resetToDefaults() {
        baseURL = provider.defaultBaseURL
        model = provider.defaultModel
    }

    var omrConfig: OMRConfig {
        OMRConfig(baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                  apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                  model: model.trimmingCharacters(in: .whitespacesAndNewlines),
                  provider: provider)
    }
}

enum Keychain {
    private static let service = "com.lemon.ScoreCoach"

    static func save(_ value: String, for key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func load(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
