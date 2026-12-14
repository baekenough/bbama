import AppKit
import Foundation

/// Run macOS Shortcuts (단축어) from the launcher.
///
/// - `단축어 <이름>` / `sc <이름>`: matching shortcuts at the top. `단축어` alone lists all of them below the
///   documents (it is also an ordinary word, so it never pushes documents down).
/// - Without a prefix, up to 2 shortcuts whose name matches strongly (exact or prefix, 2+ characters) are shown
///   below the documents (Settings → 런처 명령 → 단축어를 일반 결과에도 표시).
/// - ↩ runs the shortcut (the launcher closes; the result goes to the log, a failure beeps). When text follows the shortcut name ("단축어 번역 안녕하세요"), ⌥↩ runs it with that
///   text as input (passed with `--input-path` through a temporary text file).
///
/// The list comes from `/usr/bin/shortcuts list --show-identifiers`, loaded off the main thread and refreshed
/// at most every 60 seconds when the launcher asks for it.
struct ShortcutInfo: Equatable, Sendable {
    let name: String
    /// UUID when the list had identifiers; runs are by identifier so renamed duplicates stay distinct.
    let identifier: String?
}

struct ShortcutRunResult: Equatable, Sendable {
    var ok: Bool
    var message: String
}

protocol ShortcutsRunning: Sendable {
    func list() async -> [ShortcutInfo]?
    func run(_ shortcut: ShortcutInfo, input: String?) async -> ShortcutRunResult
}

@MainActor
final class ShortcutsCatalog {
    static let shared = ShortcutsCatalog()
    static let maxAge: TimeInterval = 60

    private(set) var shortcuts: [ShortcutInfo] = []
    private(set) var loadedAt: Date? = nil
    private(set) var isLoading = false
    /// Latest redraw request; several keystrokes during one load redraw once.
    private var onLoaded: (() -> Void)? = nil

    var runner: any ShortcutsRunning = CLIShortcutsRunner()

    /// Starts a background reload when the list is older than `maxAge` (or never loaded). `onLoaded` runs
    /// once the new list is in, so the launcher can redraw.
    func refreshIfStale(now: Date = Date(), onLoaded: (() -> Void)? = nil) {
        if let loadedAt, now.timeIntervalSince(loadedAt) < Self.maxAge, now >= loadedAt { return }
        if let onLoaded { self.onLoaded = onLoaded }
        guard !isLoading else { return }
        isLoading = true
        let runner = self.runner
        Task.detached(priority: .utility) {
            let list = await runner.list()
            await self.finish(list, at: Date())
        }
    }

    func finish(_ list: [ShortcutInfo]?, at date: Date) {
        isLoading = false
        let changed = loadedAt == nil || (list ?? []) != shortcuts
        loadedAt = date
        shortcuts = list ?? []
        let callback = onLoaded
        onLoaded = nil
        if changed { callback?() }
    }

    /// Tests.
    func setForTesting(_ list: [ShortcutInfo], loadedAt: Date?) {
        shortcuts = list
        self.loadedAt = loadedAt
        isLoading = false
        onLoaded = nil
    }
}

@MainActor @objc(BbamaAppleShortcuts)
final class AppleShortcutsProvider: NSObject, LauncherCommandProvider {
    static let enabledToggle = LauncherCommandToggle(
        key: "shortcuts",
        title: "단축어 실행 (단축어 · sc)",
        help: "「단축어 이름」 또는 「sc 이름」으로 단축어 앱의 단축어를 찾아 ↩로 실행합니다. 이름 뒤에 글자를 더 쓰고 ⌥↩를 누르면 그 글자를 입력으로 넘깁니다.",
        defaultValue: true
    )
    static let mixedToggle = LauncherCommandToggle(
        key: "shortcutsInResults",
        title: "단축어를 일반 결과에도 표시",
        help: "접두어 없이도 이름이 정확히 맞거나 이름으로 시작하는 단축어를 문서 결과 아래에 최대 2개 보여줍니다.",
        defaultValue: true
    )
    static var toggles: [LauncherCommandToggle] { [enabledToggle, mixedToggle] }

    static var catalog: ShortcutsCatalog { ShortcutsCatalog.shared }
    static let section = "단축어"
    static let prefixes = ["단축어", "sc"]
    static let mixedLimit = 2
    static let maxRows = 12

