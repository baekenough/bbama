import AppKit
import Foundation
import SQLite3
import SwiftUI

/// Reads the user's macOS 텍스트 대치 (System Settings → 키보드 → 텍스트 대치). Read-only: the system database is
/// copied to a temporary folder first and never opened in place.
enum TextReplacementReader {
    static var defaultDatabaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/KeyboardServices/TextReplacements.db")
    }

    /// Everything that can be found: the spell checker's list, the global preference, then the database
    /// (the same entry usually shows up in all three, so each shortcut is kept once).
    @MainActor
    static func readAll(databaseURL: URL = defaultDatabaseURL) -> [(shortcut: String, phrase: String)] {
        var pairs: [(shortcut: String, phrase: String)] = []
        let fromChecker = NSSpellChecker.shared.userReplacementsDictionary
        for key in fromChecker.keys.sorted() {
            if let value = fromChecker[key] { pairs.append((key, value)) }
        }
        pairs.append(contentsOf: fromPreferences(UserDefaults.standard.array(forKey: "NSUserDictionaryReplacementItems")))
        pairs.append(contentsOf: fromDatabase(at: databaseURL) ?? [])
        return uniqueByShortcut(pairs)
    }

    static func uniqueByShortcut(_ pairs: [(shortcut: String, phrase: String)]) -> [(shortcut: String, phrase: String)] {
        var seen = Set<String>()
        return pairs.filter { seen.insert($0.shortcut.precomposedStringWithCanonicalMapping).inserted }
    }

    /// `NSUserDictionaryReplacementItems`: `[{on, replace, with}]`; entries switched off are left out.
    static func fromPreferences(_ items: [Any]?) -> [(shortcut: String, phrase: String)] {
        (items ?? []).compactMap { item in
            guard let dict = item as? [String: Any],
                  let shortcut = dict["replace"] as? String, let phrase = dict["with"] as? String else { return nil }
            if let on = dict["on"] as? NSNumber, !on.boolValue { return nil }
            return (shortcut, phrase)
        }
    }

    /// Rows of `ZTEXTREPLACEMENTENTRY` that are not deleted. nil when the file is missing or unreadable.
    static func fromDatabase(at url: URL) -> [(shortcut: String, phrase: String)]? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let dir = fm.temporaryDirectory.appendingPathComponent("bbama-textreplacements-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Recent edits may still sit in the -wal file next to the database, so copy those too.
            for suffix in ["", "-wal", "-shm"] {
                let src = URL(fileURLWithPath: url.path + suffix)
                guard fm.fileExists(atPath: src.path) else { continue }
                try fm.copyItem(at: src, to: dir.appendingPathComponent(url.lastPathComponent + suffix))
            }
        } catch {
            return nil
        }
        var db: OpaquePointer?
        let copy = dir.appendingPathComponent(url.lastPathComponent).path
        guard sqlite3_open_v2(copy, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT ZSHORTCUT, ZPHRASE FROM ZTEXTREPLACEMENTENTRY WHERE IFNULL(ZWASDELETED, 0) = 0 ORDER BY ZTIMESTAMP"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var out: [(shortcut: String, phrase: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let s = sqlite3_column_text(stmt, 0), let p = sqlite3_column_text(stmt, 1) else { continue }
            out.append((String(cString: s), String(cString: p)))
        }
        return out
    }
}

/// Opens Settings → 스니펫 from the launcher.
@MainActor
enum SnippetSettingsOpener {
    /// SwiftUI's settings opener, picked up by a launcher snippet row (macOS 14 ignores the old selector).
    static var openSettingsAction: OpenSettingsAction?
    static let tabTitle = "스니펫"

    static func open() {
        NSApp.activate(ignoringOtherApps: true)
        if let action = openSettingsAction {
            action()
        } else {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
        selectTab(attempt: 0)
    }

    /// The settings window shows its tabs as toolbar items; press the 스니펫 one once the window is up.
    private static func selectTab(attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            MainActor.assumeIsolated {
                for window in NSApp.windows {
                    guard let toolbar = window.toolbar,
                          let item = toolbar.items.first(where: { $0.label == tabTitle }) else { continue }
                    if toolbar.selectedItemIdentifier != item.itemIdentifier, let action = item.action {
                        NSApp.sendAction(action, to: item.target, from: item)
                    }
                    window.makeKeyAndOrderFront(nil)
                    return
                }
                if attempt < 10 { selectTab(attempt: attempt + 1) }
            }
        }
    }
}

/// Invisible helper inside a launcher snippet row that remembers SwiftUI's settings opener.
struct SnippetSettingsOpenerCapture: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { SnippetSettingsOpener.openSettingsAction = openSettings }
    }
}
