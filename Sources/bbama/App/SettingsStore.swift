import AppKit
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

    var shortcut: HotkeyShortcut {
        HotkeyShortcut(keyCode: keyCode, carbonModifiers: carbonModifiers, keyLabel: "Space")
    }
}

/// A global hotkey: one key plus Carbon modifier flags (cmdKey / optionKey / controlKey / shiftKey).
struct HotkeyShortcut: Codable, Equatable, Hashable, Sendable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    /// Key name captured when the shortcut was recorded, so the label follows the user's keyboard layout.
    var keyLabel: String
    /// Alfred-style "double-tap a modifier" (e.g. ⌘ ⌘). `keyCode` is then the left-side modifier key code
    /// and `carbonModifiers` is 0. Needs Accessibility permission, since Carbon hotkeys cannot express it.
    var isDoubleTap: Bool = false

    private static let modifierOrder: [(UInt32, String)] = [
        (UInt32(controlKey), "⌃"),
        (UInt32(optionKey), "⌥"),
        (UInt32(shiftKey), "⇧"),
        (UInt32(cmdKey), "⌘")
    ]

    var modifierSymbols: String {
        Self.modifierOrder.filter { carbonModifiers & $0.0 != 0 }.map(\.1).joined()
    }

    /// e.g. "⌃⌥Space", "⌘⇧K", "F5", "⌘⌘"
    var displayString: String {
        if isDoubleTap, let symbol = Self.doubleTapSymbols[Int(keyCode)] {
            return symbol + symbol
        }
        // Prefer a label derived from the key code, so a shortcut recorded with the Korean input source
        // shows "⌘K" rather than "⌘ㅋ" (older settings may still hold such a label).
        let key = Self.keyName(forKeyCode: keyCode) ?? (keyLabel.isEmpty ? "Key \(keyCode)" : keyLabel)
        return modifierSymbols + key
    }

    /// Same physical shortcut (key code, modifiers, double tap), ignoring the stored label.
    func hasSameKeys(as other: HotkeyShortcut) -> Bool {
        keyCode == other.keyCode && carbonModifiers == other.carbonModifiers && isDoubleTap == other.isDoubleTap
    }

    var isFunctionKey: Bool { Self.functionKeyCodes.contains(Int(keyCode)) }

    /// A global hotkey needs ⌘, ⌥ or ⌃ (⇧ alone would swallow normal typing); F-keys may stand alone.
    var isValidGlobalHotkey: Bool {
        guard UInt16(exactly: keyCode) != nil else { return false }
        if isDoubleTap { return Self.doubleTapSymbols[Int(keyCode)] != nil }
        let required = UInt32(cmdKey) | UInt32(optionKey) | UInt32(controlKey)
        if Self.modifierOnlyKeyCodes.contains(Int(keyCode)) { return false }
        return carbonModifiers & required != 0 || isFunctionKey
    }

    /// The modifier a double-tap shortcut listens for.
    var doubleTapFlag: NSEvent.ModifierFlags {
        switch Int(keyCode) {
        case kVK_Command: return .command
        case kVK_Option: return .option
        case kVK_Control: return .control
        case kVK_Shift: return .shift
        default: return []
        }
    }

    /// Double-tap shortcut for a single modifier flag (.command, .option, .control or .shift).
    static func doubleTap(_ flag: NSEvent.ModifierFlags) -> HotkeyShortcut? {
        let code: Int
        switch flag {
        case .command: code = kVK_Command
        case .option: code = kVK_Option
        case .control: code = kVK_Control
        case .shift: code = kVK_Shift
        default: return nil
        }
        return HotkeyShortcut(keyCode: UInt32(code), carbonModifiers: 0, keyLabel: "", isDoubleTap: true)
    }

    private static let doubleTapSymbols: [Int: String] = [
        kVK_Command: "⌘", kVK_Option: "⌥", kVK_Control: "⌃", kVK_Shift: "⇧"
    ]

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        return mods
    }

    /// Builds a shortcut from a recorded key-down event.
    /// The label comes from the key code (independent of the input source); the typed character is only a fallback.
    static func from(event: NSEvent) -> HotkeyShortcut {
        let keyCode = UInt32(event.keyCode)
        let raw = event.charactersIgnoringModifiers ?? ""
        let label = keyName(forKeyCode: keyCode) ?? raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return HotkeyShortcut(
            keyCode: keyCode,
            carbonModifiers: carbonModifiers(from: event.modifierFlags),
            keyLabel: label
        )
    }

    /// Key name for a key code, independent of the current input source (Korean 2-set gives jamo otherwise):
    /// special keys first, then the user's ASCII-capable layout (so AZERTY/Dvorak users still see their letters),
    /// then a US ANSI table.
    static func keyName(forKeyCode keyCode: UInt32) -> String? {
        if let special = specialKeyLabels[Int(keyCode)] { return special }
        if let ascii = asciiLayoutCharacter(forKeyCode: keyCode) { return ascii }
        return usANSIKeyLabels[Int(keyCode)]
    }

    /// Character produced by `keyCode` (no modifiers) on the current ASCII-capable keyboard layout.
    static func asciiLayoutCharacter(forKeyCode keyCode: UInt32) -> String? {
        guard let code = UInt16(exactly: keyCode),
              let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let rawData = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(rawData).takeUnretainedValue() as Data
        var deadKeyState: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = data.withUnsafeBytes { buffer -> OSStatus in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
            return UCKeyTranslate(
                layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, chars.count, &length, &chars
            )
        }
        guard status == noErr, length > 0 else { return nil }
        let text = String(utf16CodeUnits: chars, count: length).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x21 }) else { return nil }
        return text.uppercased()
    }

    static let usANSIKeyLabels: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F",
        kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R",
        kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
        kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
        kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",",
        kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ANSI_Grave: "`"
    ]

    private static let functionKeyCodes: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]

    private static let modifierOnlyKeyCodes: Set<Int> = [
        kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption,
        kVK_Control, kVK_RightControl, kVK_CapsLock, kVK_Function
    ]

    private static let specialKeyLabels: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "⎋",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
        kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
        kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20"
    ]
}

