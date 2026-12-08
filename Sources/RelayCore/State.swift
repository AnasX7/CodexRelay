import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum JobStatus: String, Codable {
    case queued, running, succeeded, failed, skipped, dryRun, interrupted, needsApproval, needsDetails
    case review // Kept to decode history from builds that accepted incoming commands.
}
public enum MonitoringMode: String, Codable {
    case stopped = "Stopped", monitoring = "Monitoring", paused = "Paused"
}

public struct Job: Codable, Identifiable {
    public var id = UUID()
    public let date: Date
    public let chat: String
    public let original: String
    public let fromMe: Bool
    public var project: Project?
    public var prompt: String?
    public var status: JobStatus
    public var detail: String
    public var threadID: String? = nil
    public var quote: QuotePreview?
    public init(message: Message, status: JobStatus, detail: String, command: Command? = nil, quote: QuotePreview? = nil) {
        date = message.date; chat = message.chat.name; original = message.text; fromMe = message.fromMe
        project = command?.project; prompt = command?.prompt; self.status = status; self.detail = detail
        self.quote = quote
    }
}
public struct State: Codable {
    public var settings = Settings()
    public var cursor: Int64 = 0
    public var fingerprint: String? = nil
    public var processed = Set<String>()
    public var jobs = [Job]()
    public var resumeMonitoringAfterLogin: Bool?
    public var monitoringMode: MonitoringMode?
    public var monitoringLoginSession: String?
    private var outgoingOnly: Bool?
    private var localExecutionScope: Bool?
    public init() {}
    public mutating func recover() {
        if outgoingOnly != true || localExecutionScope != true {
            // Reconfirm live execution when upgrading from a narrower authorization scope.
            settings.liveExecution = false
            monitoringMode = .stopped
            outgoingOnly = true
            localExecutionScope = true
        }
        for i in jobs.indices where [.queued,.review,.running].contains(jobs[i].status) {
            jobs[i].status = .interrupted
            jobs[i].detail = "Previous session ended. Never automatically retried."
        }
    }
}
public final class StateStore {
    public let root: URL
    public var codexHome: URL { root.appendingPathComponent("codex-home", isDirectory: true) }
    private var lockFD: Int32 = -1
    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let lock = root.appendingPathComponent("relay.lock").path
        lockFD = open(lock, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw RelayError("Cannot open state lock.") }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            close(lockFD); lockFD = -1; throw RelayError("Another Codex Relay instance is already running.")
        }
        do {
            try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codexHome.path)
        } catch { close(lockFD); lockFD = -1; throw error }
    }
    deinit { if lockFD >= 0 { close(lockFD) } }
    private var url: URL { root.appendingPathComponent("state.json") }
    public func load() throws -> State {
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: url)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return State() }
    }
    public func save(_ state: State) throws {
        let data = try JSONEncoder().encode(state)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public func jobDirectory(_ id: UUID) throws -> URL {
        let url = root.appendingPathComponent("runs", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    public func attachmentDirectory(_ id: UUID) -> URL {
        Policy.attachmentsRoot(for: root).appendingPathComponent(id.uuidString, isDirectory: true)
    }
}
