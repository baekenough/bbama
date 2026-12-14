import AppKit

/// Full-screen overlay that shows text in a huge font on a dark rounded box ("크게 보기").
/// Any key, a click anywhere, or switching away closes it.
@MainActor
final class LargeTypeController {
    static let shared = LargeTypeController()

    private var panel: LargeTypePanel?

    var isVisible: Bool { panel?.isVisible ?? false }

    func show(_ rawText: String) {
        guard let prepared = LargeTypeText.prepare(rawText) else { return }
        let text = LargeTypeText.readable(prepared)
        close(restoreFocus: false)

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let fitted = LargeTypeLayout.fit(text, in: LargeTypeLayout.textBounds(forScreen: visible))

        let panel = LargeTypePanel(frame: screen.frame)
        panel.onDismiss = { [weak self] in self?.close(restoreFocus: true) }
        let root = LargeTypeBackdrop(frame: NSRect(origin: .zero, size: screen.frame.size))
        root.onClick = { [weak self] in self?.close(restoreFocus: true) }

        let pad = LargeTypeLayout.padding
        let boxSize = NSSize(width: fitted.textSize.width + pad * 2, height: fitted.textSize.height + pad * 2)
        // Center on the visible frame (below the menu bar), in the panel's coordinates.
        let center = NSPoint(x: visible.midX - screen.frame.minX, y: visible.midY - screen.frame.minY)
        let box = NSView(frame: NSRect(x: center.x - boxSize.width / 2, y: center.y - boxSize.height / 2,
                                       width: boxSize.width, height: boxSize.height))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        box.layer?.cornerRadius = 28
        box.setAccessibilityLabel(text)

        let label = NSTextField(labelWithAttributedString: LargeTypeLayout.attributed(text, fontSize: fitted.fontSize))
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.isSelectable = false
        label.frame = NSRect(x: pad - 2, y: pad, width: fitted.textSize.width + 4, height: fitted.textSize.height)
        box.addSubview(label)
        root.addSubview(box)
        panel.contentView = root

        self.panel = panel
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
    }

    func close(restoreFocus: Bool) {
        guard let panel else { return }
        self.panel = nil
        panel.onDismiss = nil
        panel.orderOut(nil)
        // Hand focus back to the app the user was in, unless a bbama window (e.g. Settings) is still open.
        if restoreFocus, !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) {
            NSApp.hide(nil)
        }
    }
}

final class LargeTypePanel: NSPanel {
    var onDismiss: (() -> Void)?

    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) { onDismiss?() }
    override func cancelOperation(_ sender: Any?) { onDismiss?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        onDismiss?()
        return true
    }
    override func resignKey() {
        super.resignKey()
        onDismiss?()
    }
}

/// Transparent full-screen view: a click anywhere closes the overlay.
final class LargeTypeBackdrop: NSView {
    var onClick: (() -> Void)?
    // The box and label are decoration: every click lands here.
    override func hitTest(_ point: NSPoint) -> NSView? { self }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func rightMouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
