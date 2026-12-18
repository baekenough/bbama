import AppKit
import Foundation

@MainActor
final class AppBundleScanner {
    private(set) var apps: [AppEntryInputDTO] = []
    private var launchCounts: [String: Int64] = [:]
    private var iconCache: [String: NSImage] = [:]
    private let countsURL: URL
    private var refreshedAt: ContinuousClock.Instant?
    private var refreshing = false

    private let home: String
    private let discover: @Sendable () -> [FoundApp]
    private var standard: [FoundApp] = []
    private var system: [FoundApp] = []
    private var registered: [FoundApp] = []
    private var discovered: [FoundApp] = []
    private var registeredFolders: [String] = []
    private var scanningFolders = false
    private var discovering = false

    /// `home` and `discover` are replaced in tests.
    init(home: String = NSHomeDirectory(),
         discover: @escaping @Sendable () -> [FoundApp] = { AppDiscovery.spotlightApps() }) {
        self.home = home
        self.discover = discover
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("bbama", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.countsURL = dir.appendingPathComponent("app_frecency.json")
        if let data = try? Data(contentsOf: countsURL),
           let decoded = try? JSONDecoder().decode([String: Int64].self, from: data) {
            self.launchCounts = decoded
        }
    }

    func refreshIfNeeded() async {
        guard !refreshing else { return }
        if let refreshedAt, refreshedAt.duration(to: .now) < .seconds(60) { return }
        refreshing = true
        defer { refreshing = false }
        let home = self.home
        (standard, system) = await Task.detached(priority: .utility) {
            (Self.scan(home: home), AppDiscovery.systemApps())
        }.value
        publish()
        refreshedAt = .now
        // Not awaited: the first search must not wait for Spotlight or for a slow disk.
        scanRegisteredFolders()
        discoverApps()
    }

    /// Folders from Settings → 일반 → 앱 검색 폴더.
    func setRegisteredFolders(_ folders: [String]) {
        guard folders != registeredFolders else { return }
        registeredFolders = folders
        scanRegisteredFolders()
    }

    private func scanRegisteredFolders() {
        guard !scanningFolders else { return }
        let folders = registeredFolders
        guard !folders.isEmpty else {
            if !registered.isEmpty {
                registered = []
                publish()
            }
            return
        }
        scanningFolders = true
        Task {
            registered = await Self.offMain { AppDiscovery.apps(inFolders: folders) }
            scanningFolders = false
            publish()
            // The list was edited during the scan.
            if folders != registeredFolders { scanRegisteredFolders() }
        }
    }

    private func discoverApps() {
        guard !discovering else { return }
        discovering = true
        Task {
            discovered = await Self.offMain(discover)
            discovering = false
            publish()
        }
    }

    /// Disk and Spotlight calls can block for long, so they stay off Swift's small cooperative thread pool.
    nonisolated private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }

    private func publish() {
        let merged = AppDiscovery.merge(standard: standard, system: system, registered: registered,
                                        discovered: discovered, home: home)
        apps = merged.map { app in
            AppEntryInputDTO(name: app.name, localized_name: app.localizedName, path: app.path,
                             bundle_id: app.bundleID, launch_count: launchCounts[app.path] ?? 0)
        }
    }

    nonisolated private static func scan(home: String) -> [FoundApp] {
        let fm = FileManager.default
        let roots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "\(home)/Applications"
        ]
        var seen = Set<String>()
        var collected: [FoundApp] = []

        for root in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in items {
                let fullPath = "\(root)/\(item)"
                if item.hasSuffix(".app") {
                    appendApp(at: fullPath, seen: &seen, into: &collected)
                } else {
                    // Check one subdirectory deep (e.g. /Applications/Utilities)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue,
                       !item.hasPrefix("."),
                       let subItems = try? fm.contentsOfDirectory(atPath: fullPath) {
                        for sub in subItems where sub.hasSuffix(".app") {
                            appendApp(at: "\(fullPath)/\(sub)", seen: &seen, into: &collected)
                        }
                    }
                }
            }
        }
        return collected
    }

    nonisolated private static func appendApp(at path: String, seen: inout Set<String>, into list: inout [FoundApp]) {
        guard !seen.contains(path) else { return }
        seen.insert(path)
        let url = URL(fileURLWithPath: path)
        let rawName = url.deletingPathExtension().lastPathComponent
        let localized = FileManager.default.displayName(atPath: path)
            .replacingOccurrences(of: ".app", with: "")
        let bundleId = Bundle(url: url)?.bundleIdentifier ?? ""
        list.append(FoundApp(
            name: rawName,
            localizedName: localized == rawName ? nil : localized,
            path: path,
            bundleID: bundleId,
            key: url.resolvingSymlinksInPath().path
        ))
    }

    func recordLaunch(path: String) {
        launchCounts[path, default: 0] += 1
        if let data = try? JSONEncoder().encode(launchCounts) {
            try? data.write(to: countsURL, options: .atomic)
        }
        if let idx = apps.firstIndex(where: { $0.path == path }) {
            let old = apps[idx]
            apps[idx] = AppEntryInputDTO(
                name: old.name,
                localized_name: old.localized_name,
                path: old.path,
                bundle_id: old.bundle_id,
                launch_count: launchCounts[path] ?? (old.launch_count + 1)
            )
        }
    }

    func icon(for path: String) -> NSImage {
        if let cached = iconCache[path] {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: path)
        img.size = NSSize(width: 28, height: 28)
        if iconCache.count > 200 {
            iconCache.removeAll(keepingCapacity: true)
        }
        iconCache[path] = img
        return img
    }
}
