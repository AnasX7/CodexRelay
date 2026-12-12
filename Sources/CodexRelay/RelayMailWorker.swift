#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import RelayCore

private let relayClientInfo = [
    "name": "codex_relay",
    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1.5"
]

final class RelaySocket {
    private let fd: Int32
    private var deadline = Date().addingTimeInterval(15)

    init(path: String) throws {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw RelayError("The App Server socket path is too long.")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw RelayError("Cannot open the App Server socket.") }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var noSignal: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(descriptor)
            throw RelayError("Cannot connect to Relay’s App Server.")
        }
        fd = descriptor
    }

    deinit { Darwin.close(fd) }

    private func write(_ bytes: Data) throws {
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let sent = Darwin.send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw RelayError("The App Server stopped accepting data.") }
                offset += sent
            }
        }
    }

    private func read(_ size: Int) throws -> Data {
        var data = Data(count: size)
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < size, Date() < deadline {
                let count = Darwin.recv(fd, buffer.baseAddress!.advanced(by: offset), size - offset, 0)
                if count < 0 && [EINTR, EAGAIN, EWOULDBLOCK].contains(errno) { continue }
                guard count > 0 else { throw RelayError("The App Server connection closed.") }
                offset += count
            }
            guard offset == size else { throw RelayError("The App Server response timed out.") }
        }
        return data
    }

    func upgrade(timeout: TimeInterval = 30 * 60) throws {
        let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        let request = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        try write(Data(request.utf8))
        let end = Data("\r\n\r\n".utf8)
        var response = Data()
        while !response.suffix(4).elementsEqual(end) {
            guard response.count < 8192 else { throw RelayError("Invalid App Server handshake.") }
            response.append(try read(1))
        }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        let lines = String(decoding: response, as: UTF8.self).components(separatedBy: "\r\n")
        guard lines.first?.hasPrefix("HTTP/1.1 101 ") == true,
              lines.contains(where: { line in
                  let parts = line.split(separator: ":", maxSplits: 1)
                  return parts.count == 2 && parts[0].lowercased() == "sec-websocket-accept"
                      && parts[1].trimmingCharacters(in: .whitespaces) == accept
              }) else { throw RelayError("The App Server refused its WebSocket handshake.") }
        deadline = Date().addingTimeInterval(timeout)
    }

    private func frame(_ data: Data, opcode: UInt8) throws {
        let mask = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
        guard data.count <= 65535 else { throw RelayError("The Relay request is too large to send.") }
        var result = Data([128 | opcode])
        if data.count < 126 {
            result.append(128 | UInt8(data.count))
        } else {
            result.append(contentsOf: [254, UInt8(data.count >> 8), UInt8(data.count & 255)])
        }
        result.append(contentsOf: mask)
        result.append(contentsOf: data.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        try write(result)
    }

    func send(_ message: [String: Any]) throws {
        try frame(JSONSerialization.data(withJSONObject: message), opcode: 1)
    }

    func result(_ method: String, id: Int, params: [String: Any]) throws -> [String: Any] {
        try send(["method": method, "id": id, "params": params])
        while true {
            let event = try receive()
            guard event["method"] == nil, event["id"] as? Int == id else { continue }
            guard let result = event["result"] as? [String: Any] else {
                throw RelayError("Codex could not complete the \(method) request.")
            }
            return result
        }
    }

    func receive() throws -> [String: Any] {
        var text = Data()
        var started = false
        while true {
            let header = try read(2)
            let opcode = header[0] & 15
            let length = header[1] & 127
            guard header[0] & 112 == 0, header[1] & 128 == 0 else {
                throw RelayError("Invalid App Server frame.")
            }
            let size: UInt64
            if length == 126 || length == 127 {
                size = try read(length == 126 ? 2 : 8).reduce(0) { ($0 << 8) | UInt64($1) }
            } else { size = UInt64(length) }
            guard size <= UInt64(8 * 1024 * 1024 - text.count) else { throw RelayError("App Server event too large.") }
            let data = try read(Int(size))
            switch opcode {
            case 8: throw RelayError("The App Server closed the chat.")
            case 9: try frame(data, opcode: 10); continue
            case 10: continue
            case 1 where !started: started = true
            case 0 where started: break
            default: throw RelayError("Unexpected App Server message.")
            }
            text.append(data)
            if header[0] & 128 != 0 {
                guard let value = try JSONSerialization.jsonObject(with: text) as? [String: Any] else {
                    throw RelayError("Invalid App Server event.")
                }
                return value
            }
        }
    }
}

