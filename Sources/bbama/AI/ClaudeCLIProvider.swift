import Foundation

/// Adapter for local Claude Code CLI (`claude -p`) preserving user subscription OAuth while minimizing overhead & maximizing Prompt Cache hits.
struct ClaudeCLIProvider: AIProvider {
    let kind: AIProviderKind = .claude
    let binaryPath: String
    /// Optional gateway address (e.g. ocx, magpie). Empty keeps the previous arguments and environment unchanged.
    var baseURL: String = ""

    private struct ClaudeEnvelope: Decodable {
        let is_error: Bool?
        let result: String?
        let structured_output: AnyCodableJSON?
    }

    func completeJSON<T: Decodable & Sendable>(
        systemPrompt: String,
        userPrompt: String,
        jsonSchema: String,
        model: String?,
        timeout: TimeInterval
    ) async throws -> T {
        let gateway = try AIGatewayURL.resolved(baseURL)
        let args = Self.arguments(systemPrompt: systemPrompt, jsonSchema: jsonSchema, model: model)

        let res = try await runCancellableProcess(
            executablePath: binaryPath,
            arguments: args,
            stdinText: userPrompt,
            timeout: timeout,
            environmentOverrides: Self.environmentOverrides(gateway: gateway)
        )

        if res.exitCode != 0 {
            let errDetail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let outDetail = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AIProviderError.processFailed(res.exitCode, errDetail.isEmpty ? outDetail : errDetail)
        }

        return try parseClaudeOutput(res.stdout)
    }

    /// `--setting-sources ""` stays in place: the user's own claude settings (hooks, plugins, MCP) are never loaded.
    static func arguments(systemPrompt: String, jsonSchema: String, model: String?) -> [String] {
        var args = [
            "-p",
            "--output-format", "json",
            "--json-schema", jsonSchema,
            "--system-prompt", systemPrompt,
            "--strict-mcp-config",
            "--mcp-config", "{\"mcpServers\":{}}",
            "--setting-sources", "",
            "--tools", "",
            "--no-session-persistence",
            "--disable-slash-commands",
            "--effort", "low"
        ]
        if let model, !model.isEmpty {
            args.append(contentsOf: ["--model", model])
        }
        return args
    }

    /// Only `ANTHROPIC_BASE_URL` is added, and only when a gateway is configured.
    static func environmentOverrides(gateway: String?) -> [String: String] {
        guard let gateway else { return [:] }
        return ["ANTHROPIC_BASE_URL": gateway]
    }

    private func parseClaudeOutput<T: Decodable>(_ raw: String) throws -> T {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else {
            throw AIProviderError.invalidJSON("Empty stdout from claude")
        }

        let decoder = JSONDecoder()

        // 1. Standard Claude `--output-format json` envelope with `structured_output` or `result`
        if let jsonObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let isError = jsonObj["is_error"] as? Bool, isError {
                let msg = (jsonObj["result"] as? String) ?? "Claude CLI returned is_error=true"
                throw AIProviderError.processFailed(1, msg)
            }
            if let structured = jsonObj["structured_output"] {
                let sData = try JSONSerialization.data(withJSONObject: structured)
                return try decoder.decode(T.self, from: sData)
            }
            if let resultStr = jsonObj["result"] as? String {
                return try decodeEmbeddedJSON(resultStr, as: T.self)
            }
        }

        // 2. Fallback: raw JSON directly
        return try decodeEmbeddedJSON(trimmed, as: T.self)
    }
}

private struct AnyCodableJSON: Decodable {}

func decodeEmbeddedJSON<T: Decodable>(_ text: String, as type: T.Type) throws -> T {
    let decoder = JSONDecoder()
    var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.hasPrefix("```") {
        if let firstNewline = cleaned.firstIndex(of: "\n") {
            cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
        }
        if cleaned.hasSuffix("```") {
            cleaned = String(cleaned.dropLast(3))
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let data = cleaned.data(using: .utf8), let direct = try? decoder.decode(T.self, from: data) {
        return direct
    }
    if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") {
        let slice = String(cleaned[start...end])
        if let data = slice.data(using: .utf8) {
            return try decoder.decode(T.self, from: data)
        }
    }
    throw AIProviderError.invalidJSON(String(cleaned.prefix(300)))
}
