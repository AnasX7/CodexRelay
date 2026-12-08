import Foundation

public struct ConnectorOutcome {
    public let tool: String
    public let status: JobStatus
    public let detail: String

    public init?(event: [String: Any]) {
        guard event["type"] as? String == "item.completed",
              let item = event["item"] as? [String: Any],
              item["type"] as? String == "mcp_tool_call",
              item["server"] as? String == "codex_apps",
              let tool = item["tool"] as? String else { return nil }
        self.tool = tool
        let action: String
        switch tool {
        case "gmail.send_email", "gmail.send_draft": action = "Gmail send"
        case "gmail.create_draft": action = "Gmail draft"
        case "linear.save_issue": action = "Linear issue change"
        default: return nil
        }

        let result = item["result"] as? [String: Any]
        let error = (item["error"] as? [String: Any])?["message"] as? String ?? ""
        if item["status"] as? String == "completed", let result,
           result["isError"] as? Bool != true, result["is_error"] as? Bool != true {
            status = .succeeded
            detail = "\(action) confirmed."
        } else if error.range(of: #"(?i)\b(?:approval|elicitation)\b"#, options: .regularExpression) != nil {
            status = .needsApproval
            detail = "\(action) requires approval. Review the Codex chat."
        } else {
            status = .failed
            detail = "\(action) failed. Review the Codex chat."
        }
    }
}
