//
//  PerchAgentProcessSupervisor.swift
//  notch
//
//  Owns the v5 agent service process (uvicorn). Mirrors
//  BrowserSubagentProcessSupervisor: the agent must be the app's OWN
//  child (that is what makes macOS permission grants persist), spawned
//  from a staged directory outside ~/Downloads (macOS denies a child
//  exec/read under the repo checkout — the dev build stages the agent
//  into ~/.perch-dev-agent and points PerchAgentPath there).
//

import Foundation

final class PerchAgentProcessSupervisor {
    private static let agentPathInfoKey = "PerchAgentPath"
    private static let agentBaseURLInfoKey = "PerchAgentBaseURL"

    static let defaultBaseURLString = "http://127.0.0.1:8765"

    /// Where the agent serves. The plist override wins (the dev build
    /// writes it); the default matches the agent's own default port.
    static var baseURLString: String {
        AppBundleConfiguration.stringValue(forKey: agentBaseURLInfoKey)
            ?? defaultBaseURLString
    }

    static var channelURL: URL? {
        guard var components = URLComponents(string: baseURLString) else { return nil }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path = "/channel"
        return components.url
    }

    static var receiveURL: URL? {
        URL(string: baseURLString + "/receive")
    }

    enum SupervisorError: Error, LocalizedError {
        case agentPathMissing
        case serviceEntryMissing(String)
        case serviceNeverAnswered

        var errorDescription: String? {
            switch self {
            case .agentPathMissing:
                return "PerchAgentPath is not configured — no agent to spawn"
            case .serviceEntryMissing(let path):
                return "no runnable agent venv at \(path) — stage it (uv sync) first"
            case .serviceNeverAnswered:
                return "the agent process started but never answered on its port"
            }
        }
    }

    private var agentProcess: Process?

    var isRunning: Bool { agentProcess?.isRunning ?? false }

    /// Idempotent: spawns the agent if needed and waits until it answers.
    func ensureRunning() async throws {
        if await Self.serviceAnswers() { return }
        guard !isRunning else {
            try await waitUntilServiceAnswers()
            return
        }
        guard
            let agentDirectoryPath = AppBundleConfiguration.stringValue(
                forKey: Self.agentPathInfoKey)
        else {
            throw SupervisorError.agentPathMissing
        }
        let pythonPath = agentDirectoryPath + "/.venv/bin/python"
        guard FileManager.default.isExecutableFile(atPath: pythonPath) else {
            throw SupervisorError.serviceEntryMissing(pythonPath)
        }
        try launchAgent(agentDirectoryPath: agentDirectoryPath)
        try await waitUntilServiceAnswers()
    }

    func terminate() {
        agentProcess?.terminate()
        agentProcess = nil
    }

    private func launchAgent(agentDirectoryPath: String) throws {
        let port = URLComponents(string: Self.baseURLString)?.port ?? 8765
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Login shell, matching the sidecar spawn: picks up the user's
        // toolchain; the agent loads its own staged .env for keys.
        let command =
            "cd \(Self.shellQuote(agentDirectoryPath)) && exec .venv/bin/python -m uvicorn "
            + "--factory perch_agent.api.server:create_default_app --port \(port)"
        process.arguments = ["-lc", command]
        var environment = ProcessInfo.processInfo.environment
        environment["PERCH_SUPPORT_DIRECTORY"] = PerchSupportPaths.supportDirectoryURL.path
        process.environment = environment
        if let logHandle = Self.agentLogFileHandle() {
            process.standardOutput = logHandle
            process.standardError = logHandle
        }
        try process.run()
        agentProcess = process
    }

    private func waitUntilServiceAnswers(timeoutSeconds: Double = 60) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await Self.serviceAnswers() { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        throw SupervisorError.serviceNeverAnswered
    }

    /// One cheap readiness probe: FastAPI answers /openapi.json once up.
    private static func serviceAnswers() async -> Bool {
        guard let probeURL = URL(string: baseURLString + "/openapi.json") else {
            return false
        }
        var request = URLRequest(url: probeURL)
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let httpResponse = response as? HTTPURLResponse
        else { return false }
        return httpResponse.statusCode == 200
    }

    private static func agentLogFileHandle() -> FileHandle? {
        let logURL = PerchSupportPaths.file("agent-v5.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return nil }
        handle.seekToEndOfFile()
        if let marker = "===== agent launch \(ISO8601DateFormatter().string(from: Date())) =====\n"
            .data(using: .utf8)
        {
            handle.write(marker)
        }
        return handle
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
