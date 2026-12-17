//
//  AgentTitleService.swift
//  Perch
//
//  Generates the short display titles the Agents tab shows for runs — a 2–4
//  word noun phrase ("F1 cards report"), never the user's raw prompt. The
//  heuristic `AgentTaskTitle.summarize` renders instantly as a fallback; one
//  cheap call per distinct task swaps in the real title when it lands.
//  Finished runs persist their title into `AgentRunRecord`, so history never
//  re-generates.
//
//  This talks to the gateway's dedicated `/title` route, NOT to `/chat`.
//
//  That distinction is the whole bug fix. `/chat` deliberately discards the model
//  the caller asks for and re-routes to the cheapest capable provider — right for a
//  free-form answer, fatal for a call whose entire value is OBEYING A SYSTEM PROMPT.
//  It served titling requests with `perplexity/sonar`, a search model, which ignored
//  "reply with only a short title" and tried to ANSWER the task. Combined with a
//  sanitizer that clamped any reply to five words, users saw agent runs titled
//  "I cannot directly create a" — a refusal, truncated into something title-shaped.
//
//  So: the title path is now isolated from the agent/chat path end to end. `/title`
//  pins its model, owns the prompt, and validates the reply server-side. Everything
//  below treats a title as OPTIONAL — when the gateway can't produce a real one it
//  says so, and we keep the local heuristic, which is built from the user's own
//  words and is always better than laundered prose.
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

    private static var titleURL: URL? { URL(string: "\(workerBaseURL)/title") }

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
            // A nil title is a normal answer, not an error: the gateway rejected a
            // reply that wasn't a title, or an older gateway has no /title route at
            // all. Either way the heuristic stays on screen — never overwrite a good
            // title with a bad one.
            if let title = await Self.requestTitle(for: task) {
                self.generatedTitles[task] = title
            }
        }
    }

    /// One isolated call to the gateway's `/title` route. Returns nil on any failure,
    /// on a non-200, or when the gateway judged the model's reply not to be a title.
    private static func requestTitle(for task: String) async -> String? {
        guard let titleURL else { return nil }

        var request = URLRequest(url: titleURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Identify this install to the gateway (per-install auth + rate limiting), the
        // same way every other proxied route does.
        if let installToken = PerchInstallIdentity.currentInstallToken() {
            request.setValue(installToken, forHTTPHeaderField: "X-Perch-Install-Token")
        }
        request.httpBody = try? JSONEncoder().encode(TitleRequest(task: task))
        guard request.httpBody != nil else { return nil }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode)
            else { return nil }
            let decoded = try JSONDecoder().decode(TitleResponse.self, from: data)
            // Validate again on this side. The gateway already rejects prose, but a title
            // is displayed to the user and an old or misbehaving gateway must not be able
            // to put a sentence in the Agents tab.
            return decoded.title.flatMap(validated)
        } catch {
            print("⚠️ AgentTitleService: title request failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// The reply if it is actually a title, else nil. Mirrors the gateway's check.
    ///
    /// Note what this deliberately does NOT do: truncate. The old version clamped any
    /// reply to five words, which is precisely how a refusal ("I cannot directly create
    /// a" — exactly five words) became a title. An over-long or prose-shaped reply is a
    /// FAILURE to be rejected, not a string to be trimmed into shape.
    static func validated(_ raw: String) -> String? {
        let title = raw
            .components(separatedBy: .newlines)[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’.!,"))
        guard !title.isEmpty else { return nil }

        let lowered = title.lowercased()
        let prosePrefixes = [
            "i cannot", "i can't", "i am unable", "i'm unable", "i don't", "i do not",
            "sorry", "unfortunately", "as an ai", "i'll", "i will", "let me",
            "here is", "here's", "sure", "certainly", "the most", "to ",
        ]
        if prosePrefixes.contains(where: { lowered.hasPrefix($0) }) { return nil }

        // Sentence punctuation mid-string, or markdown, means prose rather than a title.
        if title.range(of: "[.!?;:]\\s", options: .regularExpression) != nil
            || title.contains("**") || title.contains("](")
        {
            return nil
        }

        guard title.split(separator: " ").count <= 5 else { return nil }
        return title
    }

    private struct TitleRequest: Encodable {
        let task: String
    }

    private struct TitleResponse: Decodable {
        let title: String?
    }
}