struct RelayAppInfo: Identifiable, Sendable {
    let id: String
    let name: String

    static func installed(socketPath: String) throws -> [Self] {
        let socket = try RelaySocket(path: socketPath)
        try socket.upgrade(timeout: 30)
        _ = try socket.result("initialize", id: 1, params: [
            "clientInfo": relayClientInfo,
            "capabilities": ["experimentalApi": true]
        ])
        try socket.send(["method": "initialized"])
        let data = try socket.result("app/installed", id: 2, params: ["forceRefresh": true])
        guard let apps = data["apps"] as? [[String: Any]] else { throw RelayError("Codex returned no plugin list.") }
        return apps.compactMap { app in
            guard let id = app["id"] as? String, !id.isEmpty else { return nil }
            return Self(id: id, name: app["runtimeName"] as? String ?? id)
        }
    }
}

enum RelayMailWorker {
    struct Request: Codable {
        let recipients: Set<String>
        let attachment: String?
        let reply: MailSend.Reply?
        let followUp: MailSend.FollowUp?
        var continuationThreadID: String? = nil
        var draftOnly: Bool? = nil

        func approvesSend(tool: String, arguments: [String: Any], reply: MailSend.ReplyTarget?) -> Bool {
            guard tool == "gmail.send_email", draftOnly != true else { return false }
            let authorizedRecipients = reply.map { Set([$0.recipient]) } ?? recipients
            return MailSend.matches(arguments, recipients: authorizedRecipients, attachment: attachment, reply: reply)
        }
    }

    struct Review: Codable {
        static let filename = "gmail-review.json"
        let action: String
        let to: String
        let subject: String
        let body: String
        let attachment: String?
        let expires: Date

        init?(tool: String, arguments: [String: Any], authorization: Request, reply: MailSend.ReplyTarget?) {
            let draft = tool == "gmail.create_draft"
            guard draft || (tool == "gmail.send_email" && authorization.draftOnly != true) else { return nil }
            let to = arguments["to"] as? String ?? ""
            var checked = arguments
            if draft && to.isEmpty { checked["to"] = "me" }
            guard let normalized = checked["to"] as? String, let recipients = MailSend.reviewRecipients(normalized),
                  MailSend.matches(checked, recipients: authorization.recipients.isEmpty ? recipients : authorization.recipients,
                                   attachment: authorization.attachment, reply: reply,
                                   reviewReply: authorization.recipients.isEmpty),
                  let subject = arguments["subject"] as? String, subject.count <= 998,
                  let payload = arguments["payload"] as? [String: Any], let content = payload["body"] as? [String: Any],
                  let body = content["content"] as? String, body.utf8.count <= 40_000 else { return nil }
            self.to = to
            self.subject = subject
            self.body = body
            self.attachment = (arguments["attachment_files"] as? [String])?.first.map {
                URL(fileURLWithPath: $0).lastPathComponent
            }
            action = draft ? "Save Draft" : (arguments["reply_message_id"] as? String ?? "").isEmpty ? "Send Email" : "Send Reply"
            expires = Date().addingTimeInterval(120)
        }

        func waitForDecision(in directory: URL) throws -> Bool {
            let path = directory.appendingPathComponent(Self.filename)
            try JSONEncoder().encode(self).write(to: path, options: .atomic)
            defer { try? FileManager.default.removeItem(at: path) }
            var stdin = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let deadline = ContinuousClock.now + .seconds(120)
            while ContinuousClock.now < deadline {
                let result = Darwin.poll(&stdin, 1, 250)
                if result > 0 {
                    var byte: UInt8 = 0
                    return Darwin.read(STDIN_FILENO, &byte, 1) == 1 && byte == 1 && Date() < expires
                }
                if result < 0 && errno != EINTR { return false }
            }
            return false
        }
    }

