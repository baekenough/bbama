import AppKit
import Carbon
import Combine
import Foundation
import os

/// Owns the snippet list (snippets.json), pastes snippets from the launcher, and — when auto-expansion is turned
/// on and Accessibility is granted — replaces snippet keywords typed in other apps.
/// Typed characters are kept only in a short in-memory buffer and are never logged or saved.
@MainActor
final class SnippetCenter: ObservableObject {
    static let shared = SnippetCenter()

    enum PasteOutcome: Equatable {
        case pasteRequested
        case copied
        case copiedNeedsAccessibility
        case unavailable
    }

    @Published private(set) var snippets: [Snippet] = []
    @Published private(set) var settings = SnippetSettings()
    @Published private(set) var lastSaveError: String? = nil

    let storeURL: URL
    private var loaded = false
    private var settingsCancellable: AnyCancellable?
    private var activationObserver: NSObjectProtocol?
    private var becomeActiveObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var monitorInstalledTrusted = false
    private var buffer = SnippetTypingBuffer()
    private var isInjecting = false
    /// Last app other than bbama that was frontmost — the paste target after the launcher hides.
    private var previousApp: NSRunningApplication?

    private static let log = Logger(subsystem: "com.sangyi.bbama", category: "snippets")
    /// Marks our own synthetic key events so the monitor ignores them.
    private static let injectedMarker: Int64 = 0x6262_736E // "bbsn"
    /// Pasteboard marker that clipboard managers (including bbama's own history) skip.
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static var defaultStoreURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("bbama", isDirectory: true)
            .appendingPathComponent("snippets.json")
    }

    init(storeURL: URL = SnippetCenter.defaultStoreURL) {
        self.storeURL = storeURL
    }

    // MARK: - Settings

    func bind(to store: SettingsStore) {
        apply(store.settings.snippets)
        settingsCancellable = store.$settings
            .map(\.snippets)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newSettings in
                self?.apply(newSettings)
            }
    }

    func apply(_ newSettings: SnippetSettings) {
        settings = newSettings
        buffer.reset()
        loadIfNeeded()
        startTrackingApps()
        updateKeyMonitor()
    }

    static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    // MARK: - Library

    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: storeURL), var lib = SnippetLibrary.decodeLenient(data) {
            // Snippets with neither keyword nor text (an "추가" press never filled in) are dropped quietly.
            let removed = lib.removeBlanks()
            snippets = lib.snippets
            if removed > 0 { save() }
        }
    }

    @discardableResult
    func add(_ snippet: Snippet) -> Snippet {
        loadIfNeeded()
        snippets.append(snippet)
        save()
        return snippet
    }

    /// Adds keyword + text from the settings form or the launcher (keyword gets its `;`). nil = not addable.
    @discardableResult
    func addDraft(keyword: String, text: String, name: String = "") -> Snippet? {
        loadIfNeeded()
        guard SnippetDraft.problem(keyword: keyword, text: text, existing: snippets) == nil else { return nil }
        return add(Snippet(keyword: SnippetKeyword.normalize(keyword), name: name, text: text))
    }

    /// Imports macOS 텍스트 대치 entries (new keywords only).
    func importTextReplacements(_ pairs: [(shortcut: String, phrase: String)]) -> (added: Int, skipped: Int) {
        loadIfNeeded()
        let result = TextReplacementImport.snippets(from: pairs, existing: snippets)
        if !result.new.isEmpty {
            snippets.append(contentsOf: result.new)
            save()
        }
        return (result.new.count, result.skipped)
    }

    func update(_ snippet: Snippet) {
        loadIfNeeded()
        guard let i = snippets.firstIndex(where: { $0.id == snippet.id }), snippets[i] != snippet else { return }
        snippets[i] = snippet
        save()
    }

    func delete(id: UUID) {
        loadIfNeeded()
        snippets.removeAll { $0.id == id }
        save()
    }

    func move(id: UUID, by delta: Int) {
        guard let i = snippets.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard snippets.indices.contains(j) else { return }
        snippets.swapAt(i, j)
        save()
    }

    /// Adds snippets from an export file; existing keywords are kept (skipped). nil when the file is unreadable.
    func importLibrary(from data: Data) -> (added: Int, skipped: Int)? {
        loadIfNeeded()
        guard let incoming = SnippetLibrary.decodeLenient(data) else { return nil }
        var lib = SnippetLibrary(snippets: snippets)
        var incomingLib = incoming
        incomingLib.removeBlanks()
        let result = lib.merge(incomingLib.snippets)
        snippets = lib.snippets
        save()
        return result
    }

    func exportData() -> Data? {
        loadIfNeeded()
        return SnippetLibrary(snippets: snippets).encoded()
    }

    private func save() {
        guard let data = SnippetLibrary(snippets: snippets).encoded() else { return }
        do {
            try FileManager.default.createDirectory(
                at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: storeURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
            lastSaveError = nil
        } catch {
            lastSaveError = error.localizedDescription
            Self.log.error("snippets save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Launcher

    /// Rows for a `;…` launcher query (also `sn …` / `스니펫 …` once a snippet exists), or nil when it is not one.
    func launcherMatches(for query: String) -> [SnippetMatch]? {
        loadIfNeeded()
        guard let text = SnippetSearch.parse(query, words: !snippets.isEmpty) else { return nil }
        return SnippetMatch.rows(for: snippets, searchText: text, clipboardText: Self.clipboardTextForNewSnippet())
    }

    /// Clipboard text offered for "save as snippet" — never a password manager's concealed copy.
    private static func clipboardTextForNewSnippet() -> String? {
        guard let text = SystemClipboardPasteboard().readCapture().text, text.count <= 20_000 else { return nil }
        return text
    }

    /// Puts the snippet on the clipboard and — with Accessibility — pastes it into the app that was in front
    /// before the launcher opened. `copyOnly` (⌘↩) leaves it on the clipboard.
    func paste(_ snippet: Snippet, copyOnly: Bool, hideLauncher: () -> Void) -> PasteOutcome {
        let pb = NSPasteboard.general
        let expansion = SnippetPlaceholders.expand(snippet.text, clipboard: SystemClipboardPasteboard(pb).readCapture().text)
        let target = pasteTarget()
        let trusted = Self.isAccessibilityTrusted
        let willPaste = !copyOnly && trusted && target != nil
        let saved = willPaste && settings.restoreClipboard ? Self.snapshot(pb) : nil
        let written = Self.write(expansion.text, to: pb, transient: willPaste)
        hideLauncher()
        guard !copyOnly, let target, !target.isTerminated, target.activate() else { return .copied }
        guard trusted else { return .copiedNeedsAccessibility }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self, pb.changeCount == written else { return }
            if let saved { self.restore(saved, ifUnchanged: written, after: 0.6) }
            guard !target.isTerminated, target.isActive, !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication == target else { return }
            self.isInjecting = true
            Self.postKey(9, flags: .maskCommand, to: target.processIdentifier)                       // ⌘V
            Self.moveCursorLeft(expansion.cursorOffsetFromEnd, in: target.processIdentifier)
            self.isInjecting = false
        }
        return .pasteRequested
    }

    private func pasteTarget() -> NSRunningApplication? {
        let own = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own { return front }
        return previousApp
    }

    private func startTrackingApps() {
        guard activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self else { return }
                self.buffer.reset()
                guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                self.previousApp = app
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        becomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Accessibility may have been granted in System Settings meanwhile: reinstall the key monitor.
            MainActor.assumeIsolated { self?.updateKeyMonitor() }
        }
    }

    // MARK: - Auto-expansion

    private func updateKeyMonitor() {
        let want = settings.autoExpand
        let trusted = Self.isAccessibilityTrusted
        if keyMonitor != nil && (!want || trusted != monitorInstalledTrusted) {
            NSEvent.removeMonitor(keyMonitor!)
            keyMonitor = nil
        }
        guard want, trusted, keyMonitor == nil else { return }
        monitorInstalledTrusted = trusted
        keyMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        Self.log.notice("snippet auto-expansion: \(trusted ? "on" : "waiting for Accessibility", privacy: .public)")
    }

    private func handle(_ event: NSEvent) {
        guard event.type == .keyDown else { buffer.reset(); return }
        if isInjecting { return }
        if let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == Self.injectedMarker { return }
        guard let front = NSWorkspace.shared.frontmostApplication, SnippetExpansionGate.allows(
            settings: settings,
            accessibilityTrusted: Self.isAccessibilityTrusted,
            secureInput: IsSecureEventInputEnabled(),
            frontBundleID: front.bundleIdentifier,
            ownBundleID: Bundle.main.bundleIdentifier
        ) else { buffer.reset(); return }

        let flags = event.modifierFlags
        let action = SnippetKeyAction.classify(
            keyCode: event.keyCode,
            command: flags.contains(.command),
            control: flags.contains(.control),
            option: flags.contains(.option),
            characters: event.characters
        )
        switch action {
        case .reset: buffer.reset(); return
        case .ignore: return
        case .backspace: buffer.backspace(); return
        case .type(let s): buffer.type(s)
        }
        guard let hit = SnippetAutoExpand.match(buffer: buffer.text, snippets: snippets, trigger: settings.trigger) else {
            return
        }
        buffer.reset()
        expandTyped(hit, target: front)
    }

    /// Revalidate focus and permissions before each delayed action.
    private func canExpand(in target: NSRunningApplication) -> Bool {
        !target.isTerminated && NSWorkspace.shared.frontmostApplication == target &&
        SnippetExpansionGate.allows(settings: settings, accessibilityTrusted: Self.isAccessibilityTrusted,
                                    secureInput: IsSecureEventInputEnabled(), frontBundleID: target.bundleIdentifier,
                                    ownBundleID: Bundle.main.bundleIdentifier)
    }

    private func expandTyped(_ hit: SnippetAutoMatch, target: NSRunningApplication) {
        let pb = NSPasteboard.general
        let original = pb.changeCount
        guard !Self.isProtected(pb) else { return }
        let expansion = SnippetPlaceholders.expand(hit.snippet.text + hit.suffix, clipboard: SystemClipboardPasteboard(pb).readCapture().text)
        let saved = settings.restoreClipboard ? Self.snapshot(pb) : nil
        // Let the key that completed the keyword reach the app before deleting it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, self.canExpand(in: target), pb.changeCount == original else { return }
            self.isInjecting = true
            for _ in 0..<hit.deleteCount { Self.postKey(51, to: target.processIdentifier) }           // ⌫
            let written = Self.write(expansion.text, to: pb, transient: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                if pb.changeCount == written && self.canExpand(in: target) {
                    Self.postKey(9, flags: .maskCommand, to: target.processIdentifier)                 // ⌘V
                    Self.moveCursorLeft(expansion.cursorOffsetFromEnd, in: target.processIdentifier)
                }
                self.isInjecting = false
                self.buffer.reset()
                if let saved { self.restore(saved, ifUnchanged: written, after: 0.6) }
            }
        }
        Self.log.notice("snippet expanded")
    }

    // MARK: - Pasteboard / key helpers

    private typealias PasteboardSnapshot = [[NSPasteboard.PasteboardType: Data]]

    private static func isProtected(_ pb: NSPasteboard) -> Bool {
        pb.types?.contains(where: { ClipboardPolicy.skipMarkerTypes.contains($0.rawValue) }) == true
    }

    private static func snapshot(_ pb: NSPasteboard) -> PasteboardSnapshot? {
        guard !isProtected(pb) else { return nil }
        return (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { dict[type] = data }
            }
            return dict
        }
    }

    private func restore(_ saved: PasteboardSnapshot, ifUnchanged written: Int, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            let pb = NSPasteboard.general
            guard pb.changeCount == written else { return }   // the user copied something else meanwhile
            pb.clearContents()
            guard !saved.isEmpty else { return }
            let items: [NSPasteboardItem] = saved.map { dict in
                let item = NSPasteboardItem()
                for (type, data) in dict { item.setData(data, forType: type) }
                item.setData(Data(), forType: SnippetCenter.transientType)
                return item
            }
            pb.writeObjects(items)
        }
    }

    /// Writes text and returns the new change count.
    private static func write(_ text: String, to pb: NSPasteboard, transient: Bool) -> Int {
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if transient { item.setData(Data(), forType: transientType) }
        pb.writeObjects([item])
        return pb.changeCount
    }

    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { continue }
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: injectedMarker)
            e.postToPid(pid)
        }
    }

    private static func moveCursorLeft(_ count: Int?, in pid: pid_t) {
        guard let count, count > 0 else { return }
        for _ in 0..<min(count, 2000) { postKey(123, to: pid) }                  // ←
    }
}
