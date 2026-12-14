import AppKit
import Foundation

/// Launcher system commands: 잠금, 잠자기, 화면 끄기, 로그아웃, 재시작, 시스템 종료, 휴지통 비우기, 꺼내기,
/// 다크 모드, 화면 보호기. The rows are added next to the normal results, so a document named "잠금 해제"
/// is still found; only an exact command name puts the command at the top.
enum SystemAction: Equatable, Sendable {
    case lockScreen
    case sleep
    case displaySleep
    case logOut
    case restart
    case shutDown
    case emptyTrash
    case eject([String])
    case toggleDarkMode
    case screenSaver
}

struct EjectableVolume: Equatable, Sendable {
    let name: String
    let path: String
}

/// Everything the provider reads from the Mac, replaceable in tests.
struct SystemCommandEnvironment {
    var ejectableVolumes: () -> [EjectableVolume]
    var trashItemCount: () -> Int?
    var isDarkMode: () -> Bool
    var isAccessibilityTrusted: () -> Bool

    @MainActor static let live = SystemCommandEnvironment(
        ejectableVolumes: SystemCommandEnvironment.liveVolumes,
        trashItemCount: {
            let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash").path
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: trash) else { return nil }
            return items.filter { $0 != ".DS_Store" && $0 != ".localized" }.count
        },
        isDarkMode: {
            NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        },
        isAccessibilityTrusted: { AXIsProcessTrusted() }
    )

    static func liveVolumes() -> [EjectableVolume] {
        let keys: [URLResourceKey] = [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeLocalizedNameKey, .volumeIsRootFileSystemKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            if v.volumeIsRootFileSystem == true { return nil }
            guard v.volumeIsEjectable == true || v.volumeIsRemovable == true else { return nil }
            return EjectableVolume(name: v.volumeLocalizedName ?? url.lastPathComponent, path: url.path)
        }
    }
}

struct SystemCommandResult: Equatable, Sendable {
    var ok: Bool
    var message: String
}

@MainActor
protocol SystemCommandExecuting {
    func perform(_ action: SystemAction) async -> SystemCommandResult
}

@MainActor @objc(BbamaSystemCommands)
final class SystemCommandProvider: NSObject, LauncherCommandProvider {
    static let enabledToggle = LauncherCommandToggle(
        key: "systemCommands",
        title: "시스템 명령 (잠금·잠자기·꺼내기 등)",
        help: "런처에 「잠금」「잠자기」「화면 끄기」「꺼내기」「휴지통 비우기」「다크 모드」「재시작」 등을 입력해 바로 실행합니다. 재시작·시스템 종료·로그아웃·휴지통 비우기는 ↩를 한 번 더 눌러야 실행됩니다.",
        defaultValue: true
    )

    static var toggles: [LauncherCommandToggle] { [enabledToggle] }

    static var executor: any SystemCommandExecuting = SystemCommandExecutor()
    static var environment: SystemCommandEnvironment = .live

    static let section = "시스템 명령"

    struct Spec {
        let key: String
        let title: String
        let names: [String]
        let symbol: String
        let tint: LauncherCommand.Tint
        let subtitle: String
        let confirm: String?
        let action: SystemAction
    }

