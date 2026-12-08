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
