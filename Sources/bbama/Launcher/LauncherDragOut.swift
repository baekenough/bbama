import AppKit
import SwiftUI

/// SwiftUI's default file drag may offer a move on the same volume. Use an AppKit
/// source to offer only copies and keep the launcher open through cancellation.
@MainActor
final class LauncherDragOut: NSObject, NSDraggingSource {
    static let shared = LauncherDragOut()
    private(set) var isActive = false

    private let rows = NSHashTable<LauncherDragRow>.weakObjects()
    private weak var pressWindow: LauncherPanel?
    private weak var pressRow: LauncherDragRow?
    private var pressEvent: NSEvent?
    private var pressPath: String?
    private var restoreMovable: Bool?

    nonisolated static let dragThreshold: CGFloat = 4

    nonisolated static func exceedsThreshold(from start: NSPoint, to current: NSPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= dragThreshold
    }

    nonisolated static func draggableURL(forPath path: String?, fileManager: FileManager = .default) -> URL? {
        guard let path, !path.isEmpty, fileManager.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    nonisolated static func operationMask(for context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    nonisolated static func shouldHideAfterDrag(operation: NSDragOperation) -> Bool {
        operation.contains(.copy)
    }

    func register(_ row: LauncherDragRow) {
        rows.add(row)
    }

    /// A hover event can be stale or missing when the panel opens or results change.
    /// Resolve the actual visible row in this window at mouse-down time.
    func row(at point: NSPoint, in window: NSWindow) -> LauncherDragRow? {
        var match: LauncherDragRow?
        for row in rows.allObjects where row.window === window && !row.isHiddenOrHasHiddenAncestor {
            guard row.visibleRect.contains(row.convert(point, from: nil)) else { continue }
            // During animations two rows can overlap. Don't guess which file to send.
            guard match == nil else { return nil }
            match = row
        }
        return match
    }

    /// Return true only for the gesture that starts a native file drag.
    func consume(_ event: NSEvent, in window: LauncherPanel) -> Bool {
        guard !isActive else { return false }
        switch event.type {
        case .leftMouseDown:
            endPress()
            guard let row = row(at: event.locationInWindow, in: window),
                  let path = row.path, Self.draggableURL(forPath: path) != nil else { return false }
            pressWindow = window
            pressRow = row
            pressEvent = event
            pressPath = path
            restoreMovable = window.isMovableByWindowBackground
            window.isMovableByWindowBackground = false
        case .leftMouseDragged:
            guard pressWindow === window, let press = pressEvent,
                  Self.exceedsThreshold(from: press.locationInWindow, to: event.locationInWindow) else { return false }
            guard let pressRow, pressRow.path == pressPath,
                  row(at: press.locationInWindow, in: window) === pressRow,
                  let url = Self.draggableURL(forPath: pressPath),
                  let view = window.contentView else {
                endPress()
                return false
            }
            startDrag(url: url, press: press, in: view)
            return true
        case .leftMouseUp:
            endPress()
        default: break
        }
        return false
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

    func endPress() {
        if let restoreMovable { pressWindow?.isMovableByWindowBackground = restoreMovable }
        restoreMovable = nil
        pressWindow = nil
        pressRow = nil
        pressEvent = nil
        pressPath = nil
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        Self.operationMask(for: context)
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        MainActor.assumeIsolated {
            let panel = pressWindow
            isActive = false
            endPress()
            guard let panel, panel.isVisible else { return }
            if Self.shouldHideAfterDrag(operation: operation) {
                panel.hidePanel()
            } else if !panel.isKeyWindow {
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }
}

/// A background geometry marker. It never intercepts clicks or scrolling.
final class LauncherDragRow: NSView {
    var path: String?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { LauncherDragOut.shared.register(self) }
    }
}

private struct DragRowMarker: NSViewRepresentable {
    let path: String?
    func makeNSView(context: Context) -> LauncherDragRow { LauncherDragRow() }
    func updateNSView(_ view: LauncherDragRow, context: Context) { view.path = path }
}

extension View {
    func launcherDragOut(path: String?) -> some View {
        background(DragRowMarker(path: path).allowsHitTesting(false))
    }
}
