//
//  AgentTitleService.swift
//  Perch
//
//  Generates the short display titles the Agents tab shows for runs — a 2–4
//  word noun phrase ("F1 cards report"), never the user's raw prompt. The
//  heuristic `AgentTaskTitle.summarize` renders instantly as a fallback; one
//  cheap model call per distinct task swaps in the real title when it lands.
//  Finished runs persist their title into `AgentRunRecord`, so history never
//  re-generates.
//

import Foundation

@MainActor
final class AgentTitleService: ObservableObject {

    static let shared = AgentTitleService()

    /// Task description → generated short title. In-memory only; records
    /// carry their title durably.
    @Published private(set) var generatedTitles: [String: String] = [:]

    private var tasksInFlight: Set<String> = []

    private static let workerBaseURL = AppBundleConfiguration.stringValue(forKey: "WorkerBaseURL")
        ?? "https://your-worker-name.your-subdomain.workers.dev"

    /// Built lazily so app start-up never constructs a network client / fires
    /// its TLS warm-up.
    private lazy var claudeAPI = ClaudeAPI(
        proxyURL: "\(Self.workerBaseURL)/chat", model: "claude-sonnet-4-6"
    )

    private static let systemPrompt = """
        You name background agent tasks. Reply with ONLY a short title for the \
        given task: 2 to 4 words, a compact noun phrase, no quotes, no trailing \
        punctuation. Capture the subject, not the verb chain. \
        Example: "Create a report about F1 cards and email it to Sam" → "F1 cards report".
        """

    /// The best title currently available for a task: the generated one if it
    /// has landed, else the instant heuristic. Kicks off generation on first
    /// sight of a task. Safe to call from a view body — it only reads published
    /// state synchronously; generation happens async.
    func title(for task: String) -> String {
        if let generated = generatedTitles[task] { return generated }
        generateTitleIfNeeded(for: task)
        return AgentTaskTitle.summarize(task)
    }

    /// The generated title if one has landed (for persisting into a history
    /// record), without triggering generation.
    func cachedTitle(for task: String) -> String? {
        generatedTitles[task]
    }

    private func generateTitleIfNeeded(for task: String) {
        guard generatedTitles[task] == nil, !tasksInFlight.contains(task) else { return }
        tasksInFlight.insert(task)
        Task { [weak self] in
            guard let self else { return }
            defer { self.tasksInFlight.remove(task) }
            do {
                let response = try await self.claudeAPI.analyzeImage(
                    images: [],
                    systemPrompt: Self.systemPrompt,
                    userPrompt: task,
                    maxTokens: 24
                )
                if let title = Self.sanitize(response.text) {
                    self.generatedTitles[task] = title
                }
            } catch {
                // The heuristic fallback stays on screen; a later sighting of
                // the task retries.
                print("⚠️ AgentTitleService: title generation failed: \(error.localizedDescription)")
            }
        }
    }

    /// Defends against a chatty model reply: strips quotes/punctuation, takes
    /// the first line, clamps to 5 words. nil when nothing usable remains.
    private static func sanitize(_ raw: String) -> String? {
        var title = raw
            .components(separatedBy: .newlines)[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’.!,"))
        let words = title.split(separator: " ")
        if words.count > 5 {
            title = words.prefix(5).joined(separator: " ")
        }
        guard !title.isEmpty else { return nil }
        return title
    }
}
