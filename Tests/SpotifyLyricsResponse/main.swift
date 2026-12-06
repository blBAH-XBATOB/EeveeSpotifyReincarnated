import Foundation

func check(_ value: Bool, _ message: String) {
    if !value { fatalError(message) }
}

func encode(_ value: UInt64) -> Data {
    var value = value
    var data = Data()
    while value >= 0x80 {
        data.append(UInt8(value & 0x7f) | 0x80)
        value >>= 7
    }
    data.append(UInt8(value))
    return data
}
func varintField(_ number: Int, _ value: UInt64) -> Data { encode(UInt64(number << 3)) + encode(value) }
func lengthField(_ number: Int, _ bytes: Data) -> Data { encode(UInt64(number << 3 | 2)) + encode(UInt64(bytes.count)) + bytes }
func textField(_ number: Int, _ text: String) -> Data { lengthField(number, Data(text.utf8)) }
func fixed32Field(_ number: Int, _ value: UInt32) -> Data {
    encode(UInt64(number << 3 | 5)) + Data([UInt8(value & 0xff), UInt8(value >> 8 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 24 & 0xff)])
}

let colors = lengthField(2, varintField(1, 0x336699) + varintField(2, 0) + varintField(3, 0xffffff))

// What Spotify sends for a free account (as far as is known), plus everything a provider's answer
// does not have: per-line extras, a restriction, provider ids, a language, a preview count.
let spotifyLines: [(offset: Int, text: String)] = [(1200, "Hello"), (2500, "World")]

func spotifyLine(_ offset: Int, _ text: String) -> Data {
    var line = varintField(1, UInt64(offset))
    line += textField(2, text)
    line += textField(3, "syllables")
    line += varintField(4, 3000)
    return line
}

var spotifyData = varintField(1, 2)
for line in spotifyLines { spotifyData += lengthField(2, spotifyLine(line.offset, line.text)) }
spotifyData += textField(3, "provider-id")
spotifyData += textField(4, "lyrics-id")
spotifyData += textField(5, "Musixmatch")
spotifyData += textField(9, "en")
spotifyData += varintField(12, 4)
spotifyData += varintField(14, 1)

var spotify = lengthField(1, spotifyData)
spotify += colors
spotify += varintField(3, 1)

var expectedData = varintField(1, 1)
for line in spotifyLines { expectedData += lengthField(2, varintField(1, UInt64(line.offset)) + textField(2, line.text)) }
expectedData += textField(5, "Musixmatch (EeveeSpotify)")
var expected = lengthField(1, expectedData)
expected += colors

guard let shaped = SpotifyLyricsWire.providerShaped(spotify) else { fatalError("Spotify's answer was not rewritten") }
check(shaped.data == expected, "the answer is not exactly a provider's: sync, lines, credit, colors only")
check(shaped.report.contains("14v=1"), "the restriction Spotify sent is not in the report")
check(shaped.report.contains("12v=4"), "an undeclared field Spotify sent is not in the report")
check(shaped.report.contains("2len×2"), "the repeated lines are not in the report")
check(shaped.report.contains("line0=1v=1200 2len 3len 4v=3000"), "the first line's fields are not in the report: \(shaped.report)")

// Unsynced, no credit: no sync flag, "Spotify" as the credit, no colors when there are none.
let plain = lengthField(1, varintField(1, 0) + lengthField(2, textField(2, "Only line")))
let plainExpected = lengthField(1, lengthField(2, textField(2, "Only line")) + textField(5, "Spotify (EeveeSpotify)"))
check(SpotifyLyricsWire.providerShaped(plain)?.data == plainExpected, "an unsynced answer without a credit was not shaped like a provider's")

// Rewriting twice changes nothing more: the suffix is not added again.
check(SpotifyLyricsWire.providerShaped(expected)?.data == expected, "the credit suffix was added twice")

// Not lyrics: left as they are (nil).
check(SpotifyLyricsWire.providerShaped(Data()) == nil, "an empty answer was rewritten")
check(SpotifyLyricsWire.providerShaped(Data([0xff, 0xff, 0xff])) == nil, "malformed bytes were rewritten")
check(SpotifyLyricsWire.providerShaped(colors) == nil, "an answer without data was rewritten")
check(SpotifyLyricsWire.providerShaped(lengthField(1, varintField(1, 1) + textField(5, "Musixmatch"))) == nil,
      "an answer without lines was rewritten")
check(SpotifyLyricsWire.providerShaped(lengthField(1, lengthField(2, Data([0x12, 0x09, 0x41])))) == nil,
      "a line cut short was rewritten")
check(SpotifyLyricsWire.providerShaped(lengthField(1, varintField(1, 1) + lengthField(2, textField(2, "a"))) + fixed32Field(7, 5)) != nil,
      "a fixed-width extra field broke the rewrite")

print("SpotifyLyricsResponse: all checks passed")
