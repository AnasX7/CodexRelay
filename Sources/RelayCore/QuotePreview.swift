import Foundation

public struct QuotePreview: Codable, Equatable {
    public struct OriginalCommand: Codable, Equatable {
        public let date: Date
        public let text: String
    }

    public struct Attachment: Codable, Equatable {
        public let filename: String?
        public let isDownloaded: Bool?
        let relativePath: String?
    }

    public let kind: String
    public let text: String?
    public let attachment: Attachment?
    public let isDirectAttachment: Bool?
    public let originalCommand: OriginalCommand?
    public let outgoingAddress: String?

    init(kind: String, text: String?, attachment: Attachment?, isDirectAttachment: Bool? = nil,
         originalCommand: OriginalCommand? = nil, outgoingAddress: String? = nil) {
        self.kind = kind
        self.text = text
        self.attachment = attachment
        self.isDirectAttachment = isDirectAttachment
        self.originalCommand = originalCommand
        self.outgoingAddress = outgoingAddress
    }

    static let unavailable = QuotePreview(kind: "Quoted message unavailable", text: nil, attachment: nil)
}

struct ReplyMetadata {
    let stanza: String
    let text: String?

    init?(_ data: Data) {
        // WhatsApp's Mac reply metadata uses field 5 for the stanza and 19/1 for its text.
        guard let fields = Self.readFields(ArraySlice(data), keeping: [5, 19]),
              let bytes = fields[5], (10...64).contains(bytes.count),
              bytes.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        stanza = String(decoding: bytes, as: UTF8.self)
        text = fields[19]
            .flatMap { Self.readFields($0, keeping: [1])?[1] }
            .flatMap { String(bytes: $0, encoding: .utf8) }
    }

    private static func readFields(_ bytes: ArraySlice<UInt8>, keeping wanted: Set<UInt64>) -> [UInt64: ArraySlice<UInt8>]? {
        var offset = bytes.startIndex
        var fields = [UInt64: ArraySlice<UInt8>]()

        func varint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard offset < bytes.endIndex else { return nil }
                let byte = bytes[offset]
                offset += 1
                guard shift < 63 || byte <= 1 else { return nil }
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
            }
            return nil
        }

        while offset < bytes.endIndex {
            guard let tag = varint(), tag >> 3 > 0 else { return nil }
            let field = tag >> 3
            let width: Int
            switch tag & 7 {
            case 0:
                guard varint() != nil else { return nil }
                continue
            case 1: width = 8
            case 2:
                guard let length = varint(), length <= UInt64(bytes.endIndex - offset) else { return nil }
                width = Int(length)
            case 5: width = 4
            default: return nil
            }
            guard width <= bytes.endIndex - offset else { return nil }
            if tag & 7 == 2, wanted.contains(field) {
                guard fields[field] == nil else { return nil }
                fields[field] = bytes[offset..<(offset + width)]
            }
            offset += width
        }
        return fields
    }
}
