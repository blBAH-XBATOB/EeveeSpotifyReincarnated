import Foundation
import EeveeSwiftProtobuf

/// Spotify's own lyrics, shaped like the lyrics Eevee serves for a provider.
///
/// A provider's answer is a fresh `Lyrics` message holding only the fields declared in
/// Lyrics.pb.swift (`LyricsDto.toSpotifyLyricsData`), and Spotify's lyrics view shows it in the
/// full "Lyrics" window. Spotify's own answer also carries a `restriction` and whatever the proto
/// does not declare (kept in `unknownFields`), and the same view shows that one as the
/// "Lyrics preview". Rebuilding Spotify's answer from the declared fields alone, and leaving the
/// restriction unset, gives the view the same shape a provider's answer has.
///
/// Spotify's own colors, lines and credit are kept, and so are the translation and the list of
/// languages the song can be translated to (SpotifyLyricsLanguages), which the language menu is
/// built from. Returns `buffer` unchanged when it does not hold a lyrics message.
func uncappedSpotifyLyricsData(_ buffer: Data, originalLyrics: Lyrics? = nil) -> Data {
    guard let original = originalLyrics ?? (try? Lyrics(serializedBytes: buffer)),
          original.hasData else { return buffer }

    let source = original.data
    let languages = SpotifyLyricsLanguages.kept(from: buffer)

    // What Spotify actually sent, for checking what flips the window or empties the language menu.
    writeDebugLog("[Lyrics] Spotify's own lyrics: restriction=\(source.restriction.rawValue), "
        + "\(source.lines.count) lines, \(languages.summary)")

    // The translation is not set here: it comes back below, as Spotify sent it.
    let rebuilt = LyricsData.with {
        $0.timeSynchronized = source.timeSynchronized
        $0.lines = source.lines
        $0.providedBy = source.providedBy
    }
    guard let rebuiltBytes = try? rebuilt.serializedData() else { return buffer }

    var output = SpotifyLyricsLanguages.lengthField(1, rebuiltBytes + languages.data)
    if original.hasColors {
        let colorsOnly = Lyrics.with { $0.colors = original.colors }
        if let colors = try? colorsOnly.serializedData() { output += colors }
    }
    output += languages.message
    return output
}
