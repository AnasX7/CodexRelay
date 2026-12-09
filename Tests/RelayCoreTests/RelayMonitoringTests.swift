#if os(macOS)
import AppKit
import CSQLite
import Darwin
import Foundation
import RelayCore
import XCTest
@testable import CodexRelay

final class RelayMonitoringTests: XCTestCase {
    @MainActor
    func testMenuActivityKeepsUnreviewedFailuresAndUsesNativeSymbols() async {
        let idle = RelayActivity.idle
        let completed = RelayActivity.completed(dryRun: false, detail: "Confirmed")
        let attention = RelayActivity.attention("Gmail requires approval.")
        XCTAssertNil(idle.notice(for: .running, detail: "Working"))
        XCTAssertEqual(idle.notice(for: .succeeded, detail: "Confirmed"), completed)
        XCTAssertEqual(idle.notice(for: .dryRun, detail: "Matched"), .completed(dryRun: true, detail: "Matched"))
        XCTAssertEqual(completed.notice(for: .needsApproval, detail: "Gmail requires approval."), attention)
        XCTAssertNil(attention.notice(for: .succeeded, detail: "Later task succeeded"))
        XCTAssertEqual(attention.notice(for: .failed, detail: "Linear failed."), .attention("Linear failed."))
        for activity in [RelayActivity.working, completed, attention] {
            let name = activity.systemImage ?? ""
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: activity.accessibilityLabel))
        }
    }

    private func makeDatabase(at database: URL) throws -> OpaquePointer {
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &writer), SQLITE_OK)
        let db = try XCTUnwrap(writer)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE ZWACHATSESSION(Z_PK INTEGER PRIMARY KEY,ZCONTACTJID TEXT,ZPARTNERNAME TEXT,ZSESSIONTYPE INTEGER);
            CREATE TABLE ZWAMESSAGE(Z_PK INTEGER PRIMARY KEY,ZCHATSESSION INTEGER,ZSTANZAID TEXT,ZISFROMME INTEGER,
            ZMESSAGEDATE REAL,ZTEXT TEXT,ZMESSAGETYPE INTEGER);
            INSERT INTO ZWAMESSAGE VALUES(1,1,'old',1,0,'@codex old',0);
            """, nil, nil, nil), SQLITE_OK)
        return db
    }

    func testGmailReviewSeparatesSendingRepliesAndDrafts() {
        var authorization = RelayMailWorker.Request(recipients: [], attachment: nil, reply: nil, followUp: nil)
        var message: [String: Any] = [
            "to": "alex@example.com", "subject": "Plan",
            "payload": ["mime_type": "text/plain", "body": ["content": "The plan is ready."]]
        ]
        func review(_ tool: String) -> RelayMailWorker.Review? {
            RelayMailWorker.Review(tool: tool, arguments: message, authorization: authorization, reply: nil)
        }
        XCTAssertEqual(review("gmail.send_email")?.action, "Send Email")
        message["reply_message_id"] = "original-123"
        XCTAssertEqual(review("gmail.send_email")?.action, "Send Reply")
        XCTAssertEqual(review("gmail.send_email")?.to, "alex@example.com")
        XCTAssertEqual(review("gmail.send_email")?.body, "The plan is ready.")
        authorization.draftOnly = MailSend.preventsSending("Please draft a reply to the email")
        XCTAssertNil(review("gmail.send_email"))
        XCTAssertNil(review("gmail.send_draft"))
        XCTAssertEqual(review("gmail.create_draft")?.action, "Save Draft")
        message["bcc"] = "other@example.com"
        XCTAssertNil(review("gmail.create_draft"))
        XCTAssertTrue(MailSend.preventsSending("Reply as a draft only"))
        XCTAssertFalse(MailSend.preventsSending("Send the draft"))
    }

    func testExplicitGmailSendApprovesOnlyTheVerifiedDestination() throws {
        let informal = "Send him a short email in Gmail about the plan"
        XCTAssertTrue(MailSend.isRequested(informal))
        XCTAssertTrue(MailSend.recipients(in: informal).isEmpty)
        let recipients = MailSend.recipients(in: informal + "\n\nalex@example.com")
        XCTAssertEqual(recipients, ["alex@example.com"])
        XCTAssertTrue(MailSend.recipients(in: "Send an email to alex@example.com0").isEmpty)
        var explicit = RelayMailWorker.Request(recipients: recipients, attachment: nil, reply: nil, followUp: nil)
        let unverified = RelayMailWorker.Request(recipients: [], attachment: nil, reply: nil, followUp: nil)
        var args: [String: Any] = [
            "to": "alex@example.com", "subject": "Plan",
            "payload": ["mime_type": "text/plain", "body": ["content": "The plan is ready."]]
        ]
        XCTAssertTrue(explicit.approvesSend(tool: "gmail.send_email", arguments: args, reply: nil))
        XCTAssertFalse(unverified.approvesSend(tool: "gmail.send_email", arguments: args, reply: nil))
        args["to"] = "someone-else@example.com"
        XCTAssertFalse(explicit.approvesSend(tool: "gmail.send_email", arguments: args, reply: nil))

        let selection = try XCTUnwrap(MailSend.reply(in: "Reply to alex@example.com in the Gmail thread “Plan”"))
        let reply = try XCTUnwrap(MailSend.replyTarget(selection, inbound: ["emails": [[
            "id": "original-123", "thread_id": "thread-1", "from_": "alex@example.com", "subject": "Re: Plan"
        ]]], sent: nil))
        args["to"] = "alex@example.com"
        args["reply_message_id"] = "original-123"
        XCTAssertTrue(unverified.approvesSend(tool: "gmail.send_email", arguments: args, reply: reply))
        args["reply_message_id"] = "another-456"
        XCTAssertFalse(unverified.approvesSend(tool: "gmail.send_email", arguments: args, reply: reply))
        args.removeValue(forKey: "reply_message_id")
        explicit.draftOnly = true
        XCTAssertFalse(explicit.approvesSend(tool: "gmail.send_email", arguments: args, reply: nil))
    }

    @MainActor
    func testWhatsAppReplyReusesOnlyItsOwnSavedCodexChat() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("ChatStorage.sqlite")
        let writer = try makeDatabase(at: database)
        defer { sqlite3_close(writer) }
        XCTAssertEqual(sqlite3_exec(writer, """
            ALTER TABLE ZWAMESSAGE ADD COLUMN ZPARENTMESSAGE INTEGER;
            INSERT INTO ZWACHATSESSION VALUES(1,'chat-one','Same label',0),(2,'chat-two','Same label',0);
            INSERT INTO ZWAMESSAGE VALUES
              (2,1,'original',1,800000001,'@codex Remember ORCHID',0,NULL),
              (3,1,'follow-up',1,800000002,'@codex What word did I give you?',0,2),
              (4,1,'fresh',1,800000003,'@codex Say NEW',0,NULL),
              (5,2,'other-chat',1,800000004,'@codex What word did I give you?',0,2),
              (6,1,'incoming',0,800000005,'@codex Incoming text',0,NULL),
              (7,1,'reply-to-incoming',1,800000006,'@codex Explain the quote',0,6);
            """, nil, nil, nil), SQLITE_OK)
        let db = try WhatsAppDB(url: database)
        let now = Date(timeIntervalSinceReferenceDate: 800000000)
        let batch = try db.outgoingBatch(after: 1, since: now, now: now)
        func makeJob(_ stanza: String, status: JobStatus = .queued) throws -> Job {
            let message = try XCTUnwrap(batch.messages.first { $0.stanza == stanza })
            return Job(message: message, status: status, detail: "",
                       command: Policy.command(message.text, settings: Settings()), quote: try db.quotePreview(for: message))
        }
        let chatID = UUID().uuidString
        do {
            let store = try StateStore(root: root)
            var state = RelayCore.State()
            var previous = try makeJob("original", status: .succeeded)
            previous.threadID = chatID
            state.jobs = [previous]
            try store.save(state)
        }
        let relay = RelayModel(root: root, whatsAppURL: database)
        let resumed = try XCTUnwrap(relay.continuationThread(for: makeJob("follow-up")))
        XCTAssertEqual(resumed, chatID)
        let followUpArgs = Policy.codexArguments(output: "result.txt", serverSocket: "/tmp/relay.sock", resuming: resumed)
        XCTAssertEqual(Array(followUpArgs.suffix(3)), ["resume", chatID, "-"])
        for stanza in ["fresh", "other-chat", "reply-to-incoming"] {
            let fresh = try makeJob(stanza)
            XCTAssertNil(fresh.quote?.originalCommand)
            XCTAssertNil(try relay.continuationThread(for: fresh))
        }
        let freshArgs = Policy.codexArguments(output: "result.txt", serverSocket: "/tmp/relay.sock")
        XCTAssertFalse(freshArgs.contains("resume"))
    }

    @MainActor
    func testGmailFollowUpFromAnotherChatRequiresOneConfirmedSend() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("ChatStorage.sqlite")
        let writer = try makeDatabase(at: database)
        defer { sqlite3_close(writer) }
        func command(id: Int64, chat: Int, text: String, sent: Bool) -> Job {
            let date = Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(id))
            let info = Chat(id: "chat-\(chat)", name: "Chat \(chat)", type: 0)
            let message = Message(pk: id, stanza: "command-\(id)", chat: info, fromMe: true, date: date, text: "@codex \(text)")
            let sql = """
                INSERT OR IGNORE INTO ZWACHATSESSION VALUES(\(chat),'\(info.id)','\(info.name)',0);
                INSERT INTO ZWAMESSAGE VALUES(\(id),\(chat),'\(message.stanza)',1,\(date.timeIntervalSinceReferenceDate),'\(message.text)',0);
                """
            XCTAssertEqual(sqlite3_exec(writer, sql, nil, nil, nil), SQLITE_OK)
            return Job(message: message, status: sent ? .succeeded : .needsDetails,
                       detail: sent ? MailSend.confirmedDelivery : "", command: Policy.command(message.text, settings: Settings()))
        }
        let first = command(id: 2, chat: 1, text: "Send an email to alex@example.com saying hello", sent: true)
        let second = command(id: 3, chat: 2, text: "Send an email to sam@example.com saying hello", sent: true)
        let followUp = command(id: 4, chat: 3, text: "He replied to our email. Reply to him.", sent: false)
        let followUpInOriginal = command(id: 5, chat: 1, text: "He replied to our email. Reply to him.", sent: false)
        func resolve(_ history: [Job], for followUp: Job) throws -> String? {
            do {
                let store = try StateStore(root: root)
                var state = RelayCore.State()
                state.jobs = [followUp] + history
                try store.save(state)
                for job in history {
                    let directory = try store.jobDirectory(job.id)
                    let auth = RelayMailWorker.Request(recipients: MailSend.recipients(in: try XCTUnwrap(job.prompt)),
                                                       attachment: nil, reply: nil, followUp: nil)
                    try JSONEncoder().encode(auth).write(to: directory.appendingPathComponent("mail-authorization.json"))
                    try Data().write(to: directory.appendingPathComponent("prompt.txt"))
                    try Data().write(to: directory.appendingPathComponent("events.jsonl"))
                }
            }
            return try RelayModel(root: root, whatsAppURL: database).recentMail(for: followUp)?.recipient
        }
        XCTAssertEqual(try resolve([first], for: followUp), "alex@example.com")
        XCTAssertNil(try resolve([second, first], for: followUp))
        XCTAssertEqual(try resolve([second, first], for: followUpInOriginal), "alex@example.com")
    }

    @MainActor
    func testMonitoringStartsWhileAnotherWorkerOwnsTheSocket() async throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: "/tmp/relay-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let database = root.appendingPathComponent("ChatStorage.sqlite")
        let writer = try makeDatabase(at: database)
        defer { sqlite3_close(writer) }

        let endpoint: URL
        do {
            let store = try StateStore(root: root)
            var state = RelayCore.State()
            state.recover()
            state.settings.liveExecution = true
            state.settings.codexPath = "/usr/bin/true"
            try store.save(state)
            endpoint = store.codexHome.appendingPathComponent("app-server-control/app-server-control.sock")
            try files.createDirectory(at: endpoint.deletingLastPathComponent(), withIntermediateDirectories: false)
        }

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        if listener < 0 && errno == EPERM { throw XCTSkip("The test sandbox blocks Unix sockets.") }
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(endpoint.path.utf8) + [0]
        XCTAssertLessThanOrEqual(bytes.count, MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if bound < 0 && errno == EPERM { throw XCTSkip("The test sandbox blocks Unix sockets.") }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 4), 0)

        let relay = RelayModel(root: root, whatsAppURL: database)
        XCTAssertTrue(relay.state.settings.liveExecution)
        relay.start()
        defer { relay.stop() }
        XCTAssertEqual(relay.mode, .monitoring)
        XCTAssertNil(relay.error)
        XCTAssertEqual(relay.state.cursor, 1)
        XCTAssertTrue(relay.state.jobs.isEmpty)
    }

    @MainActor
    func testQueueRecoversWhenTaskAndWorkerIgnoreTermination() async throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: "/tmp/relay-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let database = root.appendingPathComponent("ChatStorage.sqlite")
        let writer = try makeDatabase(at: database)
        defer { sqlite3_close(writer) }

        let launcher = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CodexRelay")
        let fakeCodex = root.appendingPathComponent("codex-fixture")
        try """
            #!/usr/bin/python3
            import os, pathlib, signal, socket, sys, time

            root = pathlib.Path(__file__).parent
            if sys.argv[1] == "probe":
                try:
                    with socket.socket(socket.AF_UNIX) as probe:
                        probe.bind(str(root / "probe.sock"))
                except PermissionError:
                    sys.exit(77)
                sys.exit(0)
            if sys.argv[1] == "sandbox":
                sys.exit(0)
            if sys.argv[1] == "app-server":
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                endpoint = pathlib.Path(os.environ["CODEX_HOME"]) / "app-server-control/app-server-control.sock"
                endpoint.parent.mkdir(exist_ok=True)
                endpoint.unlink(missing_ok=True)
                with socket.socket(socket.AF_UNIX) as server:
                    server.bind(str(endpoint))
                    server.listen()
                    server.settimeout(0.1)
                    with (root / "server-starts").open("a") as log:
                        log.write("started\\n")
                    while root.exists():
                        try:
                            server.accept()[0].close()
                        except socket.timeout:
                            pass
                sys.exit(0)
            if "stall-in-fixture" in sys.stdin.read():
                signal.signal(signal.SIGINT, signal.SIG_IGN)
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                (root / "task-stalled").touch()
                while root.exists():
                    time.sleep(0.05)
                sys.exit(1)
            print('{"type":"turn.completed"}')
            """.write(to: fakeCodex, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)
        let probe = Process()
        probe.executableURL = fakeCodex
        probe.arguments = ["probe"]
        try probe.run()
        probe.waitUntilExit()
        if probe.terminationStatus == 77 { throw XCTSkip("The test sandbox blocks Unix sockets.") }
        XCTAssertEqual(probe.terminationStatus, 0)
        do {
            let store = try StateStore(root: root)
            var state = RelayCore.State()
            state.recover()
            state.settings.liveExecution = true
            state.settings.codexPath = fakeCodex.path
            try store.save(state)
        }
        let relay = RelayModel(root: root, whatsAppURL: database, relayExecutableURL: launcher,
                               taskLimit: .seconds(1), cancellationGrace: .milliseconds(200))
        relay.start()
        defer { relay.stop(); relay.stopWorker() }
        XCTAssertEqual(relay.mode, .monitoring)

        let now = Date().timeIntervalSinceReferenceDate
        XCTAssertEqual(sqlite3_exec(writer, """
            INSERT INTO ZWACHATSESSION VALUES(1,'fixture-chat','Test',0);
            INSERT INTO ZWAMESSAGE VALUES
              (2,1,'stall',1,\(now),'@codex stall-in-fixture',0),
              (3,1,'next',1,\(now + 0.001),'@codex next-in-fixture',0);
            """, nil, nil, nil), SQLITE_OK)
        let deadline = ContinuousClock.now + .seconds(11)
        while ContinuousClock.now < deadline, relay.state.jobs.first?.status != .succeeded {
            try await Task.sleep(for: .milliseconds(50))
        }
        let stalled = relay.state.jobs.first { $0.prompt == "stall-in-fixture" }
        let next = relay.state.jobs.first { $0.prompt == "next-in-fixture" }
        XCTAssertTrue(files.fileExists(atPath: root.appendingPathComponent("task-stalled").path))
        XCTAssertEqual(stalled?.status, .failed)
        XCTAssertEqual(next?.status, .succeeded)
        XCTAssertFalse(relay.isBusy)
        XCTAssertEqual(relay.mode, .monitoring)
        let starts = try String(contentsOf: root.appendingPathComponent("server-starts"), encoding: .utf8)
        XCTAssertEqual(starts.split(separator: "\n").count, 2)
    }

    @MainActor
    func testResumeRequiresOptInAndNewLoginAndHonorsPauseAndStop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("ChatStorage.sqlite")
        let writer = try makeDatabase(at: database)
        defer { sqlite3_close(writer) }
        func open(_ login: String) -> RelayModel {
            RelayModel(root: root, whatsAppURL: database, loginSession: login)
        }

        var relay: RelayModel? = open("login-1")
        relay?.start()
        XCTAssertEqual(relay?.mode, .monitoring)
        relay = nil
        relay = open("login-2")
        XCTAssertEqual(relay?.mode, .stopped)

        relay?.start()
        relay?.setResumeMonitoringAfterLogin(true)
        relay = nil
        relay = open("login-2")
        XCTAssertEqual(relay?.mode, .stopped)
        relay?.start()
        XCTAssertEqual(relay?.state.cursor, 1)
        relay = nil

        let recent = Date().timeIntervalSinceReferenceDate
        XCTAssertEqual(sqlite3_exec(writer, """
            INSERT INTO ZWAMESSAGE VALUES(2,1,'offline',1,\(recent),'@codex skip this',0);
            """, nil, nil, nil), SQLITE_OK)
        relay = open("login-3")
        XCTAssertEqual(relay?.mode, .monitoring)
        XCTAssertEqual(relay?.state.cursor, 2)
        XCTAssertEqual(relay?.state.jobs.count, 0)

        relay?.pause()
        relay = nil
        relay = open("login-4")
        XCTAssertEqual(relay?.mode, .paused)
        relay?.start()
        XCTAssertEqual(relay?.mode, .monitoring)
        relay?.stop()
        relay = nil
        relay = open("login-5")
        XCTAssertEqual(relay?.mode, .stopped)
        XCTAssertEqual(relay?.state.resumeMonitoringAfterLogin, true)
    }
}
#endif
