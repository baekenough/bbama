import AppKit
import CryptoKit
import Foundation

// MARK: - Release model (GitHub REST API)

struct GitHubReleaseAsset: Decodable, Equatable, Sendable {
    let name: String
    let browserDownloadURL: URL
    let size: Int
    let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
        case digest
    }
}

struct GitHubRelease: Decodable, Equatable, Sendable {
    let tagName: String
    let htmlURL: URL
    let body: String?
    let draft: Bool?
    let prerelease: Bool?
    let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case body
        case draft
        case prerelease
        case assets
    }

    /// Version string with a leading "v"/"V" removed (e.g. "v0.1.2" -> "0.1.2").
    var version: String { UpdateVersion.normalized(tagName) }

    /// The arm64 DMG installer asset, if present.
    var dmgAsset: GitHubReleaseAsset? {
        assets.first { $0.name.hasSuffix("-arm64.dmg") }
    }
}

// MARK: - Version comparison

enum UpdateVersion {
    /// Strips a leading "v"/"V" and surrounding whitespace.
    static func normalized(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = s.first, first == "v" || first == "V" {
            s.removeFirst()
        }
        return s
    }

    /// Numeric components of a semantic version; pre-release/build suffixes are ignored.
    static func components(_ raw: String) -> [Int] {
        let core = normalized(raw).split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? ""
        return core.split(separator: ".").map { part in
            Int(part.prefix(while: { $0.isNumber })) ?? 0
        }
    }

    /// Numeric semantic comparison (missing components count as 0).
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = components(lhs)
        let b = components(rhs)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x < y { return .orderedAscending }
            if x > y { return .orderedDescending }
        }
        return .orderedSame
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        compare(candidate, current) == .orderedDescending
    }
}

// MARK: - Errors

enum UpdateError: LocalizedError {
    case http(Int)
    case invalidResponse
    case noDMGAsset
    case missingDigest
    case unsupportedDigest(String)
    case checksumMismatch
    case sizeMismatch
    case processFailed(String, String)
    case appNotFoundInDMG
    case bundleIdentifierMismatch(String)
    case versionMismatch(String, String)
    case installNotAllowed(String)

    var errorDescription: String? {
        switch self {
        case .http(let code): return "서버 응답 오류 (HTTP \(code))"
        case .invalidResponse: return "릴리즈 정보를 해석할 수 없습니다."
        case .noDMGAsset: return "릴리즈에 arm64 DMG 파일이 없습니다."
        case .missingDigest: return "릴리즈 파일에 SHA-256 체크섬이 없어 설치를 거부했습니다."
        case .unsupportedDigest(let d): return "지원하지 않는 체크섬 형식입니다: \(d)"
        case .checksumMismatch: return "다운로드한 파일의 SHA-256 체크섬이 일치하지 않습니다."
        case .sizeMismatch: return "다운로드한 파일 크기가 릴리즈 정보와 다릅니다."
        case .processFailed(let tool, let msg):
            return "\(tool) 실행 실패" + (msg.isEmpty ? "" : ": \(msg)")
        case .appNotFoundInDMG: return "DMG 안에서 bbama.app을 찾을 수 없습니다."
        case .bundleIdentifierMismatch(let id): return "번들 ID가 일치하지 않습니다: \(id)"
        case .versionMismatch(let expected, let actual):
            return "앱 버전이 릴리즈와 다릅니다 (기대 \(expected), 실제 \(actual))."
        case .installNotAllowed(let reason): return reason
        }
    }
}

// MARK: - Update manager

