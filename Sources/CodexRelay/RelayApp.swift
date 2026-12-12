#if os(macOS)
import SwiftUI
import AppKit
import Darwin
import Security
import UserNotifications
import RelayCore

private func currentLoginSession() -> String? {
    var session: SecuritySessionId = 0
    var attributes: SessionAttributeBits = []
    guard SessionGetInfo(callerSecuritySession, &session, &attributes) == errSecSuccess,
          attributes.contains(.sessionHasGraphicAccess) else { return nil }
    var bootUUID = [CChar](repeating: 0, count: 37)
    var length = bootUUID.count
    guard sysctlbyname("kern.bootsessionuuid", &bootUUID, &length, nil, 0) == 0 else { return nil }
    return "\(String(cString: bootUUID))/\(session)"
}

@MainActor
final class RelayModel: ObservableObject {
    enum WorkerStatus: Equatable {
        case starting, ready, unavailable(String)
    }
    @Published private(set) var state = RelayCore.State()
    @Published private(set) var mode: MonitoringMode = .stopped
    @Published var error: String? = nil
    @Published private(set) var needsWhatsAppAccess = false
    @Published private(set) var whatsAppConnected = false
    @Published private(set) var workerStatus: WorkerStatus?
    @Published private(set) var mailReview: RelayMailWorker.Review?
    @Published var ready = false
    private var store: StateStore?
    private var timer: Task<Void, Never>?
    private var cutoff = Date.distantFuture
    private var process: Process?
    private var mailDecision: FileHandle?
    private var worker: Process?
    private var workerInput: FileHandle?
    private var workerDeadline: ContinuousClock.Instant?
    @Published private var activeID: UUID?
    @Published private(set) var runningElapsed: Duration = .zero
    @Published private var activityNotice = RelayActivity.idle
    private var completionTimer: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var cancellation: Task<Void, Never>?
    private enum CancellationReason: Equatable { case requested, timedOut }
    private var cancellationReason: CancellationReason?
    let root: URL
    private let whatsAppURL: URL
    private let loginSession: String?
    private let relayExecutableURL: URL?
    private let taskLimit: Duration
    private let cancellationGrace: Duration
    var isBusy: Bool { activeID != nil }
    var activity: RelayActivity { isBusy ? .working : activityNotice }
    var currentPrompt: String? { state.jobs.first { $0.id == activeID }?.prompt }
    var queuedCount: Int { state.jobs.filter { $0.status == .queued }.count }
    var canEdit: Bool { mode == .stopped && !isBusy && ready }

