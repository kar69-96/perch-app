//
//  PerchAgentManager.swift
//  notch
//
//  The app-side owner of the v5 agent (dev-gated by PerchAgentV5Enabled):
//  keeps the service running and the channel connected, submits tasks to
//  POST /receive, serves followups (screenshots automatically; permission
//  requests through a consent card that NEVER auto-expires — the agent
//  applies no timeout and re-sends on reconnect), and hands completions
//  to the companion layer (escalated is presented as "Perch needs you",
//  never as success).
//
//  The app stays senses + consent + rendering; the brain is the service.
//

import Foundation

@MainActor
final class PerchAgentManager: ObservableObject {
    static let enabledFlagKey = "PerchAgentV5Enabled"

    static var isEnabled: Bool {
        AppBundleConfiguration.isFlagEnabled(forKey: enabledFlagKey)
    }

    /// The one pending consent card (agent-side queueing means at most one
    /// unanswered permission followup per task; across tasks we queue).
    @Published private(set) var pendingPermissionRequest: PerchAgentPermissionRequest?

    var onCompletion: ((PerchAgentCompletion) -> Void)?
    var onFailureToStart: ((String) -> Void)?

    private let processSupervisor = PerchAgentProcessSupervisor()
    private let channelClient = PerchAgentChannelClient()
    private var messageConsumptionTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var queuedPermissionRequests: [PerchAgentPermissionRequest] = []
    // Reconnects re-deliver: the agent re-sends unanswered followups and
    // unacked completes, so both sides of the wire must be idempotent.
    private var acknowledgedDeliveryIds: Set<String> = []

    // MARK: - Lifecycle

    func startTask(_ taskText: String) async {
        do {
            try await connectIfNeeded()
            let taskId = try await channelClient.submitTask(taskText)
            NSLog("PerchAgentManager: task submitted (%@)", taskId)
        } catch {
            NSLog("PerchAgentManager: task submission failed: %@",
                  error.localizedDescription)
            onFailureToStart?(error.localizedDescription)
        }
    }

    func shutdown() {
        reconnectTask?.cancel()
        messageConsumptionTask?.cancel()
        Task { await channelClient.disconnect() }
        processSupervisor.terminate()
    }

    private func connectIfNeeded() async throws {
        try await processSupervisor.ensureRunning()
        guard await !channelClient.isConnected else { return }
        try await channelClient.connect()
        startConsumingMessages()
    }

    private func startConsumingMessages() {
        messageConsumptionTask?.cancel()
        messageConsumptionTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.channelClient.messages()
            for await message in stream {
                self.handle(message)
            }
            // Stream finished = connection dropped. The agent buffers, so
            // a quiet retry loop is enough; it re-sends on reconnect.
            self.scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            defer { self?.reconnectTask = nil }
            for attemptNumber in 1...20 {
                try? await Task.sleep(
                    nanoseconds: UInt64(min(attemptNumber, 10)) * 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if (try? await self.connectIfNeeded()) != nil { return }
            }
        }
    }

    // MARK: - Inbound messages

    private func handle(_ message: PerchAgentChannelMessage) {
        switch message {
        case .screenshotFollowup(let screenshotFollowup):
            Task { await self.serveScreenshotFollowup(screenshotFollowup) }
        case .permissionsFollowup(let permissionRequest):
            enqueuePermissionRequest(permissionRequest)
        case .complete(let completion):
            handleCompletion(completion)
        }
    }

    private func serveScreenshotFollowup(
        _ screenshotFollowup: PerchAgentScreenshotFollowup
    ) async {
        do {
            let imageBase64 = try await PerchAgentScreenshotService.captureBase64PNG(
                target: screenshotFollowup.target)
            try await channelClient.send(
                replyDictionary: PerchAgentChannelReply.screenshotResponse(
                    followupId: screenshotFollowup.followupId,
                    imageBase64: imageBase64,
                    capturedAt: ISO8601DateFormatter().string(from: Date())))
        } catch {
            // No error shape on this wire: not answering lets the agent's
            // short screenshot timeout degrade the gather honestly.
            NSLog("PerchAgentManager: screenshot followup unserved: %@",
                  error.localizedDescription)
        }
    }

    private func enqueuePermissionRequest(
        _ permissionRequest: PerchAgentPermissionRequest
    ) {
        // Idempotency on re-sent followups: already showing or queued →
        // nothing to do.
        if pendingPermissionRequest?.followupId == permissionRequest.followupId
            || queuedPermissionRequests.contains(where: {
                $0.followupId == permissionRequest.followupId
            })
        {
            return
        }
        if pendingPermissionRequest == nil {
            pendingPermissionRequest = permissionRequest
            NotificationCenter.default.post(
                name: .perchAgentAttentionRequired, object: nil)
        } else {
            queuedPermissionRequests.append(permissionRequest)
        }
    }

    /// Called from the consent card. Replies on the channel and promotes
    /// the next queued request, if any.
    func respondToPermissionRequest(granted: Bool) {
        guard let permissionRequest = pendingPermissionRequest else { return }
        pendingPermissionRequest = nil
        Task {
            try? await channelClient.send(
                replyDictionary: PerchAgentChannelReply.permissionsResponse(
                    followupId: permissionRequest.followupId,
                    granted: granted,
                    toolName: permissionRequest.toolName))
        }
        if !queuedPermissionRequests.isEmpty {
            let nextPermissionRequest = queuedPermissionRequests.removeFirst()
            pendingPermissionRequest = nextPermissionRequest
            NotificationCenter.default.post(
                name: .perchAgentAttentionRequired, object: nil)
        }
    }

    private func handleCompletion(_ completion: PerchAgentCompletion) {
        // Always ack (the agent re-sends until acked); render only once.
        Task {
            try? await channelClient.send(
                replyDictionary: PerchAgentChannelReply.completeAcknowledgement(
                    deliveryId: completion.deliveryId))
        }
        guard !acknowledgedDeliveryIds.contains(completion.deliveryId) else { return }
        acknowledgedDeliveryIds.insert(completion.deliveryId)
        onCompletion?(completion)
    }
}
