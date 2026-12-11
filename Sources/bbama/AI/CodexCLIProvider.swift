import Foundation

/// Adapter for local OpenAI Codex CLI (`codex exec`) with ephemeral execution, isolated config, and schema-validated JSON output.
struct CodexCLIProvider: AIProvider {
    let kind: AIProviderKind = .codex
    let binaryPath: String
    /// Optional gateway address (e.g. ocx). Empty keeps the previous arguments and environment unchanged.
    var baseURL: String = ""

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

        let gateway = try AIGatewayURL.resolved(baseURL)
        let args = Self.arguments(schemaPath: schemaURL.path, outputPath: outURL.path, model: model, gateway: gateway)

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

    /// `--ignore-user-config` stays in place: the user's own codex config (MCP servers, hooks, notify) is never loaded.
    /// With a gateway, only `openai_base_url` is added as a `-c` override (the URL is pre-validated: printable ASCII, no quotes or backslashes).
    static func arguments(schemaPath: String, outputPath: String, model: String?, gateway: String?) -> [String] {
        var args = [
            "exec",
            "--ephemeral",
            "--skip-git-repo-check",
            "--ignore-user-config",
            "--ignore-rules",
            "--sandbox", "read-only",
            "-c", "model_reasoning_effort=\"low\""
        ]
        if let gateway {
            args.append(contentsOf: ["-c", "openai_base_url=\"\(gateway)\""])
        }
        args.append(contentsOf: [
            "--output-schema", schemaPath,
            "--output-last-message", outputPath,
            "--color", "never"
        ])
        if let model, !model.isEmpty {
            args.append(contentsOf: ["--model", model])
        }
        args.append("-") // read prompt from stdin
        return args
    }
}