    static func run(socketPath: String, directory: URL) throws {
        signal(SIGINT, SIG_IGN)
        var interrupt: DispatchSourceSignal?
        defer { interrupt?.cancel() }
        let authorization = try JSONDecoder().decode(Request.self,
            from: Data(contentsOf: directory.appendingPathComponent("mail-authorization.json")))
        let input = directory.appendingPathComponent("prompt.txt")
        let output = directory.appendingPathComponent("result.txt")
        let socket = try RelaySocket(path: socketPath)
        try socket.upgrade()
        func log(_ event: [String: Any]) throws {
            var line = try JSONSerialization.data(withJSONObject: event)
            line.append(10)
            try FileHandle.standardOutput.write(contentsOf: line)
        }
        func startThread(ephemeral: Bool, callID: Int) throws -> String {
            let result = try socket.result("thread/start", id: callID, params: ["ephemeral": ephemeral])
            guard let thread = result["thread"] as? [String: Any], let id = thread["id"] as? String,
                  UUID(uuidString: id) != nil else { throw RelayError("The App Server returned an invalid chat ID.") }
            return id
        }
        _ = try socket.result("initialize", id: 1, params: [
            "clientInfo": relayClientInfo,
            "capabilities": ["experimentalApi": true, "mcpServerOpenaiFormElicitation": true]
        ])
        try socket.send(["method": "initialized"])
        var request = try String(contentsOf: input, encoding: .utf8)
        var replyTarget: MailSend.ReplyTarget?
        if authorization.reply != nil || authorization.followUp != nil {
            let lookupID = try startThread(ephemeral: true, callID: 2)
            func search(_ query: String, callID: Int) throws -> [String: Any] {
                let result = try socket.result("mcpServer/tool/call", id: callID, params: [
                    "threadId": lookupID, "server": "codex_apps", "tool": "gmail.search_emails",
                    "arguments": ["query": query, "max_results": 25]
                ])
                guard result["isError"] as? Bool != true, let data = result["structuredContent"] as? [String: Any] else {
                    throw RelayError("Gmail could not verify the reply thread.")
                }
                return data
            }
            let target: MailSend.ReplyTarget?
            if let reply = authorization.reply {
                let inbound = try search(reply.inboundQuery, callID: 4)
                let sent = reply.recipientIsAddress ? nil : try search(reply.sentQuery, callID: 5)
                target = MailSend.replyTarget(reply, inbound: inbound, sent: sent)
            } else if let followUp = authorization.followUp,
                      let sent = try followUp.sentEmail(in: search(followUp.sentQuery, callID: 4)) {
                target = try followUp.replyTarget(sent: sent, inbound: search(followUp.inboundQuery, callID: 5))
            } else {
                target = nil
            }
            guard let target else {
                let message = "Supply the recipient’s email address and the exact Gmail subject so Relay can identify one reply."
                try message.write(to: output, atomically: true, encoding: .utf8)
                try log(["type": "mail.needs_details"])
                throw RelayError(message)
            }
            replyTarget = target
            request += "\n\nRelay verified this Gmail reply target. If it matches my request, use Send Email once with to \(target.recipient), subject Re: \(target.subject), and reply_message_id \(target.messageID). Send plain text. If my request names a different person or conversation, ask me to clarify."
        }
        let threadID: String
        if let continuation = authorization.continuationThreadID {
            guard UUID(uuidString: continuation) != nil else { throw RelayError("Invalid Codex chat ID.") }
            let result = try socket.result("thread/resume", id: 6, params: [
                "threadId": continuation, "excludeTurns": true
            ])
            guard let thread = result["thread"] as? [String: Any], thread["id"] as? String == continuation,
                  (thread["status"] as? [String: Any])?["type"] as? String != "active" else {
                throw RelayError("Codex could not resume an idle chat.")
            }
            threadID = continuation
        } else {
            threadID = try startThread(ephemeral: false, callID: 6)
        }
        var items: [[String: Any]] = [["type": "text", "text": request, "text_elements": [] as [String]]]
        if !authorization.recipients.isEmpty || replyTarget != nil {
            items.append(["type": "mention", "name": "Gmail", "path": "app://\(MailSend.gmail)"])
        }
        try socket.send(["method": "turn/start", "id": 3, "params": ["threadId": threadID, "input": items]])
        var turnID: String?
        var reviewOffered = false
        var sendAuthorized = false
        var answer = ""
        while true {
            let event = try socket.receive()
            if event["method"] == nil, event["id"] as? Int == 3 {
                guard let result = event["result"] as? [String: Any], let turn = result["turn"] as? [String: Any],
                      let id = turn["id"] as? String, !id.isEmpty else {
                    throw RelayError("The App Server rejected the Gmail chat request.")
                }
                turnID = id
                let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .utility))
                source.setEventHandler {
                    try? interruptTurn(socketPath: socketPath, threadID: threadID, turnID: id)
                }
                source.resume()
                interrupt = source
                try log(["type": "thread.started", "thread_id": threadID])
                continue
            }
            guard let method = event["method"] as? String, let params = event["params"] as? [String: Any],
                  params["threadId"] as? String == threadID else { continue }
            if let id = event["id"] {
                if method == "mcpServer/elicitation/request" {
                    let meta = (params["_meta"] ?? params["meta"]) as? [String: Any]
                    let requestedTurn = params["turnId"] as? String
                    let mode = params["mode"] as? String
                    let tool = meta?["tool_name"] as? String ?? ""
                    let gmail = meta?["connector_id"] as? String == MailSend.gmail
                    let valid = !reviewOffered && turnID != nil && (requestedTurn == nil || requestedTurn == turnID)
                        && params["serverName"] as? String == "codex_apps"
                        && (mode == "form" || mode == "openai/form")
                        && meta?["codex_approval_kind"] as? String == "mcp_tool_call"
                        && meta?["source"] as? String == "connector"
                        && gmail
                    var approved = false
                    let arguments = meta?["tool_params"] as? [String: Any] ?? [:]
                    if valid, let review = Review(tool: tool, arguments: arguments,
                                                  authorization: authorization, reply: replyTarget) {
                        reviewOffered = true
                        let verifiedTurn = requestedTurn == turnID || authorization.continuationThreadID == nil
                        if verifiedTurn && authorization.approvesSend(tool: tool, arguments: arguments, reply: replyTarget) {
                            approved = true
                        } else {
                            approved = try review.waitForDecision(in: directory)
                        }
                        if approved && tool == "gmail.send_email" {
                            sendAuthorized = true
                            try log(["type": "mail.send_authorized", "thread_id": threadID])
                        } else if !approved {
                            try log(["type": "mail.review_declined"])
                        }
                    } else if gmail && !reviewOffered {
                        try log(["type": "mail.needs_approval"])
                    }
                    let content: Any = approved ? [:] as [String: Any] : NSNull()
                    try socket.send(["id": id, "result": ["action": approved ? "accept" : "decline",
                                                          "content": content]])
                } else {
                    try socket.send(["id": id, "error": ["code": -32000, "message": "Relay cannot approve this request."]])
                }
                continue
            }
            if method == "item/completed" || method == "turn/completed" {
                let eventTurn = params["turnId"] as? String ?? (params["turn"] as? [String: Any])?["id"] as? String
                guard let turnID, eventTurn == turnID else { continue }
            }
            if method == "item/completed", let item = params["item"] as? [String: Any] {
                if item["type"] as? String == "agentMessage", let text = item["text"] as? String {
                    answer = text
                }
                if item["type"] as? String == "mcpToolCall" {
                    var normalized = item
                    normalized["type"] = "mcp_tool_call"
                    let outcomeEvent: [String: Any] = ["type": "item.completed", "item": normalized]
                    if let outcome = ConnectorOutcome(event: outcomeEvent) {
                        if sendAuthorized && outcome.tool == "gmail.send_email" && outcome.status == .succeeded {
                            try log(["type": "mail.sent", "thread_id": threadID])
                        }
                        try log(outcomeEvent)
                    }
                }
            }
            if method == "turn/completed" {
                try log(["type": "turn.completed"])
                try answer.write(to: output, atomically: true, encoding: .utf8)
                guard (params["turn"] as? [String: Any])?["status"] as? String == "completed" else {
                    throw RelayError("The Codex turn did not complete.")
                }
                return
            }
        }
    }

    private static func interruptTurn(socketPath: String, threadID: String, turnID: String) throws {
        let socket = try RelaySocket(path: socketPath)
        try socket.upgrade(timeout: 3)
        _ = try socket.result("initialize", id: 1, params: ["clientInfo": relayClientInfo])
        try socket.send(["method": "initialized"])
        _ = try socket.result("turn/interrupt", id: 2, params: ["threadId": threadID, "turnId": turnID])
    }
}
#endif