    static let specs: [Spec] = [
        Spec(key: "lock", title: "화면 잠금", names: ["화면 잠금", "잠금", "화면잠금", "lock", "lock screen"],
             symbol: "lock.fill", tint: .blue, subtitle: "지금 화면을 잠급니다", confirm: nil, action: .lockScreen),
        Spec(key: "sleep", title: "잠자기", names: ["잠자기", "sleep"],
             symbol: "moon.zzz.fill", tint: .indigo, subtitle: "Mac을 잠자기 상태로 전환합니다", confirm: nil, action: .sleep),
        Spec(key: "displaysleep", title: "화면 끄기", names: ["화면 끄기", "디스플레이 끄기", "모니터 끄기", "display sleep", "displaysleep"],
             symbol: "display", tint: .indigo, subtitle: "디스플레이만 끕니다 (작업은 계속 실행)", confirm: nil, action: .displaySleep),
        Spec(key: "screensaver", title: "화면 보호기", names: ["화면 보호기", "화면보호기", "screensaver", "screen saver"],
             symbol: "sparkles.tv", tint: .teal, subtitle: "화면 보호기를 시작합니다", confirm: nil, action: .screenSaver),
        Spec(key: "logout", title: "로그아웃", names: ["로그아웃", "logout", "log out"],
             symbol: "rectangle.portrait.and.arrow.right", tint: .orange, subtitle: "열린 앱을 닫고 로그아웃합니다",
             confirm: "한 번 더 ↩를 누르면 로그아웃합니다", action: .logOut),
        Spec(key: "restart", title: "재시작", names: ["재시작", "다시 시작", "재부팅", "restart", "reboot"],
             symbol: "arrow.clockwise.circle.fill", tint: .orange, subtitle: "Mac을 다시 시작합니다",
             confirm: "한 번 더 ↩를 누르면 재시작합니다", action: .restart),
        Spec(key: "shutdown", title: "시스템 종료", names: ["시스템 종료", "전원 끄기", "컴퓨터 끄기", "shutdown", "shut down", "power off"],
             symbol: "power", tint: .red, subtitle: "Mac을 끕니다",
             confirm: "한 번 더 ↩를 누르면 Mac을 끕니다", action: .shutDown),
        Spec(key: "emptytrash", title: "휴지통 비우기", names: ["휴지통 비우기", "휴지통", "empty trash", "emptytrash"],
             symbol: "trash.fill", tint: .red, subtitle: "휴지통의 항목을 완전히 지웁니다",
             confirm: "한 번 더 ↩를 누르면 휴지통을 비웁니다 (되돌릴 수 없음)", action: .emptyTrash),
        Spec(key: "darkmode", title: "다크 모드 전환", names: ["다크 모드", "다크모드", "라이트 모드", "라이트모드", "dark mode", "darkmode", "light mode"],
             symbol: "circle.lefthalf.filled", tint: .purple, subtitle: "", confirm: nil, action: .toggleDarkMode),
    ]

    static let ejectNames = ["꺼내기", "추출", "eject", "디스크 꺼내기"]

    static func commandGroups(for query: String, env: LauncherCommandEnvironment) -> [LauncherCommandGroup] {
        guard env.isOn(enabledToggle) else { return [] }
        var top: [LauncherCommand] = []
        var late: [LauncherCommand] = []

        for spec in specs {
            guard let strength = LauncherCommandMatcher.match(query, names: spec.names) else { continue }
            let command = makeCommand(spec)
            if strength == .exact { top.append(command) } else { late.append(command) }
        }

        // "꺼내기" lists every ejectable disk; "꺼내기 bbama" only the matching ones.
        let (head, rest) = splitFirstWord(query)
        if LauncherCommandMatcher.match(head, names: ejectNames) == .exact, !rest.isEmpty {
            top.append(contentsOf: ejectCommands(filter: rest))
        } else if let strength = LauncherCommandMatcher.match(query, names: ejectNames) {
            let rows = ejectCommands(filter: nil)
            if strength == .exact { top.append(contentsOf: rows) } else { late.append(contentsOf: rows) }
        }

        var groups: [LauncherCommandGroup] = []
        if !top.isEmpty { groups.append(LauncherCommandGroup(commands: top, placement: .top)) }
        if !late.isEmpty { groups.append(LauncherCommandGroup(commands: late, placement: .beforeAITrigger)) }
        return groups
    }

    static func splitFirstWord(_ query: String) -> (String, String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard let space = trimmed.firstIndex(where: { $0.isWhitespace }) else { return (trimmed, "") }
        return (String(trimmed[..<space]), trimmed[space...].trimmingCharacters(in: .whitespaces))
    }

