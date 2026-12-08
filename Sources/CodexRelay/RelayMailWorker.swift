#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import RelayCore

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

    func upgrade() throws {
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
        deadline = Date().addingTimeInterval(30 * 60)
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

enum RelayMailWorker {
    struct Request: Codable {
        let recipients: Set<String>
        let attachment: String?
    }

    static func run(socketPath: String, directory: URL) throws {
        let authorization = try JSONDecoder().decode(Request.self,
            from: Data(contentsOf: directory.appendingPathComponent("mail-authorization.json")))
        let input = directory.appendingPathComponent("prompt.txt")
        let output = directory.appendingPathComponent("result.txt")
        let recipients = authorization.recipients
        guard !recipients.isEmpty else { throw RelayError("Supply a recipient email address to send from WhatsApp.") }
        let socket = try RelaySocket(path: socketPath)
        try socket.upgrade()
        func rpc(_ method: String, _ id: Int, _ params: [String: Any]) throws {
            try socket.send(["method": method, "id": id, "params": params])
        }
        func log(_ event: [String: Any]) throws {
            var line = try JSONSerialization.data(withJSONObject: event)
            line.append(10)
            try FileHandle.standardOutput.write(contentsOf: line)
        }
        try rpc("initialize", 1, ["clientInfo": ["name": "codex_relay", "version": "0.3.2"],
                                  "capabilities": ["experimentalApi": true, "mcpServerOpenaiFormElicitation": true]])
        var threadID: String?
        var turnID: String?
        var accepted = false
        var sent = false
        var answer = ""
        while true {
            let event = try socket.receive()
            if event["method"] == nil, let id = event["id"] as? Int, (1...3).contains(id) {
                guard let result = event["result"] as? [String: Any] else {
                    throw RelayError("The App Server rejected the Gmail chat request.")
                }
                if id == 1 {
                    try socket.send(["method": "initialized"])
                    try rpc("thread/start", 2, ["ephemeral": false])
                } else if id == 2 {
                    guard let thread = result["thread"] as? [String: Any], let id = thread["id"] as? String,
                          UUID(uuidString: id) != nil else { throw RelayError("The App Server returned an invalid chat ID.") }
                    threadID = id
                    try log(["type": "thread.started", "thread_id": id])
                    let request = try String(contentsOf: input, encoding: .utf8)
                    try rpc("turn/start", 3, ["threadId": id, "input": [
                        ["type": "text", "text": request, "text_elements": [] as [String]],
                        ["type": "mention", "name": "Gmail", "path": "app://\(MailSend.gmail)"]
                    ]])
                } else {
                    turnID = (result["turn"] as? [String: Any])?["id"] as? String
                }
                continue
            }
            guard let method = event["method"] as? String, let params = event["params"] as? [String: Any],
                  let threadID, params["threadId"] as? String == threadID else { continue }
            if let id = event["id"] {
                if method == "mcpServer/elicitation/request" {
                    let meta = (params["_meta"] ?? params["meta"]) as? [String: Any]
                    let requestedTurn = params["turnId"] as? String
                    let mode = params["mode"] as? String
                    let valid = !accepted && turnID != nil && (requestedTurn == nil || requestedTurn == turnID)
                        && params["serverName"] as? String == "codex_apps"
                        && (mode == "form" || mode == "openai/form")
                        && meta?["codex_approval_kind"] as? String == "mcp_tool_call"
                        && meta?["source"] as? String == "connector"
                        && meta?["connector_id"] as? String == MailSend.gmail
                        && meta?["tool_name"] as? String == "gmail.send_email"
                        && MailSend.matches(meta?["tool_params"] as? [String: Any] ?? [:],
                                            recipients: recipients, attachment: authorization.attachment)
                    if valid {
                        accepted = true
                        try log(["type": "mail.send_authorized", "thread_id": threadID])
                    }
                    let content: Any = valid ? [:] as [String: Any] : NSNull()
                    try socket.send(["id": id, "result": ["action": valid ? "accept" : "decline",
                                                          "content": content]])
                } else {
                    try socket.send(["id": id, "error": ["code": -32000, "message": "Relay cannot approve this request."]])
                }
                continue
            }
            if method == "item/completed", let item = params["item"] as? [String: Any] {
                if item["type"] as? String == "agentMessage", let text = item["text"] as? String {
                    answer = text
                }
                if accepted, item["type"] as? String == "mcpToolCall",
                   item["server"] as? String == "codex_apps", item["tool"] as? String == "gmail.send_email",
                   item["status"] as? String == "completed",
                   (item["result"] as? [String: Any])?["isError"] as? Bool != true {
                    sent = true
                    try log(["type": "mail.sent", "thread_id": threadID])
                }
            }
            if method == "turn/completed" {
                if !sent {
                    answer = accepted ? "Gmail send was not confirmed. Check Sent Mail before retrying.\n\n" + answer
                        : "No email was sent.\n\n" + answer
                }
                try answer.write(to: output, atomically: true, encoding: .utf8)
                guard sent else { throw RelayError("Relay could not confirm a Gmail send.") }
                return
            }
        }
    }
}
#endif
