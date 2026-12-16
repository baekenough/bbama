import AppKit

/// Pure selection rule for opening a web page in a browser that is already running,
/// so the page shows up in an existing window instead of waiting for a browser launch.
enum RunningBrowserRule {
    /// Only http(s) pages go through the running-browser rule; every other scheme keeps the
    /// system's normal handler (file://, shortcuts://, x-apple…).
    static func isWebPage(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host?.isEmpty == false
    }

    /// Picks the running app to open a web page in, or nil to fall back to the default browser.
    /// - `preferred` (e.g. a bookmark's source browser) wins when it is running.
    /// - Otherwise the default browser wins when it is running.
    /// - Otherwise the first running app (in `running` order) that can open https URLs.
    /// Bundle ids compare case-insensitively (LaunchServices treats them that way); `excluding`
    /// (bbama itself) is never chosen. The returned id is the one from `running`.
    static func choose(preferred: String?, defaultBrowser: String?, running: [String],
                       webHandlers: Set<String>, excluding own: String?) -> String? {
        let ownKey = own?.lowercased()
        let candidates = running.filter { $0.lowercased() != ownKey }
        func runningMatch(_ id: String?) -> String? {
            guard let key = id?.lowercased() else { return nil }
            return candidates.first { $0.lowercased() == key }
        }
        if let hit = runningMatch(preferred) { return hit }
        if let hit = runningMatch(defaultBrowser) { return hit }
        let handlers = Set(webHandlers.map { $0.lowercased() })
        return candidates.first { handlers.contains($0.lowercased()) }
    }

    /// Orders running apps most recently active first (`recentlyActive` is newest first),
    /// then the rest in their original order. Duplicates and apps no longer running are dropped.
    static func byRecency(running: [String], recentlyActive: [String]) -> [String] {
        let runningKeys = Set(running.map { $0.lowercased() })
        var seen = Set<String>()
        var out: [String] = []
        for id in recentlyActive + running {
            let key = id.lowercased()
            guard runningKeys.contains(key), seen.insert(key).inserted else { continue }
            out.append(id)
        }
        return out
    }
}

/// Opens web pages in an already-running browser (see `RunningBrowserRule`).
@MainActor
enum WebPageOpener {
    /// Starts recording app activation order. Call once at launch so "most recently used
    /// browser" has history; before that, running apps fall back to launch order.
    static func startTracking() {
        AppActivationHistory.shared.start()
    }

    /// Opens `url`. http(s) pages go to a running browser (`preferredBundleID` first) and fall back
    /// to `NSWorkspace.open` when none runs or the open fails; other URLs use `NSWorkspace.open` directly.
    /// Returns false only when the synchronous fallback open fails.
    @discardableResult
    static func open(_ url: URL, preferredBundleID: String? = nil) -> Bool {
        guard RunningBrowserRule.isWebPage(url) else { return NSWorkspace.shared.open(url) }
        let workspace = NSWorkspace.shared
        let apps = workspace.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.bundleIdentifier != nil && $0.bundleURL != nil
        }
        let running = RunningBrowserRule.byRecency(running: apps.compactMap(\.bundleIdentifier),
                                                   recentlyActive: AppActivationHistory.shared.recentBundleIDs)
        let defaultBrowser = workspace.urlForApplication(toOpen: url).flatMap { Bundle(url: $0)?.bundleIdentifier }
        let probe = URL(string: "https://example.com")!
        let handlers = Set(workspace.urlsForApplications(toOpen: probe).compactMap { Bundle(url: $0)?.bundleIdentifier })
        guard let chosen = RunningBrowserRule.choose(preferred: preferredBundleID, defaultBrowser: defaultBrowser,
                                                     running: running, webHandlers: handlers,
                                                     excluding: Bundle.main.bundleIdentifier),
              let appURL = apps.first(where: { $0.bundleIdentifier == chosen })?.bundleURL
        else { return workspace.open(url) }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        workspace.open([url], withApplicationAt: appURL, configuration: config) { _, error in
            if error != nil {
                Task { @MainActor in NSWorkspace.shared.open(url) }
            }
        }
        return true
    }
}

/// Bundle ids of apps in the order they were last activated (newest first), excluding bbama.
@MainActor
private final class AppActivationHistory {
    static let shared = AppActivationHistory()
    private static let limit = 32

    private(set) var recentBundleIDs: [String] = []
    private var observer: NSObjectProtocol?

    func start() {
        guard observer == nil else { return }
        let workspace = NSWorkspace.shared
        if let front = workspace.frontmostApplication { record(front) }
        // queue: .main delivers on the main thread, so assumeIsolated holds. The singleton lives
        // for the whole process, so the observer is never removed.
        observer = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                if let app { AppActivationHistory.shared.record(app) }
            }
        }
    }

    private func record(_ app: NSRunningApplication) {
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let id = app.bundleIdentifier else { return }
        recentBundleIDs.removeAll { $0 == id }
        recentBundleIDs.insert(id, at: 0)
        if recentBundleIDs.count > Self.limit { recentBundleIDs.removeLast(recentBundleIDs.count - Self.limit) }
    }
}
