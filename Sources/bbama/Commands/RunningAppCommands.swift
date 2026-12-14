import AppKit
import Darwin
import Foundation

/// `kill 크롬` / `종료 카카오톡` / `quit slack`: quit a running app from the launcher.
/// ↩ asks the app to quit (it can still ask to save); ⌥↩ force-quits after a second ⌥↩.
///
/// The prefix only takes effect with a following name that matches a running app, so a document search such as
/// "종료 보고서" is unchanged (no app matches → no rows). `kill` or `quit` on its own lists every running app;
/// `종료` on its own does nothing here, because it is also an ordinary Korean word.
struct RunningAppInfo: Equatable, Sendable {
    let pid: Int32
    let name: String
    let bundleID: String?
    let bundlePath: String?
    var launchDate: Date? = nil
}

@MainActor
protocol RunningAppControlling {
    func runningApps() -> [RunningAppInfo]
    /// Resident memory (phys footprint) in bytes, nil when unavailable.
    func memoryBytes(pid: Int32) -> UInt64?
    func terminate(_ app: RunningAppInfo) -> Bool
    func forceTerminate(_ app: RunningAppInfo) -> Bool
}

@MainActor @objc(BbamaRunningApps)
final class RunningAppCommandProvider: NSObject, LauncherCommandProvider {
    static let enabledToggle = LauncherCommandToggle(
        key: "quitApps",
        title: "실행 중인 앱 종료 (kill · 종료 · quit)",
        help: "「kill 크롬」「종료 카카오톡」처럼 입력하면 실행 중인 앱이 나오고 ↩로 종료합니다. ⌥↩를 두 번 누르면 강제 종료합니다. Finder·Dock 같은 시스템 앱과 bbama는 목록에 나오지 않습니다.",
        defaultValue: true
    )
    static var toggles: [LauncherCommandToggle] { [enabledToggle] }

    static var controller: any RunningAppControlling = LiveRunningAppController()
    static let section = "실행 중인 앱"
    static let prefixes = ["kill", "quit", "종료", "끄기"]
    /// Prefixes that list every running app when typed alone.
    static let listAllWords = ["kill", "quit"]
    static let maxRows = 12

