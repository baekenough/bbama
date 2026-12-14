import AppKit
import SwiftUI

// MARK: - Launcher commands
//
// A small extension point for launcher rows that *do* something instead of opening a file:
// system commands (잠금, 잠자기, 꺼내기 …), quitting a running app, running a Shortcut.
//
// A feature plugs in by declaring an `@objc(<name>)` NSObject subclass that conforms to
// `LauncherCommandProvider` and listing `<name>` in `LauncherCommandRegistry.providerClassNames`.
// Names whose class is not part of the build are skipped, so each feature can ship on its own.

/// One actionable launcher row.
struct LauncherCommand: Identifiable {
    enum Icon {
        /// SF Symbol name.
        case symbol(String)
        /// Finder icon of a file, app bundle or volume at this path.
        case file(String)
    }

    enum Tint {
        case gray, blue, orange, red, purple, green, indigo, teal

        var color: Color {
            switch self {
            case .gray: return .secondary
            case .blue: return .blue
            case .orange: return .orange
            case .red: return .red
            case .purple: return .purple
            case .green: return .green
            case .indigo: return .indigo
            case .teal: return .teal
            }
        }
    }

    /// ⌥↩ variant of a command (e.g. 강제 종료).
    struct Alternate {
        /// Shown in the row while it is selected, e.g. "⌥↩ 강제 종료".
        var hint: String
        /// Non-nil: needs a second ⌥↩ (shown as status text) before it runs.
        var confirmText: String?
        let perform: @MainActor (LauncherCommandContext) -> Void
    }

    /// Stable across rebuilds of the same query (used for selection and the confirm step).
    let id: String
    /// Section header in the result list, e.g. "시스템 명령".
    var section: String
    var title: String
    var subtitle: String
    var icon: Icon
    var tint: Tint = .gray
    /// Short capsule at the right, e.g. "명령".
    var badge: String
    /// Non-nil: the first ↩ only arms the row (this text is shown); a second ↩ within 5 seconds runs it.
    var confirmText: String? = nil
    var alternate: Alternate? = nil
    let perform: @MainActor (LauncherCommandContext) -> Void
}

/// What a running command may do with the launcher.
@MainActor
struct LauncherCommandContext {
    let query: String
    let log: (_ message: String, _ isError: Bool) -> Void
    /// One-line status under the search field (visible while the launcher stays open).
    let setStatus: (String) -> Void
    let hideLauncher: () -> Void
    /// Re-run the current query (e.g. after quitting an app, so the list updates).
    let refresh: () -> Void
}

enum LauncherCommandPlacement {
    /// Above local results (after explicit AI results and the web-search row), like the calculator.
    case top
    /// Below local results, just before the "AI로 찾기" row, so Enter keeps opening the best document.
    case beforeAITrigger
}

struct LauncherCommandGroup {
    var commands: [LauncherCommand]
    var placement: LauncherCommandPlacement
}

/// On/off switch shown in Settings → 일반 → 런처 명령. Stored in `BbamaSettings.launcherCommands[key]`.
struct LauncherCommandToggle: Identifiable {
    let key: String
    let title: String
    let help: String
    let defaultValue: Bool
    var id: String { key }
}

@MainActor
struct LauncherCommandEnvironment {
    /// `BbamaSettings.launcherCommands` (only keys the user changed).
    var toggleValues: [String: Bool]
    /// Re-run the current query later (for providers that load data in the background).
    var refreshQuery: () -> Void = {}

    func isOn(_ toggle: LauncherCommandToggle) -> Bool {
        toggleValues[toggle.key] ?? toggle.defaultValue
    }
}

@MainActor
protocol LauncherCommandProvider: AnyObject {
    static var toggles: [LauncherCommandToggle] { get }
    /// Called on every query change with the trimmed query. Must be cheap and never block.
    static func commandGroups(for query: String, env: LauncherCommandEnvironment) -> [LauncherCommandGroup]
}

enum LauncherCommandRegistry {
    /// `@objc` names of the provider classes. Missing ones are skipped.
    static let providerClassNames = [
        "BbamaSystemCommands",
        "BbamaRunningApps",
        "BbamaAppleShortcuts",
    ]

    /// Tests can replace the provider list.
    @MainActor static var override: [any LauncherCommandProvider.Type]? = nil

    @MainActor static var providers: [any LauncherCommandProvider.Type] {
        if let override { return override }
        if let cached { return cached }
        let found = providerClassNames.compactMap { NSClassFromString($0) as? any LauncherCommandProvider.Type }
        cached = found
        return found
    }

    @MainActor private static var cached: [any LauncherCommandProvider.Type]? = nil

    @MainActor static var toggles: [LauncherCommandToggle] {
        providers.flatMap { $0.toggles }
    }
}

/// Where command rows go in the result list.
enum LauncherCommandPlacing {
    /// `late` rows go right before the AI-trigger row (or at the end); `top` rows go after the leading rows
    /// that must stay first (explicit AI results, the web-search row).
    static func place<Row>(
        _ rows: [Row],
        top: [Row],
        late: [Row],
        isAITrigger: (Row) -> Bool,
        staysAboveTop: (Row) -> Bool
    ) -> [Row] {
        guard !top.isEmpty || !late.isEmpty else { return rows }
        var out = rows
        if !late.isEmpty {
            out.insert(contentsOf: late, at: out.firstIndex(where: isAITrigger) ?? out.count)
        }
        if !top.isEmpty {
            out.insert(contentsOf: top, at: out.firstIndex { !staysAboveTop($0) } ?? out.count)
        }
        return out
    }
}

