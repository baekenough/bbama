import Foundation

/// Adapter for local OpenAI Codex CLI (`codex exec`) with ephemeral execution, isolated config, and schema-validated JSON output.
struct CodexCLIProvider: AIProvider {
    let kind: AIProviderKind = .codex
    let binaryPath: String
    /// Load ~/.codex/config.toml so a model provider / base URL set by a local gateway (ocx, magpie) applies.
    var useUserConfig: Bool = false

    func completeJSON<T: Decodable & Sendable>(
        systemPrompt: String,
        userPrompt: String,
        jsonSchema: String,
        model: String?,
        timeout: TimeInterval
    ) async throws -> T {
        let tmpDir = FileManager.default.temporaryDirectory
        let uuid = UUID().uuidString
        let schemaURL = tmpDir.appendingPathComponent("bbama-schema-\(uuid).json")
        let outURL = tmpDir.appendingPathComponent("bbama-out-\(uuid).json")

        try jsonSchema.write(to: schemaURL, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: schemaURL)
            try? FileManager.default.removeItem(at: outURL)
        }

        var args = [
            "exec",
            "--ephemeral",
            "--skip-git-repo-check"
        ]
        if !useUserConfig {
            args.append("--ignore-user-config")
        }
        args += [
            "--ignore-rules",
            "--sandbox", "read-only",
            "-c", "model_reasoning_effort=\"low\"",
            "--output-schema", schemaURL.path,
            "--output-last-message", outURL.path,
            "--color", "never"
        ]
        if let model, !model.isEmpty {
            args.append(contentsOf: ["--model", model])
        }
        args.append("-") // read prompt from stdin

        // Keep static system prompt at the exact start for Codex Prefix Prompt Caching
        let combinedPrompt = """
        [SYSTEM INSTRUCTIONS]
        \(systemPrompt)

        \(userPrompt)
        """

        let res = try await runCancellableProcess(
            executablePath: binaryPath,
            arguments: args,
            stdinText: combinedPrompt,
            timeout: timeout
        )

        if res.exitCode != 0 {
            let errDetail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let outDetail = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AIProviderError.processFailed(res.exitCode, errDetail.isEmpty ? outDetail : errDetail)
        }

        if let outText = try? String(contentsOf: outURL, encoding: .utf8), !outText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try decodeEmbeddedJSON(outText, as: T.self)
        }

        return try decodeEmbeddedJSON(res.stdout, as: T.self)
    }
}
