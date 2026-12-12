import AppKit
import ApplicationServices
import Combine
import Foundation
import os

/// The bits of NSPasteboard the monitor needs (a protocol so tests can use an in-memory pasteboard).
@MainActor
protocol ClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    func readCapture() -> ClipboardCapture
    func write(_ entry: ClipboardEntry) -> Bool
}

@MainActor
final class SystemClipboardPasteboard: ClipboardPasteboard {
    let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    func readCapture() -> ClipboardCapture {
        let types = (pasteboard.types ?? []).map(\.rawValue)
        // Marker check first: never read the payload of a concealed item.
        if types.contains(where: { ClipboardPolicy.skipMarkerTypes.contains($0) }) {
            return ClipboardCapture(types: types, text: nil)
        }
        var files: [String] = []
        if types.contains(NSPasteboard.PasteboardType.fileURL.rawValue),
           let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
           ) as? [URL] {
            files = urls.map(\.path)
        }
        let text = files.isEmpty ? pasteboard.string(forType: .string) : nil
        return ClipboardCapture(types: types, text: text, filePaths: files)
    }

    func write(_ entry: ClipboardEntry) -> Bool {
        pasteboard.clearContents()
        switch entry.kind {
        case .text:
            return pasteboard.setString(entry.text, forType: .string)
        case .files:
            let urls = entry.files.map { URL(fileURLWithPath: $0) as NSURL }
            return pasteboard.writeObjects(urls)
        }
    }
}

/// Records the system clipboard while the user has turned the history on.
///
/// - Polls `NSPasteboard.changeCount` every 0.5 s (a cheap integer read; the pasteboard is only read
///   when the count changes). macOS has no clipboard-change notification.
/// - Stores entries only in `~/Library/Application Support/bbama/clipboard-history.json` (mode 0600).
///   Nothing is sent anywhere.
/// - Skips concealed/transient items (password managers) and copies made in excluded apps.
@MainActor
final class ClipboardMonitor: ObservableObject {
    enum PasteOutcome: Equatable {
        case pasteRequested
        case unavailable
        case copiedNeedsAccessibility
        case copied
    }

    @Published private(set) var entryCount: Int = 0

    private(set) var history = ClipboardHistoryList()
    private(set) var settings = ClipboardHistorySettings()

    private let pasteboard: ClipboardPasteboard
    private let storeURL: URL
    private let sourceApp: @MainActor () -> (bundleID: String?, name: String?)
    private let tracksPreviousApp: Bool
    private var lastChangeCount: Int
    private var nextExpiry = Date.distantFuture
    private var timer: Timer?
    private var loaded = false
    private var settingsCancellable: AnyCancellable?
    private var activationObserver: NSObjectProtocol?
    /// Last app other than bbama that was frontmost — the paste target after the launcher hides.
    private var previousApp: NSRunningApplication?

    private static let log = Logger(subsystem: "com.sangyi.bbama", category: "clipboard")
    static let pollInterval: TimeInterval = 0.5
    /// Mirrors `settings.pasteOnEnter` for the launcher row badge.
    static var pasteOnEnterForBadge = true

