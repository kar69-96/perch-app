//
//  PerchAgentChannelClient.swift
//  notch
//
//  The transport half of the v5 integration: a URLSessionWebSocketTask
//  to the agent's /channel plus a plain POST to /receive. Decoded
//  messages stream out; the owner (PerchAgentManager) decides what to do
//  with them. Modeled on AssemblyAIStreamingTranscriptionProvider's
//  socket usage, simplified with async receive.
//

import Foundation

actor PerchAgentChannelClient {
    enum ChannelError: Error, LocalizedError {
        case badConfiguration
        case notConnected
        case receiveFailed(String)

        var errorDescription: String? {
            switch self {
            case .badConfiguration: return "the agent base URL is not usable"
            case .notConnected: return "the agent channel is not connected"
            case .receiveFailed(let detail): return "agent channel dropped: \(detail)"
            }
        }
    }

    private var webSocketTask: URLSessionWebSocketTask?
    private var messageStreamContinuation:
        AsyncStream<PerchAgentChannelMessage>.Continuation?
    private var messageStream: AsyncStream<PerchAgentChannelMessage>?

    /// The decoded inbound messages. A finished stream means the
    /// connection dropped — the owner reconnects and calls connect again
    /// (a fresh stream is created per connect; a finished AsyncStream is
    /// terminal, same lesson as the sidecar IPC client).
    func messages() -> AsyncStream<PerchAgentChannelMessage> {
        if let existingStream = messageStream { return existingStream }
        let stream = AsyncStream<PerchAgentChannelMessage> { continuation in
            self.messageStreamContinuation = continuation
        }
        messageStream = stream
        return stream
    }

    func connect() throws {
        guard let channelURL = PerchAgentProcessSupervisor.channelURL else {
            throw ChannelError.badConfiguration
        }
        recreateMessageStream()
        let task = URLSession.shared.webSocketTask(with: channelURL)
        webSocketTask = task
        task.resume()
        Task { await self.receiveLoop(on: task) }
    }

    func disconnect() {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        messageStreamContinuation?.finish()
    }

    var isConnected: Bool {
        webSocketTask?.state == .running
    }

    func send(replyDictionary: [String: Any]) async throws {
        guard let task = webSocketTask else { throw ChannelError.notConnected }
        let replyData = try JSONSerialization.data(withJSONObject: replyDictionary)
        guard let replyString = String(data: replyData, encoding: .utf8) else {
            throw ChannelError.notConnected
        }
        try await task.send(.string(replyString))
    }

    /// POST the user's task to /receive; returns the task id.
    nonisolated func submitTask(_ taskText: String) async throws -> String {
        guard let receiveURL = PerchAgentProcessSupervisor.receiveURL else {
            throw ChannelError.badConfiguration
        }
        var request = URLRequest(url: receiveURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["task": taskText])
        let (responseData, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200,
              let responseObject = try? JSONSerialization.jsonObject(
                  with: responseData) as? [String: Any],
              let taskId = responseObject["task_id"] as? String
        else {
            throw ChannelError.receiveFailed(
                "POST /receive did not return a task id")
        }
        return taskId
    }

    private func recreateMessageStream() {
        messageStreamContinuation?.finish()
        messageStream = nil
        messageStreamContinuation = nil
        _ = messages()
    }

    private func receiveLoop(on task: URLSessionWebSocketTask) async {
        while webSocketTask === task {
            do {
                let rawMessage = try await task.receive()
                guard case .string(let messageText) = rawMessage,
                      let messageData = messageText.data(using: .utf8),
                      let messageDictionary = try? JSONSerialization.jsonObject(
                          with: messageData) as? [String: Any],
                      let decodedMessage = PerchAgentChannelMessage.from(
                          messageDictionary: messageDictionary)
                else { continue }  // unknown/malformed messages are ignored
                messageStreamContinuation?.yield(decodedMessage)
            } catch {
                if webSocketTask === task {
                    webSocketTask = nil
                    messageStreamContinuation?.finish()
                }
                return
            }
        }
    }
}
