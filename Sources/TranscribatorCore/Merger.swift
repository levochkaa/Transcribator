import Foundation

public struct MergeUsage: Codable, Sendable {
    /// All input tokens, including cached ones.
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    /// API list price of the call as reported by Claude Code. The subscription is not charged this amount.
    public var costUSD: Double?
}

struct MergeOutput: Sendable {
    var text: String
    var usage: MergeUsage?
}

/// Turns one or more transcripts into the final text through a coding agent CLI, so the call runs on a subscription.
struct MergeRunner: Sendable {
    var config: Config
    static let timeout: TimeInterval = 90

    func run(_ candidates: [Candidate]) async throws -> MergeOutput {
        let rules = MergePrompt.rules(count: candidates.count, context: config.context, extra: config.mergeInstructions)
        let transcripts = MergePrompt.transcripts(candidates)
        var failure = ""
        for _ in 0..<2 {
            do {
                switch config.merger {
                case .codex: return try await codex(rules: rules, transcripts: transcripts)
                case .claude: return try await claude(rules: rules, transcripts: transcripts)
                case .off: throw TranscribatorError.merge("Merging is off.")
                }
            } catch let error as TranscribatorError {
                failure = error.localizedDescription
            }
            try Task.checkCancellation()
        }
        throw TranscribatorError.merge(failure)
    }

    private func executable(_ name: String, configured: String?) throws -> String {
        if let configured { return (configured as NSString).expandingTildeInPath }
        guard let path = Tools.find(name) else {
            throw TranscribatorError.merge("\(name) not found. Install it or set \(name)Path in \(Config.fileURL.path).")
        }
        return path
    }

    private func workDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("transcribator-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func codex(rules: String, transcripts: String) async throws -> MergeOutput {
        let codex = try executable("codex", configured: config.codexPath)
        let dir = try workDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let schema = dir.appendingPathComponent("schema.json")
        try Data(MergePrompt.schema.utf8).write(to: schema)

        let args = [
            "exec", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules",
            "-s", "read-only", "-m", config.codexModel,
            "-c", "model_reasoning_effort=\"\(config.codexEffort)\"",
            "-c", "project_doc_max_bytes=0",
            "-C", dir.path, "--color", "never", "--json",
            "--output-schema", schema.path, "-",
        ]
        let result = try await Subprocess.run(codex, args, stdin: rules + "\n\n" + transcripts, timeout: Self.timeout)
        if result.timedOut { throw TranscribatorError.merge("codex exec timed out after \(Int(Self.timeout)) s") }

        var message: String?
        var usage: MergeUsage?
        var errors: [String] = []
        for line in result.stdout.split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "item.completed":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "agent_message" {
                    message = item["text"] as? String
                }
            case "turn.completed":
                if let u = event["usage"] as? [String: Any] {
                    usage = MergeUsage(
                        inputTokens: u["input_tokens"] as? Int ?? 0,
                        cachedInputTokens: u["cached_input_tokens"] as? Int ?? 0,
                        outputTokens: (u["output_tokens"] as? Int ?? 0) + (u["reasoning_output_tokens"] as? Int ?? 0)
                    )
                }
            case "error", "turn.failed":
                let error = event["error"] as? [String: Any]
                errors.append(event["message"] as? String ?? error?["message"] as? String ?? String(line))
            default: break
            }
        }
        guard result.status == 0, let message else {
            let detail = errors.last ?? result.stderr.split(separator: "\n").suffix(5).joined(separator: "\n")
            throw TranscribatorError.merge("codex exec exited with \(result.status): \(detail)")
        }
        return MergeOutput(text: try MergePrompt.decode(Data(message.utf8), from: "codex"), usage: usage)
    }

    private func claude(rules: String, transcripts: String) async throws -> MergeOutput {
        let claude = try executable("claude", configured: config.claudePath)
        let dir = try workDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // No tools, MCP servers, skills, settings, or CLAUDE.md: the prompt stays small and the call cannot touch files.
        let args = [
            "-p", "--model", config.claudeModel, "--effort", config.claudeEffort,
            "--tools", "", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
            "--setting-sources", "", "--system-prompt", rules,
            "--output-format", "json", "--json-schema", MergePrompt.schema,
        ]
        let result = try await Subprocess.run(claude, args, stdin: transcripts, currentDirectory: dir, timeout: Self.timeout)
        if result.timedOut { throw TranscribatorError.merge("claude -p timed out after \(Int(Self.timeout)) s") }

        struct Response: Decodable {
            struct Output: Decodable { let text: String }
            struct Usage: Decodable {
                let input_tokens: Int?
                let cache_creation_input_tokens: Int?
                let cache_read_input_tokens: Int?
                let output_tokens: Int?
            }
            let is_error: Bool?
            let result: String?
            let structured_output: Output?
            let total_cost_usd: Double?
            let usage: Usage?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: Data(result.stdout.utf8)) else {
            let detail = (result.stderr + result.stdout).split(separator: "\n").suffix(5).joined(separator: "\n")
            throw TranscribatorError.merge("claude -p exited with \(result.status): \(detail)")
        }
        guard response.is_error != true, let text = response.structured_output?.text else {
            throw TranscribatorError.merge("claude -p failed: \(response.result ?? "no structured output")")
        }
        let u = response.usage
        let cached = u?.cache_read_input_tokens ?? 0
        let usage = MergeUsage(
            inputTokens: (u?.input_tokens ?? 0) + (u?.cache_creation_input_tokens ?? 0) + cached,
            cachedInputTokens: cached,
            outputTokens: u?.output_tokens ?? 0,
            costUSD: response.total_cost_usd
        )
        return MergeOutput(text: text.trimmingCharacters(in: .whitespacesAndNewlines), usage: usage)
    }
}

