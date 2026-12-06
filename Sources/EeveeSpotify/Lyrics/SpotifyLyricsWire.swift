import Foundation

/// Spotify's own lyrics response, reshaped like the one Eevee builds for a provider.
///
/// A provider's answer holds exactly: `data` (sync flag, lines with an offset and a text, a credit)
/// and `colors`. Spotify's lyrics view shows that as the normal "Lyrics" card. Spotify's own answer
/// carries more (a restriction, provider ids, per-line extras, ...), and the card shows it as the
/// "Lyrics preview". This works on the raw protobuf bytes, so it holds whatever the generated
/// types can or cannot decode, and drops everything a provider's answer does not have.
///
/// Field numbers are the ones in Lyrics.pb.swift: Lyrics { data = 1, colors = 2 },
/// LyricsData { timeSynchronized = 1, lines = 2, providedBy = 5 }, LyricsLine { offsetMs = 1, content = 2 }.
enum SpotifyLyricsWire {
    struct Rewritten {
        let data: Data
        /// Every field Spotify sent (number, type, count), for finding what flips the card.
        let report: String
    }

    static let creditSuffix = " (EeveeSpotify)"

    private static let dataField = 1, colorsField = 2
    private static let syncField = 1, linesField = 2, creditField = 5
    private static let offsetField = 1, textField = 2

    /// The response as a provider's answer would be, or nil when it is not a lyrics message
    /// (not protobuf, no `data`, no lines), in which case it should be left as it is.
    static func providerShaped(_ buffer: Data) -> Rewritten? {
        guard let top = parse(buffer),
              let dataBytes = top.first(where: { $0.number == dataField && $0.wireType == 2 })?.bytes,
              let inner = parse(dataBytes) else { return nil }

        var rebuilt = Data()
        var credit: String?
        var lineCount = 0
        var firstLine: [Field]?

        for field in inner {
            switch (field.number, field.wireType) {
            case (syncField, 0):
                // Any sync kind (line, syllable) is the provider's plain "time synchronized".
                if (field.varint ?? 0) != 0 { rebuilt += varintField(syncField, 1) }
            case (linesField, 2):
                guard let bytes = field.bytes, let line = parse(bytes) else { return nil }
                if firstLine == nil { firstLine = line }
                var kept = Data()
                for part in line {
                    let isOffset = part.number == offsetField && part.wireType == 0
                    let isText = part.number == textField && part.wireType == 2
                    if isOffset || isText { kept += part.raw }
                }
                rebuilt += lengthField(linesField, kept)
                lineCount += 1
            case (creditField, 2):
                if credit == nil, let bytes = field.bytes { credit = String(data: bytes, encoding: .utf8) }
            default:
                break
            }
        }
        guard lineCount > 0 else { return nil }

        let name = (credit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let named = name.isEmpty ? "Spotify" : name
        rebuilt += lengthField(creditField, Data((named.hasSuffix(creditSuffix) ? named : named + creditSuffix).utf8))

        var output = lengthField(dataField, rebuilt)
        if let colors = top.first(where: { $0.number == colorsField && $0.wireType == 2 }) { output += colors.raw }

        let line0 = firstLine.map(describe) ?? "-"
        return Rewritten(data: output, report: "top=\(describe(top)) data=\(describe(inner)) line0=\(line0)")
    }

    // MARK: Wire format

    private struct Field {
        let number: Int
        let wireType: Int
        let varint: UInt64?
        let bytes: Data?
        let raw: Data
    }

    private static func parse(_ input: Data) -> [Field]? {
        let data = Data(input)
        var i = 0
        var fields = [Field]()
        while i < data.count {
            let start = i
            guard let key = varint(data, &i), key >> 3 > 0, key >> 3 <= UInt64(Int32.max) else { return nil }
            let wireType = Int(key & 7)
            var value: UInt64?
            var bytes: Data?
            switch wireType {
            case 0:
                guard let number = varint(data, &i) else { return nil }
                value = number
            case 1:
                guard data.count - i >= 8 else { return nil }
                i += 8
            case 2:
                guard let length = varint(data, &i), length <= UInt64(data.count - i) else { return nil }
                bytes = data.subdata(in: i..<i + Int(length))
                i += Int(length)
            case 5:
                guard data.count - i >= 4 else { return nil }
                i += 4
            default:
                return nil
            }
            fields.append(Field(number: Int(key >> 3), wireType: wireType, varint: value, bytes: bytes,
                                raw: data.subdata(in: start..<i)))
        }
        return fields
    }

    private static func varint(_ data: Data, _ i: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while i < data.count, shift < 64 {
            let byte = data[i]
            i += 1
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

    private static func varintField(_ number: Int, _ value: UInt64) -> Data {
        encode(UInt64(number << 3)) + encode(value)
    }

    private static func lengthField(_ number: Int, _ bytes: Data) -> Data {
        encode(UInt64(number << 3 | 2)) + encode(UInt64(bytes.count)) + bytes
    }

    /// "1v=2 2len×40 5len 14v=1": each field once, in the order it first appears, with a
    /// count when repeated and its value when it is a single number.
    private static func describe(_ fields: [Field]) -> String {
        var order = [String]()
        var counts = [String: Int]()
        var values = [String: UInt64]()
        for field in fields {
            let key = "\(field.number)\(typeName(field.wireType))"
            if counts[key] == nil { order.append(key) }
            counts[key, default: 0] += 1
            if let number = field.varint { values[key] = number }
        }
        return order.map { key -> String in
            let count = counts[key] ?? 0
            if count > 1 { return "\(key)×\(count)" }
            if let number = values[key] { return "\(key)=\(number)" }
            return key
        }.joined(separator: " ")
    }

    private static func typeName(_ wireType: Int) -> String {
        switch wireType {
        case 0: return "v"
        case 1: return "f64"
        case 2: return "len"
        case 5: return "f32"
        default: return "?"
        }
    }
}
