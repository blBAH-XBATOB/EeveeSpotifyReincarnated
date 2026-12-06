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
/// Spotify's own colors, lines, translation and credit are kept. Returns `buffer` unchanged when
/// it does not hold a lyrics message.
func uncappedSpotifyLyricsData(_ buffer: Data, originalLyrics: Lyrics? = nil) -> Data {
    guard let original = originalLyrics ?? (try? Lyrics(serializedBytes: buffer)),
          original.hasData else { return buffer }

    let source = original.data

    // What Spotify actually sent besides the declared fields, for checking what flips the window.
    writeDebugLog("[Lyrics] Spotify's own lyrics: restriction=\(source.restriction.rawValue), "
        + "\(source.lines.count) lines, undeclared in data=\(describeUndeclared(source.unknownFields.data)), "
        + "undeclared in message=\(describeUndeclared(original.unknownFields.data))")

    var lyrics = Lyrics.with {
        $0.data = LyricsData.with {
            $0.timeSynchronized = source.timeSynchronized
            $0.lines = source.lines
            $0.providedBy = source.providedBy
            if source.hasTranslation { $0.translation = source.translation }
        }
    }
    if original.hasColors { lyrics.colors = original.colors }

    return (try? lyrics.serializedData()) ?? buffer
}

private func describeUndeclared(_ bytes: Data) -> String {
    guard !bytes.isEmpty else { return "none" }
    let head = bytes.prefix(48).map { String(format: "%02x", $0) }.joined()
    return "\(bytes.count)B \(head)\(bytes.count > 48 ? "…" : "")"
}
