import AppKit
import SwiftUI

/// Records a key combination for the global launcher hotkey (Alfred/Raycast style):
/// click the field, press the combination (or double-tap a modifier such as ⌘ ⌘), and it is captured. ⎋ cancels.
@MainActor
final class HotkeyRecorderModel: ObservableObject {
    @Published private(set) var isRecording = false
    @Published var hint: String? = nil

    /// Called with `true` when recording starts and `false` when it ends, so the app can
    /// release the current global hotkey while the user is pressing keys.
    var onRecordingChanged: ((Bool) -> Void)?

    private var monitor: Any?
    /// After a key combination is captured, swallows the auto-repeat keyDowns of the still-held key
    /// (otherwise holding ⌘W would close the settings window right after recording it).
    private var repeatDrainMonitor: Any?
    private var resignObservers: [NSObjectProtocol] = []
    private var tapDetector = DoubleTapDetector(target: [])
    private var onCapture: ((HotkeyShortcut) -> Void)?

    /// `window` is the settings window: recording is cancelled when it stops being the key window,
    /// and when bbama stops being the active app, so the launcher hotkey is never left unregistered.
    func start(window: NSWindow? = nil, onCapture: @escaping (HotkeyShortcut) -> Void) {
        if isRecording { cancel() }
        self.onCapture = onCapture
        hint = "새 단축키를 누르세요. ⌘ 두 번처럼 보조키 두 번 누르기도 됩니다 (⎋ 취소)"
        tapDetector = DoubleTapDetector(target: [])
        removeRepeatDrain()
        isRecording = true
        onRecordingChanged?(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            MainActor.assumeIsolated {
                self.handle(event)
            }
            // Swallow every key while recording so combinations like ⌘W or ⌘Q do not act on the window.
            return nil
        }
        let center = NotificationCenter.default
        let cancelOnResign: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancel()
            }
        }
        resignObservers = [
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: cancelOnResign),
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window ?? NSApp.keyWindow, queue: .main, using: cancelOnResign)
        ]
    }

    func cancel() {
        finish(with: nil)
    }

    private func handle(_ event: NSEvent) {
        // A held key repeats; only the first press counts (repeats are still swallowed by the monitor).
        if event.type == .keyDown && event.isARepeat { return }
        if event.type == .flagsChanged {
            if let flag = tapDetector.flagsChanged(event.modifierFlags, at: event.timestamp),
               let shortcut = HotkeyShortcut.doubleTap(flag) {
                finish(with: shortcut)
            }
            return
        }
        tapDetector.keyDown()
        let shortcut = HotkeyShortcut.from(event: event)
        if shortcut.keyCode == UInt32(53) && shortcut.carbonModifiers == 0 { // kVK_Escape
            cancel()
            return
        }
        guard shortcut.isValidGlobalHotkey else {
            hint = "⌘, ⌥, ⌃ 중 하나 이상과 함께 눌러주세요 (F1~F20은 단독 사용 가능)"
            NSSound.beep()
            return
        }
        finish(with: shortcut)
        installRepeatDrain(keyCode: event.keyCode)
    }

    private func installRepeatDrain(keyCode: UInt16) {
        removeRepeatDrain()
        repeatDrainMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            let decision = RecorderRepeatDrain.decide(
                isKeyDown: event.type == .keyDown, isRepeat: event.isARepeat,
                keyCode: event.keyCode, capturedKeyCode: keyCode
            )
            if decision.finished {
                MainActor.assumeIsolated { self?.removeRepeatDrain() }
            }
            return decision.swallow ? nil : event
        }
    }

    private func removeRepeatDrain() {
        if let repeatDrainMonitor {
            NSEvent.removeMonitor(repeatDrainMonitor)
        }
        repeatDrainMonitor = nil
    }

    private func finish(with shortcut: HotkeyShortcut?) {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        for observer in resignObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        resignObservers = []
        let capture = onCapture
        onCapture = nil
        // Store the new shortcut first so the hotkey re-registered on `false` is the new one.
        if let shortcut {
            capture?(shortcut)
        }
        hint = nil
        let wasRecording = isRecording
        isRecording = false
        if wasRecording {
            onRecordingChanged?(false)
        }
    }
}

/// What to do with a key event while draining the auto-repeat of a just-recorded key.
enum RecorderRepeatDrain {
    struct Decision: Equatable {
        var swallow: Bool
        /// Stop draining after this event.
        var finished: Bool
    }

    static func decide(isKeyDown: Bool, isRepeat: Bool, keyCode: UInt16, capturedKeyCode: UInt16) -> Decision {
        if isKeyDown && isRepeat && keyCode == capturedKeyCode {
            return Decision(swallow: true, finished: false)
        }
        if !isKeyDown && keyCode == capturedKeyCode {
            // The recorded key was released: swallow its keyUp too, then stop.
            return Decision(swallow: true, finished: true)
        }
        // Any other key: the user moved on.
        return Decision(swallow: false, finished: true)
    }
}

/// Decides when the launcher hotkey must be (re)registered around recording, so finishing a recording
/// registers exactly once: settings changes are ignored while recording, and the end of recording registers.
struct HotkeyRegistrationGate {
    private(set) var isRecording = false

    /// Returns true when the current hotkey should be released (recording started).
    mutating func recordingChanged(_ recording: Bool) -> Bool {
        isRecording = recording
        return recording
    }

    /// A settings change re-registers only outside recording; the end of recording does it otherwise.
    var registersOnSettingsChange: Bool { !isRecording }
}

/// Button-like field that shows the recorded shortcut and starts recording when clicked.
struct HotkeyRecorderField: View {
    @ObservedObject var recorder: HotkeyRecorderModel
    let shortcut: HotkeyShortcut?
    let onStart: () -> Void

    var body: some View {
        Button {
            if recorder.isRecording {
                recorder.cancel()
            } else {
                onStart()
            }
        } label: {
            Text(label)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .frame(minWidth: 150)
                .padding(.vertical, 2)
        }
        .buttonStyle(.bordered)
        .tint(recorder.isRecording ? .accentColor : nil)
    }

    private var label: String {
        if recorder.isRecording { return "키 조합 입력 중…" }
        return shortcut?.displayString ?? "클릭해서 단축키 녹화"
    }
}