    init(root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexRelay", isDirectory: true),
         whatsAppURL: URL = WhatsAppDB.defaultURL, loginSession: String? = currentLoginSession(),
         relayExecutableURL: URL? = Bundle.main.executableURL, taskLimit: Duration = .seconds(30 * 60),
         cancellationGrace: Duration = .seconds(5)) {
        self.root = root
        self.whatsAppURL = whatsAppURL
        self.loginSession = loginSession
        self.relayExecutableURL = relayExecutableURL
        self.taskLimit = taskLimit
        self.cancellationGrace = cancellationGrace
        do {
            let store = try StateStore(root: root)
            self.store = store
            var initial = try store.load()
            initial.recover()
            initial.settings.followStandaloneUpdates()
            let shouldResume = initial.resumeMonitoringAfterLogin == true && initial.monitoringMode == .monitoring
                && loginSession != nil && initial.monitoringLoginSession != nil
                && initial.monitoringLoginSession != loginSession
            // A fresh start must succeed before monitoring is recorded as active again.
            if initial.monitoringMode == .monitoring { initial.monitoringMode = .stopped }
            try store.save(initial)
            state = initial
            mode = initial.monitoringMode ?? .stopped
            ready = true
            if shouldResume { start() }
            Task { [weak self] in
                while !Task.isCancelled, self != nil {
                    self?.checkWorker()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        } catch { self.error = "State unavailable: \(error.localizedDescription). Monitoring disabled." }
    }
    private func commit(_ next: RelayCore.State) throws {
        guard let store else { throw RelayError("State storage unavailable.") }
        try store.save(next)
        state = next
    }
    func setResumeMonitoringAfterLogin(_ enabled: Bool) {
        guard ready else { return }
        do {
            var next = state
            next.resumeMonitoringAfterLogin = enabled
            try commit(next)
        } catch { self.error = error.localizedDescription }
    }
    private func openDatabase() throws -> WhatsAppDB {
        do {
            let db = try WhatsAppDB(url: whatsAppURL)
            if let fingerprint = state.fingerprint, fingerprint != db.fingerprint {
                throw RelayError("WhatsApp database changed. Reset the database connection in Settings.")
            }
            return db
        } catch {
            if whatsAppConnected { whatsAppConnected = false }
            throw error
        }
    }
    func checkWhatsAppConnection() {
        guard ready else { return }
        do {
            _ = try openDatabase()
            whatsAppConnected = true
            needsWhatsAppAccess = false
            error = nil
        } catch {
            reportWhatsAppError(error)
        }
    }
    private func reportWhatsAppError(_ error: Error, prefix: String = "") {
        needsWhatsAppAccess = error is WhatsAppDB.AccessDenied
        self.error = needsWhatsAppAccess ? nil : prefix + error.localizedDescription
    }
    func resetConnection() {
        guard canEdit else { return }
        do {
            var next = state
            next.fingerprint = nil; next.cursor = 0
            next.settings.liveExecution = false
            try commit(next); checkWhatsAppConnection()
        } catch { self.error = error.localizedDescription }
    }
    func save(_ settings: RelayCore.Settings) -> Bool {
        guard canEdit else { return false }
        var settings = settings
        settings.followStandaloneUpdates()
        do {
            let db = try openDatabase()
            whatsAppConnected = true
            if settings.liveExecution { _ = try executable(settings.codexPath) }
            if settings.codexPath != state.settings.codexPath || settings.connectedTools != state.settings.connectedTools
                || settings.disabledApps != state.settings.disabledApps
                || (!settings.liveExecution && !desktopEnabled) { stopWorker() }
            var next = state; next.settings = settings; next.fingerprint = db.fingerprint
            try commit(next); error = nil; needsWhatsAppAccess = false; return true
        } catch { reportWhatsAppError(error); return false }
    }
    func executable(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
            throw RelayError("Select a trusted, absolute Codex executable path (run which codex in Terminal).")
        }
        return URL(fileURLWithPath: path)
    }
    func installedApps() async throws -> [RelayAppInfo] {
        guard state.settings.connectedTools == true, let store else {
            throw RelayError("Enable and save connected apps before loading them.")
        }
        for _ in 0..<10 {
            if let endpoint = try workerSocket(executable: executable(state.settings.codexPath), store: store) {
                let path = endpoint.path
                return try await Task.detached { try RelayAppInfo.installed(socketPath: path) }.value
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw RelayError("Codex is still starting. Try loading plugins again.")
    }
    func start() {
        guard ready, mode != .monitoring else { return }
        do {
            let settings = state.settings
            // Start from the current database and time, including after login.
            let db = try openDatabase()
            let high = try db.highWater()
            guard high >= state.cursor else { throw RelayError("The WhatsApp message cursor moved backwards. Check your account and reset the database connection in Settings.") }
            var next = state; next.cursor = high
            next.fingerprint = db.fingerprint
            next.monitoringMode = .monitoring
            next.monitoringLoginSession = loginSession
            if settings.liveExecution { _ = try executable(settings.codexPath) }
            cutoff = Date()
            try commit(next)
            mode = .monitoring; error = nil; needsWhatsAppAccess = false; whatsAppConnected = true
            timer?.cancel()
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    self?.poll()
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
        } catch { reportWhatsAppError(error); mode = .stopped }
    }
    func pause() { halt(.paused) }
    func stop() { halt(.stopped) }
    private func halt(_ destination: MonitoringMode) {
        timer?.cancel(); timer = nil; mode = destination
        // In-flight execution is not killed: interruption is a separate explicit action.
        do {
            var next = state
            next.monitoringMode = destination
            next.monitoringLoginSession = nil
            for i in next.jobs.indices where next.jobs[i].status == .queued {
                next.jobs[i].status = .skipped; next.jobs[i].detail = "Monitoring paused/stopped before execution."
            }
            try commit(next)
        } catch { self.error = error.localizedDescription; ready = false }
    }
    private func poll() {
        guard mode == .monitoring else { return }
        do {
            let db = try openDatabase()
            let batch = try db.outgoingBatch(after: state.cursor, since: cutoff)
            var next = state
            next.cursor = batch.cursor
            for message in batch.messages {
                guard message.fromMe, !next.processed.contains(message.identity) else { continue }
                do {
                    guard let command = Policy.command(message.text, settings: next.settings) else { continue }
                    next.processed.insert(message.identity)
                    let queueFull = next.jobs.filter { $0.status == .queued }.count >= 20
                    let status: JobStatus = queueFull ? .skipped : .queued
                    let detail = queueFull ? "Queue full; ignored." : "Accepted"
                    let quote = !queueFull ? try db.quotePreview(for: message) : nil
                    let job = Job(message: message, status: status, detail: detail, command: command, quote: quote)
                    next.jobs.insert(job, at: 0)
                } catch {
                    next.processed.insert(message.identity)
                    next.jobs.insert(Job(message: message, status: .skipped, detail: error.localizedDescription), at: 0)
                }
            }
            // Bound displayed history, not the identity ledger; never prune active work.
            let active = next.jobs.filter { [.queued,.running].contains($0.status) }
            let finished = Array(next.jobs.filter { ![.queued,.running].contains($0.status) }.prefix(100))
            next.jobs = (active + finished).sorted { $0.date > $1.date }
            if next.cursor != state.cursor || next.jobs.count != state.jobs.count || next.processed != state.processed {
                try commit(next)
            }
            error = nil
            runNext()
        } catch {
            // Fail closed rather than guessing or repeatedly acting on a broken store.
            halt(.stopped); whatsAppConnected = false
            reportWhatsAppError(error, prefix: "Monitoring stopped. ")
        }
    }
    private func update(_ id: UUID, _ status: JobStatus, _ detail: String, thread: String? = nil) throws {
        guard let i = state.jobs.firstIndex(where: {$0.id == id}) else { throw RelayError("Task missing from history.") }
        var next = state; next.jobs[i].status = status; next.jobs[i].detail = detail; next.jobs[i].threadID = thread
        try commit(next)
        guard let notice = activityNotice.notice(for: status, detail: detail) else { return }
        completionTimer?.cancel()
        completionTimer = nil
        activityNotice = notice
        if case .completed = notice {
            completionTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                self?.acknowledgeActivity()
            }
        }
    }

    func acknowledgeActivity() {
        completionTimer?.cancel()
        completionTimer = nil
        activityNotice = .idle
    }
    func recentMail(for job: Job) throws -> MailSend.FollowUp? {
        guard job.fromMe, let store else { return nil }
        let recentSends = state.jobs.filter {
            $0.fromMe && $0.status == .succeeded && $0.detail == MailSend.confirmedDelivery
                && $0.date < job.date && job.date.timeIntervalSince($0.date) < 7 * 24 * 60 * 60
        }
        guard !recentSends.isEmpty else { return nil }
        let db = try openDatabase()
        guard let chat = try db.outgoingChatID(for: job) else { return nil }
        let candidates = try recentSends.compactMap { prior -> (job: Job, chat: String?, folder: URL, approval: RelayMailWorker.Request?)? in
            let folder = try store.jobDirectory(prior.id)
            let data = try? Data(contentsOf: folder.appendingPathComponent("mail-authorization.json"))
            let approval = data.flatMap { try? JSONDecoder().decode(RelayMailWorker.Request.self, from: $0) }
            guard approval?.reply == nil, approval?.followUp == nil else { return nil }
            return (prior, try db.outgoingChatID(for: prior), folder, approval)
        }
        let local = candidates.filter { $0.chat == chat }
        let matches = local.isEmpty ? candidates : local
        guard matches.count == 1, let prior = matches.first, prior.chat != nil,
              let approval = prior.approval, approval.recipients.count == 1, let recipient = approval.recipients.first,
              let priorPrompt = prior.job.prompt,
              MailSend.recipients(in: priorPrompt, quote: prior.job.quote) == approval.recipients,
              let began = try? prior.folder.appendingPathComponent("prompt.txt").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              let ended = try? prior.folder.appendingPathComponent("events.jsonl").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              ended >= began, ended.timeIntervalSince(began) <= 31 * 60 else { return nil }
        return MailSend.FollowUp(recipient: recipient, start: began.addingTimeInterval(-3), end: ended.addingTimeInterval(3))
    }

    func continuationThread(for job: Job) throws -> String? {
        guard job.fromMe, let original = job.quote?.originalCommand else { return nil }
        let matches = state.jobs.filter {
            $0.id != job.id && $0.fromMe && $0.date == original.date && $0.original == original.text
        }
        guard matches.count == 1, let prior = matches.first, prior.status != .needsDetails,
              let threadID = prior.threadID, UUID(uuidString: threadID) != nil else { return nil }
        let db = try openDatabase()
        guard let chat = try db.outgoingChatID(for: job), try db.outgoingChatID(for: prior) == chat else { return nil }
        return threadID
    }

    private func runNext() {
        guard mode == .monitoring, !isBusy, let job = state.jobs.last(where: {$0.status == .queued}) else { return }
        do {
            guard job.fromMe else { throw RelayError("Only outgoing WhatsApp messages can run commands.") }
            guard let prompt = job.prompt else { throw RelayError("Missing WhatsApp request.") }
            guard let store else { throw RelayError("State missing.") }
            if !state.settings.liveExecution {
                try update(job.id, .dryRun, "Would ask Codex to handle this request from your home folder.")
                notify("Dry run matched", "No AI request sent.")
                return // Next poll processes any remaining queued items.
            }
            let continuation = try continuationThread(for: job)
            if job.quote?.originalCommand != nil && continuation == nil {
                try update(job.id, .needsDetails, "This command has no available Codex chat. Send a fresh @codex message to start one.")
                notify("Codex chat unavailable", "Open Recent Commands for details.")
                return
            }
            let executable = try executable(state.settings.codexPath)
            guard let socket = try workerSocket(executable: executable, store: store) else { return }
            let directory = try store.jobDirectory(job.id)
            let attachment: URL?
            if let file = job.quote?.attachment {
                attachment = try openDatabase().stageAttachment(file, in: store.attachmentDirectory(job.id))
            } else {
                attachment = nil
            }
            let input = directory.appendingPathComponent("prompt.txt")
            var request = Policy.prompt(for: prompt, project: job.project, quote: job.quote, attachment: attachment,
                                        personalInstructions: state.settings.personalInstructions)
            let wantsSend = state.settings.permitsApp(MailSend.gmail) && MailSend.isRequested(prompt)
            let wantsReply = state.settings.permitsApp(MailSend.gmail) && MailSend.isReplyRequested(prompt)
            let reply = wantsReply ? MailSend.reply(in: prompt) : nil
            let followUp = wantsReply && reply == nil && MailSend.referencesRecentMail(prompt)
                ? try recentMail(for: job) : nil
            let recipients = wantsSend ? MailSend.recipients(in: prompt, quote: job.quote) : []
            let gmailEnabled = state.settings.permitsApp(MailSend.gmail)
            if gmailEnabled {
                request += "\n\nFor Gmail messages use a plain-text body and bare email addresses. For a send or reply use Send Email once. For a draft use Create Draft and leave it unsent. Relay shows required Gmail approvals. Wait for the Gmail result before reporting the outcome."
                if let address = job.quote?.outgoingAddress, recipients == [address] {
                    request += "\nUse \(address) from my quoted WhatsApp message as the email recipient."
                }
            }
            try Data(request.utf8).write(to: input, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
            let p = Process()
            p.executableURL = executable; p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            p.arguments = Policy.codexArguments(output: directory.appendingPathComponent("result.txt").path,
                                                 serverSocket: socket.path, resuming: continuation)
            let decision = gmailEnabled ? Pipe() : nil
            if let decision {
                guard let relayBinary = relayExecutableURL else { throw RelayError("Cannot locate Relay’s mail worker.") }
                let includesAttachment = prompt.range(of: #"(?i)\b(?:attach|with (?:the )?(?:attached|attachment))\b"#, options: .regularExpression) != nil
                let authorization = RelayMailWorker.Request(recipients: recipients, attachment: includesAttachment ? attachment?.path : nil,
                                                            reply: reply, followUp: followUp, continuationThreadID: continuation,
                                                            draftOnly: MailSend.preventsSending(prompt))
                let approval = directory.appendingPathComponent("mail-authorization.json")
                try JSONEncoder().encode(authorization).write(to: approval, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: approval.path)
                p.executableURL = relayBinary
                p.arguments = ["--relay-gmail-send", socket.path, directory.path]
                p.standardInput = decision
            } else {
                p.standardInput = try FileHandle(forReadingFrom: input)
            }
            let environment = workerEnvironment(executable: executable, store: store)
            p.environment = environment
            try preflight(executable: executable, directory: directory, environment: environment, store: store,
                          attachment: attachment)
            func log(_ name: String) throws -> FileHandle {
                let url = directory.appendingPathComponent(name)
                guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw RelayError("Cannot create task log.") }
                return try FileHandle(forWritingTo: url)
            }
            let out = try log("events.jsonl"), err = try log("stderr.log")
            p.standardOutput = out; p.standardError = err
            // Persist the launch decision BEFORE starting the subprocess.
            try update(job.id, .running, attachment == nil ? "Running on this Mac" : "Running with an attachment")
            activeID = job.id; process = p
            runningElapsed = .zero
            p.terminationHandler = { [weak self] finished in
                let exit = finished.terminationStatus
                try? out.close(); try? err.close()
                Task { @MainActor [weak self] in self?.finished(job.id, exit: exit, directory: directory) }
            }
            try p.run()
            if let decision {
                let writer = decision.fileHandleForWriting
                _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                mailDecision = writer
            }
            let started = ContinuousClock.now
            timeout = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self, self.activeID == job.id else { return }
                    self.runningElapsed = started.duration(to: .now)
                    self.checkMailReview(in: directory)
                    if self.runningElapsed >= self.taskLimit {
                        self.cancelTask(.timedOut)
                        return
                    }
                }
            }
        } catch {
            process = nil; activeID = nil
            do { try update(job.id, .failed, error.localizedDescription) }
            catch { halt(.stopped); self.error = error.localizedDescription }
            notify("Codex Relay task failed", "See local history for details.")
        }
    }
    var desktopEnabled: Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("Desktop Connection/enabled").path)
    }

    private func checkWorker() {
        guard desktopEnabled || (mode == .monitoring && state.settings.liveExecution), let store else {
            if workerStatus != nil { workerStatus = nil }
            return
        }
        let status: WorkerStatus
        do {
            let socket = try workerSocket(executable: executable(state.settings.codexPath), store: store)
            status = socket == nil ? .starting : .ready
        } catch {
            status = .unavailable(error.localizedDescription)
        }
        if workerStatus != status { workerStatus = status }
    }

    private func workerEnvironment(executable: URL, store: StateStore) -> [String: String] {
        ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "USER": NSUserName(), "LOGNAME": NSUserName(),
         "LANG": "en_US.UTF-8", "PATH": "\(executable.deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
         "CODEX_HOME": store.codexHome.path, "TMPDIR": NSTemporaryDirectory()]
    }

    private func workerSocket(executable: URL, store: StateStore) throws -> URL? {
        let socket = store.codexHome.appendingPathComponent("app-server-control/app-server-control.sock")
        let files = FileManager.default
        let resolved = socket.resolvingSymlinksInPath()
        if worker?.isRunning == true {
            guard workerInput != nil else { return nil }
            if workerDeadline == nil, files.fileExists(atPath: resolved.path) { return resolved }
            if (try? RelaySocket(path: resolved.path)) != nil {
                workerDeadline = nil
                return resolved
            }
            if workerDeadline == nil { workerDeadline = .now + .seconds(15) }
            if let workerDeadline, ContinuousClock.now >= workerDeadline {
                stopWorker()
                throw RelayError("Codex did not start. Check Relay’s app-server.log and the executable in Advanced settings.")
            }
            return nil
        }
        if workerInput != nil, workerDeadline != nil {
            stopWorker()
            throw RelayError("Codex exited during startup. Check Relay’s app-server.log and the executable in Advanced settings.")
        }
        stopWorker()
        guard (try? RelaySocket(path: resolved.path)) == nil else {
            throw RelayError("Another Codex process is using Relay’s home. Quit that process and Relay will retry.")
        }
        guard let relayBinary = relayExecutableURL else { throw RelayError("Cannot locate Relay’s worker.") }
        let server = Process()
        let home = files.homeDirectoryForCurrentUser
        server.executableURL = relayBinary
        server.currentDirectoryURL = home
        server.environment = workerEnvironment(executable: executable, store: store)
        server.arguments = ["--relay-app-server", executable.path]
            + Policy.appServerArguments(directory: home.path, privateRoot: store.root.path, executable: executable,
                                        connectedTools: state.settings.connectedTools == true,
                                        disabledApps: Set(state.settings.disabledApps?.keys.map { $0 } ?? []))
        let lifetime = Pipe()
        server.standardInput = lifetime
        let logURL = store.root.appendingPathComponent("app-server.log")
        guard files.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RelayError("Cannot create App Server log.")
        }
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        server.standardOutput = log; server.standardError = log
        try server.run()
        worker = server
        workerInput = lifetime.fileHandleForWriting
        workerDeadline = .now + .seconds(15)
        return nil
    }

    func stopWorker() {
        try? workerInput?.close()
        workerInput = nil
        workerDeadline = nil
    }

    private func preflight(executable: URL, directory: URL, environment: [String: String], store: StateStore,
                           attachment: URL?) throws {
        let fm = FileManager.default
        let outside = fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex-relay-canary-\(UUID().uuidString)")
        let inside = directory.appendingPathComponent("private-canary")
        defer { try? fm.removeItem(at: outside); try? fm.removeItem(at: inside) }
        try Data("relay canary".utf8).write(to: outside, options: .withoutOverwriting)
        try Data("relay canary".utf8).write(to: inside, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outside.path)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: inside.path)
        let path = directory.appendingPathComponent("sandbox-check.log")
        guard fm.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw RelayError("Cannot create sandbox check log.") }
        let log = try FileHandle(forWritingTo: path)
        defer { try? log.close() }
        let test = Process()
        let home = fm.homeDirectoryForCurrentUser
        test.executableURL = executable; test.currentDirectoryURL = home
        test.arguments = Policy.sandboxArguments(directory: home.path, privateRoot: store.root.path, executable: executable,
                                                 outsideCanary: outside.path, privateCanary: inside.path, attachment: attachment,
                                                 connectedTools: state.settings.connectedTools == true,
                                                 disabledApps: Set(state.settings.disabledApps?.keys.map { $0 } ?? []))
        test.environment = environment; test.standardInput = FileHandle.nullDevice
        test.standardOutput = log; test.standardError = log
        let done = DispatchSemaphore(value: 0)
        test.terminationHandler = { _ in done.signal() }
        try test.run()
        guard done.wait(timeout: .now() + 8) == .success else {
            if test.isRunning { test.terminate() }
            throw RelayError("Sandbox preflight timed out. No prompt sent; see sandbox-check.log.")
        }
        guard test.terminationStatus == 0 else {
            throw RelayError("File access check failed (exit \(test.terminationStatus)). See sandbox-check.log.")
        }
    }
    func cancelTask() { cancelTask(.requested) }

    private func checkMailReview(in directory: URL) {
        guard mailDecision != nil else { return }
        let path = directory.appendingPathComponent(RelayMailWorker.Review.filename)
        guard let data = try? Data(contentsOf: path),
              let review = try? JSONDecoder().decode(RelayMailWorker.Review.self, from: data),
              review.expires > Date() else {
            mailReview = nil
            return
        }
        if mailReview == nil {
            mailReview = review
            notify("Gmail approval required", "Choose Review Gmail Request in the Relay menu.")
        }
    }

    func decideMail(approve: Bool) {
        guard let review = mailReview, let writer = mailDecision else { return }
        mailReview = nil
        mailDecision = nil
        if approve && review.expires > Date() { try? writer.write(contentsOf: Data([1])) }
        try? writer.close()
    }

    private func cancelTask(_ reason: CancellationReason) {
        guard cancellationReason == nil, let id = activeID, let process, process.isRunning else { return }
        cancellationReason = reason
        decideMail(approve: false)
        process.interrupt()
        cancellation = Task { [weak self] in
            guard let grace = self?.cancellationGrace else { return }
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self, self.activeID == id, process.isRunning else { return }
            self.stopWorker()
            process.terminate()
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, self.activeID == id else { return }
            RelayWorker.forceStop(process)
        }
    }

    private func finished(_ id: UUID, exit: Int32, directory: URL) {
        guard activeID == id else { return }
        timeout?.cancel(); timeout = nil; process = nil; activeID = nil
        try? mailDecision?.close(); mailDecision = nil; mailReview = nil
        cancellation?.cancel(); cancellation = nil
        let reason = cancellationReason
        cancellationReason = nil
        // Extract only a UUID thread ID; never open a URL supplied by message text/output.
        var thread: String?
        var mailAuthorized = false
        var mailSent = false
        var mailNeedsDetails = false
        var mailNeedsApproval = false
        var mailReviewDeclined = false
        var turnEnded = false
        var outcomes: [String: ConnectorOutcome] = [:]
        let events = directory.appendingPathComponent("events.jsonl")
        if let h = try? FileHandle(forReadingFrom: events) {
            defer { try? h.close() }
            func observe(_ line: Data) {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
                switch obj["type"] as? String {
                case "thread.started":
                    if let raw = obj["thread_id"] as? String, UUID(uuidString: raw) != nil { thread = raw }
                case "mail.send_authorized": mailAuthorized = true
                case "mail.sent": mailSent = true
                case "mail.needs_details": mailNeedsDetails = true
                case "mail.needs_approval": mailNeedsApproval = true
                case "mail.review_declined": mailReviewDeclined = true
                case "turn.completed", "turn.failed": turnEnded = true
                default: break
                }
                if let outcome = ConnectorOutcome(event: obj) { outcomes[outcome.tool] = outcome }
            }
            var line = Data()
            var oversized = false
            while let chunk = try? h.read(upToCount: 32 * 1024), !chunk.isEmpty {
                var start = chunk.startIndex
                while start != chunk.endIndex {
                    let newline = chunk[start...].firstIndex(of: 10)
                    let end = newline ?? chunk.endIndex
                    if line.count + end - start > 2 * 1024 * 1024 { oversized = true }
                    if !oversized { line.append(contentsOf: chunk[start..<end]) }
                    if newline != nil {
                        if !oversized { observe(line) }
                        line.removeAll(keepingCapacity: true)
                        oversized = false
                    }
                    start = newline.map { chunk.index(after: $0) } ?? chunk.endIndex
                }
            }
            if !oversized && !line.isEmpty { observe(line) }
        }
        if reason != nil && !turnEnded { stopWorker() }
        let connector = outcomes.values.sorted { $0.tool < $1.tool }
        let unresolved = connector.first { $0.status != .succeeded }
        let detail: String
        let status: JobStatus
        if mailSent { (status, detail) = (.succeeded, MailSend.confirmedDelivery) }
        else if mailAuthorized { (status, detail) = (.failed, "Gmail delivery unconfirmed. Check Sent before retrying.") }
        else if reason == .timedOut { (status, detail) = (.failed, "The task timed out. Verify any external actions before retrying.") }
        else if reason == .requested { (status, detail) = (.interrupted, "Task cancelled. Verify any external actions before retrying.") }
        else if mailNeedsDetails { (status, detail) = (.needsDetails, "Gmail couldn’t identify one reply. Specify the email address and exact subject.") }
        else if mailReviewDeclined { (status, detail) = (.interrupted, "Gmail approval was declined or expired.") }
        else if mailNeedsApproval && !connector.contains(where: { $0.tool.hasPrefix("gmail.") && $0.status == .succeeded }) {
            (status, detail) = (.needsApproval, "Relay couldn’t review this Gmail action. Open the Codex chat for details.")
        }
        else if let unresolved { (status, detail) = (unresolved.status, unresolved.detail) }
        else if exit == 0 { (status, detail) = (.succeeded, connector.first?.detail ?? "Codex completed the task.") }
        else { (status, detail) = (.failed, "Codex exit status \(exit).") }
        do { try update(id, status, detail, thread: thread) }
        catch { halt(.stopped); self.error = error.localizedDescription }
        notify(status == .succeeded ? "Codex task finished" : "Codex task needs attention", "Open Codex Relay for the result.")
        runNext()
    }
    private func notify(_ title: String, _ body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent(); content.title = title; content.body = body; content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil), withCompletionHandler: nil)
    }
    func openOutput(_ job: Job) {
        guard let store else { return }
        let dir = store.root.appendingPathComponent("runs/\(job.id.uuidString)")
        let result = dir.appendingPathComponent("result.txt")
        // Open the directory in Finder, not model-generated files with executable extensions.
        if FileManager.default.fileExists(atPath: result.path) { NSWorkspace.shared.activateFileViewerSelecting([result]) }
        else if FileManager.default.fileExists(atPath: dir.path) { NSWorkspace.shared.open(dir) }
    }
    func hasOutput(_ job: Job) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent("runs/\(job.id.uuidString)").path) }
}

