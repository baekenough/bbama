import Carbon
import Foundation
import ServiceManagement

enum AIProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case claude
    case codex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude Code (claude)"
        case .codex: return "GPT Codex (codex)"
        }
    }

    var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        }
    }
}

enum HotkeyPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case optionSpace
    case commandSpace
    case controlSpace

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .optionSpace: return "⌥ Space (Option + Space)"
        case .commandSpace: return "⌘ Space (Spotlight 대체)"
        case .controlSpace: return "⌃ Space (Control + Space)"
        }
    }

    var shortLabel: String {
        switch self {
        case .optionSpace: return "⌥Space"
        case .commandSpace: return "⌘Space"
        case .controlSpace: return "⌃Space"
        }
    }

    var keyCode: UInt32 { UInt32(kVK_Space) }

    var carbonModifiers: UInt32 {
        switch self {
        case .optionSpace: return UInt32(optionKey)
        case .commandSpace: return UInt32(cmdKey)
        case .controlSpace: return UInt32(controlKey)
        }
    }
}

/// Persisted as settings.json. Decoding is hand-written so a missing or wrong-typed key falls back to its default
/// instead of failing the whole decode (which would reset every setting).
/// IMPORTANT: every new stored property MUST also be added to `init(from:)` below, using `field(_:_:)`.
struct BbamaSettings: Codable, Equatable, Sendable {
    var provider: AIProviderKind = .claude
    var claudeCLIPath: String = "/opt/homebrew/bin/claude"
    var codexCLIPath: String = "/opt/homebrew/bin/codex"
    /// Empty means "use the Bun bundled in the app" (falls back to a system Bun).
    var bunPath: String = ""
    var kordocWorkerPath: String = ""
    /// Alfred-style launcher web search keywords ("n 검색어" → 네이버).
    var webSearchKeywords: [WebSearchKeyword] = WebSearchKeyword.defaults

    var claudeSearchModel: String = "haiku"
    var claudeCardModel: String = "sonnet"
    var codexSearchModel: String = ""
    var codexCardModel: String = ""

    /// Optional local AI gateway addresses (ocx, magpie, ...). Empty = previous behavior, nothing extra is passed to the CLI.
    var claudeBaseURL: String = ""
    var codexBaseURL: String = ""

    /// Show folders (e.g. `02.위탁`) in launcher results next to documents and apps.
    var searchFolders: Bool = true

    var hotkeyPreset: HotkeyPreset = .optionSpace
    var extraExcludedDirs: [String] = []
    var allowedExtensions: [String] = [
        "hwp", "hwpx", "pdf", "docx", "doc", "xlsx", "xls", "pptx", "ppt", "md", "txt", "rtf", "csv"
    ]
    /// Show byte-identical copies (Downloads/Desktop, `name (1).ext`) as one search row with "외 N곳".
    var collapseDuplicates: Bool = true
    var maxFileSizeMB: Int = 50
    /// Launcher currency conversion with Hana Bank rates ("100 eur"). Off by default because it uses the network.
    var currencyConversionEnabled: Bool = false
    var autoBuildCards: Bool = false
    var cardBatchSize: Int = 15

