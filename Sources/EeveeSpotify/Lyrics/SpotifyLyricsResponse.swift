import Foundation

/// Spotify's own lyrics, shown in the normal "Lyrics" card and not the "Lyrics preview" one.
///
/// A free account gets lyrics with `restriction = SHOW_LYRICS`, which makes the card a static
/// preview with a "Show lyrics" button. A provider's answer never carries a restriction. So
/// Spotify's answer is passed on with that one field removed (SpotifyLyricsRestriction); the
/// lines, colors, credit, translation and the list of languages for the language menu stay as
/// Spotify sent them. Used when lyrics are not replaced and when the provider has none.
/// Returns `buffer` unchanged when it does not hold a lyrics message.
///
/// `originalLyrics` is only for the log: whether the generated types could decode Spotify's answer.
func uncappedSpotifyLyricsData(_ buffer: Data, originalLyrics: Lyrics? = nil) -> Data {
    let source = UserDefaults.lyricsSource.description
    let typed = originalLyrics == nil ? "failed" : "ok"

    // What Spotify actually sent, for checking what flips the card or empties the language menu.
    // Logged for every answer, so a missing line means the answer never reached this code.
    guard let lifted = SpotifyLyricsRestriction.lifted(buffer) else {
        writeDebugLog("[Lyrics] Spotify's own lyrics (source=\(source), \(buffer.count)B): not a lyrics message, left as is; typed decode \(typed)")
        return buffer
    }
    writeDebugLog("[Lyrics] Spotify's own lyrics (source=\(source), \(buffer.count)B -> \(lifted.data.count)B): "
        + "restriction=\(lifted.restriction) removed, typed decode \(typed); \(lifted.summary)")
    return lifted.data
}
