import Foundation
import CSQLite

public struct RelayError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
public struct Chat: Identifiable, Equatable {
    public let id: String // JID, not the display name or local PK
    public let name: String
    public let type: Int
    public init(id: String, name: String, type: Int) { self.id = id; self.name = name; self.type = type }
}
public struct Message {
    public let pk: Int64
    public let stanza: String
    public let chat: Chat
    public let fromMe: Bool
    public let date: Date
    public let text: String
    let type: Int32
    public var identity: String { "\(chat.id.utf8.count):\(chat.id)\(stanza)" }
    public init(pk: Int64, stanza: String, chat: Chat, fromMe: Bool, date: Date, text: String) {
        self.init(pk: pk, stanza: stanza, chat: chat, fromMe: fromMe, date: date, text: text, type: 0)
    }

    init(pk: Int64, stanza: String, chat: Chat, fromMe: Bool, date: Date, text: String, type: Int32) {
        self.pk = pk; self.stanza = stanza; self.chat = chat; self.fromMe = fromMe; self.date = date; self.text = text
        self.type = type
    }
}
public struct Batch {
    public let cursor: Int64
    public let messages: [Message]
}
public final class WhatsAppDB {
    public struct AccessDenied: LocalizedError {
        public var errorDescription: String? { "Codex Relay needs permission to read WhatsApp chats." }
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite")
    }
    private var db: OpaquePointer?
    public let fingerprint: String
    private let messageColumns: Set<String>
    private let mediaColumns: Set<String>
    private let mediaRoot: URL
    public init(url: URL = WhatsAppDB.defaultURL) throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw AccessDenied()
        }
        guard let inode = attributes[.systemFileNumber] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber else { throw RelayError("Cannot identify database file.") }
        fingerprint = "\(device):\(inode)"
        mediaRoot = url.deletingLastPathComponent().appendingPathComponent("Message", isDirectory: true)
        // Do not create a database, set journal mode, or open immutable live data.
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle = db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open database"
            let failure = Self.databaseError(rc, handle: db, message: "WhatsApp database: \(message)")
            if let db { sqlite3_close(db) }; db = nil
            throw failure
        }
        do {
            sqlite3_busy_timeout(handle, 200)
            guard sqlite3_db_readonly(handle, "main") == 1 else { throw RelayError("Database is not read-only.") }
            let result = sqlite3_exec(handle, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;", nil, nil, nil)
            guard result == SQLITE_OK else {
                throw Self.databaseError(result, handle: handle, message: "Cannot set SQLite read-only protections.")
            }
            func columns(_ table: String) throws -> Set<String> {
                var statement: OpaquePointer?
                let prepared = sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table))", -1, &statement, nil)
                guard prepared == SQLITE_OK, let statement else {
                    throw Self.databaseError(prepared, handle: handle, message: "Cannot inspect schema.")
                }
                defer { sqlite3_finalize(statement) }
                var result = Set<String>()
                while true {
                    let step = sqlite3_step(statement)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW else { throw Self.databaseError(step, handle: handle, message: "Schema inspection failed.") }
                    if let value = sqlite3_column_text(statement, 1) { result.insert(String(cString: value).uppercased()) }
                }
                return result
            }
            let m = try columns("ZWAMESSAGE"), c = try columns("ZWACHATSESSION")
            let requiredM: Set<String> = ["Z_PK", "ZCHATSESSION", "ZSTANZAID", "ZISFROMME", "ZMESSAGEDATE", "ZTEXT", "ZMESSAGETYPE"]
            let requiredC: Set<String> = ["Z_PK", "ZCONTACTJID", "ZPARTNERNAME", "ZSESSIONTYPE"]
            let missing = requiredM.subtracting(m).union(requiredC.subtracting(c))
            guard missing.isEmpty else { throw RelayError("Unsupported WhatsApp schema. Missing: \(missing.sorted().joined(separator: ", ")).") }
            messageColumns = m
            mediaColumns = m.contains("ZMEDIAITEM") ? try columns("ZWAMEDIAITEM") : []
        } catch {
            sqlite3_close(handle); db = nil; throw error
        }
    }
    deinit { if let db { sqlite3_close(db) } }
    private static func databaseError(_ result: Int32, handle: OpaquePointer?, message: String) -> Error {
        switch result & 0xff {
        case SQLITE_AUTH, SQLITE_PERM:
            return AccessDenied()
        case SQLITE_CANTOPEN, SQLITE_IOERR:
            let reason = handle.map(sqlite3_system_errno)
            if reason == EACCES || reason == EPERM { return AccessDenied() }
        default:
            break
        }
        return RelayError(message)
    }
    private func error(_ result: Int32? = nil) -> Error {
        Self.databaseError(result ?? sqlite3_errcode(db), handle: db, message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error")
    }
    private func query<T>(_ sql: String, bind: (OpaquePointer) throws -> Void = { _ in }, read: (OpaquePointer) throws -> T) throws -> [T] {
        var raw: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &raw, nil)
        guard result == SQLITE_OK, let s = raw else { throw error(result) }
        defer { sqlite3_finalize(s) }
        try bind(s)
        var rows = [T]()
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { return rows }
            guard rc == SQLITE_ROW else { throw error(rc) }
            rows.append(try read(s))
        }
    }
    private func string(_ s: OpaquePointer, _ i: Int32) -> String {
        guard let p = sqlite3_column_text(s, i) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(s, i))), as: UTF8.self)
    }
    public func highWater() throws -> Int64 {
        try query("SELECT COALESCE(MAX(Z_PK),0) FROM ZWAMESSAGE") { sqlite3_column_int64($0,0) }.first ?? 0
    }

    public func outgoingChatID(for job: Job) throws -> String? {
        guard job.fromMe else { return nil }
        let matches = try query("""
            SELECT c.ZCONTACTJID FROM ZWAMESSAGE m JOIN ZWACHATSESSION c ON m.ZCHATSESSION=c.Z_PK
            WHERE m.ZISFROMME=1 AND m.ZMESSAGEDATE=?1 AND m.ZTEXT=?2
              AND c.ZSESSIONTYPE IN (0,1) AND c.ZCONTACTJID != ''
            LIMIT 2
            """, bind: { row in
                guard sqlite3_bind_double(row, 1, job.date.timeIntervalSinceReferenceDate) == SQLITE_OK,
                      sqlite3_bind_text(row, 2, job.original, Int32(job.original.utf8.count),
                                        unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw self.error() }
            }) { self.string($0, 0) }
        return matches.count == 1 ? matches[0] : nil
    }

    public func outgoingBatch(after: Int64, since: Date, now: Date = Date()) throws -> Batch {
        // Snapshot upper bound and short SELECTs. Rows added beyond upper are read next poll.
        let upper = try highWater()
        guard upper >= after else { throw RelayError("Message cursor moved backwards. Stop and review database identity.") }
        let forwardedCondition = messageColumns.contains("ZISFORWARDED") ? "AND COALESCE(m.ZISFORWARDED,0)=0" : ""
        let mediaCondition = mediaColumns.contains("Z_PK")
            ? "OR (m.ZMESSAGETYPE IN (1,2,3,8,11) AND m.ZMEDIAITEM>0)" : ""
        let sql = """
        SELECT m.Z_PK,m.ZSTANZAID,c.ZCONTACTJID,COALESCE(NULLIF(c.ZPARTNERNAME,''),c.ZCONTACTJID),
               c.ZSESSIONTYPE,m.ZISFROMME,m.ZMESSAGEDATE,m.ZTEXT,m.ZMESSAGETYPE
        FROM ZWAMESSAGE m JOIN ZWACHATSESSION c ON m.ZCHATSESSION=c.Z_PK
        WHERE m.Z_PK>?1 AND m.Z_PK<=?2 AND m.ZMESSAGEDATE>?3 AND m.ZMESSAGEDATE<=?4
          AND (m.ZMESSAGETYPE=0 \(mediaCondition)) AND m.ZISFROMME=1 \(forwardedCondition)
          AND c.ZSESSIONTYPE IN (0,1) AND c.ZCONTACTJID IS NOT NULL AND c.ZCONTACTJID != ''
          AND m.ZSTANZAID IS NOT NULL AND m.ZSTANZAID != '' AND m.ZTEXT IS NOT NULL
          AND length(m.ZTEXT)<=4000 AND lower(ltrim(m.ZTEXT)) LIKE '@codex%'
        ORDER BY m.Z_PK LIMIT 100
        """
        let rows = try query(sql, bind: { s in
            guard sqlite3_bind_int64(s,1,after)==SQLITE_OK,
                  sqlite3_bind_int64(s,2,upper)==SQLITE_OK,
                  sqlite3_bind_double(s,3,since.timeIntervalSinceReferenceDate)==SQLITE_OK,
                  sqlite3_bind_double(s,4,now.addingTimeInterval(60).timeIntervalSinceReferenceDate)==SQLITE_OK else { throw self.error() }
        }) { s in
            Message(pk: sqlite3_column_int64(s,0), stanza: self.string(s,1),
                    chat: Chat(id: self.string(s,2),name: self.string(s,3),type:Int(sqlite3_column_int(s,4))),
                    fromMe: sqlite3_column_int(s,5)==1,
                    date: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(s,6)),
                    text: self.string(s,7), type: sqlite3_column_int(s,8))
        }
        return Batch(cursor: rows.count == 100 ? (rows.last?.pk ?? after) : upper, messages: rows)
    }

    public func quotePreview(for message: Message) throws -> QuotePreview? {
        guard message.fromMe else { return nil }
        if message.type != 0, mediaColumns.contains("Z_PK") {
            let media = try query("""
                SELECT \(mediaTitle), \(mediaPath) FROM ZWAMESSAGE m
                LEFT JOIN ZWAMEDIAITEM media ON media.Z_PK=m.ZMEDIAITEM
                WHERE m.Z_PK=?1 AND m.ZISFROMME=1
                """, bind: {
                    guard sqlite3_bind_int64($0, 1, message.pk) == SQLITE_OK else { throw self.error() }
                }) { (title: self.string($0, 0), path: self.string($0, 1)) }.first
            return QuotePreview(kind: "Attached \(Self.messageKinds[message.type] ?? "file")", text: nil,
                                attachment: attachmentPreview(title: media?.title ?? "", path: media?.path ?? ""),
                                isDirectAttachment: true)
        }
        let hasMetadata = mediaColumns.isSuperset(of: ["Z_PK", "ZMETADATA"])
        let hasQuoteColumn = messageColumns.contains("ZQUOTEDMESSAGE")
        let hasParentColumn = messageColumns.contains("ZPARENTMESSAGE")
        guard hasQuoteColumn || hasParentColumn || hasMetadata else { return nil }

        let quoteColumn = hasQuoteColumn ? "NULLIF(m.ZQUOTEDMESSAGE,0)" : "NULL"
        let parentColumn = hasParentColumn ? "NULLIF(m.ZPARENTMESSAGE,0)" : "NULL"
        let metadata = hasMetadata ? "CASE WHEN length(media.ZMETADATA)<=262144 THEN media.ZMETADATA END" : "NULL"
        let mediaJoin = hasMetadata ? "LEFT JOIN ZWAMEDIAITEM media ON media.Z_PK=m.ZMEDIAITEM" : ""
        let reference = try query("""
            SELECT COALESCE(\(quoteColumn),\(parentColumn)), \(metadata)
            FROM ZWAMESSAGE m \(mediaJoin)
            WHERE m.Z_PK=?1 AND m.ZISFROMME=1
            """, bind: {
                guard sqlite3_bind_int64($0, 1, message.pk) == SQLITE_OK else { throw self.error() }
            }) { row in
                let bytes = sqlite3_column_blob(row, 1).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(row, 1))) }
                return (parentID: sqlite3_column_int64(row, 0), metadata: bytes.flatMap(ReplyMetadata.init))
            }.first

        guard let reference, reference.parentID != 0 || reference.metadata != nil else { return nil }
        let snapshot = Self.previewText(reference.metadata?.text, limit: 12_000)
        if let original = try quotedOriginal(for: message.pk, parentID: reference.parentID,
                                             stanza: reference.metadata?.stanza, snapshot: snapshot) {
            return original
        }
        if let snapshot {
            return QuotePreview(kind: "Quoted text", text: snapshot, attachment: nil)
        }
        return .unavailable
    }

    private func quotedOriginal(for replyID: Int64, parentID: Int64, stanza: String?, snapshot: String?) throws -> QuotePreview? {
        let hasMedia = mediaColumns.contains("Z_PK")
        let mediaJoin = hasMedia ? "LEFT JOIN ZWAMEDIAITEM media ON media.Z_PK=q.ZMEDIAITEM" : ""
        let rows = try query("""
            SELECT q.Z_PK, q.ZMESSAGETYPE, substr(q.ZTEXT,1,12001), \(mediaTitle), \(mediaPath),
                   q.ZISFROMME, q.ZMESSAGEDATE, q.ZSTANZAID
            FROM ZWAMESSAGE r JOIN ZWAMESSAGE q ON q.ZCHATSESSION=r.ZCHATSESSION \(mediaJoin)
            WHERE r.Z_PK=?1 AND r.ZISFROMME=1 AND q.Z_PK<>r.Z_PK
              AND (q.Z_PK=?2 OR q.ZSTANZAID=?3)
            ORDER BY q.Z_PK=?2 DESC LIMIT 2
            """, bind: { row in
                guard sqlite3_bind_int64(row, 1, replyID) == SQLITE_OK,
                      sqlite3_bind_int64(row, 2, parentID) == SQLITE_OK else { throw self.error() }
                let result = stanza.map {
                    sqlite3_bind_text(row, 3, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } ?? sqlite3_bind_null(row, 3)
                guard result == SQLITE_OK else { throw self.error(result) }
            }) { row in
                (id: sqlite3_column_int64(row, 0), type: sqlite3_column_int(row, 1),
                 text: self.string(row, 2), title: self.string(row, 3), path: self.string(row, 4),
                 fromMe: sqlite3_column_int(row, 5) == 1, date: sqlite3_column_double(row, 6),
                 stanza: self.string(row, 7))
            }

        guard let row = rows.first, rows.count == 1 || row.id == parentID else { return nil }
        if row.type == 14 { return .unavailable }

        let isAttachment = row.path.hasPrefix("Media/") || [1, 2, 3, 8, 11, 15].contains(row.type)
        let attachment = isAttachment ? attachmentPreview(title: row.title, path: row.path) : nil
        let originalText = Self.previewText(row.text, limit: 12_000)
        let text = row.type == 0 ? originalText ?? snapshot : originalText
        let isOwnQuote = row.fromMe && (parentID == 0 || parentID == row.id) && (stanza == nil || stanza == row.stanza)
        let originalCommand: QuotePreview.OriginalCommand? =
            isOwnQuote && Policy.command(row.text, settings: Settings()) != nil
            ? .init(date: Date(timeIntervalSinceReferenceDate: row.date), text: row.text) : nil
        let outgoingAddress = isOwnQuote && row.type == 0 ? MailSend.standaloneAddress(row.text) : nil
        return QuotePreview(kind: "Quoted \(Self.messageKinds[row.type] ?? (isAttachment ? "attachment" : "message"))",
                            text: text, attachment: attachment, originalCommand: originalCommand, outgoingAddress: outgoingAddress)
    }

    private static let messageKinds: [Int32: String] = [
        0: "text", 1: "photo", 2: "video", 3: "audio", 4: "contact", 5: "location",
        6: "group event", 7: "link", 8: "document", 10: "group event", 11: "GIF", 15: "sticker"
    ]

    private var mediaTitle: String {
        mediaColumns.isSuperset(of: ["Z_PK", "ZTITLE"]) ? "substr(media.ZTITLE,1,255)" : "NULL"
    }

    private var mediaPath: String {
        mediaColumns.isSuperset(of: ["Z_PK", "ZMEDIALOCALPATH"])
            ? "CASE WHEN length(media.ZMEDIALOCALPATH)<=4096 THEN media.ZMEDIALOCALPATH END" : "NULL"
    }

    private func attachmentPreview(title: String, path: String) -> QuotePreview.Attachment {
        let storedPath = path.hasPrefix("Media/") ? path : nil
        let filename = Self.previewText(title) ?? storedPath?.split(separator: "/").last.map(String.init)
        let downloaded = mediaColumns.contains("ZMEDIALOCALPATH") ? storedPath.flatMap(mediaFile) != nil : nil
        return .init(filename: filename, isDownloaded: downloaded, relativePath: storedPath)
    }

    private func mediaFile(_ path: String) -> URL? {
        guard path.hasPrefix("Media/"), !path.contains("\0"),
              !path.split(separator: "/").contains("..") else { return nil }
        let container = mediaRoot.deletingLastPathComponent().resolvingSymlinksInPath()
        let root = mediaRoot.resolvingSymlinksInPath()
        let file = root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
        guard root.path.hasPrefix(container.path + "/"), file.path.hasPrefix(root.path + "/"),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return file
    }

    public func stageAttachment(_ attachment: QuotePreview.Attachment, in directory: URL) throws -> URL? {
        guard let relativePath = attachment.relativePath, let source = mediaFile(relativePath) else { return nil }
        let extensionCandidates = [attachment.filename.map { ($0 as NSString).pathExtension }, source.pathExtension]
        let fileExtension = extensionCandidates.compactMap { $0 }.first {
            $0.range(of: "^[a-zA-Z0-9]{1,12}$", options: .regularExpression) != nil
        }
        let target = directory.appendingPathComponent(fileExtension.map { "quoted.\($0.lowercased())" } ?? "quoted")
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.copyItem(at: source, to: target)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return target
    }

    private static func previewText(_ value: String?, limit: Int = 500) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let preview = value.unicodeScalars.prefix(limit)
        return String(preview) + (preview.endIndex == value.endIndex ? "" : "…")
    }
}