    static func makeCommand(_ spec: Spec) -> LauncherCommand {
        var title = spec.title
        var subtitle = spec.subtitle
        switch spec.action {
        case .toggleDarkMode:
            let dark = environment.isDarkMode()
            title = dark ? "라이트 모드로 전환" : "다크 모드로 전환"
            subtitle = dark ? "지금은 다크 모드입니다" : "지금은 라이트 모드입니다"
        case .emptyTrash:
            if let count = environment.trashItemCount() {
                subtitle = count == 0 ? "휴지통이 비어 있습니다" : "휴지통의 항목 \(count)개를 완전히 지웁니다"
            }
        case .lockScreen:
            if !environment.isAccessibilityTrusted() {
                subtitle = "화면을 끄고 잠급니다 (손쉬운 사용 권한이 있으면 바로 잠금)"
            }
        default:
            break
        }
        let action = spec.action
        return LauncherCommand(
            id: "system-\(spec.key)",
            section: section,
            title: title,
            subtitle: subtitle,
            icon: .symbol(spec.symbol),
            tint: spec.tint,
            badge: "명령",
            confirmText: spec.confirm,
            perform: { context in run(action, title: title, context: context) }
        )
    }

    static func ejectCommands(filter: String?) -> [LauncherCommand] {
        var volumes = environment.ejectableVolumes()
        if let filter, !filter.isEmpty {
            let f = LauncherCommandMatcher.normalize(filter)
            volumes = volumes.filter { LauncherCommandMatcher.normalize($0.name).contains(f) }
        }
        guard !volumes.isEmpty else {
            return [LauncherCommand(
                id: "system-eject-none",
                section: section,
                title: "꺼낼 디스크가 없습니다",
                subtitle: filter.map { "‘\($0)’와 이름이 맞는 디스크·디스크 이미지가 없습니다" } ?? "연결된 외장 디스크나 열린 디스크 이미지(DMG)가 없습니다",
                icon: .symbol("eject.fill"),
                tint: .gray,
                badge: "명령",
                perform: { context in context.setStatus("꺼낼 디스크가 없습니다") }
            )]
        }
        var rows = volumes.map { volume in
            LauncherCommand(
                id: "system-eject-\(volume.path)",
                section: section,
                title: "‘\(volume.name)’ 꺼내기",
                subtitle: volume.path,
                icon: .file(volume.path),
                tint: .gray,
                badge: "꺼내기",
                perform: { context in run(.eject([volume.path]), title: "‘\(volume.name)’ 꺼내기", context: context) }
            )
        }
        if volumes.count > 1 {
            let paths = volumes.map(\.path)
            rows.insert(LauncherCommand(
                id: "system-eject-all",
                section: section,
                title: "디스크 \(volumes.count)개 모두 꺼내기",
                subtitle: volumes.map(\.name).joined(separator: ", "),
                icon: .symbol("eject.fill"),
                tint: .blue,
                badge: "꺼내기",
                perform: { context in run(.eject(paths), title: "디스크 모두 꺼내기", context: context) }
            ), at: 0)
        }
        return rows
    }

    /// Hides the launcher first for actions that change the screen, then runs and reports.
    static func run(_ action: SystemAction, title: String, context: LauncherCommandContext) {
        switch action {
        case .eject, .toggleDarkMode:
            break
        default:
            context.hideLauncher()
        }
        let executor = self.executor
        Task { @MainActor in
            let result = await executor.perform(action)
            context.log(result.message.isEmpty ? "시스템 명령: \(title)" : result.message, !result.ok)
            if case .eject = action {
                context.setStatus(result.message)
                context.refresh()
            } else if case .toggleDarkMode = action {
                context.refresh()
            }
        }
    }
}

// MARK: - Executor

