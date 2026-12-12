import AppKit
import ApplicationServices
import Carbon
import Foundation

/// Detects an Alfred-style double tap of one modifier key (press and release it alone, twice, quickly).
/// Pure state machine so it can be fed from NSEvent monitors and tested without a UI.
struct DoubleTapDetector {
    /// Modifier being watched. `[]` means "whichever single modifier is tapped" (used by the recorder).
    var target: NSEvent.ModifierFlags
    /// Max time a single tap may be held down.
    var maxHold: TimeInterval = 0.35
    /// Max time between the first and second tap releases.
    var maxGap: TimeInterval = 0.45

    private var downFlag: NSEvent.ModifierFlags = []
    private var downAt: TimeInterval?
    private var interrupted = false
    private var lastTapFlag: NSEvent.ModifierFlags = []
    private var lastTapAt: TimeInterval?
    /// Set once two modifiers were held together (e.g. ⌘⇧). A tap can only start again after every
    /// modifier is released, so letting go of ⇧ first and then ⌘ is not counted as a ⌘ tap.
    private var chorded = false

    static let watchedFlags: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    init(target: NSEvent.ModifierFlags) {
        self.target = target
    }

    /// Feed a flagsChanged event. Returns the modifier that was double-tapped, or nil.
    mutating func flagsChanged(_ rawFlags: NSEvent.ModifierFlags, at time: TimeInterval) -> NSEvent.ModifierFlags? {
        let flags = rawFlags.intersection(Self.watchedFlags)
        if flags.isEmpty {
            // Released: count it as a tap if exactly one modifier was held, briefly, with no key in between.
            if chorded {
                chorded = false
                downAt = nil
                downFlag = []
                return nil
            }
            guard let pressedAt = downAt else { return nil }
            let flag = downFlag
            downAt = nil
            downFlag = []
            if interrupted || time - pressedAt > maxHold {
                lastTapAt = nil
                return nil
            }
            if let previous = lastTapAt, lastTapFlag == flag, time - previous <= maxGap {
                lastTapAt = nil
                return flag
            }
            lastTapAt = time
            lastTapFlag = flag
            return nil
        }
        if !chorded, Self.isSingleModifier(flags), target.isEmpty || flags == target, downAt == nil {
            downFlag = flags
            downAt = time
            interrupted = false
            return nil
        }
        // A second modifier joined (e.g. ⌘⇧), or another modifier was pressed: not a plain tap,
        // and nothing counts until all modifiers are up again.
        downAt = nil
        downFlag = []
        lastTapAt = nil
        chorded = true
        return nil
    }

    /// Any normal key press cancels the pending tap (so ⌘C ⌘V never counts as ⌘ ⌘).
    mutating func keyDown() {
        interrupted = true
        lastTapAt = nil
    }

    static func isSingleModifier(_ flags: NSEvent.ModifierFlags) -> Bool {
        [NSEvent.ModifierFlags.command, .option, .control, .shift].contains(flags)
    }
}

/// How the launcher hotkey is registered, and what can (and cannot) be detected about conflicts.
///
/// `RegisterEventHotKey` with options 0 succeeds even when another process already registered the
/// same combination, so it cannot detect conflicts. Registering with `kEventHotKeyExclusive` fails
/// with `eventHotKeyExistsErr` only when the combination is held *exclusively* by someone else
/// (this includes Spotlight's ⌘Space). A non-exclusive registration by another app cannot be
/// detected through the public API at all.
///
/// So: try exclusive first. If that reports a conflict, still register normally (the shortcut may
/// work once the other app releases it) and report `conflictStatus` so the UI can warn.
enum HotkeyConflictCheck {
    struct Outcome: Equatable {
        var status: OSStatus
        /// Whether a hotkey is now registered (exclusive or normal).
        var registered: Bool
        /// Whether the registered hotkey holds the combination exclusively.
        var exclusive: Bool
    }

    static let exclusiveOptions = OptionBits(kEventHotKeyExclusive)
    /// Reported when the combination is already held exclusively by someone else.
    static let conflictStatus: OSStatus = OSStatus(eventHotKeyExistsErr)

