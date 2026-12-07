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

let colors = lengthField(2, varintField(1, 0x336699))

// What Spotify sends for a free account with a translated song (the shape seen in the log of
// Spotify 9.2.x): sync flag, lines, provider fields, the translation, a language, the restriction
// (1, SHOW_LYRICS) and two repeated fields that the proto does not declare and the language menu needs.
func line(_ offset: Int, _ text: String) -> Data { lengthField(2, varintField(1, UInt64(offset)) + textField(2, text)) }

let beforeRestriction: Data = {
    var data = varintField(1, 1)
    data += line(1200, "Hello")
    data += line(2500, "World")
    data += textField(3, "musixmatch")
    data += textField(4, "12345678")
    data += textField(5, "Musixmatch")
    data += lengthField(9, textField(1, "fr") + textField(2, "Bonjour") + textField(2, "Monde"))
    data += textField(10, "en")
    return data
}()
let restriction = varintField(14, 1)
let afterRestriction: Data = {
    var data = Data()
    for code in ["es", "pt", "fr", "de", "ja"] { data += lengthField(17, textField(1, code) + textField(2, "name")) }
    for index in 0..<4 { data += lengthField(19, varintField(1, UInt64(index))) }
    return data
}()

let spotify = lengthField(1, beforeRestriction + restriction + afterRestriction) + colors
let expected = lengthField(1, beforeRestriction + afterRestriction) + colors

guard let lifted = SpotifyLyricsRestriction.lifted(spotify, summarize: true) else { fatalError("Spotify's answer was not handled") }
check(lifted.data == expected, "the answer is not Spotify's own with only the restriction removed")

// The summary is for the debug log only: not built unless asked for, and the answer is the same.
let quiet = SpotifyLyricsRestriction.lifted(spotify)
check(quiet?.summary == "", "a summary was built without being asked for")
check(quiet?.data == expected && quiet?.restriction == 1, "the answer differs when no summary is built")
check(lifted.restriction == 1, "the restriction Spotify sent was not reported")
check(lifted.summary.contains("14v=1"), "the restriction is not in the summary: \(lifted.summary)")
check(lifted.summary.contains("17len") && lifted.summary.contains("×5"), "the repeated fields are not in the summary: \(lifted.summary)")
check(lifted.summary.contains("3len10:6d75736978"), "the first bytes of an undeclared field are not in the summary: \(lifted.summary)")

// No restriction: the answer is passed on as it is.
let free = lengthField(1, beforeRestriction + afterRestriction) + colors
check(SpotifyLyricsRestriction.lifted(free)?.data == free, "an answer without a restriction was changed")
check(SpotifyLyricsRestriction.lifted(free)?.restriction == 0, "a missing restriction was not reported as 0")

// Other restriction values go too, wherever the field sits; other top-level fields stay in place.
let monthly = lengthField(1, varintField(14, 2) + beforeRestriction) + varintField(3, 1) + colors
check(SpotifyLyricsRestriction.lifted(monthly)?.data == lengthField(1, beforeRestriction) + varintField(3, 1) + colors,
      "a restriction at the start, or a top-level field, was not handled")

// Fixed-width fields next to the restriction survive.
let fixed = lengthField(1, line(1, "a") + fixed32Field(30, 7) + restriction)
check(SpotifyLyricsRestriction.lifted(fixed)?.data == lengthField(1, line(1, "a") + fixed32Field(30, 7)),
      "a fixed-width field was lost")

// Not lyrics: left as they are (nil).
check(SpotifyLyricsRestriction.lifted(Data()) == nil, "an empty answer was handled")
check(SpotifyLyricsRestriction.lifted(Data([0xff, 0xff, 0xff])) == nil, "malformed bytes were handled")
check(SpotifyLyricsRestriction.lifted(colors) == nil, "an answer without data was handled")
check(SpotifyLyricsRestriction.lifted(lengthField(1, varintField(1, 1) + restriction)) == nil, "an answer without lines was handled")
check(SpotifyLyricsRestriction.lifted(lengthField(1, line(1, "a") + Data([0x42, 0x09, 0x41]))) == nil,
      "a data message cut short was handled")
check(SpotifyLyricsRestriction.lifted(spotify + Data([0x0a, 0x7f])) == nil, "an answer cut short at the end was handled")

print("SpotifyLyricsRestriction: all checks passed")