    static var defaultStoreURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("bbama", isDirectory: true)
            .appendingPathComponent("clipboard-history.json")
    }

    init(
        pasteboard: ClipboardPasteboard = SystemClipboardPasteboard(),
        storeURL: URL = ClipboardMonitor.defaultStoreURL,
        tracksPreviousApp: Bool = true,
        sourceApp: @escaping @MainActor () -> (bundleID: String?, name: String?) = {
            let app = NSWorkspace.shared.frontmostApplication
            return (app?.bundleIdentifier, app?.localizedName)
        }
    ) {
        self.pasteboard = pasteboard
        self.storeURL = storeURL
        self.tracksPreviousApp = tracksPreviousApp
        self.sourceApp = sourceApp
        self.lastChangeCount = pasteboard.changeCount
    }

    /// Follows the clipboard settings in `store` (start/stop polling, re-prune on limit changes).
    func bind(to store: SettingsStore) {
        apply(store.settings.clipboardHistory)
        settingsCancellable = store.$settings
            .map(\.clipboardHistory)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newSettings in
                self?.apply(newSettings)
            }
    }

    func apply(_ newSettings: ClipboardHistorySettings) {
        let wasEnabled = settings.enabled
        settings = newSettings
        Self.pasteOnEnterForBadge = newSettings.pasteOnEnter
        if newSettings.enabled {
            loadIfNeeded()
            pruneAndPersist()
            if !wasEnabled || timer == nil { start() }
        } else {
            stop()
        }
    }

    var isEnabled: Bool { settings.enabled }

    // MARK: - Polling

    private func start() {
        stop()
        // Only changes made from now on are recorded (not whatever was on the clipboard before opting in).
        lastChangeCount = pasteboard.changeCount
        let t = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.poll() }
        }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
        Self.log.notice("clipboard history: recording on")
        guard tracksPreviousApp else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self else { return }
                // A change spanning an app switch cannot be attributed reliably. Never
                // read a pending payload copied in a potentially excluded application.
                if !self.settings.excludedBundleIDs.isEmpty {
                    self.lastChangeCount = self.pasteboard.changeCount
                }
                guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                self.previousApp = app
            }
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        previousApp = nil
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
    }

    /// Checks the pasteboard once. Returns the skip reason when a change was seen but not recorded.
    @discardableResult
    func poll(now: Date = Date()) -> ClipboardSkipReason? {
        guard settings.enabled else { return nil }
        if now > nextExpiry { pruneAndPersist(now: now) }
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return nil }
        lastChangeCount = count

        let app = sourceApp()
        if !settings.excludedBundleIDs.isEmpty {
            guard let id = app.bundleID else { return .excludedApp("") }
            if settings.excludedBundleIDs.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
                return .excludedApp(id)
            }
        }
        let capture = pasteboard.readCapture()
        guard count == pasteboard.changeCount, app.bundleID == sourceApp().bundleID else { return .empty }
        let result = ClipboardPolicy.entry(
            for: capture,
            sourceBundleID: app.bundleID,
            sourceAppName: app.name,
            settings: settings,
            now: now
        )
        switch result {
        case .success(let entry):
            loadIfNeeded()
            history.record(entry, settings: settings, now: now)
            save()
            return nil
        case .failure(let reason):
            return reason
        }
    }

    // MARK: - Launcher

    func search(_ text: String, limit: Int = 30) -> [ClipboardEntry] {
        guard settings.enabled else { return [] }
        loadIfNeeded()
        if Date() > nextExpiry { pruneAndPersist() }
        return history.search(text, limit: limit)
    }

    /// Puts `entry` back on the clipboard, moves it to the top of the history and — when allowed and
    /// Accessibility is granted — pastes it into the app that was in front before the launcher opened.
    /// `hideLauncher` is called before switching apps.
    func restore(_ entry: ClipboardEntry, paste: Bool, hideLauncher: () -> Void) -> PasteOutcome {
        guard settings.enabled else { return .unavailable }
        if Date() > nextExpiry { pruneAndPersist() }
        guard history.entries.contains(where: { $0.id == entry.id }), pasteboard.write(entry) else {
            return .unavailable
        }
        // Our own write must not come back as a new entry from another source.
        lastChangeCount = pasteboard.changeCount
        history.touch(id: entry.id)
        save()

        let target = previousApp
        hideLauncher()
        guard let target, !target.isTerminated, target.activate() else { return .copied }
        guard paste && settings.pasteOnEnter else { return .copied }
        let trusted = AXIsProcessTrusted()
        guard trusted else { return .copiedNeedsAccessibility }
        let written = lastChangeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self, self.settings.enabled, self.settings.pasteOnEnter,
                  self.pasteboard.changeCount == written, !target.isTerminated,
                  target.isActive, NSWorkspace.shared.frontmostApplication == target else { return }
            Self.postCommandV(to: target.processIdentifier)
        }
        return .pasteRequested
    }

    private static func postCommandV(to pid: pid_t) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9 // kVK_ANSI_V
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.postToPid(pid)
        up?.postToPid(pid)
    }

    static var isAccessibilityTrusted: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        // kAXTrustedCheckOptionPrompt's value; the global itself is not concurrency-safe in Swift 6.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    // MARK: - Storage

    func clear() {
        history.entries.removeAll()
        loaded = true
        save()
        Self.log.notice("clipboard history cleared")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: storeURL),
           let decoded = try? JSONDecoder.clipboard.decode(ClipboardHistoryList.self, from: data) {
            history = decoded
            pruneAndPersist()
        }
        entryCount = history.entries.count
    }

    private func pruneAndPersist(now: Date = Date()) {
        let before = history.entries.count
        history.prune(settings: settings, now: now)
        if history.entries.count != before { save() } else { updateExpiry() }
    }

    private func updateExpiry() {
        let age = Double(settings.effectiveMaxAgeDays) * 86_400
        nextExpiry = history.entries.lazy.map(\.copiedAt).min()?.addingTimeInterval(age) ?? .distantFuture
    }

    private func save() {
        updateExpiry()
        entryCount = history.entries.count
        guard let data = try? JSONEncoder.clipboard.encode(history) else { return }
        let url = storeURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Self.log.error("clipboard history save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

private extension JSONEncoder {
    static var clipboard: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }
}

private extension JSONDecoder {
    static var clipboard: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}
