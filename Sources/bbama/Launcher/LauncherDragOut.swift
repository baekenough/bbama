import AppKit
import SwiftUI

/// Dragging a document or app row out of the launcher hands the real file to the drop target
/// (KakaoTalk, Slack, Mail, Finder, ...), the same as dragging it from Finder with ⌥ held: a copy.
///
/// SwiftUI's `onDrag` offers `.move` for file URLs, so a drop on a Finder folder on the same volume
/// would move the original out of its folder. The drag is therefore started through AppKit with a
/// source that only offers `.copy`:
/// - each row reports hover so the panel knows which file is under the mouse;
/// - a local monitor turns a left-button drag of ≥ 4pt that started on such a row into an
///   `NSDraggingSession` (window-background moving is switched off for that press);
/// - while the session runs the launcher stays open even if it loses key status; after a drop the
///   launcher closes, a cancelled drag leaves it open.
@MainActor
final class LauncherDragOut: NSObject, NSDraggingSource {
    static let shared = LauncherDragOut()

    /// True from the moment a row drag starts until the session ends.
    private(set) var isActive = false

    private var hoveredPath: String?
    private var pressEvent: NSEvent?
    private var pressPath: String?
    private var restoreMovable: Bool?
    private var monitor: Any?
    var onDropped: (() -> Void)?

    // MARK: - Pure helpers (unit tested)

    /// Minimum pointer travel before a press on a row becomes a drag (clicks keep working).
    nonisolated static let dragThreshold: CGFloat = 4

    nonisolated static func exceedsThreshold(from start: NSPoint, to current: NSPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= dragThreshold
    }

    /// The file URL to put on the drag pasteboard, or nil when the indexed file no longer exists
    /// (moved or deleted since it was indexed) so nothing misleading is dropped.
    nonisolated static func draggableURL(forPath path: String?, fileManager: FileManager = .default) -> URL? {
        guard let path, !path.isEmpty, fileManager.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Operations offered to drop targets: copy only outside bbama (never move the original), none
    /// inside the launcher (dropping back on it just cancels).
    nonisolated static func operationMask(for context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    /// The launcher closes after a drop that another app accepted.
    nonisolated static func shouldHideAfterDrag(operation: NSDragOperation) -> Bool {
        !operation.isEmpty
    }

    // MARK: - Row hover

    func hoverChanged(path: String?, inside: Bool) {
        if inside {
            hoveredPath = path
        } else if hoveredPath == path {
            hoveredPath = nil
        }
        installMonitorIfNeeded()
    }

    // MARK: - Event monitor

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window as? LauncherPanel else { return event }
        switch event.type {
        case .leftMouseDown:
            endPress()
            guard let path = hoveredPath, Self.draggableURL(forPath: path) != nil else { return event }
            pressEvent = event
            pressPath = path
            // A press on a file row must not start moving the borderless panel instead of the file.
            restoreMovable = window.isMovableByWindowBackground
            window.isMovableByWindowBackground = false
            return event
        case .leftMouseDragged:
            guard !isActive, let press = pressEvent,
                  Self.exceedsThreshold(from: press.locationInWindow, to: event.locationInWindow),
                  let url = Self.draggableURL(forPath: pressPath),
                  let view = window.contentView else { return event }
            startDrag(url: url, press: press, in: view)
            return nil
        case .leftMouseUp:
            if !isActive { endPress() }
            return event
        default:
            return event
        }
    }

    private func startDrag(url: URL, press: NSEvent, in view: NSView) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 48, height: 48)
        let origin = view.convert(press.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: origin.x - 24, y: origin.y - 24, width: 48, height: 48), contents: icon)
        isActive = true
        let session = view.beginDraggingSession(with: [item], event: press, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    private func endPress() {
        if let restoreMovable, let panel = NSApp.windows.first(where: { $0 is LauncherPanel }) {
            panel.isMovableByWindowBackground = restoreMovable
        }
        restoreMovable = nil
        pressEvent = nil
        pressPath = nil
    }

    // MARK: - NSDraggingSource

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        Self.operationMask(for: context)
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        MainActor.assumeIsolated {
            isActive = false
            endPress()
            if Self.shouldHideAfterDrag(operation: operation) {
                onDropped?()
            } else if let panel = NSApp.windows.first(where: { $0 is LauncherPanel && $0.isVisible }), !panel.isKeyWindow {
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }
}

private struct LauncherDragOutModifier: ViewModifier {
    let path: String?
    let state: AppState

    func body(content: Content) -> some View {
        if path != nil {
            content.onHover { inside in
                let source = LauncherDragOut.shared
                source.onDropped = { [weak state] in state?.onRequestHideLauncher?() }
                source.hoverChanged(path: path, inside: inside)
            }
            .onDisappear {
                // A row removed under a resting pointer never reports hover-out.
                LauncherDragOut.shared.hoverChanged(path: path, inside: false)
            }
        } else {
            content
        }
    }
}

extension View {
    /// Lets the row be dragged out of the launcher as the file at `path` (no-op for rows without a file).
    func launcherDragOut(path: String?, state: AppState) -> some View {
        modifier(LauncherDragOutModifier(path: path, state: state))
    }
}