    enum Mode: Equatable {
        /// `단축어` alone: list everything (below documents).
        case listAll
        /// `단축어 …` / `sc …`.
        case prefixed(String)
        /// No prefix.
        case mixed(String)
    }

    static func mode(for query: String) -> Mode {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed == "단축어" { return .listAll }
        if let space = trimmed.firstIndex(where: { $0.isWhitespace }) {
            let head = trimmed[..<space].lowercased()
            if prefixes.contains(head) {
                let term = trimmed[space...].trimmingCharacters(in: .whitespaces)
                if !term.isEmpty { return .prefixed(term) }
            }
        }
        return .mixed(trimmed)
    }

    struct Match {
        let shortcut: ShortcutInfo
        let strength: LauncherCommandMatcher.Strength
        /// Text after the shortcut name, used as ⌥↩ input.
        let input: String?
    }

    /// Name match; "번역 안녕하세요" matches the shortcut "번역" with input "안녕하세요".
    static func match(_ term: String, _ shortcut: ShortcutInfo) -> Match? {
        let nameNorm = LauncherCommandMatcher.normalize(shortcut.name)
        let trimmed = term.trimmingCharacters(in: .whitespaces)
        if !nameNorm.isEmpty {
            // Stop at the end of the name even when the input contains a long pasted paragraph.
            var head = ""
            for index in trimmed.indices {
                let ch = trimmed[index]
                if ch.isWhitespace {
                    if head == nameNorm {
                        let rest = trimmed[index...].trimmingCharacters(in: .whitespacesAndNewlines)
                        return Match(shortcut: shortcut, strength: .exact, input: rest.isEmpty ? nil : rest)
                    }
                } else {
                    head += ch.lowercased()
                    if !nameNorm.hasPrefix(head) { break }
                }
            }
        }
        guard let s = LauncherCommandMatcher.match(trimmed, names: [shortcut.name]) else { return nil }
        return Match(shortcut: shortcut, strength: s, input: nil)
    }

    static func commandGroups(for query: String, env: LauncherCommandEnvironment) -> [LauncherCommandGroup] {
        guard env.isOn(enabledToggle) else { return [] }
        let mode = mode(for: query)
        if case .mixed = mode, !env.isOn(mixedToggle) { return [] }
        catalog.refreshIfStale(onLoaded: env.refreshQuery)
        let all = catalog.shortcuts

        switch mode {
        case .listAll:
            guard !all.isEmpty else { return [] }
            let rows = all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .prefix(maxRows).map { command(Match(shortcut: $0, strength: .contains, input: nil)) }
            return [LauncherCommandGroup(commands: Array(rows), placement: .beforeAITrigger)]
        case .prefixed(let term):
            let rows = ranked(term, all).prefix(maxRows).map(command)
            if rows.isEmpty {
                let loading = catalog.loadedAt == nil
                return [LauncherCommandGroup(commands: [LauncherCommand(
                    id: "shortcut-none",
                    section: section,
                    title: loading ? "단축어 목록을 불러오는 중…" : "‘\(term)’와 맞는 단축어가 없습니다",
                    subtitle: loading ? "잠시 후 다시 표시됩니다" : "↩ 단축어 앱 열기",
                    icon: .symbol("square.stack.3d.up.fill"),
                    tint: .gray,
                    badge: "단축어",
                    perform: { context in
                        if let url = URL(string: "shortcuts://") { NSWorkspace.shared.open(url) }
                        context.hideLauncher()
                    }
                )], placement: .top)]
            }
            return [LauncherCommandGroup(commands: Array(rows), placement: .top)]
        case .mixed(let term):
            guard LauncherCommandMatcher.normalize(term).count >= 2 else { return [] }
            let rows = ranked(term, all).filter { $0.strength >= .prefix }.prefix(mixedLimit).map(command)
            guard !rows.isEmpty else { return [] }
            return [LauncherCommandGroup(commands: Array(rows), placement: .beforeAITrigger)]
        }
    }

    static func ranked(_ term: String, _ all: [ShortcutInfo]) -> [Match] {
        all.compactMap { match(term, $0) }.sorted {
            if $0.strength != $1.strength { return $0.strength > $1.strength }
            // "sc 번역 영어" should run "번역 영어" before "번역" with an input of "영어".
            if ($0.input == nil) != ($1.input == nil) { return $0.input == nil }
            if $0.input != nil && $0.shortcut.name.count != $1.shortcut.name.count {
                return $0.shortcut.name.count > $1.shortcut.name.count
            }
            return $0.shortcut.name.localizedStandardCompare($1.shortcut.name) == .orderedAscending
        }
    }