    static func commandGroups(for query: String, env: LauncherCommandEnvironment) -> [LauncherCommandGroup] {
        guard env.isOn(enabledToggle), let parsed = parse(query) else { return [] }
        let apps = controller.runningApps()
        let rows: [RunningAppInfo]
        if let term = parsed {
            rows = apps.compactMap { app -> (RunningAppInfo, LauncherCommandMatcher.Strength)? in
                guard let s = LauncherCommandMatcher.match(term, names: names(for: app)) ?? looseMatch(term, app) else { return nil }
                return (app, s)
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.name.localizedStandardCompare($1.0.name) == .orderedAscending }
            .map(\.0)
        } else {
            rows = apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        guard !rows.isEmpty else { return [] }
        return [LauncherCommandGroup(commands: rows.prefix(maxRows).map(command(for:)), placement: .top)]
    }

    /// nil = not a quit query; .some(nil) = list every app; .some(term) = filter by term.
    static func parse(_ query: String) -> String?? {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()
        if listAllWords.contains(lower) { return .some(nil) }
        guard let space = trimmed.firstIndex(where: { $0.isWhitespace }) else { return nil }
        let head = String(trimmed[..<space]).lowercased()
        guard prefixes.contains(head) else { return nil }
        let term = trimmed[space...].trimmingCharacters(in: .whitespaces)
        return term.isEmpty ? nil : .some(term)
    }

    static func names(for app: RunningAppInfo) -> [String] {
        var out = [app.name]
        if let path = app.bundlePath {
            out.append(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        }
        if let id = app.bundleID, let last = id.split(separator: ".").last { out.append(String(last)) }
        if let id = app.bundleID?.lowercased() {
            out.append(contentsOf: koreanAliases.first { id.hasPrefix($0.key) }?.value ?? [])
        }
        return out
    }

    /// Korean names people type for apps whose own name is English ("kill 크롬" → Google Chrome).
    /// Keyed by bundle-ID prefix (lower-cased).
    static let koreanAliases: [String: [String]] = [
        "com.google.chrome": ["크롬"],
        "com.microsoft.edgemac": ["엣지"],
        "org.mozilla.firefox": ["파이어폭스"],
        "com.apple.safari": ["사파리"],
        "com.tinyspeck.slackmacgap": ["슬랙"],
        "com.kakao.kakaotalkmac": ["카톡", "카카오톡"],
        "notion.id": ["노션"],
        "us.zoom.xos": ["줌"],
        "com.hnc.discord": ["디스코드"],
        "ru.keepcoder.telegram": ["텔레그램"],
        "com.microsoft.excel": ["엑셀"],
        "com.microsoft.word": ["워드"],
        "com.microsoft.powerpoint": ["파워포인트", "피피티"],
        "com.microsoft.teams": ["팀즈"],
        "com.spotify.client": ["스포티파이"],
        "com.figma.desktop": ["피그마"],
        "com.microsoft.vscode": ["비주얼 스튜디오 코드", "브이에스코드"],
        "com.naver.whale": ["웨일"],
    ]

    /// A single character matches only the start of a name ("k" alone would be too noisy otherwise, but
    /// "kill k" should still offer KakaoTalk).
    static func looseMatch(_ term: String, _ app: RunningAppInfo) -> LauncherCommandMatcher.Strength? {
        let t = LauncherCommandMatcher.normalize(term)
        guard t.count == 1 else { return nil }
        for n in names(for: app) {
            let nn = LauncherCommandMatcher.normalize(n)
            if nn.hasPrefix(t) || LauncherCommandMatcher.choseong(nn).hasPrefix(t) { return .contains }
        }
        return nil
    }

    static func command(for app: RunningAppInfo) -> LauncherCommand {
        var subtitle = "↩ 종료"
        if let bytes = controller.memoryBytes(pid: app.pid) {
            subtitle = "메모리 \(formatBytes(bytes)) · ↩ 종료"
        }
        let pid = app.pid
        let name = app.name
        return LauncherCommand(
            id: "quit-\(pid)",
            section: section,
            title: "‘\(name)’ 종료",
            subtitle: subtitle,
            icon: app.bundlePath.map { .file($0) } ?? .symbol("app.dashed"),
            tint: .red,
            badge: "종료",
            alternate: LauncherCommand.Alternate(
                hint: "⌥↩ 강제 종료",
                confirmText: "한 번 더 ⌥↩를 누르면 ‘\(name)’를 강제 종료합니다 (저장 안 한 내용은 사라짐)",
                perform: { context in
                    let ok = controller.forceTerminate(app)
                    report(ok ? "‘\(name)’를 강제 종료했습니다" : "‘\(name)’를 강제 종료하지 못했습니다", ok: ok, context: context)
                }
            ),
            perform: { context in
                let ok = controller.terminate(app)
                report(ok ? "‘\(name)’에 종료를 요청했습니다" : "‘\(name)’를 종료하지 못했습니다 (이미 종료됐거나 거부됨)", ok: ok, context: context)
            }
        )
    }

    static func report(_ message: String, ok: Bool, context: LauncherCommandContext) {
        context.log(message, !ok)
        context.setStatus(message)
        // The app needs a moment to quit; then the list drops it.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            context.refresh()
        }
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 { return String(format: "%.1fGB", mb / 1024) }
        return "\(Int(mb.rounded()))MB"
    }
}

/// NSWorkspace-backed controller. Lists regular and menu-bar (accessory) apps, never bbama itself or core
/// system UI (Finder, Dock, menu bar, Control Center, login window …).
@MainActor
struct LiveRunningAppController: RunningAppControlling {
    static let protectedBundleIDs: Set<String> = [
        "com.apple.finder", "com.apple.dock", "com.apple.systemuiserver", "com.apple.loginwindow",
        "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.Spotlight",
        "com.apple.WindowManager", "com.apple.TextInputMenuAgent", "com.apple.TextInputSwitcher",
        "com.apple.dock.extra", "com.apple.coreservices.uiagent", "com.apple.AirPlayUIAgent",
    ]

    static func isListable(bundleID: String?, pid: Int32, ownPID: Int32, ownBundleID: String?, policyProhibited: Bool) -> Bool {
        if policyProhibited || pid <= 0 || pid == ownPID { return false }
        if let bundleID {
            if bundleID == ownBundleID || protectedBundleIDs.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) { return false }
        }
        return true
    }

    func runningApps() -> [RunningAppInfo] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownID = Bundle.main.bundleIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard Self.isListable(bundleID: app.bundleIdentifier, pid: app.processIdentifier, ownPID: ownPID,
                                  ownBundleID: ownID, policyProhibited: app.activationPolicy == .prohibited),
                  !app.isTerminated else { return nil }
            let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "pid \(app.processIdentifier)"
            return RunningAppInfo(pid: app.processIdentifier, name: name, bundleID: app.bundleIdentifier, bundlePath: app.bundleURL?.path,
                                  launchDate: app.launchDate)
        }
    }

    func memoryBytes(pid: Int32) -> UInt64? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }

    /// Never use a stale row to quit a different app that inherited the PID.
    private func currentTarget(_ expected: RunningAppInfo) -> NSRunningApplication? {
        guard let app = NSRunningApplication(processIdentifier: expected.pid), !app.isTerminated,
              app.bundleIdentifier == expected.bundleID, app.bundleURL?.path == expected.bundlePath,
              app.launchDate == expected.launchDate,
              Self.isListable(bundleID: app.bundleIdentifier, pid: app.processIdentifier,
                              ownPID: ProcessInfo.processInfo.processIdentifier, ownBundleID: Bundle.main.bundleIdentifier,
                              policyProhibited: app.activationPolicy == .prohibited) else { return nil }
        return app
    }

    func terminate(_ app: RunningAppInfo) -> Bool {
        currentTarget(app)?.terminate() ?? false
    }

    func forceTerminate(_ app: RunningAppInfo) -> Bool {
        currentTarget(app)?.forceTerminate() ?? false
    }
}
