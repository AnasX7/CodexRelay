#if os(macOS)
import CSQLite
import Darwin
import Foundation
import RelayCore
import XCTest
@testable import CodexRelay

final class RelayMonitoringTests: XCTestCase {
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
