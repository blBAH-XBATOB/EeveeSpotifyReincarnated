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

/// What Spotify lists for a language: its code, then the translated lines.
func language(_ code: String, _ lines: [String] = []) -> Data {
    var entry = textField(1, code)
    for line in lines { entry += textField(2, line) }
    return entry
}

let colors = lengthField(2, varintField(1, 0x336699))

// Spotify's own `data`: the declared fields, a list of languages in a field the proto does not
// declare, the declared translation, and other undeclared fields that must not come back.
let spanish = lengthField(8, language("es"))
let brazilian = lengthField(8, language("pt-BR", ["Olá"]))
let japanese = lengthField(8, language("ja"))
let translation = lengthField(9, language("fr", ["Bonjour", "Monde"]))

var spotifyData = varintField(1, 1)
spotifyData += lengthField(2, varintField(1, 1200) + textField(2, "Hello"))
spotifyData += textField(3, "provider-id")
spotifyData += textField(4, "lyrics-id")
spotifyData += textField(5, "Musixmatch")
spotifyData += textField(6, "spotify:lyrics:sync")
spotifyData += spanish
spotifyData += brazilian
spotifyData += translation
spotifyData += varintField(11, 1)
spotifyData += varintField(12, 3)
spotifyData += japanese
spotifyData += varintField(14, 1)
spotifyData += lengthField(15, lengthField(2, Data([1, 2, 3])))   // a message, but not a language entry

let topLanguage = lengthField(7, language("de"))
var spotify = lengthField(1, spotifyData)
spotify += colors
spotify += topLanguage
spotify += varintField(3, 1)

let kept = SpotifyLyricsLanguages.kept(from: spotify)
check(kept.data == spanish + brazilian + translation + japanese,
      "the languages and the translation were not kept as Spotify sent them, in order, and nothing else")
check(kept.message == topLanguage, "a top-level language entry was not kept alone")
check(kept.summary.contains("kept 4 in data and 1 in message"), "the summary does not count what was kept: \(kept.summary)")
check(kept.summary.contains("14v=1") && kept.summary.contains("12v=3"), "the fields Spotify sent are not in the summary: \(kept.summary)")

// The translation alone, repeated: every entry is kept, not merged into one.
let twoTranslations = lengthField(9, language("fr", ["Salut"])) + lengthField(9, language("es", ["Hola"]))
let repeated = SpotifyLyricsLanguages.kept(from: lengthField(1, varintField(1, 1) + twoTranslations))
check(repeated.data == twoTranslations, "repeated translation entries were merged or dropped")

// Codes that are languages, and strings that are not.
for code in ["es", "ja", "pt-BR", "zh-Hans", "es-419", "fil"] {
    let entry = lengthField(8, language(code))
    check(SpotifyLyricsLanguages.kept(from: lengthField(1, entry)).data == entry, "\(code) was not taken for a language")
}
for text in ["provider-id", "spotify:lyrics:sync", "Musixmatch", "a", "this-is-far-too-long-for-a-code"] {
    let entry = lengthField(8, language(text))
    check(SpotifyLyricsLanguages.kept(from: lengthField(1, entry)).data.isEmpty, "\(text) was taken for a language")
}
check(SpotifyLyricsLanguages.kept(from: lengthField(1, lengthField(8, textField(2, "es")))).data.isEmpty,
      "an entry that does not start with the code was taken for a language")
check(SpotifyLyricsLanguages.kept(from: lengthField(1, lengthField(8, Data()))).data.isEmpty, "an empty entry was kept")

// Nothing to keep, or not protobuf: nothing kept, no crash.
check(SpotifyLyricsLanguages.kept(from: Data()).data.isEmpty, "an empty response kept something")
check(SpotifyLyricsLanguages.kept(from: Data([0xff, 0xff, 0xff])).data.isEmpty, "malformed bytes kept something")
check(SpotifyLyricsLanguages.kept(from: colors).data.isEmpty, "a response without data kept something")
check(SpotifyLyricsLanguages.kept(from: lengthField(1, varintField(1, 1) + lengthField(2, textField(2, "a")))).data.isEmpty,
      "a response without languages kept something")

// What was found before a malformed field is still kept.
let truncated = lengthField(1, spanish + Data([0x42, 0x09, 0x41]))
check(SpotifyLyricsLanguages.kept(from: truncated).data == spanish, "the language before a cut-off field was lost")

check(SpotifyLyricsLanguages.lengthField(1, Data([0xaa, 0xbb])) == Data([0x0a, 0x02, 0xaa, 0xbb]), "lengthField encodes wrongly")

print("SpotifyLyricsLanguages: all checks passed")