extension HotkeyShortcut {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try c.decode(UInt32.self, forKey: .keyCode)
        carbonModifiers = try c.decode(UInt32.self, forKey: .carbonModifiers)
        keyLabel = (try? c.decodeIfPresent(String.self, forKey: .keyLabel)) ?? ""
        isDoubleTap = (try? c.decodeIfPresent(Bool.self, forKey: .isDoubleTap)) ?? false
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
    /// Launcher tracking rows for waybill numbers ("택배 6894-1234-5678").
    var parcelTracking = ParcelTrackingSettings()
    /// Alfred-style launcher web search keywords ("n 검색어" → 네이버).
    var webSearchKeywords: [WebSearchKeyword] = WebSearchKeyword.defaults
    /// Browser bookmarks (and opt-in history) in launcher results.
    var browserBookmarks = BrowserBookmarkSettings()

    var claudeSearchModel: String = "haiku"
    var claudeCardModel: String = "sonnet"
    var codexSearchModel: String = ""
    var codexCardModel: String = ""
    /// Alfred-style clipboard history (off by default; stored only on this Mac).
    var clipboardHistory = ClipboardHistorySettings()
    /// Alfred-style web searches offered when the launcher finds nothing (Settings → 웹 검색 키워드).
    var webSearchFallback = WebSearchFallbackSettings()

    /// Optional local AI gateway addresses (ocx, magpie, ...). Empty = previous behavior, nothing extra is passed to the CLI.
    var claudeBaseURL: String = ""
    var codexBaseURL: String = ""
    /// Alfred-style snippets (off by default). The snippet texts live in snippets.json, not here.
    var snippets = SnippetSettings()

    /// Show folders (e.g. `02.위탁`) in launcher results next to documents and apps.
    var searchFolders: Bool = true