    /// `attempt(options)` performs the registration with the given options and returns its status.
    static func register(releaseProbe: () -> OSStatus, _ attempt: (OptionBits) -> OSStatus) -> Outcome {
        let exclusive = attempt(exclusiveOptions)
        if exclusive == noErr {
            // Keep exclusive ownership only for the probe, never for normal use.
            let released = releaseProbe()
            guard released == noErr else {
                return Outcome(status: released, registered: true, exclusive: true)
            }
            let normal = attempt(0)
            return Outcome(status: normal, registered: normal == noErr, exclusive: false)
        }
        guard exclusive == OSStatus(eventHotKeyExistsErr) else {
            return Outcome(status: exclusive, registered: false, exclusive: false)
        }
        let normal = attempt(0)
        return Outcome(status: normal == noErr ? conflictStatus : normal, registered: normal == noErr, exclusive: false)
    }
}

@MainActor
final class HotkeyManager {
    nonisolated(unsafe) private var hotKeyRef: EventHotKeyRef?
    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?
    nonisolated(unsafe) private var globalMonitor: Any?
    nonisolated(unsafe) private var localMonitor: Any?
    private var detector: DoubleTapDetector?

    /// Returned by `register` for a double-tap shortcut while bbama lacks Accessibility permission.
    static let accessibilityRequiredStatus: OSStatus = -25211 // kAXErrorAPIDisabled

    private static weak var sharedInstance: HotkeyManager?

    /// Returned by `register` when the hotkey was registered but the combination is already taken
    /// exclusively (for example ⌘Space by Spotlight), so bbama will most likely not receive it.
    nonisolated static let conflictStatus: OSStatus = HotkeyConflictCheck.conflictStatus

    /// Registers `shortcut` as the global launcher hotkey.
    /// Returns the Carbon status: `noErr` on success, `conflictStatus` when the combination is already
    /// registered exclusively elsewhere (see `HotkeyConflictCheck`), or another Carbon error.
    @discardableResult
    func register(shortcut: HotkeyShortcut, onTrigger: @escaping () -> Void) -> OSStatus {
        unregister()
        self.onTrigger = onTrigger
        Self.sharedInstance = self

        if shortcut.isDoubleTap {
            return registerDoubleTap(shortcut)
        }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, _, _ in
            Task { @MainActor in
                HotkeyManager.sharedInstance?.onTrigger?()
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x4242_4D41), id: 1) // 'BBMA'
        let outcome = HotkeyConflictCheck.register(releaseProbe: {
            guard let ref = hotKeyRef else { return OSStatus(paramErr) }
            let result = UnregisterEventHotKey(ref)
            if result == noErr { hotKeyRef = nil }
            return result
        }) { options in
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                shortcut.keyCode,
                shortcut.carbonModifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                options,
                &ref
            )
            if status == noErr { hotKeyRef = ref }
            return status
        }
        if outcome.registered == false {
            hotKeyRef = nil
        }
        return outcome.status
    }

    /// Double-tap shortcuts cannot be Carbon hotkeys, so watch modifier changes with NSEvent monitors.
    /// The global monitor only receives key events once bbama is trusted for Accessibility.
    private func registerDoubleTap(_ shortcut: HotkeyShortcut) -> OSStatus {
        detector = DoubleTapDetector(target: shortcut.doubleTapFlag)
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            MainActor.assumeIsolated {
                HotkeyManager.sharedInstance?.handleDoubleTapEvent(event)
            }
        }
        // Also watch while bbama's own windows are focused (global monitors skip those events).
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            MainActor.assumeIsolated {
                HotkeyManager.sharedInstance?.handleDoubleTapEvent(event)
            }
            return event
        }
        return Self.isAccessibilityTrusted(prompt: false) ? noErr : Self.accessibilityRequiredStatus
    }

    private func handleDoubleTapEvent(_ event: NSEvent) {
        guard detector != nil else { return }
        if event.type != .flagsChanged {
            detector?.keyDown()
            return
        }
        if detector?.flagsChanged(event.modifierFlags, at: event.timestamp) != nil {
            onTrigger?()
        }
    }

    static func isAccessibilityTrusted(prompt: Bool) -> Bool {
        let key = "AXTrustedCheckOptionPrompt" // kAXTrustedCheckOptionPrompt (a non-Sendable global in Swift 6)
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    func unregister() {
        detector = nil
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    deinit {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }
}
