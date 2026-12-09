import Foundation

public enum MailSend {
    public static let gmail = "connector_2128aebfecb84f64a069897515042a44"
    public static let confirmedDelivery = "Gmail confirmed the email was sent."
    private static let sendOpening = #"(?i)^\s*(?:(?:can you|could you|please)\s+)*send\s+"#
    private static let sendPrefix = sendOpening + #"(?:(?:an?|the|this)\s+)?(?:e-?mail|mail|it)\b"#
    private static let sendReplyPrefix = sendOpening
        + #"(?:(?:to\h+)?(?:him|her|them|me|us)\h+)?(?:(?:the|this|my|your)\h+)?(?:answer|reply|response|result|summary|it)\h+(?:in|by|via|as)\h+(?:an?\h+)?(?:e-?mail|mail)\b"#
    private static let sendPersonEmailPrefix = sendOpening
        + #"(?:to\h+)?(?:him|her|them|me|us)\h+(?:(?:an?|the|this)\h+)?(?:[\p{L}-]+\h+){0,3}(?:e-?mail|mail)\b"#
    private static let address = #"[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#
    private static let replyOpening = #"(?i)^\s*(?:(?:can you|could you|please)\h+)*reply\b"#
    private static let replyToRecentMail = replyOpening
        + #"\h+to\h+(?:(?:the|that|this|his|her|their)\h+(?:latest\h+|last\h+)?(?:gmail|e-?mail)|(?:his|her|their)\h+(?:latest\h+)?(?:reply|message)\h+(?:in|on)\h+(?:gmail|e-?mail))\b"#
    private static let mailReplyThenRequest =
        #"(?i)^\s*(?:he|she|they)\h+(?:replied|responded)\h+to\h+(?:(?:my|our|the|that)\h+)?e-?mail(?:[.!?,]\s*|\h+)(?:(?:can you|could you|please)\h+)*(?:reply\h+(?:back\b|to\h+(?:him|her|them)\b)|reply(?=[.!?]|\s*$))"#
    private static let draftOnly = #"(?i)(?:^\s*(?:(?:can you|could you|please)\h+)*draft\b|\b(?:as\s+(?:a\s+)?draft|(?:create|save|make|keep|leave)(?:\s+\w+){0,3}\s+draft|draft\s+only|do\s+not\s+send|don['’]t\s+send|without\s+sending)\b)"#

    public static func preventsSending(_ request: String) -> Bool {
        request.range(of: draftOnly, options: .regularExpression) != nil
    }

    public struct Reply: Codable, Equatable {
        public let recipient: String
        public let subject: String
        public var recipientIsAddress: Bool { MailSend.mailbox(recipient) == recipient.lowercased() }

        public var inboundQuery: String {
            "subject:\"\(subject)\" from:\"\(recipient)\" -in:sent -in:trash -in:spam"
        }
        public var sentQuery: String { "subject:\"\(subject)\" in:sent" }
    }

    public struct ReplyTarget: Equatable {
        public let messageID: String
        public let recipient: String
        public let subject: String
    }

    public struct FollowUp: Codable {
        public let recipient: String
        public let start: Date
        public let end: Date

        public init?(recipient: String, start: Date, end: Date) {
            guard MailSend.mailbox(recipient) == recipient, start <= end else { return nil }
            self.recipient = recipient
            self.start = start
            self.end = end
        }

        public var sentQuery: String {
            "in:sent to:\"\(recipient)\" after:\(Int(start.timeIntervalSince1970.rounded(.down))) before:\(Int(end.timeIntervalSince1970.rounded(.up)) + 1)"
        }

        public var inboundQuery: String {
            "from:\"\(recipient)\" -in:sent -in:trash -in:spam after:\(Int(start.timeIntervalSince1970.rounded(.down)))"
        }

        public func sentEmail(in response: [String: Any]) -> (thread: String, subject: String, date: Date)? {
            guard response["next_page_token"] as? String == nil,
                  let emails = response["emails"] as? [[String: Any]] else { return nil }
            let candidates = emails.compactMap { email -> (String, String, Date)? in
                guard let thread = email["thread_id"] as? String, !thread.isEmpty,
                      let subject = email["subject"] as? String, !subject.contains(where: \.isNewline),
                      !MailSend.normalizedSubject(subject).isEmpty,
                      let labels = email["labels"] as? [String], labels.contains("SENT"),
                      let to = email["to"] as? [String], to.count == 1,
                      MailSend.mailbox(to[0]) == recipient,
                      let date = MailSend.timestamp(email), (start...end).contains(date) else { return nil }
                return (thread, MailSend.normalizedSubject(subject), date)
            }
            return candidates.count == 1 ? candidates[0] : nil
        }

