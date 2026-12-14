import AppKit
import QuickLookUI
import SwiftUI

@MainActor
final class LauncherPanel: NSPanel {
    var onClose: (() -> Void)?

    init<Content: View>(contentView: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = true
        self.hidesOnDeactivate = false

        let hosting = NSHostingView(rootView: contentView)
        hosting.wantsLayer = true
        hosting.layer?.cornerRadius = 18
        hosting.layer?.masksToBounds = true
        self.contentView = hosting
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if !LauncherDragOut.shared.consume(event, in: self) {
            super.sendEvent(event)
        }
    }

    override func resignKey() {
        super.resignKey()
        // A row is being dragged out to another app: stay open until the drop (LauncherDragOut).
        if LauncherDragOut.shared.isActive {
            return
        }
        // Close launcher when user clicks outside (unless Quick Look panel took focus)
        if let ql = QLPreviewPanel.shared(), ql.isVisible {
            return
        }
        hidePanel()
    }

    func showCentered() {
        let screen = NSScreen.main ?? NSScreen.screens.first
        if let frame = screen?.visibleFrame {
            let x = frame.midX - (self.frame.width / 2)
            let y = frame.midY - (self.frame.height / 2) + 80
            self.setFrameOrigin(NSPoint(x: x, y: y))
        }
        EmojiPaste.capturePreviousApp()
        self.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hidePanel() {
        if !LauncherDragOut.shared.isActive { LauncherDragOut.shared.endPress() }
        QuickLookController.shared.closeIfVisible()
        self.orderOut(nil)
        onClose?()
    }
}
