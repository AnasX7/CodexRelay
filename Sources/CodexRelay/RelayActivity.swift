import RelayCore

enum RelayActivity: Equatable {
    case idle
    case working
    case completed(dryRun: Bool, detail: String)
    case attention(String)

    func notice(for status: JobStatus, detail: String) -> Self? {
        switch status {
        case .failed, .needsApproval, .needsDetails, .interrupted:
            return .attention(detail)
        case .succeeded, .dryRun:
            if case .attention = self { return nil }
            return .completed(dryRun: status == .dryRun, detail: detail)
        default:
            return nil
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .idle: return "Codex Relay"
        case .working: return "Codex Relay — Task running"
        case .completed(let dryRun, _): return dryRun ? "Codex Relay — Dry run matched" : "Codex Relay — Task completed"
        case .attention: return "Codex Relay — Task needs attention"
        }
    }

    var systemImage: String? {
        switch self {
        case .idle: return nil
        case .working: return "clock"
        case .completed: return "checkmark.circle.fill"
        case .attention: return "exclamationmark.circle.fill"
        }
    }
}
