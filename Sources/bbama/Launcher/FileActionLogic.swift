import AppKit

/// What the ⌘K action menu acts on: the file behind the selected launcher row.
struct FileActionTarget: Equatable {
    let path: String
    let isApp: Bool

    var url: URL { URL(fileURLWithPath: path) }
    // A path may be replaced after opening the menu. Check again before modifying it.
    var canModify: Bool {
        guard !isApp, let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        return attributes[.type] as? FileAttributeType == .typeRegular
    }

    var displayName: String { (path as NSString).lastPathComponent }
}

enum FileAction: String, CaseIterable, Identifiable {
    case open, openWith, reveal, copyFile, copyPath, rename, trash, share
    /// Shows the file name in huge type (⌘L does the same from the list).
    case largeType

    var id: String { rawValue }

    var title: String {
        switch self {
        case .open: "열기"
        case .openWith: "다른 앱으로 열기…"
        case .reveal: "Finder에서 보기"
        case .copyFile: "파일 복사"
        case .copyPath: "경로 복사"
        case .largeType: "크게 보기"
        case .rename: "이름 바꾸기…"
        case .trash: "휴지통으로 이동"
        case .share: "공유…"
        }
    }

    /// Short explanation shown under the title.
    var detail: String {
        switch self {
        case .open: "기본 앱으로 엽니다"
        case .openWith: "이 파일을 열 수 있는 앱 목록"
        case .reveal: "Finder에서 파일을 선택해 보여줍니다"
        case .copyFile: "카카오톡·슬랙·Finder에 ⌘V로 붙여넣기"
        case .copyPath: "전체 경로를 텍스트로 복사"
        case .largeType: "파일 이름을 화면 가득 크게 (⌘L)"
        case .rename: "확장자는 그대로 둡니다"
        case .trash: "한 번 더 ↩를 눌러야 이동합니다"
        case .share: "AirDrop, 메일, 메시지 등"
        }
    }

    var symbol: String {
        switch self {
        case .open: "arrow.up.forward.app"
        case .openWith: "square.grid.2x2"
        case .reveal: "folder"
        case .copyFile: "doc.on.doc"
        case .copyPath: "link"
        case .largeType: "textformat.size"
        case .rename: "pencil"
        case .trash: "trash"
        case .share: "square.and.arrow.up"
        }
    }

    /// Actions offered for a target. Apps, folders and links are launched, revealed or have their path copied only:
    /// renaming or trashing an application bundle from a launcher is too easy to do by accident.
    /// A document that no longer exists on disk only offers its path.
    static func actions(for target: FileActionTarget, fileExists: Bool) -> [FileAction] {
        guard fileExists else { return [.copyPath, .largeType] }
        if !target.canModify { return [.open, .reveal, .copyPath, .largeType] }
        return [.open, .openWith, .reveal, .copyFile, .copyPath, .largeType, .rename, .trash, .share]
    }
}

/// Rename rules for the inline rename field. The field edits the name without the extension; the
/// original extension is always kept.
enum FileRename {
    enum Outcome: Equatable {
        case rename(to: URL)
        case unchanged
        case invalid(String)
    }

    /// Splits "보고서.final.pdf" into ("보고서.final", "pdf"); names without extension or dotfiles keep it all.
    static func split(_ filename: String) -> (base: String, ext: String) {
        let ns = filename as NSString
        let ext = ns.pathExtension
        guard !ext.isEmpty, filename.count > ext.count + 1 else { return (filename, "") }
        return (ns.deletingPathExtension, ext)
    }

    static func validate(newBase raw: String, original: URL, fileManager: FileManager = .default) -> Outcome {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let (oldBase, ext) = split(original.lastPathComponent)
        if base.isEmpty { return .invalid("이름을 입력하세요") }
        if base == oldBase { return .unchanged }
        if base.contains("/") || base.contains(":") { return .invalid("이름에 / 또는 : 은 쓸 수 없습니다") }
        if base.hasPrefix(".") { return .invalid("마침표(.)로 시작하면 숨김 파일이 됩니다") }
        let newName = ext.isEmpty ? base : "\(base).\(ext)"
        if newName.utf8.count > 255 { return .invalid("이름이 너무 깁니다") }
        let dest = original.deletingLastPathComponent().appendingPathComponent(newName)
        // Case-only renames ("a.pdf" -> "A.pdf") hit the same file on a case-insensitive volume.
        let sameFile = dest.path.precomposedStringWithCanonicalMapping.lowercased()
            == original.path.precomposedStringWithCanonicalMapping.lowercased()
        if !sameFile && fileManager.fileExists(atPath: dest.path) {
            return .invalid("같은 이름의 파일이 이미 있습니다")
        }
        return .rename(to: dest)
    }
}

/// Puts a file (not its path) on the pasteboard, the way Finder's ⌘C does, so ⌘V in KakaoTalk,
/// Slack, Mail or a Finder window pastes the file itself.
enum FileClipboard {
    static func item(for url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        // Text fields paste the file name, like Finder.
        item.setString(url.lastPathComponent, forType: .string)
        return item
    }

    @discardableResult
    static func copy(_ url: URL, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.writeObjects([item(for: url)])
    }
}

/// Apps that can open a file: the default app first, then the rest by name, without duplicates.
enum OpenWithApps {
    struct App: Equatable, Identifiable {
        let url: URL
        let name: String
        let isDefault: Bool
        var id: String { url.path }
    }

    static func list(candidates: [URL], defaultApp: URL?, limit: Int = 20) -> [App] {
        var seen = Set<String>()
        var result: [App] = []
        func name(_ u: URL) -> String {
            let n = FileManager.default.displayName(atPath: u.path)
            return n.hasSuffix(".app") ? String(n.dropLast(4)) : n
        }
        if let d = defaultApp {
            seen.insert(d.standardizedFileURL.path)
            result.append(App(url: d, name: name(d), isDefault: true))
        }
        let rest = candidates
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
            .map { App(url: $0, name: name($0), isDefault: false) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        result.append(contentsOf: rest)
        return Array(result.prefix(limit))
    }
}

/// Keyboard rules for opening the menu from the search field.
enum FileActionKeys {
    static let kKey: UInt16 = 40
    static let rightArrow: UInt16 = 124

    /// ⌘K always opens (and closes) the menu.
    static func isMenuToggle(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        keyCode == kKey && flags.intersection([.command, .shift, .option, .control]) == .command
    }

    /// → opens the menu only when it would not move the caret: no modifiers, caret at the very end,
    /// no selection and no Korean IME composition in progress.
    static func rightArrowOpensMenu(keyCode: UInt16, flags: NSEvent.ModifierFlags,
                                    selection: NSRange, textLength: Int, hasMarkedText: Bool) -> Bool {
        guard keyCode == rightArrow,
              flags.intersection([.command, .shift, .option, .control]).isEmpty,
              !hasMarkedText else { return false }
        return selection.length == 0 && selection.location == textLength
    }
}
