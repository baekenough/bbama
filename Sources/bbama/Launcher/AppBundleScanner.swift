import AppKit
import Foundation

@MainActor
final class AppBundleScanner {
    private(set) var apps: [AppEntryInputDTO] = []
    private var launchCounts: [String: Int64] = [:]
    private var iconCache: [String: NSImage] = [:]
    private let countsURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("bbama", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.countsURL = dir.appendingPathComponent("app_frecency.json")
        if let data = try? Data(contentsOf: countsURL),
           let decoded = try? JSONDecoder().decode([String: Int64].self, from: data) {
            self.launchCounts = decoded
        }
        refresh()
    }

    func refresh() {
        let fm = FileManager.default
        let roots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "\(NSHomeDirectory())/Applications"
        ]
        var seen = Set<String>()
        var collected: [AppEntryInputDTO] = []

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
        self.apps = collected
    }

    private func appendApp(at path: String, seen: inout Set<String>, into list: inout [AppEntryInputDTO]) {
        guard !seen.contains(path) else { return }
        seen.insert(path)
        let url = URL(fileURLWithPath: path)
        let rawName = url.deletingPathExtension().lastPathComponent
        let localized = FileManager.default.displayName(atPath: path)
            .replacingOccurrences(of: ".app", with: "")
        let bundleId = Bundle(url: url)?.bundleIdentifier ?? ""
        let count = launchCounts[path] ?? 0
        list.append(AppEntryInputDTO(
            name: rawName,
            localized_name: localized == rawName ? nil : localized,
            path: path,
            bundle_id: bundleId,
            launch_count: count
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