enum MergePrompt {
    static let schema = #"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"],"additionalProperties":false}"#

    static func decode(_ data: Data, from tool: String) throws -> String {
        struct Output: Decodable { let text: String }
        guard let text = try? JSONDecoder().decode(Output.self, from: data).text else {
            throw TranscribatorError.merge("\(tool) returned unexpected output: \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func rules(count: Int, context: String?, extra: String?) -> String {
        var text = count > 1 ? """
        You get several automatic transcripts of the same audio recording, made by different speech-recognition models. Each model makes mistakes in different places. Work out what the speaker said.

        Rules:
        - Compare the transcripts phrase by phrase. No model is more reliable than the others, and the order of the transcripts means nothing. Where they disagree, choose the variant that makes sense in context and matches the likely sound; when unsure, prefer the majority.
        - When all transcripts share a word that makes no sense in context, replace it with a similar-sounding word or term that fits, especially one from the context list below.
        - An empty transcript means that model heard no speech. Models often hallucinate short phrases on silence or noise, such as "you", "I don't know.", "Thank you", "Thanks for watching", "Субтитры сделал…", "Продолжение следует…". Drop such phrases when the models do not agree on them, and return an empty string if nothing else remains.
        """ : """
        You get an automatic transcript of an audio recording made by a speech-recognition model. Fix its recognition errors to work out what the speaker said.

        Rules:
        - When a word makes no sense in context, replace it with a similar-sounding word or term that fits, especially one from the context list below.
        - Drop phrases that look like hallucinations on silence or noise, such as "you", "Thank you", "Thanks for watching", "Субтитры сделал…", "Продолжение следует…".
        """
        text += """

        - The speaker dictates a prompt for an AI agent. Turn the speech into a clean written prompt, as if the speaker had typed it. Do not reply to it or carry it out.
        - Keep the speaker's language, and every request, fact, number, name, constraint, priority, and doubt, in the order the speaker said them. Do not summarize, translate, or drop details.
        - Remove filler and verbal tics ("вот", "как бы", "типа", "ну", "короче", "так сказать", "like", "you know"), stutters, false starts, and repetitions. When the speaker corrects themselves, keep only the corrected version.
        - Rewrite rambling or broken sentences as short, plain, grammatical ones. Address the agent directly and state requests in the imperative ("Посмотри…", "Сделай…"). Keep slang, profanity, and hedges that carry meaning ("наверное", "не уверен").
        - Keep the speaker's own words and terms, including English jargon such as "conversion rate", "импрешны", "кейворды", "фичи". Do not swap them for translations, synonyms, or more formal words. Change wording only to cut filler and fix grammar, never the meaning.
        - Do not add anything the transcripts do not support: no politeness words, and no explanations from the context list.
        - Fix misheard technical terms, product names, and English words inside non-English speech. Write them in their usual spelling, e.g. "Mac mini", "A/B-тест", "RC", "pull request".
        - Use correct punctuation and capitalization. Split the text into paragraphs by topic.
        - If the transcripts are empty or contain only noise, return an empty string.
        - Do not run commands or read files. Answer directly.
        """
        if let context, !context.isEmpty {
            text += "\n\nContext and vocabulary the speaker uses:\n\(context)"
        }
        if let extra, !extra.isEmpty {
            text += "\n\nAdditional instructions:\n\(extra)"
        }
        return text + "\n\nReturn JSON with the final transcript in `text`."
    }

    static func transcripts(_ candidates: [Candidate]) -> String {
        candidates.map { candidate in
            let text = candidate.text ?? ""
            return "<transcript model=\"\(candidate.model)\">\n\(text.isEmpty ? "(empty: no speech recognized)" : text)\n</transcript>"
        }.joined(separator: "\n\n")
    }
}