/// Runs system commands with documented tools only:
/// - 잠금: ⌃⌘Q (the system "화면 잠금" shortcut) posted with CGEvent when bbama has Accessibility access;
///   otherwise `pmset displaysleepnow`, which locks when the Mac asks for the password right after the display sleeps.
/// - 잠자기 / 화면 끄기: `pmset sleepnow` / `pmset displaysleepnow`.
/// - 로그아웃 / 재시작 / 시스템 종료: Apple events to loginwindow (Apple Technical Q&A QA1134), sent by `osascript`.
///   Open apps can still ask to save documents.
/// - 휴지통 비우기: `osascript` → Finder `empty trash`. 다크 모드: System Events appearance preferences.
///   macOS asks once for permission to control Finder / System Events.
/// - 꺼내기: `NSWorkspace.unmountAndEjectDevice(at:)`. 화면 보호기: opens ScreenSaverEngine.app.
@MainActor
struct SystemCommandExecutor: SystemCommandExecuting {
    func perform(_ action: SystemAction) async -> SystemCommandResult {
        switch action {
        case .lockScreen:
            if AXIsProcessTrusted() {
                postLockShortcut()
                return SystemCommandResult(ok: true, message: "화면 잠금")
            }
            let r = await Self.runTool("/usr/bin/pmset", ["displaysleepnow"])
            return SystemCommandResult(ok: r.ok, message: r.ok
                ? "화면을 껐습니다. 바로 잠기게 하려면 손쉬운 사용에서 bbama를 허용하세요."
                : "화면 잠금 실패: \(r.error)")
        case .sleep:
            return await Self.tool("잠자기", "/usr/bin/pmset", ["sleepnow"])
        case .displaySleep:
            return await Self.tool("화면 끄기", "/usr/bin/pmset", ["displaysleepnow"])
        case .logOut:
            return await Self.tool("로그아웃", "/usr/bin/osascript", ["-e", "tell application \"loginwindow\" to «event aevtrlgo»"])
        case .restart:
            return await Self.tool("재시작", "/usr/bin/osascript", ["-e", "tell application \"loginwindow\" to «event aevtrrst»"])
        case .shutDown:
            return await Self.tool("시스템 종료", "/usr/bin/osascript", ["-e", "tell application \"loginwindow\" to «event aevtshut»"])
        case .emptyTrash:
            return await Self.tool("휴지통 비우기", "/usr/bin/osascript", ["-e", "tell application \"Finder\" to empty trash"])
        case .toggleDarkMode:
            return await Self.tool("다크 모드 전환", "/usr/bin/osascript", ["-e",
                "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode"])
        case .screenSaver:
            let url = URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")
            do {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                return SystemCommandResult(ok: true, message: "화면 보호기 시작")
            } catch {
                return SystemCommandResult(ok: false, message: "화면 보호기 실패: \(error.localizedDescription)")
            }
        case .eject(let paths):
            var failed: [String] = []
            for path in paths {
                do {
                    try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: path))
                } catch {
                    failed.append((path as NSString).lastPathComponent)
                }
            }
            if failed.isEmpty {
                return SystemCommandResult(ok: true, message: paths.count == 1
                    ? "‘\((paths[0] as NSString).lastPathComponent)’를 꺼냈습니다"
                    : "디스크 \(paths.count)개를 꺼냈습니다")
            }
            return SystemCommandResult(ok: false, message: "꺼내지 못했습니다 (사용 중일 수 있음): \(failed.joined(separator: ", "))")
        }
    }

    /// ⌃⌘Q = macOS "화면 잠금".
    private func postLockShortcut() {
        let source = CGEventSource(stateID: .hidSystemState)
        let q: CGKeyCode = 0x0C
        let down = CGEvent(keyboardEventSource: source, virtualKey: q, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: q, keyDown: false)
        down?.flags = [.maskCommand, .maskControl]
        up?.flags = [.maskCommand, .maskControl]
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private static func tool(_ label: String, _ path: String, _ args: [String]) async -> SystemCommandResult {
        let r = await runTool(path, args)
        if r.ok { return SystemCommandResult(ok: true, message: label) }
        if r.error.contains("-1743") || r.error.contains("허용되지") || r.error.lowercased().contains("not allowed") {
            return SystemCommandResult(ok: false, message: "\(label) 실패: 시스템 설정 → 개인정보 보호 및 보안 → 자동화에서 bbama를 허용하세요")
        }
        return SystemCommandResult(ok: false, message: "\(label) 실패: \(r.error)")
    }

    nonisolated static func runTool(_ path: String, _ args: [String]) async -> (ok: Bool, error: String) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            let errPipe = Pipe()
            process.standardError = errPipe
            process.standardOutput = FileHandle.nullDevice
            process.terminationHandler = { p in
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (p.terminationStatus == 0, text))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: (false, error.localizedDescription))
            }
        }
    }
}
