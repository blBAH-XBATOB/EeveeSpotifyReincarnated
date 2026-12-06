import Foundation

/// Spotify's own lyrics, shaped like the lyrics Eevee serves for a provider (see
/// SpotifyLyricsWire), so Spotify's lyrics view shows them in the normal "Lyrics" card and not
/// the "Lyrics preview" one. Used when lyrics are not replaced and when the provider has none.
/// Returns `buffer` unchanged when it does not hold a lyrics message.
///
/// `originalLyrics` is only for the log: whether the generated types could decode Spotify's answer.
func uncappedSpotifyLyricsData(_ buffer: Data, originalLyrics: Lyrics? = nil) -> Data {
    let source = UserDefaults.lyricsSource.description
    let typed = originalLyrics == nil ? "failed" : "ok"

    // What Spotify actually sent, for checking what flips the card. Logged for every answer,
    // so a missing line means the answer never reached this code.
    guard let rewritten = SpotifyLyricsWire.providerShaped(buffer) else {
        writeDebugLog("[Lyrics] Spotify's own lyrics (source=\(source), \(buffer.count)B): not a lyrics message, left as is; typed decode \(typed)")
        return buffer
    }
    writeDebugLog("[Lyrics] Spotify's own lyrics (source=\(source), \(buffer.count)B -> \(rewritten.data.count)B): typed decode \(typed); \(rewritten.report)")
    return rewritten.data
}