/// Manual, user-initiated updater. Nothing runs until the user presses a button in Settings.
@MainActor
final class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable
        case downloading(Double)
        case verifying
        case preparing
        case readyToInstall
        case installing
        case failed(String)
    }

    static let latestReleaseURL = URL(string: "https://api.github.com/repos/baekenough/bbama/releases/latest")!
    static let userAgent = "bbama-updater"
    static let appBundleName = "bbama.app"

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var latestRelease: GitHubRelease?

    private var workDir: URL?
    private var stagedAppURL: URL?

    let currentVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    var currentVersionDisplay: String { currentVersion ?? "알 수 없음 (개발 빌드)" }

    var isUpdateAvailable: Bool {
        guard let latestRelease else { return false }
        return UpdateVersion.isNewer(latestRelease.version, than: currentVersion ?? "0.0.0")
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .verifying, .preparing, .installing: return true
        default: return false
        }
    }

    /// Non-nil when in-place install is impossible (e.g. `swift run`, read-only location).
    let installBlockReason: String? = UpdateManager.computeInstallBlockReason()

    private init() {}

    private nonisolated static func computeInstallBlockReason() -> String? {
        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app") else {
            return "앱 번들(.app)로 실행 중이 아니어서 자동 설치를 사용할 수 없습니다 (개발 빌드)."
        }
        guard Bundle.main.bundleIdentifier != nil else {
            return "번들 ID를 확인할 수 없어 자동 설치를 사용할 수 없습니다."
        }
        let fm = FileManager.default
        let parent = (bundlePath as NSString).deletingLastPathComponent
        guard fm.isWritableFile(atPath: parent), fm.isWritableFile(atPath: bundlePath) else {
            return "앱 위치(\(parent))에 쓰기 권한이 없어 자동 설치를 사용할 수 없습니다."
        }
        return nil
    }

    // MARK: Check

    func checkForUpdates() async {
        guard !isBusy else { return }
        phase = .checking
        do {
            var request = URLRequest(url: Self.latestReleaseURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidResponse }
            guard http.statusCode == 200 else { throw UpdateError.http(http.statusCode) }
            let release = try Self.decodeRelease(data)
            if release.draft == true || release.prerelease == true {
                latestRelease = nil
                phase = .upToDate
                return
            }
            latestRelease = release
            phase = isUpdateAvailable ? .updateAvailable : .upToDate
        } catch {
            phase = .failed("업데이트 확인 실패: \(error.localizedDescription)")
        }
    }

    nonisolated static func decodeRelease(_ data: Data) throws -> GitHubRelease {
        do {
            return try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateError.invalidResponse
        }
    }

    // MARK: Download → verify → stage

    func downloadAndPrepare() async {
        guard !isBusy, let release = latestRelease, isUpdateAvailable else { return }
        if let reason = installBlockReason {
            phase = .failed(reason)
            return
        }
        cleanupWorkDir()
        do {
            guard let asset = release.dmgAsset else { throw UpdateError.noDMGAsset }
            guard let digest = asset.digest else { throw UpdateError.missingDigest }
            let expectedHex = try Self.parseSHA256Digest(digest)

            let work = FileManager.default.temporaryDirectory
                .appendingPathComponent("bbama-update-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            workDir = work

            // 1. Download
            phase = .downloading(0)
            let dmgURL = work.appendingPathComponent(asset.name)
            let downloader = DMGDownloader(destination: dmgURL) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, case .downloading = self.phase else { return }
                    self.phase = .downloading(fraction)
                }
            }
            try await downloader.download(from: asset.browserDownloadURL, userAgent: Self.userAgent)

            // 2. Verify
            phase = .verifying
            let attrs = try FileManager.default.attributesOfItem(atPath: dmgURL.path)
            if let size = attrs[.size] as? NSNumber, asset.size > 0, size.intValue != asset.size {
                throw UpdateError.sizeMismatch
            }
            let actualHex = try await Task.detached(priority: .userInitiated) {
                try Self.sha256Hex(of: dmgURL)
            }.value
            guard actualHex == expectedHex else { throw UpdateError.checksumMismatch }

            // 3. Mount, copy out, detach, sanity-check
            phase = .preparing
            let mountPoint = work.appendingPathComponent("mnt", isDirectory: true)
            let stagingDir = work.appendingPathComponent("staged", isDirectory: true)
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            try await Self.runTool("/usr/bin/hdiutil", [
                "attach", "-nobrowse", "-readonly", "-noautoopen",
                "-mountpoint", mountPoint.path, dmgURL.path
            ])
            let stagedApp = stagingDir.appendingPathComponent(Self.appBundleName, isDirectory: true)
            var copyError: Error?
            let sourceApp = mountPoint.appendingPathComponent(Self.appBundleName, isDirectory: true)
            if FileManager.default.fileExists(atPath: sourceApp.path) {
                do {
                    try await Self.runTool("/usr/bin/ditto", [sourceApp.path, stagedApp.path])
                } catch {
                    copyError = error
                }
            } else {
                copyError = UpdateError.appNotFoundInDMG
            }
            await Self.detach(mountPoint)
            if let copyError { throw copyError }

            try Self.validateStagedApp(
                at: stagedApp,
                expectedBundleID: Bundle.main.bundleIdentifier ?? "",
                expectedVersion: release.version
            )
            try? FileManager.default.removeItem(at: dmgURL)

            stagedAppURL = stagedApp
            phase = .readyToInstall
        } catch {
            cleanupWorkDir()
            phase = .failed("업데이트 준비 실패: \(error.localizedDescription)")
        }
    }

    nonisolated static func parseSHA256Digest(_ digest: String) throws -> String {
        let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("sha256:") else { throw UpdateError.unsupportedDigest(trimmed) }
        let hex = String(trimmed.dropFirst("sha256:".count)).lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { throw UpdateError.unsupportedDigest(trimmed) }
        return hex
    }

    nonisolated static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func validateStagedApp(at appURL: URL, expectedBundleID: String, expectedVersion: String) throws {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw UpdateError.appNotFoundInDMG }
        let bundleID = plist["CFBundleIdentifier"] as? String ?? ""
        guard !expectedBundleID.isEmpty, bundleID == expectedBundleID else {
            throw UpdateError.bundleIdentifierMismatch(bundleID)
        }
        let version = plist["CFBundleShortVersionString"] as? String ?? ""
        guard UpdateVersion.compare(version, expectedVersion) == .orderedSame else {
            throw UpdateError.versionMismatch(expectedVersion, version)
        }
    }

    // MARK: Install

    /// Spawns a detached helper that swaps the bundle after this process exits, then quits the app.
    func installAndRelaunch() {
        guard phase == .readyToInstall, let stagedApp = stagedAppURL, let work = workDir else { return }
        if let reason = installBlockReason {
            phase = .failed(reason)
            return
        }
        phase = .installing
        do {
            let scriptURL = work.appendingPathComponent("install.sh")
            try Self.installScript.write(to: scriptURL, atomically: true, encoding: .utf8)
            let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("bbama-update.log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            let logHandle = try FileHandle(forWritingTo: logURL)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                scriptURL.path,
                String(ProcessInfo.processInfo.processIdentifier),
                Bundle.main.bundlePath,
                stagedApp.path,
                work.path
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = logHandle
            process.standardError = logHandle
            try process.run()
        } catch {
            phase = .failed("설치 도우미 실행 실패: \(error.localizedDescription)")
            return
        }
        // Normal termination path so applicationWillTerminate cleanup runs.
        NSApp.terminate(nil)
    }

    /// Positional args: $1 PID, $2 target bundle path, $3 staged app path, $4 work dir.
    static let installScript = """
    #!/bin/sh
    PID="$1"
    TARGET="$2"
    NEW_APP="$3"
    WORK="$4"
    case "$TARGET" in *.app) ;; *) echo "[bbama-update] invalid target: $TARGET"; exit 1 ;; esac
    if [ -z "$WORK" ] || [ ! -d "$WORK" ] || [ ! -d "$NEW_APP" ]; then
        echo "[bbama-update] invalid work dir or staged app"
        exit 1
    fi
    BACKUP="$WORK/backup-$(date +%s).app"

    echo "[bbama-update] $(date) waiting for pid $PID"
    i=0
    while kill -0 "$PID" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -gt 300 ]; then
            echo "[bbama-update] app did not exit in time; aborting"
            rm -rf "$WORK"
            exit 1
        fi
        sleep 0.2
    done

    if ! /bin/mv "$TARGET" "$BACKUP"; then
        echo "[bbama-update] could not move old bundle aside; aborting"
        /usr/bin/open "$TARGET"
        rm -rf "$WORK"
        exit 1
    fi

    if /usr/bin/ditto "$NEW_APP" "$TARGET"; then
        /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
        echo "[bbama-update] installed new bundle"
    else
        echo "[bbama-update] copy failed; restoring backup"
        rm -rf "$TARGET"
        /bin/mv "$BACKUP" "$TARGET"
    fi

    /usr/bin/open "$TARGET"
    rm -rf "$WORK"
    echo "[bbama-update] done"
    """

    // MARK: Helpers

    func openReleasePage() {
        guard let url = latestRelease?.htmlURL else { return }
        NSWorkspace.shared.open(url)
    }

    private func cleanupWorkDir() {
        if let workDir {
            try? FileManager.default.removeItem(at: workDir)
        }
        workDir = nil
        stagedAppURL = nil
    }

    private nonisolated static func detach(_ mountPoint: URL) async {
        do {
            try await runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet"])
        } catch {
            _ = try? await runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"])
        }
    }

    @discardableResult
    nonisolated static func runTool(_ executable: String, _ arguments: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // Drain stderr concurrently to avoid pipe back-pressure deadlocks.
                let errBox = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                let tool = (executable as NSString).lastPathComponent
                if process.terminationStatus == 0 {
                    continuation.resume(returning: String(decoding: outData, as: UTF8.self))
                } else {
                    let msg = String(decoding: errBox.data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: UpdateError.processFailed(tool, msg))
                }
            }
        }
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

// MARK: - Download with progress

private final class DMGDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var lastReportedPercent = -1
    private var finishedError: Error?
    private var moved = false

    init(destination: URL, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func download(from url: URL, userAgent: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.withLock { continuation = cont }
            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 60
            let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
            session.downloadTask(with: request).resume()
            session.finishTasksAndInvalidate()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        let percent = Int(fraction * 100)
        let shouldReport: Bool = lock.withLock {
            guard percent != lastReportedPercent else { return false }
            lastReportedPercent = percent
            return true
        }
        if shouldReport { onProgress(fraction) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        var error: Error?
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            error = UpdateError.http(http.statusCode)
        } else {
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
            } catch let moveError {
                error = moveError
            }
        }
        lock.withLock {
            finishedError = error
            moved = error == nil
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        guard let cont else { return }
        let finalError: Error? = lock.withLock {
            if let error { return error }
            if let finishedError { return finishedError }
            return moved ? nil : UpdateError.invalidResponse
        }
        if let finalError {
            cont.resume(throwing: finalError)
        } else {
            cont.resume()
        }
    }
}