    var hotkeyPreset: HotkeyPreset = .optionSpace
    /// User-recorded shortcut. When set it overrides `hotkeyPreset`.
    var customHotkey: HotkeyShortcut? = nil
    var extraExcludedDirs: [String] = []
    /// Extra folders scanned besides ~ (e.g. ~/OneDrive, which points into ~/Library/CloudStorage).
    var extraIncludedDirs: [String] = []
    /// Extra folders searched for apps (Settings → 일반 → 앱 검색 폴더), for apps that are not found automatically.
    var appSearchDirs: [String] = []
    /// Default exclusion folder names (IndexingCoordinator.defaultExcludedDirNames) the user turned off.
    var disabledDefaultExcludes: [String] = []
    var allowedExtensions: [String] = [
        "hwp", "hwpx", "pdf", "docx", "doc", "xlsx", "xls", "pptx", "ppt", "md", "txt", "rtf", "csv", "html", "htm"
    ]
    /// Show byte-identical copies (Downloads/Desktop, `name (1).ext`) as one search row with "외 N곳".
    var collapseDuplicates: Bool = true
    /// Launcher command switches (Settings → 일반 → 런처 명령), keyed by `LauncherCommandToggle.key`. Missing = default.
    var launcherCommands: [String: Bool] = [:]
    var maxFileSizeMB: Int = 50
    /// Launcher currency conversion with Hana Bank rates ("100 eur"). Off by default because it uses the network.
    var currencyConversionEnabled: Bool = false
    /// "맞춤법 <문장>" in the launcher. Defaults to the offline macOS checker; Naver (online) is opt-in.
    var spellCheckEngine: SpellCheckEngine = .local
    var autoBuildCards: Bool = false
    var cardBatchSize: Int = 15
    /// Replace 주민·사업자·법인·계좌·카드·전화번호 and e-mail addresses with tokens before text is sent to AI.
    var maskSensitiveForAI: Bool = true
    /// Folders whose documents are never sent to AI (no memory cards, left out of AI search catalogs).
    var aiExcludedDirs: [String] = []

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
        parcelTracking = field(.parcelTracking, parcelTracking)
        claudeSearchModel = field(.claudeSearchModel, claudeSearchModel)
        claudeCardModel = field(.claudeCardModel, claudeCardModel)
        codexSearchModel = field(.codexSearchModel, codexSearchModel)
        codexCardModel = field(.codexCardModel, codexCardModel)
        snippets = field(.snippets, snippets)
        maskSensitiveForAI = field(.maskSensitiveForAI, maskSensitiveForAI)
        spellCheckEngine = field(.spellCheckEngine, spellCheckEngine)
        aiExcludedDirs = field(.aiExcludedDirs, aiExcludedDirs)
        claudeBaseURL = field(.claudeBaseURL, claudeBaseURL)
        codexBaseURL = field(.codexBaseURL, codexBaseURL)
        webSearchFallback = field(.webSearchFallback, webSearchFallback)
        webSearchKeywords = field(.webSearchKeywords, webSearchKeywords)
        browserBookmarks = field(.browserBookmarks, browserBookmarks)
        hotkeyPreset = field(.hotkeyPreset, hotkeyPreset)
        customHotkey = field(.customHotkey, customHotkey)
        if customHotkey?.isValidGlobalHotkey == false { customHotkey = nil }
        extraExcludedDirs = field(.extraExcludedDirs, extraExcludedDirs)
        extraIncludedDirs = field(.extraIncludedDirs, extraIncludedDirs)
        appSearchDirs = field(.appSearchDirs, appSearchDirs)
        disabledDefaultExcludes = field(.disabledDefaultExcludes, disabledDefaultExcludes)
        allowedExtensions = field(.allowedExtensions, allowedExtensions)
        collapseDuplicates = field(.collapseDuplicates, collapseDuplicates)
        launcherCommands = field(.launcherCommands, launcherCommands)
        maxFileSizeMB = field(.maxFileSizeMB, maxFileSizeMB)
        currencyConversionEnabled = field(.currencyConversionEnabled, currencyConversionEnabled)
        autoBuildCards = field(.autoBuildCards, autoBuildCards)
        searchFolders = field(.searchFolders, searchFolders)
        cardBatchSize = field(.cardBatchSize, cardBatchSize)
        clipboardHistory = field(.clipboardHistory, clipboardHistory)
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

    /// The shortcut actually registered: the recorded one if any, otherwise the preset.
    var activeHotkey: HotkeyShortcut {
        customHotkey ?? hotkeyPreset.shortcut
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
            extra_included_dirs: extraIncludedDirs,
            disabled_default_excludes: disabledDefaultExcludes,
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

    lazy var launchAtLogin = LaunchAtLogin(service: SMAppService.mainApp, defaults: .standard)
}
