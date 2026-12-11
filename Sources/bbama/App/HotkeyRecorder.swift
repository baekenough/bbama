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
    private var tapDetector = DoubleTapDetector(target: [])
    private var onCapture: ((HotkeyShortcut) -> Void)?

    func start(onCapture: @escaping (HotkeyShortcut) -> Void) {
        if isRecording { cancel() }
        self.onCapture = onCapture
        hint = "새 단축키를 누르세요. ⌘ 두 번처럼 보조키 두 번 누르기도 됩니다 (⎋ 취소)"
        tapDetector = DoubleTapDetector(target: [])
        isRecording = true
        onRecordingChanged?(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handle(event)
            }
            // Swallow every key while recording so combinations like ⌘W or ⌘Q do not act on the window.
            return nil
        }
    }

    func cancel() {
        finish(with: nil)
    }

    private func handle(_ event: NSEvent) {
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
    }

    private func finish(with shortcut: HotkeyShortcut?) {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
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
