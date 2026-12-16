import AppKit
import Carbon
import SwiftUI

@MainActor
final class AppCoordinator: NSObject, NSApplicationDelegate {
    let state = AppState()
    private let hotkeyManager = HotkeyManager()
    private var hotkeyGate = HotkeyRegistrationGate()
    private var launcherPanel: LauncherPanel?
    private var accessibilityPollTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar utility only: no Dock icon
        NSApp.setActivationPolicy(.accessory)

        // An older instance would keep writing the retired SQLite schema.
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: {
               $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
           }) {
            let alert = NSAlert()
            alert.messageText = "bbama가 이미 실행 중입니다"
            alert.informativeText = "검색 색인을 보호하려면 실행 중인 bbama를 종료하고 새 버전을 열어 주세요."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        WebPageOpener.startTracking()

        let panel = LauncherPanel(contentView: LauncherView(state: state))
        panel.onClose = { [weak self] in
            self?.state.onLauncherClosed()
        }
        self.launcherPanel = panel

        state.onRequestHideLauncher = { [weak self] in
            self?.launcherPanel?.hidePanel()
        }
        state.onHotkeyChanged = { [weak self] shortcut in
            guard let self, self.hotkeyGate.registersOnSettingsChange else { return }
            self.registerHotkey(shortcut)
        }
        state.onHotkeyRecordingChanged = { [weak self] recording in
            guard let self else { return }
            if self.hotkeyGate.recordingChanged(recording) {
                // Release the current hotkey so pressing it while recording reaches the recorder.
                self.hotkeyManager.unregister()
            } else {
                self.registerHotkey(self.state.settingsStore.settings.activeHotkey)
            }
        }

        registerHotkey(state.settingsStore.settings.activeHotkey)
        state.bootstrap()
    }

    func applicationWillTerminate(_ notification: Notification) {
        KordocProcessRegistry.shared.terminateAll()
    }

    func registerHotkey(_ shortcut: HotkeyShortcut) {
        let status = hotkeyManager.register(shortcut: shortcut) { [weak self] in
            self?.toggleLauncher()
        }
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = nil
        if status == noErr {
            state.hotkeyRegistrationError = nil
        } else if status == HotkeyManager.accessibilityRequiredStatus {
            let message = "\(shortcut.displayString)(보조키 두 번 누르기)는 손쉬운 사용 권한이 필요합니다. 시스템 설정 → 개인정보 보호 및 보안 → 손쉬운 사용에서 bbama를 켜주세요. 켜는 즉시 적용됩니다."
            state.hotkeyRegistrationError = message
            state.addLog(message, isError: true)
            // Re-register once the permission is granted so the user does not have to restart bbama.
            accessibilityPollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, HotkeyManager.isAccessibilityTrusted(prompt: false) else { return }
                    self.registerHotkey(self.state.settingsStore.settings.activeHotkey)
                }
            }
        } else if status == HotkeyManager.conflictStatus {
            // Only exclusive owners (e.g. Spotlight's ⌘Space) can be detected; see HotkeyConflictCheck.
            let message = "\(shortcut.displayString)는 Spotlight 같은 다른 기능이 이미 독점하고 있어 런처가 열리지 않을 수 있습니다. 그쪽 단축키를 끄거나 다른 조합을 지정해 주세요."
            state.hotkeyRegistrationError = message
            state.addLog(message, isError: true)
        } else {
            let message = "\(shortcut.displayString) 단축키를 등록하지 못했습니다 (macOS 오류 \(status)). 다른 조합을 지정해 주세요."
            state.hotkeyRegistrationError = message
            state.addLog(message, isError: true)
        }
    }

    func toggleLauncher() {
        guard let panel = launcherPanel else { return }
        if panel.isVisible {
            panel.hidePanel()
        } else {
            state.onLauncherOpened()
            panel.showCentered()
        }
    }

    func openLauncher() {
        guard let panel = launcherPanel else { return }
        state.onLauncherOpened()
        panel.showCentered()
    }
}

@main
struct BbamaApp: App {
    @NSApplicationDelegateAdaptor(AppCoordinator.self) private var coordinator

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(
                state: coordinator.state,
                settingsStore: coordinator.state.settingsStore,
                onOpenLauncher: { coordinator.openLauncher() }
            )
        } label: {
            Image(systemName: "text.magnifyingglass")
                .accessibilityLabel("bbama")
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(
                state: coordinator.state,
                settingsStore: coordinator.state.settingsStore
            )
        }
    }
}

private struct MenuBarPopoverView: View {
    @ObservedObject var state: AppState
    @ObservedObject var settingsStore: SettingsStore
    @Environment(\.openSettings) private var openSettings
    let onOpenLauncher: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text("bbama")
                        .font(.system(size: 14, weight: .bold))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(state.isScanning || state.isBuildingCards ? Color.purple : Color.green)
                            .frame(width: 6, height: 6)
                        Text(state.indexerStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Text(settingsStore.settings.activeHotkey.displayString)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            // Primary CTA
            Button {
                onOpenLauncher()
            } label: {
                HStack {
                    Image(systemName: "magnifyingglass")
                    Text("런처 열기")
                        .fontWeight(.semibold)
                    Spacer()
                    Text(settingsStore.settings.activeHotkey.displayString)
                        .font(.caption2)
                        .opacity(0.8)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .foregroundStyle(.white)
                .background(
                    LinearGradient(
                        colors: [Color(red: 0.40, green: 0.26, blue: 0.86), Color(red: 0.24, green: 0.45, blue: 0.90)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)

            // 3-Column Mini Stat Cards
            HStack(spacing: 6) {
                statTile(title: "문서", value: state.stats.ok_documents.groupedString, accent: .blue)
                statTile(title: "기억 카드", value: state.stats.memory_card_count.groupedString, accent: .purple)
                statTile(title: "캐시 절약", value: (state.stats.ai_cache_total_hits + state.stats.hash_card_reuses).groupedString, accent: .green)
            }

            Divider().opacity(0.4)

            // AI Provider Switcher
            HStack {
                Label("AI 엔진", systemImage: "sparkles")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $settingsStore.settings.provider) {
                    ForEach(AIProviderKind.allCases) { kind in
                        Text(kind.shortName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 146)
            }

            // Maintenance actions
            HStack(spacing: 8) {
                Button {
                    Task { await state.triggerFullScan() }
                } label: {
                    Label(state.isScanning ? "스캔 중…" : "재스캔", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .disabled(state.isScanning)

                Button {
                    if state.isBuildingCards {
                        state.cancelBuildMemoryCards()
                    } else {
                        Task { await state.triggerBuildMemoryCards() }
                    }
                } label: {
                    Label(
                        state.isBuildingCards ? "중단" : "카드 (\(state.stats.pending_card_count.groupedString))",
                        systemImage: state.isBuildingCards ? "stop.fill" : "wand.and.stars"
                    )
                    .frame(maxWidth: .infinity)
                }
                .disabled(!state.isBuildingCards && state.stats.pending_card_count == 0)
            }
            .controlSize(.small)

            Divider().opacity(0.4)

            HStack {
                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                } label: {
                    Label("설정…", systemImage: "gearshape")
                }
                .buttonStyle(.borderless)

                Spacer()

                Button("종료") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
        }
        .padding(14)
        .frame(width: 290)
    }

    private func statTile(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
