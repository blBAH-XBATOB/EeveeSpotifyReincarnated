import Foundation

/// Decides which Musixmatch search results are really the song Spotify is playing, and which
/// lyrics are placeholders. No I/O: `MusixmatchLyricsRepository` feeds it what Musixmatch sent.
///
/// Ported from navidrome-musixmatch-plugin (`0_main__identity_validation.go`, `utils.go`,
/// `poisoned_content.go`). Musixmatch's catalogue holds many duplicate entries per song, so a hit
/// is only used when its title and artist are strictly similar to what was asked for.
enum MusixmatchTrackMatching {

    /// One hit of `track.search`.
    struct Candidate {
        let trackId: Int
        let title: String
        let artist: String
        let hasLyrics: Bool
        let instrumental: Bool
    }

    /// Both names must be at least this similar (1 - editDistance / longerLength) after `normalize`.
    private static let similarityThreshold = 0.9

    /// Musixmatch answers some songs with this text instead of lyrics.
    private static let poisonedPrefix = "wob gopini den tefe woxica fero gogoh vudob wiya"

    private static let bracketed = try! NSRegularExpression(pattern: #"[\(\[\{][^\)\]\}]*[\)\]\}]"#)
    private static let versionSuffix = try! NSRegularExpression(
        pattern: #"\s*-\s*(remaster(ed)?|single version|live|deluxe|edit|mix|version|radio edit|extended).*$"#,
        options: [.caseInsensitive]
    )
    private static let whitespace = try! NSRegularExpression(pattern: #"\s+"#)
    private static let lrcTimestamp = try! NSRegularExpression(pattern: #"\[[0-9]{1,2}:[0-9]{2}(?:[.:][0-9]{1,3})?\]"#)
    /// The first of several artists: "A feat. B", "A & B", "A and B", and Spotify's "A, B".
    private static let artistSeparator = try! NSRegularExpression(
        pattern: #"\s+(feat\.|featuring|ft\.|&|and)\s+|\s*[,;]\s*"#,
        options: [.caseInsensitive]
    )

    private static func replacing(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }

    // MARK: - Names

    /// Lowercase, no diacritics, no bracketed parts, no "- Remastered" style suffix, single spaces.
    static func normalize(_ value: String) -> String {
        let lowercased = value.lowercased()
        let withoutMarks = String(
            String.UnicodeScalarView(
                lowercased.decomposedStringWithCanonicalMapping.unicodeScalars.filter {
                    $0.properties.generalCategory != .nonspacingMark
                }
            )
        ).precomposedStringWithCanonicalMapping

        var text = replacing(bracketed, in: withoutMarks, with: " ")
        text = replacing(versionSuffix, in: text, with: "")
        text = replacing(whitespace, in: text, with: " ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 1 for identical, 0 for nothing in common; edit distance over unicode scalars.
    static func similarity(_ a: String, _ b: String) -> Double {
        let left = Array(a.unicodeScalars)
        let right = Array(b.unicodeScalars)
        let longest = max(left.count, right.count)
        guard longest > 0 else { return 1 }
        return 1 - Double(editDistance(left, right)) / Double(longest)
    }

    private static func editDistance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)

        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    static func isStrictlySimilar(_ a: String, _ b: String) -> Bool {
        let left = normalize(a)
        let right = normalize(b)
        guard !left.isEmpty, !right.isEmpty else { return false }
        return similarity(left, right) > similarityThreshold
    }

    static func primaryArtist(_ artist: String) -> String {
        let range = NSRange(artist.startIndex..., in: artist)
        guard let match = artistSeparator.firstMatch(in: artist, range: range),
              let separator = Range(match.range, in: artist) else {
            return artist
        }
        return String(artist[..<separator.lowerBound])
    }

    static func artistsMatch(_ requested: String, _ found: String) -> Bool {
        isStrictlySimilar(requested, found)
            || isStrictlySimilar(primaryArtist(requested), primaryArtist(found))
    }

    /// Does what Musixmatch matched (`foundTitle` by `foundArtist`) describe the requested song?
    static func identityMatches(title: String, artist: String, foundTitle: String, foundArtist: String) -> Bool {
        guard !foundTitle.isEmpty, !foundArtist.isEmpty else { return false }
        return artistsMatch(artist, foundArtist) && isStrictlySimilar(title, foundTitle)
    }

    // MARK: - Search results

    /// The hits worth asking lyrics for, in Musixmatch's relevance order: no duplicates, with
    /// lyrics, not instrumental, the right song. Spotify's query has no duration, so there is
    /// nothing to re-rank by (the plugin keeps the search order in that case too).
    static func filter(_ candidates: [Candidate], title: String, artist: String, limit: Int) -> [Candidate] {
        var seen = Set<Int>()
        var result: [Candidate] = []

        for candidate in candidates {
            guard candidate.trackId != 0, seen.insert(candidate.trackId).inserted else { continue }
            guard candidate.hasLyrics, !candidate.instrumental else { continue }
            guard identityMatches(
                title: title, artist: artist,
                foundTitle: candidate.title, foundArtist: candidate.artist
            ) else { continue }

            result.append(candidate)
            if result.count >= limit { break }
        }
        return result
    }

    // MARK: - Lyrics

    /// Placeholder text Musixmatch serves in place of lyrics it refuses to give.
    static func isPoisoned(_ lyrics: String) -> Bool {
        let withoutTimestamps = replacing(lrcTimestamp, in: lyrics, with: " ")
        let flattened = replacing(whitespace, in: withoutTimestamps.lowercased(), with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flattened.hasPrefix(poisonedPrefix)
    }
}
