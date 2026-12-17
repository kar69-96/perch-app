//
//  PerchAgentProtocol.swift
//  notch
//
//  Wire vocabulary for the v5 agent channel (see the backend's
//  agent/perch_agent/api/channel_socket.py — the source of truth for
//  these shapes).
//
//  agent → app over ws://…/channel:
//      {"type": "followup", "followup_id", "payload": {…}}     (screenshot | request_permissions)
//      {"type": "complete", "delivery_id", "payload": {…}}
//  app → agent:
//      {"type": "followup_response", "followup_id", "payload": {…}}
//      {"type": "complete_ack", "delivery_id"}
//
//  The agent re-sends unanswered followups and unacked completes on every
//  reconnect, so the app must be idempotent on repeated followup_id /
//  delivery_id. Dictionaries rather than Codable, matching
//  BrowserSubagentProtocol.swift (heterogeneous payloads + base64 blobs).
//

import Foundation

/// One inbound message from the agent, decoded from the channel.
enum PerchAgentChannelMessage {
    case screenshotFollowup(PerchAgentScreenshotFollowup)
    case permissionsFollowup(PerchAgentPermissionRequest)
    case complete(PerchAgentCompletion)

    /// The single decode seam — malformed messages return nil and are
    /// ignored (never crash the read loop).
    static func from(messageDictionary: [String: Any]) -> PerchAgentChannelMessage? {
        guard let messageType = messageDictionary["type"] as? String else { return nil }
        switch messageType {
        case "followup":
            guard let followupId = messageDictionary["followup_id"] as? String,
                  let payload = messageDictionary["payload"] as? [String: Any],
                  let payloadType = payload["type"] as? String else { return nil }
            let taskId = payload["task_id"] as? String ?? ""
            switch payloadType {
            case "screenshot":
                let target = payload["target"] as? String ?? "active_window"
                return .screenshotFollowup(
                    PerchAgentScreenshotFollowup(
                        followupId: followupId, taskId: taskId, target: target))
            case "request_permissions":
                guard let toolName = payload["tool"] as? String else { return nil }
                let reason = payload["reason"] as? String ?? ""
                return .permissionsFollowup(
                    PerchAgentPermissionRequest(
                        followupId: followupId, taskId: taskId,
                        toolName: toolName, reason: reason))
            default:
                return nil
            }
        case "complete":
            guard let deliveryId = messageDictionary["delivery_id"] as? String,
                  let payload = messageDictionary["payload"] as? [String: Any],
                  let status = payload["status"] as? String else { return nil }
            return .complete(
                PerchAgentCompletion(
                    deliveryId: deliveryId,
                    taskId: payload["task_id"] as? String ?? "",
                    status: status,
                    output: payload["output"] as? String ?? "",
                    report: payload["report"] as? String ?? "",
                    attempts: payload["attempts"] as? Int ?? 1))
        default:
            return nil
        }
    }
}

struct PerchAgentScreenshotFollowup: Equatable {
    let followupId: String
    let taskId: String
    let target: String  // "active_window" | "full_screen"
}

/// A tool-connection or action-consent request. Resolves whenever the
/// user acts — the agent applies NO timeout, so this card must never
/// auto-expire. A reason prefixed "DESTRUCTIVE ACTION" comes from the
/// backend safety gate and renders with the destructive tint.
struct PerchAgentPermissionRequest: Identifiable, Equatable {
    let followupId: String
    let taskId: String
    let toolName: String
    let reason: String

    var id: String { followupId }
    var isDestructive: Bool { reason.hasPrefix("DESTRUCTIVE ACTION") }
}

struct PerchAgentCompletion: Equatable {
    let deliveryId: String
    let taskId: String
    let status: String  // "complete" | "escalated" — escalated is NEVER presented as success
    let output: String
    let report: String
    let attempts: Int
}

enum PerchAgentChannelReply {
    /// {"type": "followup_response", …} carrying a base64 png.
    static func screenshotResponse(
        followupId: String, imageBase64: String, capturedAt: String
    ) -> [String: Any] {
        [
            "type": "followup_response",
            "followup_id": followupId,
            "payload": ["image": imageBase64, "captured_at": capturedAt],
        ]
    }

    /// {"type": "followup_response", …} answering a permission request.
    static func permissionsResponse(
        followupId: String, granted: Bool, toolName: String
    ) -> [String: Any] {
        [
            "type": "followup_response",
            "followup_id": followupId,
            "payload": ["granted": granted, "tool": toolName],
        ]
    }

    static func completeAcknowledgement(deliveryId: String) -> [String: Any] {
        ["type": "complete_ack", "delivery_id": deliveryId]
    }
}
