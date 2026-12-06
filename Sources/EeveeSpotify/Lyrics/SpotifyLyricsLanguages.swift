import Foundation

/// The parts of Spotify's own lyrics response that make the translation menu: the languages a
/// song can be shown in, and the translation itself.
///
/// `uncappedSpotifyLyricsData` rebuilds Spotify's response from the fields a provider's answer
/// has, which drops everything the generated proto does not declare. That also dropped the list of
/// languages (not declared), and the typed `translation` merges a repeated entry into one, so the
/// menu only had "Off". These are taken from the raw bytes instead, exactly as Spotify sent them.
///
/// Field numbers are the ones in Lyrics.pb.swift: Lyrics { data = 1, colors = 2 },
/// LyricsData { timeSynchronized = 1, lines = 2, providedBy = 5, translation = 9, restriction = 14 }.
/// A language entry has the shape of LyricsTranslation: a language code first, then its lines.
enum SpotifyLyricsLanguages {
    struct Kept {
        /// To append to the rebuilt `data` message.
        let data: Data
        /// To append to the rebuilt top-level message.
        let message: Data
        /// Every field Spotify sent in `data` and at the top level, for the log.
        let summary: String
    }

    private static let translationField = 9
    private static let declaredInData: Set<Int> = [1, 2, 5, 14]
    private static let declaredInMessage: Set<Int> = [1, 2]

    static func kept(from buffer: Data) -> Kept {
        let top = scan(buffer)
        var dataFields = [Field]()
        if let payload = top.first(where: { $0.number == 1 && $0.wireType == 2 })?.payload {
            dataFields = scan(payload)
        }

        let data = dataFields.filter {
            $0.wireType == 2 && ($0.number == translationField
                || (!declaredInData.contains($0.number) && looksLikeLanguageEntry($0.payload)))
        }
        let message = top.filter {
            $0.wireType == 2 && !declaredInMessage.contains($0.number) && looksLikeLanguageEntry($0.payload)
        }

        let summary = "data=[\(describe(dataFields))] message=[\(describe(top))]"
            + ", kept \(data.count) in data and \(message.count) in message"
        return Kept(data: data.reduce(Data()) { $0 + $1.raw },
                    message: message.reduce(Data()) { $0 + $1.raw },
                    summary: summary)
    }

    /// A length-delimited field.
    static func lengthField(_ number: Int, _ bytes: Data) -> Data {
        encode(UInt64(number << 3 | 2)) + encode(UInt64(bytes.count)) + bytes
    }

    // MARK: Language entries

    /// A language code ("es", "pt-BR", "zh-Hans") as the first field, which is how Spotify lists a
    /// language. Provider ids, URIs and other strings do not start that way.
    private static func looksLikeLanguageEntry(_ payload: Data?) -> Bool {
        guard let payload else { return false }
        let bytes = Data(payload)
        var index = 0
        guard varint(bytes, &index) == 0x0a,
              let length = varint(bytes, &index), length > 0, length <= 16,
              length <= UInt64(bytes.count - index),
              let code = String(data: bytes.subdata(in: index..<index + Int(length)), encoding: .utf8)
        else { return false }
        return code.range(of: "^[A-Za-z]{2,3}([-_][A-Za-z0-9]{2,8})*$", options: .regularExpression) != nil
    }

    // MARK: Wire format

    private struct Field {
        let number: Int
        let wireType: Int
        let varint: UInt64?
        let payload: Data?
        let raw: Data
    }

    /// The fields of a message, up to the first one that is malformed.
    private static func scan(_ input: Data) -> [Field] {
        let data = Data(input)
        var index = 0
        var fields = [Field]()
        while index < data.count {
            let start = index
            guard let key = varint(data, &index), key >> 3 > 0, key >> 3 <= UInt64(Int32.max) else { return fields }
            let wireType = Int(key & 7)
            var number: UInt64?
            var payload: Data?
            switch wireType {
            case 0:
                guard let value = varint(data, &index) else { return fields }
                number = value
            case 1:
                guard data.count - index >= 8 else { return fields }
                index += 8
            case 2:
                guard let length = varint(data, &index), length <= UInt64(data.count - index) else { return fields }
                payload = data.subdata(in: index..<index + Int(length))
                index += Int(length)
            case 5:
                guard data.count - index >= 4 else { return fields }
                index += 4
            default:
                return fields
            }
            fields.append(Field(number: Int(key >> 3), wireType: wireType, varint: number, payload: payload,
                                raw: data.subdata(in: start..<index)))
        }
        return fields
    }

    private static func varint(_ data: Data, _ index: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while index < data.count, shift < 64 {
            let byte = data[index]
            index += 1
            value |= UInt64(byte & 0x7f) << shift
            if byte < 0x80 { return value }
            shift += 7
        }
        return nil
    }

    private static func encode(_ value: UInt64) -> Data {
        var value = value
        var data = Data()
        while value >= 0x80 {
            data.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
        return data
    }

    /// "1v=2 2len12×40 5len10 9len31": each field in order, runs of the same field counted, a
    /// single number with its value, a length-delimited field with its size.
    private static func describe(_ fields: [Field]) -> String {
        guard !fields.isEmpty else { return "none" }
        var parts = [String]()
        var index = 0
        while index < fields.count && parts.count < 40 {
            let field = fields[index]
            var run = 1
            while index + run < fields.count,
                  fields[index + run].number == field.number, fields[index + run].wireType == field.wireType { run += 1 }
            var text: String
            switch field.wireType {
            case 0: text = "\(field.number)v=\(field.varint ?? 0)"
            case 2: text = "\(field.number)len\(field.payload?.count ?? 0)"
            default: text = "\(field.number)t\(field.wireType)"
            }
            if run > 1 { text = "\(field.number)\(field.wireType == 0 ? "v" : "len")×\(run)" }
            parts.append(text)
            index += run
        }
        return parts.joined(separator: " ")
    }
}