    init() {}

    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func field<T: Decodable>(_ key: CodingKeys, _ current: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? current
        }
        provider = field(.provider, provider)
        claudeCLIPath = field(.claudeCLIPath, claudeCLIPath)
        codexCLIPath = field(.codexCLIPath, codexCLIPath)
        bunPath = field(.bunPath, bunPath)
        kordocWorkerPath = field(.kordocWorkerPath, kordocWorkerPath)
        claudeSearchModel = field(.claudeSearchModel, claudeSearchModel)
        claudeCardModel = field(.claudeCardModel, claudeCardModel)
        codexSearchModel = field(.codexSearchModel, codexSearchModel)
        codexCardModel = field(.codexCardModel, codexCardModel)
        claudeBaseURL = field(.claudeBaseURL, claudeBaseURL)
        codexBaseURL = field(.codexBaseURL, codexBaseURL)
        webSearchKeywords = field(.webSearchKeywords, webSearchKeywords)
        hotkeyPreset = field(.hotkeyPreset, hotkeyPreset)
        extraExcludedDirs = field(.extraExcludedDirs, extraExcludedDirs)
        allowedExtensions = field(.allowedExtensions, allowedExtensions)
        collapseDuplicates = field(.collapseDuplicates, collapseDuplicates)
        maxFileSizeMB = field(.maxFileSizeMB, maxFileSizeMB)
        currencyConversionEnabled = field(.currencyConversionEnabled, currencyConversionEnabled)
        autoBuildCards = field(.autoBuildCards, autoBuildCards)
        searchFolders = field(.searchFolders, searchFolders)
        cardBatchSize = field(.cardBatchSize, cardBatchSize)
    }

    /// Gateway address for the active provider, trimmed ("" when unset).
    var activeBaseURL: String {
        switch provider {
        case .claude: return claudeBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        case .codex: return codexBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Provider key for the AI search cache. Unchanged when no gateway is set; otherwise includes the gateway address
    /// so cached answers from different endpoints never mix.
    var aiCacheProviderKey: String {
        let base = activeBaseURL
        return base.isEmpty ? provider.rawValue : "\(provider.rawValue)@\(base)"
    }

    var activeSearchModel: String {
        switch provider {
        case .claude: return claudeSearchModel.trimmingCharacters(in: .whitespacesAndNewlines)
        case .codex: return codexSearchModel.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var activeCardModel: String {
        switch provider {
        case .claude: return claudeCardModel.trimmingCharacters(in: .whitespacesAndNewlines)
        case .codex: return codexCardModel.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var activeCLIPath: String {
        switch provider {
        case .claude: return claudeCLIPath
        case .codex: return codexCLIPath
        }
    }

    func toScanConfig() -> ScanConfigDTO {
        ScanConfigDTO(
            extra_excluded_dirs: extraExcludedDirs,
            allowed_extensions: allowedExtensions,
            max_file_size_bytes: UInt64(max(1, maxFileSizeMB)) * 1024 * 1024
        )
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    @Published var settings: BbamaSettings {
        didSet {
            save()
            DuplicateCollapsePreference.set(settings.collapseDuplicates)
        }
    }

    private let settingsURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("bbama", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.settingsURL = dir.appendingPathComponent("settings.json")

        var loaded = Self.load(from: settingsURL) ?? BbamaSettings()
        let originalWorkerPath = loaded.kordocWorkerPath
        if loaded.kordocWorkerPath.isEmpty
            || !FileManager.default.fileExists(atPath: loaded.kordocWorkerPath)
            || Self.isForeignBundleWorker(loaded.kordocWorkerPath) {
            loaded.kordocWorkerPath = Self.detectKordocWorkerPath()
        }
        let workerPathChanged = loaded.kordocWorkerPath != originalWorkerPath
        if !FileManager.default.fileExists(atPath: loaded.claudeCLIPath) {
            if let found = Self.findBinary("claude") { loaded.claudeCLIPath = found }
        }
        if !FileManager.default.fileExists(atPath: loaded.codexCLIPath) {
            if let found = Self.findBinary("codex") { loaded.codexCLIPath = found }
        }
        // Empty bunPath = bundled Bun. Reset legacy default / stale / foreign-bundle paths.
        let originalBunPath = loaded.bunPath
        if loaded.bunPath == "/opt/homebrew/bin/bun"
            || (!loaded.bunPath.isEmpty
                && (!FileManager.default.isExecutableFile(atPath: loaded.bunPath)
                    || Self.isForeignBundlePath(loaded.bunPath))) {
            loaded.bunPath = ""
        }
        let bunPathChanged = loaded.bunPath != originalBunPath
        FolderSearchPreference.isEnabled = loaded.searchFolders
        self.settings = loaded
        DuplicateCollapsePreference.set(loaded.collapseDuplicates)
        // didSet does not fire inside init, so persist load-time corrections explicitly.
        if workerPathChanged || bunPathChanged { save() }
    }

    /// True when `path` lives in another .app bundle's Contents/Resources/workers/
    /// while the running bundle ships its own worker.
    private static func isForeignBundleWorker(_ path: String) -> Bool {
        guard path.contains(".app/Contents/Resources/workers/"),
              let resURL = Bundle.main.resourceURL else { return false }
        let own = resURL.appendingPathComponent("workers/kordoc/kordoc-worker.mjs").path
        guard FileManager.default.fileExists(atPath: own) else { return false }
        let ownPrefix = Bundle.main.bundlePath.hasSuffix("/") ? Bundle.main.bundlePath : Bundle.main.bundlePath + "/"
        return !path.hasPrefix(ownPrefix)
    }

    /// True when `path` lives inside an .app bundle other than the running one.
    nonisolated private static func isForeignBundlePath(_ path: String) -> Bool {
        guard path.contains(".app/") else { return false }
        let bundle = Bundle.main.bundlePath
        let ownPrefix = bundle.hasSuffix("/") ? bundle : bundle + "/"
        return !path.hasPrefix(ownPrefix)
    }

    /// Resolves the Bun executable: valid configured path, then the bundled Bun, then a system Bun.
    nonisolated static func resolveBunPath(_ configured: String) -> String? {
        let fm = FileManager.default
        if !configured.isEmpty,
           fm.isExecutableFile(atPath: configured),
           !isForeignBundlePath(configured) {
            return configured
        }
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "bun")?.path,
           fm.isExecutableFile(atPath: bundled) {
            return bundled
        }
        return findBinary("bun")
    }

    private static func load(from url: URL) -> BbamaSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BbamaSettings.self, from: data)
    }

    private func save() {
        FolderSearchPreference.isEnabled = settings.searchFolders
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(settings) {
            try? data.write(to: settingsURL, options: .atomic)
        }
    }

    static var dbPath: String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("bbama", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("index.db").path
    }

    static func detectKordocWorkerPath() -> String {
        let fm = FileManager.default
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("workers/kordoc/kordoc-worker.mjs").path)
        }
        let cwd = fm.currentDirectoryPath
        candidates.append("\(cwd)/workers/kordoc/kordoc-worker.mjs")
        // Walk up from executable path (useful for .build/debug or .app/Contents/MacOS)
        var url = URL(fileURLWithPath: CommandLine.arguments.first ?? cwd).deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(url.appendingPathComponent("workers/kordoc/kordoc-worker.mjs").path)
            url.deleteLastPathComponent()
        }
        for path in candidates where fm.fileExists(atPath: path) {
            return path
        }
        return "\(cwd)/workers/kordoc/kordoc-worker.mjs"
    }

    nonisolated static func findBinary(_ name: String) -> String? {
        let searchPaths = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(NSHomeDirectory())/.bun/bin/\(name)",
            "\(NSHomeDirectory())/.local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        return searchPaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
