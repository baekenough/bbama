import AppKit
import SwiftUI

/// "외 N곳" capsule shown at the right of a collapsed document row.
struct DuplicateCopiesBadge: View {
    let row: LauncherRow
    let isSelected: Bool
    @ObservedObject private var store = DuplicateCopiesStore.shared

    var body: some View {
        if case .instant(.document(let docId, _, let filename, _, _, _, _, _, _)) = row {
            let copies = store.copies(for: docId)
            if !copies.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "square.on.square")
                        .font(.system(size: 9, weight: .semibold))
                    Text(DuplicateCopies.badgeText(count: store.count(for: docId)))
                        .font(.system(size: 10, weight: .medium))
                    if isSelected {
                        Text("⌥↩")
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06))
                .clipShape(Capsule())
                .help(DuplicateCopies.tooltip(shownFilename: filename, copies: copies, total: store.count(for: docId)))
            }
        }
    }
}

/// Settings → 일반: on/off for collapsing identical copies.
struct DuplicateCollapseSettingsSection: View {
    @Binding var settings: BbamaSettings

    var body: some View {
        Section("검색 결과") {
            Toggle("같은 파일은 한 줄로 묶기", isOn: $settings.collapseDuplicates)
            Text("내용이 똑같은 파일(다운로드·바탕화면 복사본, ‘파일 (1)’ 등)은 한 줄만 보이고 「외 N곳」으로 표시돼요. ⌥↩로 다른 위치를 골라 열 수 있어요. 클라우드의 온라인 전용 파일은 묶지 않아요.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Target object for the "other locations" menu items.
@MainActor
private final class DuplicateMenuTarget: NSObject {
    var chosen: (DuplicateCopyDTO, Bool)?

    @objc func pick(_ sender: NSMenuItem) {
        guard let copy = sender.representedObject as? DuplicateCopyBox else { return }
        chosen = (copy.copy, false)
    }

    @objc func reveal(_ sender: NSMenuItem) {
        guard let copy = sender.representedObject as? DuplicateCopyBox else { return }
        chosen = (copy.copy, true)
    }
}

private final class DuplicateCopyBox: NSObject {
    let copy: DuplicateCopyDTO
    init(_ copy: DuplicateCopyDTO) { self.copy = copy }
}

extension AppState {
    /// ⌥↩ on a collapsed row: pop up every location of the file; ↩ opens, ⌥ shows the alternate
    /// "Finder에서 보기" item. Returns false when the selected row has no other copies.
    @discardableResult
    func showDuplicateCopiesMenu() -> Bool {
        guard rows.indices.contains(selectedIndex),
              case .instant(.document(let docId, let path, let filename, let folderPath, _, let mtime, _, _, _)) = rows[selectedIndex]
        else { return false }
        let copies = DuplicateCopiesStore.shared.copies(for: docId)
        guard !copies.isEmpty else { return false }

        let entries = DuplicateCopies.menuEntries(
            shown: (docId, path, filename, folderPath, mtime), copies: copies
        )
        let target = DuplicateMenuTarget()
        let menu = NSMenu(title: "다른 위치")
        menu.autoenablesItems = false
        let header = NSMenuItem(title: "같은 내용 \(entries.count.groupedString)곳 · ⌥ 누르면 Finder에서 보기", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for (i, entry) in entries.enumerated() {
            let label = DuplicateCopies.locationLabel(entry, shownFilename: filename)
            let date = DuplicateCopies.dateLabel(entry.mtime)
            let open = NSMenuItem(title: "\(label)  —  \(date)", action: #selector(DuplicateMenuTarget.pick(_:)), keyEquivalent: "")
            open.target = target
            open.representedObject = DuplicateCopyBox(entry)
            open.state = i == 0 ? .on : .off
            open.toolTip = entry.path
            menu.addItem(open)

            let reveal = NSMenuItem(title: "Finder에서 보기: \(label)", action: #selector(DuplicateMenuTarget.reveal(_:)), keyEquivalent: "")
            reveal.target = target
            reveal.representedObject = DuplicateCopyBox(entry)
            reveal.isAlternate = true
            reveal.keyEquivalentModifierMask = .option
            menu.addItem(reveal)
        }

        guard let view = NSApp.keyWindow?.contentView else { return false }
        let y: CGFloat = view.isFlipped ? 64 : view.bounds.height - 64
        // Pre-select the first location so ↓/↩ work immediately.
        menu.popUp(positioning: menu.items.count > 1 ? menu.items[1] : nil, at: NSPoint(x: 48, y: y), in: view)

        if let (copy, reveal) = target.chosen {
            let url = URL(fileURLWithPath: copy.path)
            if reveal {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                NSWorkspace.shared.open(url)
            }
            if let core {
                let id = copy.doc_id
                Task { try? await core.recordOpen(docId: id) }
            }
            onRequestHideLauncher?()
        }
        return true
    }
}