private let fullDiskAccessURL = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!
private let desktopConnectionURL = URL(string: "codex://settings/connections/ssh/add?name=codex-relay")!

@main @MainActor
struct RelayEntry {
    static func main() {
        let args = CommandLine.arguments
        if args.count == 2, args[1] == "--check-whatsapp-access" {
            do {
                _ = try WhatsAppDB().highWater()
                print("WhatsApp database readable.")
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        } else if args.count == 4, args[1] == "--relay-gmail-send" {
            do { try RelayMailWorker.run(socketPath: args[2], directory: URL(fileURLWithPath: args[3], isDirectory: true)) }
            catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        } else if args.count > 3, args[1] == "--relay-app-server" {
            do { exit(try RelayWorker.run(executable: args[2], arguments: Array(args.dropFirst(3)))) }
            catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        } else {
            CodexRelayApp.main()
        }
    }
}

@MainActor
struct CodexRelayApp: App {
    @StateObject private var model = RelayModel()

    var body: some Scene {
        MenuBarExtra(model.activity.accessibilityLabel,
                     systemImage: model.activity.systemImage ?? (model.mode == .monitoring ? "bolt.circle.fill" : "bolt")) {
            RelayMenu(model: model)
        }
        .menuBarExtraStyle(.menu)

        Window("Codex Relay Settings", id: "relay-settings") {
            RelaySettings(model: model)
                .frame(minWidth: 460, minHeight: 420)
        }
        .defaultSize(width: 540, height: 500)

        Window("Recent Commands", id: "relay-history") {
            RelayHistory(model: model)
                .frame(minWidth: 420, minHeight: 320)
        }
        .defaultSize(width: 520, height: 450)
        Window("Review Gmail Request", id: "relay-mail-review") {
            RelayMailReviewView(model: model)
                .frame(minWidth: 440, minHeight: 360)
        }
        .defaultSize(width: 520, height: 420)
    }
}

@MainActor
struct RelayMenu: View {
    @ObservedObject var model: RelayModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let mode = model.state.settings.liveExecution ? "Live" : "Dry Run"

