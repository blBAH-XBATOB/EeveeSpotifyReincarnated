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
/// Call it only when the answer is needed (after a provider failed, or when not replacing):
/// it scans the whole message and writes a log line.
func uncappedSpotifyLyricsData(_ buffer: Data) -> Data {
    let source = UserDefaults.lyricsSource.description

    // The field summary (what flips the card or empties the language menu) is only built when
    // the debug log is on, which is the only place it can be read from.
    guard let lifted = SpotifyLyricsRestriction.lifted(buffer, summarize: UserDefaults.debugLoggingEnabled) else {
        writeDebugLog("[Lyrics] Spotify's own lyrics (source=\(source), \(buffer.count)B): not a lyrics message, left as is")
        return buffer
    }
    let summary = lifted.summary.isEmpty ? "" : "; \(lifted.summary)"
    writeDebugLog("[Lyrics] Spotify's own lyrics (source=\(source), \(buffer.count)B -> \(lifted.data.count)B): "
        + "restriction=\(lifted.restriction) removed\(summary)")
    return lifted.data
}
