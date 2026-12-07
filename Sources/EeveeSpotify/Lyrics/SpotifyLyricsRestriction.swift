import Foundation

/// Spotify's own lyrics response with its restriction taken out, and nothing else changed.
///
/// For a free account Spotify answers with `restriction = SHOW_LYRICS` (LyricsData field 14), and
/// the lyrics card then shows the "Lyrics preview": a static card with a "Show lyrics" button. A
/// provider's answer never has the field, which is what makes the normal "Lyrics" card. Every
/// other field is left exactly as Spotify sent it: the first attempt rebuilt the response from
/// the fields the proto declares, and that dropped the languages a song can be translated to,
/// so the language menu only had "Off".
///
/// Field numbers are the ones in Lyrics.pb.swift: Lyrics { data = 1, colors = 2 },
/// LyricsData { lines = 2, restriction = 14 }.
enum SpotifyLyricsRestriction {
    struct Lifted {
        let data: Data
        /// What Spotify sent (0, unrestricted, when it sent none).
        let restriction: UInt64
        /// Every field Spotify sent in `data` and at the top level, for the log. Empty unless asked for.
        let summary: String
    }

    private static let dataField = 1
    private static let linesField = 2
    private static let restrictionField = 14

    /// The response without its restriction, or nil when it is not a lyrics message (not
    /// protobuf, no `data`, no lines), in which case it should be left as it is. The field
    /// summary is only built with `summarize`, as it is only for the debug log.
    static func lifted(_ buffer: Data, summarize: Bool = false) -> Lifted? {
        guard let top = scan(buffer) else { return nil }

        var output = Data()
        var restriction: UInt64 = 0
        var dataFields: [Field]?

        for field in top {
            guard field.number == dataField, field.wireType == 2, let payload = field.payload else {
                output += field.raw
                continue
            }
            guard let inner = scan(payload) else { return nil }
            var kept = Data()
            for item in inner {
                if item.number == restrictionField, item.wireType == 0 {
                    restriction = item.varint ?? 0
                } else {
                    kept += item.raw
                }
            }
            if dataFields == nil { dataFields = inner }
            output += lengthField(dataField, kept)
        }

        guard let inner = dataFields,
              inner.contains(where: { $0.number == linesField && $0.wireType == 2 }) else { return nil }

        return Lifted(data: output, restriction: restriction,
                      summary: summarize ? "data=[\(describe(inner))] message=[\(describe(top))]" : "")
    }

    // MARK: Wire format

    private struct Field {
        let number: Int
        let wireType: Int
        let varint: UInt64?
        let payload: Data?
        let raw: Data
    }

    /// The fields of a message, or nil if any of it is malformed.
    private static func scan(_ input: Data) -> [Field]? {
        // Indices must start at 0; the buffer and the payloads cut from it already do, so no copy.
        let data = input.startIndex == 0 ? input : Data(input)
        var index = 0
        var fields = [Field]()
        while index < data.count {
            let start = index
            guard let key = varint(data, &index), key >> 3 > 0, key >> 3 <= UInt64(Int32.max) else { return nil }
            let wireType = Int(key & 7)
            var number: UInt64?
            var payload: Data?
            switch wireType {
            case 0:
                guard let value = varint(data, &index) else { return nil }
                number = value
            case 1:
                guard data.count - index >= 8 else { return nil }
                index += 8
            case 2:
                guard let length = varint(data, &index), length <= UInt64(data.count - index) else { return nil }
                payload = data.subdata(in: index..<index + Int(length))
                index += Int(length)
            case 5:
                guard data.count - index >= 4 else { return nil }
                index += 4
            default:
                return nil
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

    private static func lengthField(_ number: Int, _ bytes: Data) -> Data {
        encode(UInt64(number << 3 | 2)) + encode(UInt64(bytes.count)) + bytes
    }

    /// "1v=1 2len×45 3len10:0a... 14v=1": each field in order, runs of the same field counted, a
    /// number with its value, a length-delimited field with its size and (except the lines) its
    /// first bytes, which is enough to tell what an unknown field holds.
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
            case 0:
                text = "\(field.number)v=\(field.varint ?? 0)"
            case 2:
                let size = field.payload?.count ?? 0
                text = "\(field.number)len\(size)"
                if field.number != linesField, let payload = field.payload {
                    text += ":" + payload.prefix(12).map { String(format: "%02x", $0) }.joined()
                }
            default:
                text = "\(field.number)t\(field.wireType)"
            }
            if run > 1 { text += "×\(run)" }
            parts.append(text)
            index += run
        }
        return parts.joined(separator: " ")
    }
}
