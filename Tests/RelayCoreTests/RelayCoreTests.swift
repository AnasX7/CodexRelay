import XCTest
import Foundation
import CSQLite
@testable import RelayCore

final class RelayCoreTests: XCTestCase {
    func testStandaloneCodexFollowsUpdatesAfterOldReleaseDisappears() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        let root = home.appendingPathComponent(".codex/packages/standalone")
        let old = root.appendingPathComponent("releases/0.174.0-aarch64-apple-darwin/bin/codex").path
        var settings = Settings()
        settings.codexPath = old
        settings.followStandaloneUpdates(home: home)
        XCTAssertEqual(settings.codexPath, old)

        let current = root.appendingPathComponent("current/bin/codex")
        try files.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: current.path, withDestinationPath: "/usr/bin/true")
        settings.followStandaloneUpdates(home: home)
        XCTAssertEqual(settings.codexPath, current.path)
        settings.codexPath = "/opt/custom/bin/codex"
        settings.followStandaloneUpdates(home: home)
        XCTAssertEqual(settings.codexPath, "/opt/custom/bin/codex")
    }

    func testWhatsAppPermissionErrorIsSpecificToDeniedAccess() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try WhatsAppDB(url: url)) { XCTAssertFalse($0 is WhatsAppDB.AccessDenied) }
        try Data().write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        try XCTSkipIf(FileManager.default.isReadableFile(atPath: url.path), "The test account can read files with mode 000.")
        XCTAssertThrowsError(try WhatsAppDB(url: url)) { XCTAssertTrue($0 is WhatsAppDB.AccessDenied) }
    }

    func testReadOnlyWALAndFilters() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ChatStorage.sqlite")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        func sql(_ q: String) { XCTAssertEqual(sqlite3_exec(writer, q, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(writer))) }
        sql("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        sql("""
            CREATE TABLE ZWACHATSESSION(Z_PK INTEGER PRIMARY KEY,ZCONTACTJID TEXT,ZPARTNERNAME TEXT,ZSESSIONTYPE INTEGER);
            INSERT INTO ZWACHATSESSION VALUES(1,'direct','Direct',0),(2,'group','Group',1),(3,'other','Other',0),(4,'status','Status',2);
            CREATE TABLE ZWAMESSAGE(Z_PK INTEGER PRIMARY KEY,ZCHATSESSION INTEGER,ZSTANZAID TEXT,ZISFROMME INTEGER,ZMESSAGEDATE REAL,ZTEXT TEXT,ZMESSAGETYPE INTEGER,ZISFORWARDED INTEGER);
            INSERT INTO ZWAMESSAGE VALUES(1,1,'old',1,799999999,'@codex old',0,0);
            """)
        let now = Date(timeIntervalSinceReferenceDate: 800000000)
        let baseline = try WhatsAppDB(url: url).highWater()
        XCTAssertEqual(baseline, 1)
        sql("""
            INSERT INTO ZWAMESSAGE VALUES
              (2,1,'outgoing-direct',1,800000001,'@codex hello',0,0),
              (3,1,'incoming-direct',0,800000001,'@codex incoming',0,0),
              (4,2,'outgoing-group',1,800000001,'@codex [map] check version',0,0),
              (5,2,'incoming-group',0,800000001,'@codex incoming',0,0),
              (6,3,'outgoing-other-chat',1,800000001,'@codex check build',0,0),
              (7,1,'backfill',1,799999999,'@codex old',0,0),
              (8,1,'forwarded',1,800000001,'@codex forwarded',0,1),
              (9,1,'media',1,800000001,'@codex caption',1,0),
              (10,1,'future',1,800001000,'@codex future',0,0),
              (11,1,'unknown-sender',NULL,800000001,'@codex invalid',0,0),
              (12,4,'status',1,800000001,'@codex status',0,0),
              (13,1,'ordinary-text',1,800000001,'hello',0,0);
            """)
        let reader = try WhatsAppDB(url: url)
        let batch = try reader.outgoingBatch(after: baseline, since: now, now: now)
        XCTAssertEqual(batch.cursor, 13)
        XCTAssertEqual(batch.messages.map(\.stanza), ["outgoing-direct", "outgoing-group", "outgoing-other-chat"])
        XCTAssertTrue(batch.messages.allSatisfy(\.fromMe))
        let outgoing = try XCTUnwrap(batch.messages.first)
        let recorded = Job(message: outgoing, status: .succeeded, detail: MailSend.confirmedDelivery)
        XCTAssertEqual(try reader.outgoingChatID(for: recorded), "direct")
        XCTAssertNil(try reader.quotePreview(for: XCTUnwrap(batch.messages.first)))
        XCTAssertTrue(try reader.outgoingBatch(after: batch.cursor, since: now, now: now).messages.isEmpty)
        XCTAssertThrowsError(try reader.outgoingBatch(after: 14, since: now, now: now))
        // Writer remains usable while a read-only connection exists.
        sql("INSERT INTO ZWAMESSAGE VALUES(14,1,'new',1,800000002,'@codex next',0,0)")
        XCTAssertEqual(try reader.outgoingBatch(after: 13, since: now, now: now).messages.map(\.stanza), ["new"])
        sql("INSERT INTO ZWAMESSAGE VALUES(15,3,'duplicate',1,800000001,'@codex hello',0,0)")
        XCTAssertNil(try reader.outgoingChatID(for: recorded))
    }

    func testQuotedRepliesPreviewTextAndAttachmentsWithinTheSameChat() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let media = root.appendingPathComponent("Message/Media/chat", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fileContents = Data("PDF fixture".utf8)
        try fileContents.write(to: media.appendingPathComponent("local.pdf"))
        let outside = root.appendingPathComponent("outside.pdf")
        try Data().write(to: outside)
        try FileManager.default.createSymbolicLink(at: media.appendingPathComponent("outside.pdf"), withDestinationURL: outside)

        let url = root.appendingPathComponent("ChatStorage.sqlite")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        defer { sqlite3_close(writer) }
        func field(_ number: UInt8, _ bytes: [UInt8]) -> [UInt8] {
            let tag = number << 3 | 2
            let key = tag < 128 ? [tag] : [tag | 0x80, 1]
            return key + [UInt8(bytes.count)] + bytes
        }
        func metadata(_ stanza: String, text: String? = nil) -> String {
            let quote = field(5, Array(stanza.utf8)) + (text.map { field(19, field(1, Array($0.utf8))) } ?? [])
            return quote.map { String(format: "%02x", $0) }.joined()
        }
        let sql = """
            CREATE TABLE ZWACHATSESSION(Z_PK INTEGER PRIMARY KEY,ZCONTACTJID TEXT,ZPARTNERNAME TEXT,ZSESSIONTYPE INTEGER);
            INSERT INTO ZWACHATSESSION VALUES(1,'group','Group',1),(2,'direct','Other',0);
            CREATE TABLE ZWAMESSAGE(Z_PK INTEGER PRIMARY KEY,ZCHATSESSION INTEGER,ZSTANZAID TEXT,ZISFROMME INTEGER,
                ZMESSAGEDATE REAL,ZTEXT TEXT,ZMESSAGETYPE INTEGER,ZPARENTMESSAGE INTEGER,ZMEDIAITEM INTEGER);
            CREATE TABLE ZWAMEDIAITEM(Z_PK INTEGER PRIMARY KEY,ZTITLE TEXT,ZMEDIALOCALPATH TEXT,ZMETADATA BLOB);
            INSERT INTO ZWAMEDIAITEM VALUES
                (1,'مراجعة.pdf','Media/chat/local.pdf',NULL),
                (2,NULL,NULL,x'\(metadata("DOCUMENT123456"))'),
                (3,NULL,NULL,x'\(metadata("NOTSYNCED1234", text: "Copied quote"))'),
                (4,NULL,'Media/chat/missing.jpg',NULL),
                (5,NULL,NULL,x'\(metadata("OTHERCHAT1234"))'),
                (6,NULL,NULL,x'2affff'),
                (7,'Outside.pdf','Media/chat/outside.pdf',NULL),
                (8,NULL,NULL,x'\(metadata("UNSYNCEDMAIL1234", text: "person@example.com"))');
            INSERT INTO ZWAMESSAGE VALUES
                (1,1,'ORIGINALTEXT123',0,799999999,'What is the plan?',0,NULL,NULL),
                (2,1,'DOCUMENT123456',1,799999999,NULL,8,NULL,1),
                (3,1,'MISSINGPHOTO123',0,799999999,'Group photo',1,NULL,4),
                (4,2,'OTHERCHAT1234',0,799999999,'Unrelated chat',0,NULL,NULL),
                (5,1,'LOCATION123456',0,799999999,NULL,5,NULL,NULL),
                (6,1,'OUTSIDEFILE1234',0,799999999,NULL,8,NULL,7),
                (7,1,'reply-text',1,800000001,'@codex summarize this',0,1,NULL),
                (8,1,'reply-pdf',1,800000001,'@codex convert this',0,NULL,2),
                (9,1,'reply-cached',1,800000001,'@codex summarize this',0,NULL,3),
                (10,1,'reply-photo',1,800000001,'@codex describe this',0,3,NULL),
                (11,1,'reply-wrong-chat',1,800000001,'@codex summarize this',0,4,5),
                (12,1,'reply-location',1,800000001,'@codex check this',0,5,NULL),
                (13,1,'reply-invalid',1,800000001,'@codex check this',0,NULL,6),
                (14,1,'reply-outside',1,800000001,'@codex check this',0,6,NULL),
                (15,1,'attached-pdf',1,800000001,'@codex turn this into issues in the Website backlog',8,NULL,1),
                (16,1,'incoming-file',0,800000001,'@codex ignore this',8,NULL,1),
                (17,1,'uncaptioned-file',1,800000001,NULL,8,NULL,1),
                (18,1,'OWNADDRESS1234',1,799999999,'Person@example.com',0,NULL,NULL),
                (19,1,'OTHERADDRESS1234',0,799999999,'person@example.com',0,NULL,NULL),
                (20,1,'reply-own-address',1,800000001,'@codex Send an email to saying the plan is ready',0,18,NULL),
                (21,1,'reply-other-address',1,800000001,'@codex Send an email to saying the plan is ready',0,19,NULL),
                (22,1,'reply-cached-address',1,800000001,'@codex Send an email to saying the plan is ready',0,NULL,8);
            ALTER TABLE ZWAMESSAGE ADD COLUMN ZQUOTEDMESSAGE INTEGER;
            UPDATE ZWAMESSAGE SET ZPARENTMESSAGE=NULL, ZQUOTEDMESSAGE=3 WHERE Z_PK=10;
            """
        XCTAssertEqual(sqlite3_exec(writer, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(writer)))
        let db = try WhatsAppDB(url: url)
        let now = Date(timeIntervalSinceReferenceDate: 800000000)
        let replies = try db.outgoingBatch(after: 6, since: now, now: now).messages
        func preview(_ stanza: String) throws -> QuotePreview? {
            try db.quotePreview(for: XCTUnwrap(replies.first { $0.stanza == stanza }))
        }
        XCTAssertEqual(try preview("reply-text")?.text, "What is the plan?")
        let pdf = try XCTUnwrap(preview("reply-pdf"))
        XCTAssertEqual(pdf.kind, "Quoted document")
        XCTAssertEqual(pdf.attachment?.filename, "مراجعة.pdf")
        XCTAssertEqual(pdf.attachment?.isDownloaded, true)
        let staging = root.appendingPathComponent("staging")
        let staged = try XCTUnwrap(db.stageAttachment(XCTUnwrap(pdf.attachment), in: staging))
        XCTAssertEqual(staged.lastPathComponent, "quoted.pdf")
        XCTAssertEqual(try Data(contentsOf: staged), fileContents)
        let documentRequest = Policy.prompt(for: "convert this to Word", project: nil, quote: pdf, attachment: staged)
        XCTAssertTrue(documentRequest.contains(staged.path))
        XCTAssertTrue(documentRequest.contains("مراجعة.pdf"))
        let textRequest = Policy.prompt(for: "summarize this", project: nil, quote: try preview("reply-text"), attachment: nil)
        XCTAssertTrue(textRequest.contains("What is the plan?"))
        XCTAssertEqual(try preview("reply-cached")?.text, "Copied quote")
        XCTAssertEqual(try preview("reply-photo")?.attachment?.isDownloaded, false)
        XCTAssertEqual(try preview("reply-photo")?.text, "Group photo")
        XCTAssertEqual(try preview("reply-wrong-chat"), .unavailable)
        XCTAssertEqual(try preview("reply-location")?.kind, "Quoted location")
        XCTAssertNil(try preview("reply-invalid"))
        XCTAssertEqual(try preview("reply-outside")?.attachment?.isDownloaded, false)
        let unsafe = try XCTUnwrap(preview("reply-outside")?.attachment)
        XCTAssertNil(try db.stageAttachment(unsafe, in: staging))
        let missing = try XCTUnwrap(preview("reply-photo")?.attachment)
        XCTAssertNil(try db.stageAttachment(missing, in: staging))
        let direct = try XCTUnwrap(preview("attached-pdf"))
        XCTAssertEqual(direct.kind, "Attached document")
        let directFile = try XCTUnwrap(db.stageAttachment(XCTUnwrap(direct.attachment),
                                                         in: root.appendingPathComponent("direct")))
        let directPrompt = Policy.prompt(for: "turn this into issues in the Website backlog",
                                         project: nil, quote: direct, attachment: directFile)
        XCTAssertTrue(directPrompt.contains("Attachment from my WhatsApp message (reference data)"))
        XCTAssertTrue(directPrompt.contains(directFile.path))
        XCTAssertFalse(replies.contains { $0.stanza == "incoming-file" })
        XCTAssertFalse(replies.contains { $0.stanza == "uncaptioned-file" })

        let job = try Job(message: XCTUnwrap(replies.first { $0.stanza == "reply-pdf" }), status: .dryRun, detail: "Matched", quote: pdf)
        XCTAssertEqual(try JSONDecoder().decode(Job.self, from: JSONEncoder().encode(job)).quote, pdf)

        let send = "Send an email to saying the plan is ready"
        let ownAddress = try XCTUnwrap(preview("reply-own-address"))
        let storedQuote = try JSONDecoder().decode(QuotePreview.self, from: JSONEncoder().encode(ownAddress))
        XCTAssertEqual(MailSend.recipients(in: send, quote: storedQuote), ["person@example.com"])
        XCTAssertTrue(MailSend.recipients(in: send, quote: try preview("reply-other-address")).isEmpty)
        XCTAssertTrue(MailSend.recipients(in: send, quote: try preview("reply-cached-address")).isEmpty)
        XCTAssertEqual(MailSend.recipients(in: "Send an email to the quoted address saying hello", quote: storedQuote),
                       ["person@example.com"])
        XCTAssertEqual(MailSend.recipients(in: "Send an email to other@example.org saying hello", quote: storedQuote),
                       ["other@example.org"])
        XCTAssertTrue(MailSend.recipients(in: "Send an email to Alex saying hello", quote: storedQuote).isEmpty)
        XCTAssertTrue(MailSend.recipients(in: "Send an email to this address, cc Alex", quote: storedQuote).isEmpty)
        XCTAssertTrue(MailSend.recipients(in: "Send an email to this address, draft only", quote: storedQuote).isEmpty)
    }
    func testCommandsNeedNoProjectAndKeepLegacyHints() {
        var settings = Settings()
        XCTAssertEqual(Policy.command("@codex fix my portfolio", settings: settings)?.prompt, "fix my portfolio")
        XCTAssertNil(Policy.command("@codex fix my portfolio", settings: settings)?.project)
        let old = Project(alias: "portfolio", path: "/example/portfolio")
        settings.projects = [old]
        XCTAssertEqual(Policy.command("@CODEX [portfolio] fix it", settings: settings),
                       Command(prompt: "fix it", project: old))
        XCTAssertEqual(Policy.command("@codex [new project] fix it", settings: settings)?.prompt, "[new project] fix it")
        XCTAssertNil(Policy.command("some text @codex fix", settings: settings))
        XCTAssertNil(Policy.command("@codexx fix", settings: settings))
    }

    func testUpgradeResetsLegacyLiveModeAndKeepsProjects() throws {
        let legacy = Data("""
            {"settings":{"chats":["old-chat"],"allowOthers":true,"liveExecution":true,
              "projects":[{"alias":"map","path":"/example/map"}],"defaultProject":"map","codexPath":"/example/codex"},
             "cursor":42,"fingerprint":"1:2","processed":["old-command"],
             "jobs":[{"id":"9B6B9CCB-B3B4-4342-8B11-47A614C58D85","date":800000000,"chat":"Old",
               "original":"@codex [map] test","fromMe":false,"status":"review","detail":"Awaiting review"}]}
            """.utf8)
        var state = try JSONDecoder().decode(State.self, from: legacy)
        state.recover()
        XCTAssertFalse(state.settings.liveExecution)
        XCTAssertEqual(state.settings.projects, [Project(alias: "map", path: "/example/map")])
        XCTAssertEqual(state.cursor, 42)
        XCTAssertTrue(state.processed.contains("old-command"))
        XCTAssertEqual(state.jobs.first?.status, .interrupted)

        state.settings.liveExecution = true
        state = try JSONDecoder().decode(State.self, from: JSONEncoder().encode(state))
        state.recover()
        XCTAssertTrue(state.settings.liveExecution)
    }

    func testStatePersistenceRecoveryAndLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try StateStore(root: root)
        XCTAssertThrowsError(try StateStore(root: root))
        var s = try store.load(); s.cursor = 42; s.processed.insert("id")
        let message = Message(pk: 42, stanza: "id", chat: Chat(id: "self", name: "Me", type: 0), fromMe: true, date: Date(), text: "@codex hi")
        s.jobs = [Job(message: message, status: .running, detail: "Running")]
        try store.save(s)
        var loaded = try store.load(); loaded.recover()
        XCTAssertEqual(loaded.cursor, 42); XCTAssertTrue(loaded.processed.contains("id")); XCTAssertEqual(loaded.jobs[0].status, .interrupted)
        try Data("corrupt".utf8).write(to: root.appendingPathComponent("state.json"))
        XCTAssertThrowsError(try store.load())
    }
    func testWorkerAndPreflightUseTheSameLocalAccessProfile() {
        let binary = URL(fileURLWithPath: "/Users/example/.codex/packages/codex")
        let worker = Policy.appServerArguments(directory: "/Users/example", privateRoot: "/private/state", executable: binary)
        XCTAssertEqual(Array(worker.prefix(3)), ["app-server", "--listen", "unix://"])
        XCTAssertTrue(worker.contains("approval_policy=\"never\""))
        XCTAssertTrue(worker.contains(where: { $0.hasPrefix("permissions=") && $0.contains("\":root\"=\"write\"") }))
        XCTAssertTrue(worker.contains(where: { $0.hasPrefix("permissions=") && $0.contains("network={enabled=false}") }))
        XCTAssertTrue(worker.contains(where: { $0.contains("\"/private/state Attachments\"=\"read\"") }))
        XCTAssertTrue(worker.contains(where: { $0.contains("\"/Users/example/.codex/packages/codex\"=\"read\"") }))
        let cmd = Policy.codexArguments(output: "/private/result.txt", serverSocket: "/tmp/relay.sock")
        XCTAssertEqual(Array(cmd.prefix(3)), ["exec", "--remote", "unix:///tmp/relay.sock"])
        XCTAssertEqual(cmd.last, "-")

        let preflight = Policy.sandboxArguments(directory: "/Users/example", privateRoot: "/private/state",
                                                executable: binary, outsideCanary: "/private/canary", privateCanary: "/private/state/canary",
                                                attachment: URL(fileURLWithPath: "/private/state Attachments/quoted.pdf"))
        XCTAssertEqual(Array(preflight.prefix(6)), ["sandbox", "--permission-profile", "relay-local",
                                                     "--include-managed-config", "--cd", "/Users/example"])
        let overrides = Array(worker.dropFirst(3))
        XCTAssertEqual(Array(preflight.dropFirst(6).prefix(overrides.count)), overrides)
        XCTAssertEqual(Array(preflight.suffix(3)),
                       ["/private/canary", "/private/state/canary", "/private/state Attachments/quoted.pdf"])
    }

    func testConnectedToolsOptInEnablesGmailWithoutEnablingCommandNetworking() {
        let binary = URL(fileURLWithPath: "/example/codex")
        let defaults = Policy.codexOverrides(directory: "/example", privateRoot: "/private/state", executable: binary)
        let optIn = Policy.codexOverrides(directory: "/example", privateRoot: "/private/state", executable: binary,
                                          connectedTools: true)
        XCTAssertTrue(defaults.contains("features.apps=false"))
        XCTAssertFalse(defaults.contains { $0.contains("send_email") })
        XCTAssertTrue(optIn.contains("features.apps=true"))
        XCTAssertTrue(optIn.contains("features.plugins=true"))
        XCTAssertTrue(optIn.contains { $0.hasPrefix("developer_instructions=") && $0.contains("use tool_search") })
        XCTAssertFalse(defaults.contains { $0.hasPrefix("developer_instructions=") })
        XCTAssertTrue(optIn.contains("apps.connector_2128aebfecb84f64a069897515042a44.tools.send_email.approval_mode=\"prompt\""))
        XCTAssertTrue(optIn.contains("apps.connector_2128aebfecb84f64a069897515042a44.tools.send_draft.approval_mode=\"prompt\""))
        XCTAssertTrue(optIn.contains { $0.hasPrefix("approval_policy=") && $0.contains("mcp_elicitations=true") })
        XCTAssertTrue(optIn.contains { $0.hasPrefix("permissions=") && $0.contains("network={enabled=false}") })
    }

    func testGmailSendApprovalIsLimitedToTheExplicitRecipientAndFile() {
        let recipients = MailSend.recipients(in: "Send an email to Test@example.com saying hello")
        XCTAssertEqual(recipients, ["test@example.com"])
        XCTAssertEqual(MailSend.recipients(in: "Send an email to test@example.com and second@example.org: hi"),
                       ["test@example.com", "second@example.org"])
        XCTAssertTrue(MailSend.isRequested("Send an email to Alex"))
        XCTAssertTrue(MailSend.recipients(in: "Send an email to Alex").isEmpty)
        XCTAssertFalse(MailSend.isRequested("Make a draft for test@example.com"))
        XCTAssertFalse(MailSend.isRequested("Do not send an email to test@example.com"))

        let body: [String: Any] = ["mime_type": "text/plain", "body": ["content": "hello"]]
        var arguments: [String: Any] = ["to": "Test@example.com", "subject": "Hello", "payload": body]
        XCTAssertTrue(MailSend.matches(arguments, recipients: recipients, attachment: nil))
        arguments["bcc"] = "other@example.org"
        XCTAssertFalse(MailSend.matches(arguments, recipients: recipients, attachment: nil))
        arguments.removeValue(forKey: "bcc")
        arguments["to"] = "test@example.com, other@example.org"
        XCTAssertFalse(MailSend.matches(arguments, recipients: recipients, attachment: nil))
        arguments["to"] = "test@example.com"
        arguments["attachment_files"] = ["/tmp/quoted.pdf"]
        XCTAssertFalse(MailSend.matches(arguments, recipients: recipients, attachment: nil))
        XCTAssertTrue(MailSend.matches(arguments, recipients: recipients, attachment: "/tmp/quoted.pdf"))
    }

    func testGmailReplySendWithAddressOnItsOwnLine() {
        let send = "send to him the answer in email 😉\n\nPerson@example.com"
        XCTAssertTrue(MailSend.isRequested(send))
        XCTAssertEqual(MailSend.recipients(in: send), ["person@example.com"])
        XCTAssertEqual(MailSend.recipients(in: "Please send her the reply by email.\nPerson@example.com"),
                       ["person@example.com"])
        XCTAssertTrue(MailSend.isRequested("Send them the answer by email"))
        XCTAssertTrue(MailSend.recipients(in: "Send them the answer by email").isEmpty)
        XCTAssertTrue(MailSend.recipients(in: "Send the answer by email\nPerson@example.com\nother@example.org").isEmpty)
        XCTAssertTrue(MailSend.recipients(in: "Send the answer by email, draft only\nPerson@example.com").isEmpty)
        XCTAssertFalse(MailSend.isRequested("Draft an email with the answer\nPerson@example.com"))
        XCTAssertFalse(MailSend.isRequested("Don't send him the answer by email\nPerson@example.com"))
    }

    func testGmailFollowUpRecognizesANaturalReplyRequest() {
        let request = "he replied to our email reply to him with a funny message and told him about you."
        XCTAssertTrue(MailSend.isReplyRequested(request))
        XCTAssertTrue(MailSend.referencesRecentMail(request))
        XCTAssertTrue(MailSend.referencesRecentMail("They replied to our email. Please reply to them."))
        XCTAssertTrue(MailSend.referencesRecentMail("Reply to their latest email and thank them"))
        XCTAssertFalse(MailSend.isReplyRequested("He replied to our email with a joke."))
        XCTAssertFalse(MailSend.isReplyRequested("He replied to our email. Reply to him, but keep it as a draft."))
        XCTAssertFalse(MailSend.referencesRecentMail("Reply to Alex in the Gmail thread “Planning”"))
    }

    func testGmailFollowUpUsesOnlyTheVerifiedSentThreadAndNewerReplies() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T10:00:00Z"))
        let context = try XCTUnwrap(MailSend.FollowUp(recipient: "alex@example.com",
                                                     start: date.addingTimeInterval(-5), end: date.addingTimeInterval(5)))
        let sent: [String: Any] = ["thread_id": "thread1", "subject": "Planning", "labels": ["SENT"],
                                   "to": ["alex@example.com"], "email_ts": "2026-01-01T10:00:00Z"]
        let match = try XCTUnwrap(context.sentEmail(in: ["emails": [sent]]))
        let other = sent.merging(["thread_id": "thread2"]) { _, new in new }
        XCTAssertNil(context.sentEmail(in: ["emails": [sent, other]]))
        let newer = ["id": "latest", "thread_id": "thread1", "subject": "Re: Planning",
                     "from_": "alex@example.com", "email_ts": "2026-01-01T12:00:00Z"]
        let flattenedSender = newer.merging(["from_": "Alex Example alex@example.com"]) { _, new in new }
        let ambiguousSender = newer.merging(["from_": "other@example.com alex@example.com"]) { _, new in new }
        XCTAssertEqual(context.replyTarget(sent: match, inbound: ["emails": [flattenedSender]])?.messageID, "latest")
        XCTAssertNil(context.replyTarget(sent: match, inbound: ["emails": [ambiguousSender]]))
        let old = newer.merging(["id": "old", "email_ts": "2026-01-01T09:00:00Z"]) { _, new in new }
        let unrelated = newer.merging(["thread_id": "thread2"]) { _, new in new }
        let differentSender = newer.merging(["from_": "unknown@example.com"]) { _, new in new }
        XCTAssertNil(context.replyTarget(sent: match, inbound: ["emails": [old, unrelated, differentSender]]))
        XCTAssertEqual(context.replyTarget(sent: match, inbound: ["emails": [old, unrelated, newer]])?.messageID, "latest")
        XCTAssertNil(context.replyTarget(sent: match, inbound: ["emails": [newer], "next_page_token": "more"]))
    }

    func testGmailReplyRequiresOneVerifiedThreadAndExactReplyFields() throws {
        let prompt = "Reply to Alex Example in the Gmail thread “Planning.” Send my thanks."
        let reply = try XCTUnwrap(MailSend.reply(in: prompt))
        XCTAssertEqual(reply.subject, "Planning")
        XCTAssertFalse(MailSend.isReplyRequested("Reply to Alex in the Gmail thread “Planning”. Keep it as a draft."))
        XCTAssertNil(MailSend.reply(in: "Reply to the email"))

        let first = ["id": "abc123", "thread_id": "thread1", "from_": "alex@example.com", "subject": "Re: Planning"]
        let inbound = ["emails": [first]]
        let sent: [String: Any] = ["emails": [["thread_id": "thread1", "to": ["alex@example.com"]]]]
        XCTAssertNil(MailSend.replyTarget(reply, inbound: inbound, sent: nil))
        let target = try XCTUnwrap(MailSend.replyTarget(reply, inbound: inbound, sent: sent))
        var other = first
        other["thread_id"] = "thread2"
        let ambiguousSent: [String: Any] = ["emails": [
            ["thread_id": "thread1", "to": ["alex@example.com"]],
            ["thread_id": "thread2", "to": ["alex@example.com"]]
        ]]
        XCTAssertNil(MailSend.replyTarget(reply, inbound: ["emails": [first, other]], sent: ambiguousSent))
        XCTAssertNil(MailSend.replyTarget(reply, inbound: ["emails": [first], "next_page_token": "more"], sent: sent))

        let body: [String: Any] = ["mime_type": "text/plain", "body": ["content": "Thanks"]]
        var args: [String: Any] = ["to": "alex@example.com", "subject": "Re: Planning", "payload": body,
                                  "reply_message_id": target.messageID]
        XCTAssertTrue(MailSend.matches(args, recipients: [target.recipient], attachment: nil, reply: target))
        XCTAssertFalse(MailSend.matches(args, recipients: [target.recipient], attachment: nil))
        args["reply_message_id"] = "different-message"
        XCTAssertFalse(MailSend.matches(args, recipients: [target.recipient], attachment: nil, reply: target))
        args["reply_message_id"] = target.messageID
        args["to"] = "other@example.com"
        XCTAssertFalse(MailSend.matches(args, recipients: [target.recipient], attachment: nil, reply: target))
    }

    func testLocalPreferencesAndDisabledApps() throws {
        var settings = Settings()
        settings.connectedTools = true
        settings.personalInstructions = "Keep emails short and sign Alex."
        settings.disabledApps = [MailSend.gmail: "Gmail", "test.linear": "Linear"]
        let loaded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(loaded, settings)
        XCTAssertFalse(loaded.permitsApp(MailSend.gmail))
        XCTAssertTrue(loaded.permitsApp("test.calendar"))
        let options = Policy.codexOverrides(directory: "/example", privateRoot: "/private/state",
                                           executable: URL(fileURLWithPath: "/example/codex"), connectedTools: true,
                                           disabledApps: Set(try XCTUnwrap(loaded.disabledApps).keys))
        XCTAssertTrue(options.contains("apps.\"test.linear\".enabled=false"))
        XCTAssertFalse(options.contains { $0.contains("send_email.approval_mode") })
        let request = Policy.prompt(for: "Summarize this", project: nil, quote: nil, attachment: nil,
                                    personalInstructions: loaded.personalInstructions)
        XCTAssertTrue(request.contains("My preferences for this task:\nKeep emails short"))
        XCTAssertTrue(request.contains("My WhatsApp request:\nSummarize this"))
    }

    func testConnectorOutcomesTrackExternalResults() {
        func event(_ tool: String, status: String, extra: [String: Any]) -> [String: Any] {
            ["type": "item.completed", "item": ["type": "mcp_tool_call", "server": "codex_apps",
                                              "tool": tool, "status": status].merging(extra) { _, new in new }]
        }
        let blocked = event("gmail.send_email", status: "failed", extra: ["error": ["message": "approval unavailable"]])
        XCTAssertEqual(ConnectorOutcome(event: blocked)?.status, .needsApproval)
        let created = event("linear.save_issue", status: "completed", extra: ["result": ["is_error": false]])
        XCTAssertEqual(ConnectorOutcome(event: created)?.status, .succeeded)
        let failed = event("linear.save_issue", status: "completed", extra: ["result": ["is_error": true]])
        XCTAssertEqual(ConnectorOutcome(event: failed)?.status, .failed)
        XCTAssertNil(ConnectorOutcome(event: event("gmail.search_emails", status: "completed", extra: [:])))
    }
}
