import CoreServices
import Foundation

/// An app found on disk. `key` is the symlink-free path, resolved off the main thread because the
/// app may live on a slow or disconnected volume.
struct FoundApp: Sendable {
    let name: String
    let localizedName: String?
    let path: String
    let bundleID: String
    let key: String
}

/// Finds apps outside the standard folders. Nothing here assumes a particular user's layout:
/// macOS's own locations are fixed, everything else comes from Spotlight or from Settings.
enum AppDiscovery {
    static let finderPath = "/System/Library/CoreServices/Finder.app"
    /// Apps that ship with macOS but are kept out of /System/Applications (Archive Utility, Keychain Access, …).
    static let systemAppsFolder = "/System/Library/CoreServices/Applications"

    /// Folders the user registered may be large (or the disk root), so the walk is bounded.
    static let maxDepth = 4
    static let maxFolders = 5_000

    // MARK: - Fixed macOS locations

    static func systemApps() -> [FoundApp] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: systemAppsFolder)) ?? []).sorted()
        let paths = [finderPath] + names.filter { $0.hasSuffix(".app") }.map { "\(systemAppsFolder)/\($0)" }
        return paths.filter { fm.fileExists(atPath: $0) }.compactMap(readApp)
    }

    // MARK: - Folders from Settings

    static func apps(inFolders folders: [String]) -> [FoundApp] {
        let fm = FileManager.default
        var queue = folders.map { (path: ($0 as NSString).expandingTildeInPath, depth: 0) }
        var next = 0
        var found: [FoundApp] = []
        while next < queue.count, next < maxFolders {
            let (folder, depth) = queue[next]
            next += 1
            // The folder itself may be an app ("폴더 선택…" does not allow it, typing the path does).
            if folder.hasSuffix(".app") {
                if let app = readApp(folder) { found.append(app) }
                continue
            }
            guard let items = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            for item in items.sorted() where !item.hasPrefix(".") {
                let path = (folder as NSString).appendingPathComponent(item)
                if item.hasSuffix(".app") {
                    if let app = readApp(path) { found.append(app) }
                } else if depth + 1 < maxDepth {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                        queue.append((path, depth + 1))
                    }
                }
            }
        }
        return found
    }

    /// nil for background-only helpers, which have nothing to show when opened.
    private static func readApp(_ path: String) -> FoundApp? {
        let url = URL(fileURLWithPath: path)
        let bundle = Bundle(url: url)
        if isTrue(bundle?.object(forInfoDictionaryKey: "LSBackgroundOnly")) { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        let shown = FileManager.default.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
        return FoundApp(name: name, localizedName: shown == name ? nil : shown, path: path,
                        bundleID: bundle?.bundleIdentifier ?? "", key: url.resolvingSymlinksInPath().path)
    }

    /// Info.plist flags are written as booleans, numbers or strings.
    static func isTrue(_ value: Any?) -> Bool {
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String { return ["1", "yes", "true"].contains(text.lowercased()) }
        return false
    }

    // MARK: - Spotlight

    /// Every app Spotlight knows about, unfiltered. Empty when indexing is turned off.
    ///
    /// Only index metadata is used. Opening the bundles would make macOS ask for access to removable
    /// or network volumes just because an app happens to be stored there.
    static func spotlightApps() -> [FoundApp] {
        let query = "kMDItemContentType == 'com.apple.application-bundle'" as CFString
        guard let search = MDQueryCreate(kCFAllocatorDefault, query, nil, nil),
              MDQueryExecute(search, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        var found: [FoundApp] = []
        for index in 0..<MDQueryGetResultCount(search) {
            guard let raw = MDQueryGetResultAtIndex(search, index) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { continue }
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let shown = (MDItemCopyAttribute(item, kMDItemDisplayName) as? String)?
                .replacingOccurrences(of: ".app", with: "")
            let bundleID = MDItemCopyAttribute(item, "kMDItemCFBundleIdentifier" as CFString) as? String
            found.append(FoundApp(name: name, localizedName: shown == name ? nil : shown, path: path,
                                  bundleID: bundleID ?? "", key: path))
        }
        return found
    }

    /// Whether an app Spotlight found is one a person would open, judged by its location alone.
    static func isLaunchable(path: String, home: String) -> Bool {
        guard path.hasPrefix("/"), path.hasSuffix(".app") else { return false }
        // Support folders hold helpers, updater copies and backups rather than apps to open.
        let excluded = ["/System/", "/Library/", "/private/", "/usr/", "/bin/", "/sbin/", "\(home)/Library/"]
        if excluded.contains(where: path.hasPrefix) { return false }

        let parts = path.split(separator: "/").map(String.init)
        // The same folders of other accounts and of other disks: /Users/x/Library, /Volumes/Disk/System, …
        if parts.count > 3, parts[0] == "Users", parts[2] == "Library" { return false }
        if parts.count > 3, parts[0] == "Volumes" {
            if ["System", "Library", "private", "usr"].contains(parts[2]) { return false }
            if parts.count > 5, parts[2] == "Users", parts[4] == "Library" { return false }
        }

        let containers = [".app", ".framework", ".bundle", ".appex", ".xcarchive", ".backupdb"]
        return !parts.dropLast().contains { part in
            part.hasPrefix(".") || part == "node_modules" || buildOutputFolders.contains(part)
                || containers.contains { part.lowercased().hasSuffix($0) }
        }
    }

    /// Folders build tools write finished apps into: Xcode (`DerivedData`, legacy `build`), Cargo and Tauri
    /// (`target`), electron-builder (`dist`), Electron Forge (`out`). Spotlight indexes these copies on a
    /// developer's Mac, next to the installed app. `.build` (SwiftPM) is already hidden as a dot folder.
    ///
    /// Whole folder names only, compared case-sensitively: the tools write exactly these names, while a
    /// folder a person made and named "Build" or "Target", or one like "buildings", is left alone.
    static let buildOutputFolders: Set<String> = ["DerivedData", "build", "target", "dist", "out"]

    // MARK: - Combining

    /// `standard` always comes first and is never changed, so the apps bbama already listed stay as they were.
    /// - `system` and `discovered` skip an app that is already listed (same bundle id), e.g. an installer copy
    ///   in Downloads or an old version on another disk.
    /// - `registered` only skips the same file: the user asked for that folder explicitly.
    /// - `discovered` apps without a bundle id (Spotlight has none for some build outputs) also skip an app
    ///   that is already listed under the same name, ignoring case.
    static func merge(standard: [FoundApp], system: [FoundApp], registered: [FoundApp],
                      discovered: [FoundApp], home: String) -> [FoundApp] {
        var result = standard
        var keys = Set(standard.map(\.key)).union(standard.map(\.path))
        var bundleIDs = Set(standard.map(\.bundleID).filter { !$0.isEmpty })
        var names = Set(standard.flatMap(nameKeys))

        func append(_ app: FoundApp, uniqueBundle: Bool, uniqueNameWithoutID: Bool = false) {
            guard !keys.contains(app.key), !keys.contains(app.path) else { return }
            if uniqueBundle, bundleIDs.contains(app.bundleID) { return }
            if uniqueNameWithoutID, app.bundleID.isEmpty, !names.isDisjoint(with: nameKeys(app)) { return }
            keys.formUnion([app.key, app.path])
            if !app.bundleID.isEmpty { bundleIDs.insert(app.bundleID) }
            names.formUnion(nameKeys(app))
            result.append(app)
        }

        system.forEach { append($0, uniqueBundle: true) }
        registered.forEach { append($0, uniqueBundle: false) }
        // Spotlight returns results in no fixed order. The copy closest to the disk root wins.
        discovered
            .filter { isLaunchable(path: $0.path, home: home) }
            .map { (app: $0, depth: $0.path.split(separator: "/").count) }
            .sorted { ($0.depth, $0.app.path) < ($1.depth, $1.app.path) }
            .forEach { append($0.app, uniqueBundle: true, uniqueNameWithoutID: true) }
        return result
    }

    /// The file name and the localized name, so "Safari" also matches a copy Spotlight lists as "사파리".
    private static func nameKeys(_ app: FoundApp) -> [String] {
        [app.name, app.localizedName].compactMap { $0?.lowercased() }
    }
}
