import AppKit
import ServiceManagement
import SwiftUI

// In the macOS 27 SDK the State property wrapper is a macro whose plugin ships only with Xcode; an ObservableObject keeps CLT-only builds working.
@MainActor
final class SettingsViewUIState: ObservableObject {
    @Published var loginItemStatus: SMAppService.Status = .notRegistered
    @Published var connectionTestMessage: String? = nil
    @Published var isTestingConnection: Bool = false
    @Published var newExcludedDir: String = ""
    @Published var showInstallConfirm: Bool = false
    @Published var newAIExcludedDir: String = ""
}

struct SettingsView: View {
    @StateObject private var ui = SettingsViewUIState()
    @StateObject private var recorder = HotkeyRecorderModel()
    @ObservedObject var state: AppState
    @ObservedObject var settingsStore: SettingsStore

    @ObservedObject private var updater = UpdateManager.shared

    private let allExtensions = [
        "hwp", "hwpx", "pdf", "docx", "doc", "xlsx", "xls", "pptx", "ppt", "md", "txt", "rtf", "csv", "html", "htm"
    ]

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("일반", systemImage: "gearshape") }

            aiProviderTab
                .tabItem { Label("AI 엔진", systemImage: "sparkles") }

            indexingTab
                .tabItem { Label("인덱싱", systemImage: "folder.badge.gearshape") }

            ClipboardSettingsTab(settingsStore: settingsStore, monitor: state.clipboardHistory)
                .tabItem { Label("클립보드", systemImage: "doc.on.clipboard") }

            SnippetSettingsTab(settings: $settingsStore.settings.snippets, center: SnippetCenter.shared)
                .tabItem { Label("스니펫", systemImage: "text.insert") }

            diagnosticsTab
                .tabItem { Label("상태 · 캐시", systemImage: "chart.bar.doc.horizontal") }

            updateTab
                .tabItem { Label("업데이트", systemImage: "arrow.down.circle") }
        }
        .padding(16)
        .frame(width: 560, height: 430)
        .onDisappear {
            recorder.cancel()
        }
        .onAppear {
            ui.loginItemStatus = settingsStore.launchAtLogin.status
            Task { await state.refreshStats() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            ui.loginItemStatus = settingsStore.launchAtLogin.status
        }
    }

    // MARK: - 1. General Tab
    private static let customHotkeyTag = "custom"

    /// Radio selection: a preset's rawValue, or "custom" when a recorded shortcut is active.
    private var hotkeyChoice: Binding<String> {
        Binding(
            get: {
                settingsStore.settings.customHotkey == nil
                    ? settingsStore.settings.hotkeyPreset.rawValue
                    : Self.customHotkeyTag
            },
            set: { value in
                if let preset = HotkeyPreset(rawValue: value) {
                    recorder.cancel()
                    settingsStore.settings.hotkeyPreset = preset
                    settingsStore.settings.customHotkey = nil
                } else if settingsStore.settings.customHotkey == nil {
                    startRecordingHotkey()
                }
            }
        )
    }

    private func startRecordingHotkey() {
        recorder.onRecordingChanged = { [weak state] recording in
            state?.onHotkeyRecordingChanged?(recording)
        }
        recorder.start { shortcut in
            // Request consent only for an explicit choice, never at launch or on cancel.
            if shortcut.isDoubleTap {
                _ = HotkeyManager.isAccessibilityTrusted(prompt: true)
            }
            settingsStore.settings.customHotkey = shortcut
        }
    }

    private var generalTab: some View {
        Form {
            Section("글로벌 런처 단축키") {
                Picker("런처 열기 단축키", selection: hotkeyChoice) {
                    ForEach(HotkeyPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset.rawValue)
                    }
                    Text("직접 지정").tag(Self.customHotkeyTag)
                }
                .pickerStyle(.radioGroup)

                HStack {
                    Text("직접 지정한 단축키")
                    Spacer()
                    HotkeyRecorderField(
                        recorder: recorder,
                        shortcut: settingsStore.settings.customHotkey,
                        onStart: startRecordingHotkey
                    )
                    if settingsStore.settings.customHotkey != nil && !recorder.isRecording {
                        Button("지우기") {
                            settingsStore.settings.customHotkey = nil
                        }
                        .controlSize(.small)
                    }
                }

                if let hint = recorder.hint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let error = state.hotkeyRegistrationError, !recorder.isRecording {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                    if settingsStore.settings.activeHotkey.isDoubleTap {
                        Button("손쉬운 사용 설정 열기") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }

                if settingsStore.settings.activeHotkey.hasSameKeys(as: HotkeyPreset.commandSpace.shortcut) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("⌘Space로 Spotlight를 대체하려면 macOS 시스템 설정에서 기본 Spotlight 단축키를 꺼주세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("macOS 키보드 단축키 설정 열기") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.keyboard?Shortcuts") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(.top, 4)
                }
            }
            SpellCheckSettingsSection(settingsStore: settingsStore)

            // Opt-in currency conversion (uses the network only while it is on).
            CurrencySettingsSection(settingsStore: settingsStore)
            LauncherCommandSettingsSection(settings: $settingsStore.settings)
            AppSearchSettingsSection(settingsStore: settingsStore)

            DuplicateCollapseSettingsSection(settings: $settingsStore.settings)

            ParcelTrackingSettingsSection(settingsStore: settingsStore)

            Section("시작 옵션") {
                Toggle("로그인 시 bbama 자동 실행", isOn: Binding(
                    get: { ui.loginItemStatus == .enabled },
                    set: { enabled in
                        do {
                            try settingsStore.launchAtLogin.setEnabled(enabled)
                        } catch {
                            state.addLog("자동 실행 설정 실패: \(error.localizedDescription)", isError: true)
                        }
                        ui.loginItemStatus = settingsStore.launchAtLogin.status
                    }
                ))
                .disabled(ui.loginItemStatus == .requiresApproval)

                if ui.loginItemStatus == .requiresApproval {
                    Text("시스템 설정의 로그인 항목에서 bbama를 허용해 주세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("로그인 항목 설정 열기") {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                    .controlSize(.small)
                }

                HStack {
                    Text("전체 폴더 스캔이 막힐 경우 macOS 전체 디스크 접근 권한을 허용하세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("권한 설정 열기") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            }

            WebSearchSettingsSection(settingsStore: settingsStore)
        }
        .formStyle(.grouped)
    }

    // MARK: - 2. AI Provider Tab
    private var aiProviderTab: some View {
        Form {
            Section("사용할 AI 구독 CLI") {
                Picker("AI 엔진", selection: $settingsStore.settings.provider) {
                    ForEach(AIProviderKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)

                if settingsStore.settings.provider == .claude {
                    TextField("claude 바이너리 경로", text: $settingsStore.settings.claudeCLIPath)
                    TextField("검색용 모델 (빠른 모델 권장)", text: $settingsStore.settings.claudeSearchModel, prompt: Text("haiku"))
                    TextField("기억 카드용 모델 (정밀 모델)", text: $settingsStore.settings.claudeCardModel, prompt: Text("sonnet"))
                    gatewayField(
                        text: $settingsStore.settings.claudeBaseURL,
                        example: "http://127.0.0.1:3425",
                        envNote: "ANTHROPIC_BASE_URL"
                    )
                } else {
                    TextField("codex 바이너리 경로", text: $settingsStore.settings.codexCLIPath)
                    TextField("검색용 모델 (비우면 기본값)", text: $settingsStore.settings.codexSearchModel, prompt: Text("기본값 사용"))
                    TextField("기억 카드용 모델 (비우면 기본값)", text: $settingsStore.settings.codexCardModel, prompt: Text("기본값 사용"))
                    gatewayField(
                        text: $settingsStore.settings.codexBaseURL,
                        example: "http://127.0.0.1:10100/v1",
                        envNote: "openai_base_url"
                    )
                }

                HStack {
                    Button {
                        ui.isTestingConnection = true
                        ui.connectionTestMessage = nil
                        Task {
                            let res = await state.testAIConnection()
                            ui.isTestingConnection = false
                            switch res {
                            case .success(let msg): ui.connectionTestMessage = "✅ \(msg)"
                            case .failure(let err): ui.connectionTestMessage = "❌ \(err.localizedDescription)"
                            }
                        }
                    } label: {
                        if ui.isTestingConnection {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("연결 테스트")
                        }
                    }
                    .disabled(ui.isTestingConnection)

                    if let msg = ui.connectionTestMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }

            Section("배치 기억 카드 & 캐시 최적화") {
                Toggle("새 문서 스캔 후 자동으로 기억 카드 생성", isOn: $settingsStore.settings.autoBuildCards)
                Stepper("배치당 문서 수: \(settingsStore.settings.cardBatchSize)개", value: $settingsStore.settings.cardBatchSize, in: 5...25, step: 5)
                Text("고정 시스템 프롬프트 + doc_id 정렬 카탈로그로 Claude/Codex Prompt Cache 히트를 극대화합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            privacySection
        }
        .formStyle(.grouped)
    }

    // MARK: - AI privacy
    private var privacySection: some View {
        Section("개인정보 보호") {
            Toggle("AI로 보내기 전에 민감정보 가리기", isOn: $settingsStore.settings.maskSensitiveForAI)
            Text("주민등록번호, 사업자·법인등록번호, 계좌번호, 카드번호, 전화번호, 이메일을 [주민번호] 같은 표시로 바꿔서 보냅니다. 이 Mac 안에서만 처리되고, 색인과 즉시 검색에는 원래 내용이 그대로 남습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("AI로 보내지 않을 폴더")
            HStack {
                TextField("폴더 경로 (예: ~/Documents/계약서)", text: $ui.newAIExcludedDir)
                Button("추가") {
                    addAIExcludedDir(ui.newAIExcludedDir)
                    ui.newAIExcludedDir = ""
                }
                .disabled(ui.newAIExcludedDir.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("폴더 선택…") {
                    chooseAIExcludedDir()
                }
            }

            if settingsStore.settings.aiExcludedDirs.isEmpty {
                Text("지정한 폴더가 없습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(settingsStore.settings.aiExcludedDirs, id: \.self) { dir in
                    HStack {
                        Text(dir).font(.caption).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button(role: .destructive) {
                            settingsStore.settings.aiExcludedDirs.removeAll { $0 == dir }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            Text("이 폴더(하위 폴더 포함)의 문서는 기억 카드를 만들지 않고 AI 검색 후보에서도 빠집니다. 즉시 검색에는 그대로 나옵니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func addAIExcludedDir(_ raw: String) {
        var path = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix("/"), !settingsStore.settings.aiExcludedDirs.contains(path) else { return }
        settingsStore.settings.aiExcludedDirs.append(path)
    }

    private func chooseAIExcludedDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "AI 제외"
        panel.message = "AI로 보내지 않을 폴더를 선택하세요."
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            addAIExcludedDir(url.path)
        }
    }

    /// Optional local AI gateway address with inline validation and a data-flow explanation.
    @ViewBuilder
    private func gatewayField(text: Binding<String>, example: String, envNote: String) -> some View {
        TextField("게이트웨이 주소 (Base URL)", text: text, prompt: Text("비워 두면 사용 안 함 (예: \(example))"))
        if let error = AIGatewayURL.validationError(text.wrappedValue) {
            Text("⚠️ \(error) 올바르게 고치기 전까지 AI 호출이 실행되지 않습니다.")
                .font(.caption)
                .foregroundStyle(.red)
        }
        Text("입력하면 이 주소(\(envNote))만 CLI에 전달합니다. 문서 파일명과 본문 발췌가 이 게이트웨이로 전송되므로 신뢰하는 주소만 입력하세요. CLI 자체의 사용자 설정(hooks, MCP 서버 등)은 지금처럼 불러오지 않습니다.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 3. Indexing Tab
    private var indexingTab: some View {
        Form {
            Section("스캔 범위 및 자동 제외") {
                Text("홈 폴더(~) 전체를 스캔합니다. 숨김 폴더(.)와 아래 '기본 제외 폴더'는 건너뛰며, ~/Library 안에 있는 클라우드 폴더(OneDrive·Google Drive·Dropbox·iCloud)는 '추가 포함 폴더'에 넣어야 검색됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    TextField("추가 제외 폴더 경로 (예: ~/Downloads/raw)", text: $ui.newExcludedDir)
                    Button("추가") {
                        let expanded = (ui.newExcludedDir as NSString).expandingTildeInPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !expanded.isEmpty && !settingsStore.settings.extraExcludedDirs.contains(expanded) {
                            settingsStore.settings.extraExcludedDirs.append(expanded)
                        }
                        ui.newExcludedDir = ""
                    }
                    .disabled(ui.newExcludedDir.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if !settingsStore.settings.extraExcludedDirs.isEmpty {
                    ForEach(settingsStore.settings.extraExcludedDirs, id: \.self) { dir in
                        HStack {
                            Text(dir).font(.caption).lineLimit(1)
                            Spacer()
                            Button(role: .destructive) {
                                settingsStore.settings.extraExcludedDirs.removeAll { $0 == dir }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            IndexScopeSettingsSections(settingsStore: settingsStore)

            Section("대상 문서 확장자 & kordoc 워커") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72))], spacing: 6) {
                    ForEach(allExtensions, id: \.self) { ext in
                        let binding = Binding<Bool>(
                            get: { settingsStore.settings.allowedExtensions.contains(ext) },
                            set: { on in
                                if on {
                                    if !settingsStore.settings.allowedExtensions.contains(ext) {
                                        settingsStore.settings.allowedExtensions.append(ext)
                                    }
                                } else {
                                    settingsStore.settings.allowedExtensions.removeAll { $0 == ext }
                                }
                            }
                        )
                        Toggle(".\(ext)", isOn: binding)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                    }
                }

                ImageOCRSettingsRow(settingsStore: settingsStore)

                TextField("bun 경로", text: $settingsStore.settings.bunPath, prompt: Text("비워 두면 앱에 포함된 Bun 사용"))
                TextField("kordoc-worker.mjs 경로", text: $settingsStore.settings.kordocWorkerPath)
            }

            BrowserBookmarksSettingsSection(settingsStore: settingsStore)

            Section("런처 검색 결과") {
                Toggle("폴더도 검색 결과에 보여주기", isOn: $settingsStore.settings.searchFolders)
                Text("색인된 문서가 들어 있는 폴더를 이름으로 찾습니다 (예: 「위탁」 → 02.위탁). 최대 3개까지 보이고, ↩ 폴더 열기 · ⌘↩ 상위 폴더에서 보기.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 4. Diagnostics & Cache Tab
    private var diagnosticsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                metricCard(title: "인덱싱 문서", value: "\(state.stats.ok_documents.groupedString)개", sub: "실패 \(state.stats.failed_documents.groupedString)개", color: .blue)
                metricCard(title: "AI 기억 카드", value: "\(state.stats.memory_card_count.groupedString)개", sub: "대기 \(state.stats.pending_card_count.groupedString)개", color: .purple)
                metricCard(title: "캐시 절약", value: "\((state.stats.ai_cache_total_hits + state.stats.hash_card_reuses).groupedString)회", sub: "검색 \(state.stats.ai_cache_total_hits.groupedString) · 해시 \(state.stats.hash_card_reuses.groupedString)", color: .green)
                metricCard(title: "DB 크기", value: ByteCountFormatter.string(fromByteCount: Int64(state.stats.db_size_bytes), countStyle: .file), sub: "그래프 \(state.stats.graph_node_count.groupedString)노드", color: .orange)
            }

            HStack(spacing: 10) {
                Button("지금 재스캔") {
                    Task { await state.triggerFullScan() }
                }
                .disabled(state.isScanning)

                Button(state.isBuildingCards ? "카드 생성 중단" : "미완료 기억 카드 생성") {
                    if state.isBuildingCards {
                        state.cancelBuildMemoryCards()
                    } else {
                        Task { await state.triggerBuildMemoryCards() }
                    }
                }

                Button(state.isMaintaining ? "DB 정리 중…" : "DB 최적화") {
                    Task { await state.maintainIndex(force: true) }
                }
                .disabled(state.isScanning || state.isBuildingCards || state.isMaintaining || state.core == nil)

                Button("AI 캐시 비우기") {
                    Task { await state.clearAICache() }
                }

                Spacer()

                Button("인덱스 초기화", role: .destructive) {
                    Task { await state.resetIndex() }
                }
            }
            .controlSize(.small)

            GroupBox("최근 활동 로그") {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(state.logs) { entry in
                            HStack(alignment: .top, spacing: 6) {
                                Text(entry.timestamp, style: .time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                Text(entry.message)
                                    .font(.caption)
                                    .foregroundStyle(entry.isError ? .red : .primary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 170)
            }
        }
    }

    // MARK: - 5. Update Tab (manual only — no background checks)
    private var updateTab: some View {
        Form {
            Section("버전 정보") {
                LabeledContent("현재 버전", value: updater.currentVersionDisplay)
                if let latest = updater.latestRelease {
                    LabeledContent("최신 릴리즈", value: latest.version)
                }

                HStack {
                    Button {
                        Task { await updater.checkForUpdates() }
                    } label: {
                        if updater.phase == .checking {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("업데이트 확인")
                        }
                    }
                    .disabled(updater.isBusy || updater.phase == .readyToInstall)

                    updateStatusText
                    Spacer()
                }
            }

            if updater.isUpdateAvailable, let latest = updater.latestRelease {
                Section("v\(latest.version) 릴리즈 노트") {
                    ScrollView {
                        Text(latest.body?.isEmpty == false ? latest.body! : "릴리즈 노트가 없습니다.")
                            .font(.caption)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 110)

                    updateProgressView

                    HStack {
                        if updater.phase == .readyToInstall {
                            Button("설치 후 재시작") { ui.showInstallConfirm = true }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button("업데이트") {
                                Task { await updater.downloadAndPrepare() }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(updater.isBusy || updater.installBlockReason != nil)
                        }

                        Button("릴리즈 페이지 열기") { updater.openReleasePage() }

                        Spacer()
                    }

                    if let reason = updater.installBlockReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: updater.phase) { _, phase in
            if phase == .readyToInstall { ui.showInstallConfirm = true }
        }
        .confirmationDialog(
            "bbama를 v\(updater.latestRelease?.version ?? "")(으)로 업데이트할까요?",
            isPresented: $ui.showInstallConfirm,
            titleVisibility: .visible
        ) {
            Button("설치 후 재시작") { updater.installAndRelaunch() }
            Button("나중에", role: .cancel) {}
        } message: {
            Text("bbama가 종료된 뒤 새 버전으로 교체되고 자동으로 다시 실행됩니다.")
        }
    }

    @ViewBuilder
    private var updateStatusText: some View {
        switch updater.phase {
        case .upToDate:
            Text("최신 버전입니다").font(.caption).foregroundStyle(.secondary)
        case .updateAvailable, .downloading, .verifying, .preparing, .readyToInstall, .installing:
            if let latest = updater.latestRelease {
                Text("새 버전 v\(latest.version) 사용 가능").font(.caption).foregroundStyle(.blue)
            }
        case .failed(let message):
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(3)
        case .idle, .checking:
            EmptyView()
        }
    }

    @ViewBuilder
    private var updateProgressView: some View {
        switch updater.phase {
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: fraction)
                Text("다운로드 중 \(Int(fraction * 100))%").font(.caption).foregroundStyle(.secondary)
            }
        case .verifying:
            HStack { ProgressView().controlSize(.small); Text("검증 중").font(.caption) }
        case .preparing:
            HStack { ProgressView().controlSize(.small); Text("설치 준비 중").font(.caption) }
        case .readyToInstall:
            Text("설치 준비가 완료되었습니다. 설치하면 bbama가 재시작됩니다.").font(.caption).foregroundStyle(.secondary)
        case .installing:
            HStack { ProgressView().controlSize(.small); Text("설치 중 — 앱을 재시작합니다").font(.caption) }
        default:
            EmptyView()
        }
    }

    private func metricCard(title: String, value: String, sub: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(sub)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(color.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(color.opacity(0.18), lineWidth: 0.7)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
