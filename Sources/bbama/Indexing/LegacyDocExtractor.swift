import Foundation

/// Reads old Word (`.doc`) and RTF files with macOS's built-in `textutil`.
///
/// kordoc treats every OLE compound file as HWP 5, so Word 97-2003 `.doc` files failed with
/// "FileHeader 스트림 없음", and RTF was rejected as an unsupported format. `textutil` ships
/// with macOS, runs locally (no network), and also copes with `.doc` files that are really
/// RTF, HTML or Word XML inside.
enum LegacyDocExtractor {
    static let extensions: Set<String> = ["doc", "rtf"]
    static let textutilPath = "/usr/bin/textutil"
    /// Same per-section cap as the kordoc worker.
    static let maxSectionChars = 8_000
    static let timeout: TimeInterval = 30

    static func handles(_ path: String) -> Bool {
        extensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    static func extractAll(_ paths: [String], maxChars: Int) async -> [KordocWorkerResult] {
        await Task.detached(priority: .utility) {
            paths.map { extract(path: $0, maxChars: maxChars) }
        }.value
    }

    static func extract(path: String, maxChars: Int) -> KordocWorkerResult {
        switch runTextutil(path: path) {
        case .success(let text):
            return result(path: path, text: text, maxChars: maxChars)
        case .failure(let message):
            return KordocWorkerResult(
                path: path, success: false, title: nil, toc: nil, has_tables: nil,
                preview: nil, sections: nil, error: message.text
            )
        }
    }

    /// Builds the same shape the kordoc worker returns. Plain text has no headings, so the body
    /// is split into ≤8,000-character sections at line breaks (instead of the worker's single
    /// section) so that up to `maxChars` of it ends up searchable.
    static func result(path: String, text raw: String, maxChars: Int) -> KordocWorkerResult {
        let text = String(
            raw.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(max(0, maxChars))
        )
        return KordocWorkerResult(
            path: path,
            success: true,
            title: nil,
            toc: [],
            has_tables: false,
            preview: String(text.prefix(800)),
            sections: sections(of: text).map {
                SectionInputDTO(heading_path: "", content: $0, has_table: false)
            },
            error: nil
        )
    }

    static func sections(of text: String) -> [String] {
        var out: [String] = []
        var current = ""
        var currentCount = 0
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out.append(trimmed) }
            current = ""
            currentCount = 0
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var rest = Substring(line)
            // A single line longer than a section is cut into section-sized pieces.
            while currentCount + rest.count + 1 > maxSectionChars {
                if currentCount > 0 {
                    flush()
                    continue
                }
                current = String(rest.prefix(maxSectionChars))
                currentCount = current.count
                rest = rest.dropFirst(maxSectionChars)
                flush()
            }
            if currentCount > 0 {
                current += "\n"
                currentCount += 1
            }
            current += rest
            currentCount += rest.count
        }
        flush()
        return out.isEmpty ? [""] : out
    }

    struct Failure: Error { let text: String }

    static func runTextutil(path: String) -> Result<String, Failure> {
        guard FileManager.default.isExecutableFile(atPath: textutilPath) else {
            return .failure(Failure(text: "textutil을 찾을 수 없습니다"))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: textutilPath)
        process.arguments = ["-convert", "txt", "-encoding", "UTF-8", "-stdout", path]
        process.qualityOfService = .utility
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .failure(Failure(text: "textutil 실행 실패: \(error.localizedDescription)"))
        }
        KordocProcessRegistry.shared.add(process)
        defer { KordocProcessRegistry.shared.remove(process) }

        let timedOut = TimeoutFlag()
        let killer = DispatchWorkItem {
            if process.isRunning {
                timedOut.set()
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)

        // Drain stderr in parallel so a chatty textutil can never block on a full pipe.
        let errBox = DataBox()
        let errDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            errBox.data = stderr.fileHandleForReading.readDataToEndOfFile()
            errDone.signal()
        }
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        errDone.wait()
        killer.cancel()

        if timedOut.value {
            return .failure(Failure(text: "textutil 시간 초과 (\(Int(timeout))초)"))
        }
        let msg = String(data: errBox.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // textutil exits 0 even when it cannot open the file; it only complains on stderr.
        guard process.terminationStatus == 0, !(outData.isEmpty && !msg.isEmpty) else {
            return .failure(Failure(text: "textutil 변환 실패(exit \(process.terminationStatus))\(msg.isEmpty ? "" : ": \(String(msg.suffix(200)))")"))
        }
        return .success(String(decoding: outData, as: UTF8.self))
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }

    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func set() { lock.lock(); flag = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    }
}