        public func replyTarget(sent: (thread: String, subject: String, date: Date),
                                inbound: [String: Any]) -> ReplyTarget? {
            MailSend.replyTarget(Reply(recipient: recipient, subject: sent.subject), inbound: inbound, sent: nil,
                                 matchingThread: sent.thread, receivedAfter: sent.date)
        }
    }

    public static func isReplyRequested(_ request: String) -> Bool {
        (request.range(of: replyOpening + #"[^\r\n]{0,140}\b(?:gmail|e-?mail)\b"#, options: .regularExpression) != nil
         || request.range(of: mailReplyThenRequest, options: .regularExpression) != nil)
            && !preventsSending(request)
            && request.range(of: #"(?i)\b(?:do\s+not|don['’]t)\s+reply\b"#, options: .regularExpression) == nil
    }

    public static func referencesRecentMail(_ request: String) -> Bool {
        isReplyRequested(request) && reply(in: request) == nil
            && request.range(of: #"(?i)\b(?:subject|thread)\b"#, options: .regularExpression) == nil
            && (request.range(of: replyToRecentMail, options: .regularExpression) != nil
                || request.range(of: mailReplyThenRequest, options: .regularExpression) != nil)
    }

    public static func reply(in request: String) -> Reply? {
        guard isReplyRequested(request) else { return nil }
        let pattern = replyOpening + #"\h+to\h+([^\r\n"“”]{1,100}?)\h+in\h+(?:the\h+)?(?:gmail|e-?mail)\h+thread\h+["“]([^\r\n"“”]{1,180})["”]"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: request, range: NSRange(request.startIndex..., in: request)),
              let recipientRange = Range(match.range(at: 1), in: request),
              let subjectRange = Range(match.range(at: 2), in: request) else { return nil }
        let recipient = request[recipientRange].trimmingCharacters(in: .whitespaces)
        let subject = normalizedSubject(String(request[subjectRange]))
        guard !recipient.isEmpty, !subject.isEmpty,
              !recipient.contains("\\"), !subject.contains("\\") else { return nil }
        return Reply(recipient: recipient, subject: subject)
    }

    private static func normalizedSubject(_ subject: String) -> String {
        subject.replacingOccurrences(of: #"(?i)^(?:re:\s*)+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }

    private static func mailbox(_ header: String) -> String? {
        let value = header.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            "(?i)\\A" + address + "\\z",
            "(?i)(?<=<)" + address + "(?=>\\z)"
        ]
        for pattern in patterns {
            if let range = value.range(of: pattern, options: .regularExpression) { return value[range].lowercased() }
        }
        // Gmail also returns sender names followed by a bare address.
        guard let range = value.range(of: "(?i)(?<=\\h)" + address + "\\z", options: .regularExpression),
              value[..<range.lowerBound].range(of: #"[@<>,;\r\n]"#, options: .regularExpression) == nil else { return nil }
        return value[range].lowercased()
    }

    static func standaloneAddress(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return mailbox(value) == value ? value : nil
    }

    private static func timestamp(_ email: [String: Any]) -> Date? {
        (email["email_ts"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    public static func replyTarget(_ reply: Reply, inbound: [String: Any], sent: [String: Any]?,
                                   matchingThread: String? = nil, receivedAfter: Date? = nil) -> ReplyTarget? {
        guard let emails = inbound["emails"] as? [[String: Any]], inbound["next_page_token"] as? String == nil else { return nil }
        let sentEmails = sent?["emails"] as? [[String: Any]] ?? []
        if !reply.recipientIsAddress, sent?["next_page_token"] as? String != nil { return nil }
        let candidates = emails.compactMap { email -> (thread: String, timestamp: Date?, target: ReplyTarget)? in
            guard let id = email["id"] as? String,
                  id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil,
                  let thread = email["thread_id"] as? String, !thread.isEmpty,
                  matchingThread == nil || matchingThread == thread,
                  let from = email["from_"] as? String, let address = mailbox(from),
                  let subject = email["subject"] as? String,
                  !subject.contains(where: \.isNewline),
                  normalizedSubject(subject).caseInsensitiveCompare(reply.subject) == .orderedSame else { return nil }
            if reply.recipientIsAddress {
                guard address == reply.recipient.lowercased() else { return nil }
            } else {
                // A sender's display name alone cannot authorize delivery to their address.
                guard sentEmails.contains(where: { sent in
                    sent["thread_id"] as? String == thread
                        && (sent["to"] as? [String])?.compactMap(mailbox).contains(address) == true
                }) else { return nil }
            }
            let date = timestamp(email)
            if let receivedAfter, date.map({ $0 > receivedAfter }) != true { return nil }
            return (thread, date, ReplyTarget(messageID: id, recipient: address, subject: normalizedSubject(subject)))
        }
        guard Set(candidates.map(\.thread)).count == 1 else { return nil }
        if candidates.count == 1 { return candidates.first?.target }
        guard Set(candidates.map(\.target.recipient)).count == 1,
              candidates.allSatisfy({ $0.timestamp != nil }) else { return nil }
        return candidates.max { ($0.timestamp ?? .distantPast) < ($1.timestamp ?? .distantPast) }?.target
    }

    public static func isRequested(_ request: String) -> Bool {
        !preventsSending(request) && (request.range(of: sendPrefix, options: .regularExpression) != nil
            || request.range(of: sendReplyPrefix, options: .regularExpression) != nil
            || request.range(of: sendPersonEmailPrefix, options: .regularExpression) != nil)
    }

    public static func recipients(in request: String, quote: QuotePreview? = nil) -> Set<String> {
        guard isRequested(request) else { return [] }
        let mailboxAtBoundary = address + #"(?=$|[\s,;:!?)]|\.(?:\s|$))"#
        let pattern = sendPrefix + #"\s+to\s+"# + mailboxAtBoundary + #"(?:\s*(?:,|and\b)\s*"# + mailboxAtBoundary + #")*"#
        let reply = sendReplyPrefix + #"[\h\p{Extended_Pictographic}\uFE0F.!?…:]*\R(?:\h*\R)*\h*"#
            + address + #"\h*\z"#
        let prefix: String
        if let range = request.range(of: pattern, options: .regularExpression) {
            let tail = request[range.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
            guard tail.range(of: #"(?i)^(?:and\s|cc\s|bcc\s|,\s*[^,]+@)"#, options: .regularExpression) == nil else { return [] }
            prefix = String(request[range])
        } else if let range = request.range(of: reply, options: .regularExpression) {
            prefix = String(request[range])
        } else if let line = request.split(whereSeparator: \.isNewline).last,
                  let recipient = standaloneAddress(String(line)),
                  request[..<line.startIndex].range(of: address, options: [.regularExpression, .caseInsensitive]) == nil {
            return [recipient]
        } else {
            guard let recipient = quote?.outgoingAddress, !request.contains("@"),
                  request.range(of: #"(?i)\b(?:cc|bcc)\b"#, options: .regularExpression) == nil,
                  let send = request.range(of: sendPrefix, options: .regularExpression) else { return [] }
            let destination = #"(?i)\A\s*(?:to\b\s*(?:(?:this|that|the\s+quoted)\s+(?:e-?mail\s+)?address\b[,:]?\s*)?)?"#
            let body = #"(?:saying\b|about\b|with\s+(?:the\s+)?subject\b|\z)"#
            return request[send.upperBound...].range(of: destination + body, options: .regularExpression) == nil ? [] : [recipient]
        }
        guard let matcher = try? NSRegularExpression(pattern: address, options: .caseInsensitive) else { return [] }
        return Set(matcher.matches(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)).compactMap {
            Range($0.range, in: prefix).map { prefix[$0].lowercased() }
        })
    }

    public static func matches(_ arguments: [String: Any], recipients: Set<String>, attachment: String?,
                               reply: ReplyTarget? = nil, reviewReply: Bool = false) -> Bool {
        guard !recipients.isEmpty, let to = arguments["to"] as? String,
              let subject = arguments["subject"] as? String, !subject.isEmpty,
              !subject.contains(where: \.isNewline),
              let payload = arguments["payload"] as? [String: Any],
              payload["mime_type"] as? String == "text/plain",
              let body = payload["body"] as? [String: Any],
              let content = body["content"] as? String, !content.isEmpty else { return false }
        func empty(_ value: Any?) -> Bool {
            value == nil || value is NSNull || (value as? String) == "" || (value as? [Any])?.isEmpty == true
        }
        let sentTo = to.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        if let reply {
            guard arguments["reply_message_id"] as? String == reply.messageID,
                  sentTo == [reply.recipient],
                  normalizedSubject(subject).caseInsensitiveCompare(reply.subject) == .orderedSame else { return false }
        } else if !empty(arguments["reply_message_id"]) {
            guard reviewReply, let id = arguments["reply_message_id"] as? String,
                  id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil else { return false }
        }
        guard sentTo.count == recipients.count, Set(sentTo) == recipients,
              ["cc", "bcc", "from_address", "reply_to", "classification_label_values"]
                .allSatisfy({ empty(arguments[$0]) }),
              ["parts", "filename", "content_id", "content_disposition"].allSatisfy({ empty(payload[$0]) }),
              empty(body["base64_url_content"]) else { return false }
        if empty(arguments["attachment_files"]) { return true }
        return attachment.map { arguments["attachment_files"] as? [String] == [$0] } ?? false
    }

    public static func reviewRecipients(_ to: String) -> Set<String>? {
        let entries = to.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard entries.allSatisfy({ $0 == "me" || mailbox($0) == $0 }), Set(entries).count == entries.count else { return nil }
        return Set(entries)
    }
}