// MARK: - Confirm step

/// Two-step ↩ for commands that are hard to undo (재시작, 휴지통 비우기, 강제 종료 …).
@MainActor
final class LauncherCommandArming: ObservableObject {
    static let shared = LauncherCommandArming()

    struct Armed: Equatable {
        let id: String
        let alternate: Bool
        let query: String
        let at: Date
    }

    static let window: TimeInterval = 5

    @Published private(set) var armed: Armed? = nil

    /// True when this ↩ should run the command: the same row, variant and query was armed less than
    /// `window` seconds ago. Otherwise arms it and returns false.
    func shouldRun(id: String, alternate: Bool, query: String, now: Date = Date()) -> Bool {
        if let armed, armed.id == id, armed.alternate == alternate, armed.query == query,
           now.timeIntervalSince(armed.at) <= Self.window, now >= armed.at {
            self.armed = nil
            return true
        }
        armed = Armed(id: id, alternate: alternate, query: query, at: now)
        return false
    }

    func isArmed(_ id: String, now: Date = Date()) -> Bool {
        guard let armed, armed.id == id else { return false }
        return now.timeIntervalSince(armed.at) <= Self.window
    }

    func reset() { armed = nil }
}

// MARK: - Matching

/// Korean-aware name matching for command names ("잠금", "ㅈㄱ", "lock").
enum LauncherCommandMatcher {
    enum Strength: Int, Comparable {
        case contains = 1, choseong = 2, prefix = 3, exact = 4
        static func < (a: Strength, b: Strength) -> Bool { a.rawValue < b.rawValue }
    }

    private static let choseongTable: [Character] = Array("ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ")

    /// NFC, lower-cased, without whitespace.
    static func normalize(_ s: String) -> String {
        String(s.precomposedStringWithCanonicalMapping.lowercased().filter { !$0.isWhitespace })
    }

    static func choseong(_ s: String) -> String {
        String(s.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            if (0xAC00...0xD7A3).contains(v) {
                return choseongTable[Int((v - 0xAC00) / 588)]
            }
            return Character(scalar)
        })
    }

    static func isChoseongOnly(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { (0x3131...0x314E).contains($0.value) }
    }

    /// Best match of `query` against any of `names`. Partial matches need at least 2 characters.
    static func match(_ query: String, names: [String]) -> Strength? {
        let q = normalize(query)
        guard !q.isEmpty else { return nil }
        var best: Strength? = nil
        for name in names {
            let n = normalize(name)
            var s: Strength? = nil
            if n == q {
                s = .exact
            } else if q.count >= 2 && n.hasPrefix(q) {
                s = .prefix
            } else if q.count >= 2 && isChoseongOnly(q) && choseong(n).hasPrefix(q) {
                s = .choseong
            } else if q.count >= 2 && n.contains(q) {
                s = .contains
            }
            if let s, s > (best ?? .contains) || best == nil { best = s }
        }
        return best
    }
}

// MARK: - Row views

enum LauncherCommandRowViews {
    @ViewBuilder
    static func icon(_ command: LauncherCommand, fileIcon: (String) -> NSImage) -> some View {
        switch command.icon {
        case .file(let path):
            Image(nsImage: fileIcon(path))
                .resizable()
                .frame(width: 30, height: 30)
        case .symbol(let name):
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(command.tint.color.opacity(0.16))
                    .frame(width: 30, height: 30)
                Image(systemName: name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(command.tint.color)
            }
        }
    }

    static func title(_ command: LauncherCommand) -> some View {
        Text(command.title)
            .font(.system(size: 13.5, weight: .medium))
            .lineLimit(1)
    }

    static func badge(_ command: LauncherCommand) -> some View {
        Text(command.badge)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(command.tint == .gray ? Color.secondary : command.tint.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background((command.tint == .gray ? Color.primary : command.tint.color).opacity(0.10))
            .clipShape(Capsule())
    }
}

/// Second line of a command row; turns into the confirm prompt while the row is armed.
struct LauncherCommandDetailLine: View {
    let command: LauncherCommand
    let isSelected: Bool
    @ObservedObject private var arming = LauncherCommandArming.shared

    init(command: LauncherCommand, isSelected: Bool) {
        self.command = command
        self.isSelected = isSelected
    }

    var body: some View {
        HStack(spacing: 5) {
            if arming.isArmed(command.id), let armed = arming.armed {
                let text = armed.alternate ? command.alternate?.confirmText : command.confirmText
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.orange)
                Text(text ?? "한 번 더 ↩를 누르면 실행합니다")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else {
                Text(command.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if isSelected, let alternate = command.alternate {
                    Text("· \(alternate.hint)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
    }
}

// MARK: - Settings

/// Settings → 일반 → 런처 명령: one switch per toggle that the built-in providers declare.
struct LauncherCommandSettingsSection: View {
    @Binding var settings: BbamaSettings

    var body: some View {
        let toggles = LauncherCommandRegistry.toggles
        if !toggles.isEmpty {
            Section("런처 명령") {
                ForEach(toggles) { toggle in
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(toggle.title, isOn: Binding(
                            get: { settings.launcherCommands[toggle.key] ?? toggle.defaultValue },
                            set: { settings.launcherCommands[toggle.key] = $0 }
                        ))
                        Text(toggle.help)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
