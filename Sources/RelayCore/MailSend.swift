import Foundation

public enum MailSend {
    public static let gmail = "connector_2128aebfecb84f64a069897515042a44"
    private static let sendOpening = #"(?i)^\s*(?:(?:can you|could you|please)\s+)*send\s+"#
    private static let sendPrefix = sendOpening + #"(?:(?:an?|the|this)\s+)?(?:e-?mail|mail|it)\b"#
    private static let sendReplyPrefix = sendOpening
        + #"(?:(?:to\h+)?(?:him|her|them|me|us)\h+)?(?:(?:the|this|my|your)\h+)?(?:answer|reply|response|result|summary|it)\h+(?:in|by|via|as)\h+(?:an?\h+)?(?:e-?mail|mail)\b"#
    private static let address = #"[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#

    public static func isRequested(_ request: String) -> Bool {
        request.range(of: sendPrefix, options: .regularExpression) != nil
            || request.range(of: sendReplyPrefix, options: .regularExpression) != nil
    }

    public static func recipients(in request: String) -> Set<String> {
        let pattern = sendPrefix + #"\s+to\s+"# + address + #"(?:\s*(?:,|and\b)\s*"# + address + #")*"#
        let reply = sendReplyPrefix + #"[\h\p{Extended_Pictographic}\uFE0F.!?…:]*\R(?:\h*\R)*\h*"#
            + address + #"\h*\z"#
        let prefix: String
        if let range = request.range(of: pattern, options: .regularExpression) {
            let tail = request[range.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
            guard tail.range(of: #"(?i)^(?:and\s|cc\s|bcc\s|,\s*[^,]+@)"#, options: .regularExpression) == nil else { return [] }
            prefix = String(request[range])
        } else if let range = request.range(of: reply, options: .regularExpression) {
            prefix = String(request[range])
        } else {
            return []
        }
        guard let matcher = try? NSRegularExpression(pattern: address, options: .caseInsensitive) else { return [] }
        return Set(matcher.matches(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)).compactMap {
            Range($0.range, in: prefix).map { prefix[$0].lowercased() }
        })
    }

    public static func matches(_ arguments: [String: Any], recipients: Set<String>, attachment: String?) -> Bool {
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
        guard sentTo.count == recipients.count, Set(sentTo) == recipients,
              ["cc", "bcc", "from_address", "reply_to", "reply_message_id", "classification_label_values"]
                .allSatisfy({ empty(arguments[$0]) }),
              ["parts", "filename", "content_id", "content_disposition"].allSatisfy({ empty(payload[$0]) }),
              empty(body["base64_url_content"]) else { return false }
        if empty(arguments["attachment_files"]) { return true }
        return attachment.map { arguments["attachment_files"] as? [String] == [$0] } ?? false
    }
}