        Text(status(for: mode))

        if model.mailReview != nil {
            Button("Review Gmail Request…") {
                openWindow(id: "relay-mail-review")
                NSApp.activate()
            }
        }
        if model.mode == .monitoring {
            Button("Pause Monitoring") { model.pause() }
        } else {
            Button(model.mode == .paused ? "Resume Monitoring" : "Start Monitoring") {
                model.start()
                if model.mode == .monitoring {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                }
            }
                .disabled(!model.ready)
        }
        if model.mode != .stopped {
            Button("Stop Monitoring") { model.stop() }
        }
        if model.isBusy {
            Button("Cancel Current Task") { model.cancelTask() }
        }
        if model.needsWhatsAppAccess {
            Button("Grant WhatsApp Access…") { NSWorkspace.shared.open(fullDiskAccessURL) }
        }

        Divider()

        Button("Recent Commands…") {
            model.acknowledgeActivity()
            openWindow(id: "relay-history")
            NSApp.activate()
        }
        Button(settingsLabel) {
            openWindow(id: "relay-settings")
            NSApp.activate()
        }

        Divider()

        Button("Quit Codex Relay") {
            model.stop()
            model.stopWorker()
            NSApp.terminate(nil)
        }
        .disabled(model.isBusy)
    }

    private func status(for mode: String) -> String {
        let queued = model.queuedCount == 0 ? "" : " · \(model.queuedCount) queued"
        if model.mailReview != nil { return "Waiting for Gmail approval\(queued)" }
        switch model.activity {
        case .working:
            let time = model.runningElapsed.formatted(.time(pattern: .minuteSecond))
            let prompt = model.currentPrompt?.split(whereSeparator: \.isNewline).first.map { " · \(abbreviate(String($0), limit: 35))" } ?? ""
            return "Working \(time)\(queued)\(prompt)"
        case .completed(let dryRun, let detail):
            return (dryRun ? "Dry run matched" : abbreviate(detail, limit: 58)) + queued
        case .attention(let detail):
            return abbreviate(detail, limit: 58)
        case .idle:
            return "\(model.mode.rawValue) · \(mode)\(queued)"
        }
    }