    static func command(_ match: Match) -> LauncherCommand {
        let shortcut = match.shortcut
        let input = match.input
        var alternate: LauncherCommand.Alternate? = nil
        if let input {
            alternate = LauncherCommand.Alternate(
                hint: "⌥↩ ‘\(input.count > 20 ? String(input.prefix(20)) + "…" : input)’ 넣고 실행",
                confirmText: nil,
                perform: { context in run(shortcut, input: input, context: context) }
            )
        }
        return LauncherCommand(
            id: "shortcut-\(shortcut.identifier ?? shortcut.name)",
            section: section,
            title: shortcut.name,
            subtitle: "↩ 단축어 실행",
            icon: .symbol("square.stack.3d.up.fill"),
            tint: .indigo,
            badge: "단축어",
            alternate: alternate,
            perform: { context in run(shortcut, input: nil, context: context) }
        )
    }

    static func run(_ shortcut: ShortcutInfo, input: String?, context: LauncherCommandContext) {
        context.hideLauncher()
        context.log("단축어 실행: \(shortcut.name)", false)
        let runner = catalog.runner
        Task {
            let result = await runner.run(shortcut, input: input)
            await MainActor.run {
                context.log(result.message, !result.ok)
                // The launcher is hidden by now: beep, and leave the error as the status line for the next open.
                if !result.ok {
                    context.setStatus(result.message)
                    failureSound()
                }
            }
        }
    }

    static var failureSound: () -> Void = { NSSound.beep() }
}

/// `/usr/bin/shortcuts` wrapper.
struct CLIShortcutsRunner: ShortcutsRunning {
    var toolPath = "/usr/bin/shortcuts"

    func list() async -> [ShortcutInfo]? {
        let r = await Self.exec(toolPath, ["list", "--show-identifiers"])
        guard r.status == 0 else { return nil }
        return Self.parseList(r.out)
    }

    func run(_ shortcut: ShortcutInfo, input: String?) async -> ShortcutRunResult {
        let target = shortcut.identifier ?? shortcut.name
        guard !target.hasPrefix("-") else {
            return ShortcutRunResult(ok: false, message: "단축어 식별자를 확인하지 못했습니다.")
        }
        var args = ["run", target]
        var tempURL: URL? = nil
        if let input {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("bbama-shortcut-\(UUID().uuidString).txt")
            do {
                try input.write(to: url, atomically: true, encoding: .utf8)
                tempURL = url
                args += ["--input-path", url.path]
            } catch {
                return ShortcutRunResult(ok: false, message: "단축어 ‘\(shortcut.name)’ 입력 파일을 만들지 못했습니다")
            }
        }
        defer { if let tempURL { try? FileManager.default.removeItem(at: tempURL) } }
        let r = await Self.exec(toolPath, args)
        if r.status == 0 { return ShortcutRunResult(ok: true, message: "단축어 ‘\(shortcut.name)’ 실행 완료") }
        let detail = r.err.isEmpty ? "종료 코드 \(r.status)" : r.err
        return ShortcutRunResult(ok: false, message: "단축어 ‘\(shortcut.name)’ 실패: \(detail)")
    }

    /// Lines are "Name (UUID)" with `--show-identifiers`; plain names are accepted too.
    static func parseList(_ text: String) -> [ShortcutInfo] {
        let uuid = #/^(.*\S)\s+\(([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\)$/#
        return text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            if let m = try? uuid.wholeMatch(in: line) {
                return ShortcutInfo(name: String(m.1), identifier: String(m.2).uppercased())
            }
            return ShortcutInfo(name: line, identifier: nil)
        }
    }

    static func exec(_ path: String, _ args: [String]) async -> (status: Int32, out: String, err: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = args
                let listing = args.first == "list"
                let pipe = Pipe()
                // Only the catalog needs stdout. Never capture a Shortcut's potentially private result.
                process.standardOutput = listing ? pipe : FileHandle.nullDevice
                process.standardError = listing ? FileHandle.nullDevice : pipe
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    let text = String(decoding: data, as: UTF8.self)
                    continuation.resume(returning: (process.terminationStatus, listing ? text : "",
                                                     listing ? "" : text.trimmingCharacters(in: .whitespacesAndNewlines)))
                } catch {
                    continuation.resume(returning: (-1, "", error.localizedDescription))
                }
            }
        }
    }
}