    private func abbreviate(_ text: String, limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }

    private var settingsLabel: String {
        if model.error != nil { return "Monitoring Issue…" }
        if case .unavailable = model.workerStatus { return "Codex Worker Issue…" }
        return "Settings…"
    }
}

@MainActor
struct RelayMailReviewView: View {
    @ObservedObject var model: RelayModel
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        if let review = model.mailReview {
            VStack(alignment: .leading, spacing: 12) {
                Text(review.action).font(.title2.bold())
                LabeledContent("To") { Text(verbatim: review.to.isEmpty ? "No recipient" : review.to) }
                LabeledContent("Subject") { Text(verbatim: review.subject) }
                if let attachment = review.attachment {
                    LabeledContent("Attachment") { Text(verbatim: attachment) }
                }
                Divider()
                ScrollView {
                    Text(verbatim: review.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                Divider()
                HStack {
                    Text("Expires \(review.expires, style: .time)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Decline", role: .cancel) { finish(false) }
                    Button(review.action) { finish(true) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
        } else {
            Text("This Gmail request is no longer pending.")
                .foregroundStyle(.secondary)
        }
    }

    private func finish(_ approved: Bool) {
        model.decideMail(approve: approved)
        dismissWindow(id: "relay-mail-review")
    }
}

@MainActor
struct RelayHistory: View {
    @ObservedObject var model: RelayModel

    var body: some View {
        Group {
            if model.state.jobs.isEmpty {
                ContentUnavailableView("No commands yet", systemImage: "tray")
            } else {
                List(model.state.jobs.prefix(30)) { job in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(job.chat).font(.headline)
                            Spacer()
                            Text(job.date, style: .time)
                                .foregroundStyle(.secondary)
                        }
                        Text(job.original)
                            .lineLimit(3)
                            .textSelection(.enabled)
                        if let quote = job.quote {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(quote.kind, systemImage: "quote.bubble")
                                    .font(.callout.weight(.medium))
                                if let attachment = quote.attachment {
                                    if let filename = attachment.filename {
                                        Text(verbatim: filename).textSelection(.enabled)
                                    }
                                    if let downloaded = attachment.isDownloaded {
                                        Text(downloaded ? "Downloaded on this Mac" : "File unavailable on this Mac")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                if let text = quote.text {
                                    Text(verbatim: text).lineLimit(4).textSelection(.enabled)
                                }
                            }
                            .padding(.leading, 12)
                        }
                        Text(historyStatus(job.status))
                            .font(.callout.weight(.medium))
                        Text(job.detail)
                            .foregroundStyle(.secondary)

                        if model.hasOutput(job) {
                            Button("Show Output in Finder") { model.openOutput(job) }
                                .buttonStyle(.bordered)
                        }
                        if let id = job.threadID, job.status != .needsDetails {
                            Button("Copy Codex Chat ID") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(id, forType: .string)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .listStyle(.inset)
            }
        }
    }

    private func historyStatus(_ status: JobStatus) -> String {
        switch status {
        case .dryRun: return "Dry run matched"
        case .needsApproval: return "Needs approval"
        case .needsDetails: return "Needs details"
        default: return status.rawValue.capitalized
        }
    }
}

@MainActor
struct RelaySettings: View {
    @ObservedObject var model: RelayModel
    @State private var draft = RelayCore.Settings()
    @State private var saved = false
    @State private var confirmLive = false
    @State private var reset = false
    @State private var installedApps: [RelayAppInfo] = []
    @State private var pluginError: String?
    @State private var loadingPlugins = false

    private enum Pane { case whatsApp, advanced }
    @State private var pane = Pane.whatsApp

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $pane) {
                Form { whatsAppSettings }
                    .formStyle(.grouped)
                    .tabItem { Label("WhatsApp", systemImage: "bubble.left.and.bubble.right") }
                    .tag(Pane.whatsApp)

                Form { advancedSettings }
                    .formStyle(.grouped)
                    .tabItem { Label("Advanced", systemImage: "gearshape") }
                    .tag(Pane.advanced)
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if !model.canEdit {
                    Text("Stop monitoring and wait for any active task to finish before editing.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    if saved && draft == model.state.settings && model.canEdit {
                        Text("Saved. Start monitoring from the menu bar.")
                    } else {
                        Text(draft.liveExecution ? "Live execution" : "Dry Run · No AI requests")
                    }
                    Spacer()
                    Button("Save Settings") {
                        saved = model.save(draft)
                        if saved { draft = model.state.settings }
                        else if model.needsWhatsAppAccess { pane = .whatsApp }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canEdit)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .onAppear {
            load()
            if model.error == nil && !model.needsWhatsAppAccess {
                if case .unavailable = model.workerStatus { pane = .advanced }
                model.checkWhatsAppConnection()
            }
        }
        .confirmationDialog("Enable live tasks?", isPresented: $confirmLive) {
            Button("Enable live execution", role: .destructive) { draft.liveExecution = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Commands you send from your WhatsApp account can read or change files accessible to your macOS user and send task content to OpenAI.")
        }
        .confirmationDialog("Reset WhatsApp connection?", isPresented: $reset) {
            Button("Reset connection and disable live execution", role: .destructive) { model.resetConnection(); load() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Use this after a database replacement or account relink. Previously processed messages are still remembered.")
        }
    }

    @ViewBuilder
    private var whatsAppSettings: some View {
        if model.needsWhatsAppAccess {
            Section("WhatsApp Access") {
                Text("If macOS offers WhatsApp-only access, choose it. Otherwise, click + in Full Disk Access and add this copy of Codex Relay. Full Disk Access grants access to files beyond WhatsApp.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Show App in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    Spacer()
                    Button("Open Full Disk Access…") { NSWorkspace.shared.open(fullDiskAccessURL) }
                }
                Text("After granting access, reopen Relay if macOS asks, then check the connection.")
                    .foregroundStyle(.secondary)
            }
        }
        Section {
            LabeledContent("Connection") {
                HStack {
                    Text(model.whatsAppConnected ? "Connected" : "Unavailable")
                        .foregroundStyle(.secondary)
                    Button("Check Connection") { model.checkWhatsAppConnection() }
                }
            }
        } header: {
            Text("WhatsApp")
        } footer: {
            Text("Send a message beginning with @codex in any direct chat or group. Only messages sent by the account signed in on this Mac can trigger Relay, including messages you send from your phone using that account. Name your project in ordinary words, or reply to a message to include it.")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        Section {
            Toggle("Resume monitoring after login", isOn: Binding(
                get: { model.state.resumeMonitoringAfterLogin == true },
                set: { model.setResumeMonitoringAfterLogin($0) }
            ))
            .disabled(!model.ready)
        } header: {
            Text("Startup")
        } footer: {
            Text("Saves immediately. Relay resumes only if monitoring was active at the end of your last session. Messages sent before monitoring resumes are skipped.")
        }
        Section {
            Button("Reset WhatsApp Connection…", role: .destructive) { reset = true }
                .disabled(!model.canEdit)
        }
    }

    @ViewBuilder
    private var advancedSettings: some View {
        if model.desktopEnabled || model.workerStatus != nil {
            Section(model.desktopEnabled ? "Codex Desktop" : "Codex Worker") {
                switch model.workerStatus {
                case .starting, nil:
                    LabeledContent("Relay worker", value: "Starting…")
                case .ready:
                    LabeledContent("Relay worker", value: "Ready")
                case .unavailable(let detail):
                    Label(detail, systemImage: "exclamationmark.circle")
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if model.desktopEnabled {
                    Button("Open Codex Desktop Connection…") { NSWorkspace.shared.open(desktopConnectionURL) }
                }
            }
        }
        Section("Execution") {
            Toggle("Enable live Codex execution", isOn: Binding(
                get: { draft.liveExecution },
                set: { enabled in
                    if enabled { confirmLive = true }
                    else { draft.liveExecution = false }
                }
            ))
            if draft.liveExecution {
                HStack {
                    TextField("Absolute Codex executable", text: $draft.codexPath)
                    Button("Choose…") { chooseCodex() }
                }
            }
        }
        .disabled(!model.canEdit)

        Section {
            TextEditor(text: Binding(
                get: { draft.personalInstructions ?? "" },
                set: { draft.personalInstructions = $0.isEmpty ? nil : String($0.prefix(4_000)) }
            ))
            .frame(minHeight: 90)
            .accessibilityLabel("Personal instructions")
        } header: {
            Text("Personal Instructions")
        } footer: {
            Text("Set preferences for future @codex tasks, such as your writing style, sign-off, or default project.")
        }
        .disabled(!model.canEdit)

        Section {
            Toggle("Use connected apps and plugins", isOn: Binding(
                get: { draft.connectedTools == true },
                set: { draft.connectedTools = $0 }
            ))
            if draft.connectedTools == true {
                ForEach(appChoices) { app in
                    Toggle(app.name, isOn: Binding(
                        get: { draft.disabledApps?[app.id] == nil },
                        set: { enabled in
                            var disabled = draft.disabledApps ?? [:]
                            disabled[app.id] = enabled ? nil : app.name
                            draft.disabledApps = disabled.isEmpty ? nil : disabled
                        }
                    ))
                }
                Button(loadingPlugins ? "Loading Plugins…" : "Refresh Plugins") {
                    Task { await loadPlugins() }
                }
                .disabled(loadingPlugins || model.state.settings.connectedTools != true)
                if model.state.settings.connectedTools != true {
                    Text("Save Settings to load plugins from your Codex account.")
                        .foregroundStyle(.secondary)
                } else if let pluginError {
                    Text(pluginError)
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("Codex chooses from connected plugins based on your request and any quoted or attached material. Apps follow their tool permissions.")
        }
        .disabled(!model.canEdit)
        .task(id: model.state.settings.connectedTools) {
            if model.state.settings.connectedTools == true { await loadPlugins() }
        }
    }

    private var appChoices: [RelayAppInfo] {
        let known = Set(installedApps.map(\.id))
        let disabled = (draft.disabledApps ?? [:]).filter { !known.contains($0.key) }
        return (installedApps + disabled.map { .init(id: $0.key, name: $0.value) })
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func loadPlugins() async {
        guard !loadingPlugins else { return }
        loadingPlugins = true
        defer { loadingPlugins = false }
        do {
            installedApps = try await model.installedApps()
            pluginError = installedApps.isEmpty ? "No connected plugins are available." : nil
        } catch is CancellationError {
        } catch { pluginError = error.localizedDescription }
    }

    private func load() {
        draft = model.state.settings
        saved = false
    }

    private func chooseCodex() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url { draft.codexPath = url.path }
    }
}
#else
import Foundation
@main struct UnsupportedPlatform {
    static func main() { print("Codex Relay's UI requires macOS 14 or later. The core tests run on Linux too.") }
}
#endif
