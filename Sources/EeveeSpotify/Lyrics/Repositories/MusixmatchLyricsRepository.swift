import Foundation

/// Lyrics from Musixmatch, fetched the way navidrome-musixmatch-plugin does it: Musixmatch's iOS
/// app API with an anonymous token, no account, key or request signing.
///
///  1. `token.get` gives an anonymous `usertoken`.
///  2. `track.search` finds the song; only hits that really are the requested song are kept.
///  3. `macro.subtitles.get` per hit returns richsync, subtitles (LRC) and plain lyrics at once.
///     The first time-synced answer wins, plain lyrics are the fallback.
///  4. If no lookup by id answered, Musixmatch is asked to match by name instead.
///
/// Timing is per line. Richsync's word offsets are not used (the plugin drops them too).
class MusixmatchLyricsRepository: LyricsRepository {
    static let shared = MusixmatchLyricsRepository()

    /// Musixmatch's mobile app identity. If Musixmatch starts refusing requests, these are what to update.
    private enum Config {
        static let apiUrl = "https://apic-appmobile.musixmatch.com/ws/1.1/"
        static let appId = "mac-ios-v2.0"
        static let appVersion = "10.1.1"
        static let appUserAgent = "Musixmatch/2025120901 CFNetwork/3860.300.31 Darwin/25.2.0"

        /// The plugin keeps a token for 60 s; this one is refreshed on 401, so it can live longer.
        static let tokenLifetime: TimeInterval = 10 * 60
        static let searchPageSize = 10
        static let candidateLimit = 5
    }

    private let session: URLSession

    fileprivate struct CachedToken {
        let value: String
        let expires: Date
    }

    private let tokenLock = NSLock()
    private var cachedToken: CachedToken?

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = [
            "x-mxm-app-version": Config.appVersion,
            "X-User-Agent": Config.appUserAgent,
            "Accept-Language": "en-US,en;q=0.9",
            "Accept": "application/json"
        ]
        // Lyrics requests are made one after another and Spotify itself stops waiting after 12 s.
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false

        session = URLSession(configuration: configuration)
    }

    // MARK: - Requests

    /// Musixmatch's answer: the status is the one in the JSON header, not the HTTP one.
    fileprivate struct Reply {
        let status: Int
        let body: Any
    }

    /// One GET to a Musixmatch method. Network failures are thrown as they are.
    private func request(_ method: String, query: [String: Any], token: String?) throws -> Reply {
        var parameters = query
        parameters["app_id"] = Config.appId
        parameters["t"] = Int(Date().timeIntervalSince1970 * 1000)
        if let token = token {
            parameters["usertoken"] = token
        }

        guard let url = URL(string: "\(Config.apiUrl)\(method)?\(parameters.queryString)") else {
            throw LyricsError.decodingError
        }

        let semaphore = DispatchSemaphore(value: 0)
        var receivedData: Data?
        var requestError: Error?
        var httpStatus = 0

        let task = session.dataTask(with: URLRequest(url: url)) { data, response, error in
            receivedData = data
            requestError = error
            httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            semaphore.signal()
        }

        try LyricsDownloadHTTP.start(task)
        // Musixmatch reports its own status in the body, so those HTTP errors are read below.
        try LyricsDownloadHTTP.wait(semaphore, task: task, accepting: [401, 403, 404])

        if let requestError = requestError {
            writeDebugLog("[Musixmatch] \(method) failed: \(requestError)")
            throw requestError
        }

        guard let responseData = receivedData,
              let json = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let header = message["header"] as? [String: Any],
              let status = header["status_code"] as? Int else {
            writeDebugLog("[Musixmatch] \(method): unreadable answer (HTTP \(httpStatus))")
            // An HTML error page from a gateway is a refusal, not a missing song.
            if httpStatus >= 400 { throw LyricsProviderHTTPError(status: httpStatus) }
            throw LyricsError.decodingError
        }

        writeDebugLog("[Musixmatch] \(method) -> \(status)")
        return Reply(status: status, body: message["body"] ?? "")
    }

    private func userToken() throws -> String {
        tokenLock.lock()
        let cached = cachedToken
        tokenLock.unlock()

        if let cached = cached, cached.expires > Date() {
            return cached.value
        }

        let reply = try request("token.get", query: ["user_language": "en"], token: nil)

        guard reply.status == 200 else {
            throw LyricsProviderHTTPError(status: reply.status)
        }
        guard let body = reply.body as? [String: Any],
              let token = body["user_token"] as? String,
              !token.isEmpty else {
            throw LyricsError.decodingError
        }
        // Musixmatch's answer to an app id or version it no longer serves; a refusal, so it is
        // not cached and not used as a token.
        guard token != "UpgradeRequired" else {
            writeDebugLog("[Musixmatch] token.get: the app identity is no longer accepted")
            throw LyricsProviderHTTPError(status: 401)
        }

        tokenLock.lock()
        cachedToken = CachedToken(value: token, expires: Date().addingTimeInterval(Config.tokenLifetime))
        tokenLock.unlock()

        return token
    }

    /// Forgets a token Musixmatch rejected, unless another thread already replaced it.
    private func discardToken(_ token: String) {
        tokenLock.lock()
        if cachedToken?.value == token {
            cachedToken = nil
        }
        tokenLock.unlock()
    }

    /// A request that needs the token. A rejected token (401) is replaced once; a refusal that
    /// persists, or a busy server, is thrown as an HTTP error so a download tries again later.
    private func authorized(_ method: String, query: [String: Any]) throws -> Reply {
        var token = try userToken()
        var reply = try request(method, query: query, token: token)

        if reply.status == 401 {
            discardToken(token)
            token = try userToken()
            reply = try request(method, query: query, token: token)
        }

        switch reply.status {
        case 401, 403, 429, 500...599:
            throw LyricsProviderHTTPError(status: reply.status)
        default:
            return reply
        }
    }

    // MARK: - Search

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private static func flag(_ value: Any?) -> Bool {
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let string = value as? String { return string == "1" }
        return false
    }

    /// Musixmatch's hits for the song, as sent (not yet checked against the request).
    /// An answer that cannot be read counts as no hits, so the lookup by name still runs.
    private func search(_ query: LyricsSearchQuery) throws -> [MusixmatchTrackMatching.Candidate] {
        let reply: Reply
        do {
            reply = try authorized("track.search", query: [
                "format": "json",
                "q_track": query.title,
                "q_artist": query.primaryArtist,
                "page": 1,
                "page_size": Config.searchPageSize,
                "f_has_lyrics": 1
            ])
        } catch LyricsError.decodingError {
            return []
        }

        guard reply.status == 200,
              let body = reply.body as? [String: Any],
              let list = body["track_list"] as? [[String: Any]] else {
            return []
        }

        return list.compactMap { entry -> MusixmatchTrackMatching.Candidate? in
            guard let track = entry["track"] as? [String: Any],
                  let id = MusixmatchLyricsRepository.number(track["track_id"]) else {
                return nil
            }
            return MusixmatchTrackMatching.Candidate(
                trackId: Int(id),
                title: track["track_name"] as? String ?? "",
                artist: track["artist_name"] as? String ?? "",
                hasLyrics: MusixmatchLyricsRepository.flag(track["has_lyrics"]),
                instrumental: MusixmatchLyricsRepository.flag(track["instrumental"])
            )
        }
    }

    // MARK: - Lyrics macro

    /// The calls bundled in one `macro.subtitles.get` answer.
    fileprivate struct MacroCalls {
        let calls: [String: Any]

        /// The body of a bundled call, if that call itself answered 200.
        func body(_ name: String) -> [String: Any]? {
            guard let call = calls[name] as? [String: Any],
                  let message = call["message"] as? [String: Any],
                  let header = message["header"] as? [String: Any],
                  header["status_code"] as? Int == 200 else {
                return nil
            }
            return message["body"] as? [String: Any]
        }
    }

    /// `macro.subtitles.get` for a song named by `lookup` (`track_id`, or `q_artist` + `q_track`).
    /// nil when Musixmatch has nothing for it.
    private func macro(_ lookup: [String: Any]) throws -> MacroCalls? {
        var query: [String: Any] = [
            "format": "json",
            "namespace": "lyrics_richsynched",
            "optional_calls": "track.richsync",
            "subtitle_format": "lrc"
        ]
        for (key, value) in lookup {
            query[key] = value
        }

        let reply: Reply
        do {
            reply = try authorized("macro.subtitles.get", query: query)
        } catch LyricsError.decodingError {
            return nil
        }

        guard reply.status == 200,
              let body = reply.body as? [String: Any],
              let calls = body["macro_calls"] as? [String: Any] else {
            return nil
        }
        return MacroCalls(calls: calls)
    }

    /// Did Musixmatch's own matching (a lookup by name) pick the song that was asked for?
    private func matchedRequestedSong(_ calls: MacroCalls, _ query: LyricsSearchQuery) -> Bool {
        guard let track = calls.body("matcher.track.get")?["track"] as? [String: Any],
              let title = track["track_name"] as? String,
              let artist = track["artist_name"] as? String else {
            return false
        }
        return MusixmatchTrackMatching.identityMatches(
            title: query.title,
            artist: query.primaryArtist,
            foundTitle: title,
            foundArtist: artist
        )
    }

    // MARK: - Reading the answer

    fileprivate struct TimedLine {
        let offsetMs: Int
        let text: String
    }

    /// False for no text at all and for Musixmatch's placeholder lyrics.
    private func isUsable(_ texts: [String]) -> Bool {
        let text = texts.joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return !MusixmatchTrackMatching.isPoisoned(text)
    }

    private func romanization(of lines: [String], language: String?) -> LyricsRomanizationStatus {
        if let language = language, !language.isEmpty {
            return language.isCanBeRomanizedLanguage ? .canBeRomanized : .original
        }
        return lines.canBeRomanized ? .canBeRomanized : .original
    }

    private func syncedDto(_ timed: [TimedLine], language: String?) -> LyricsDto? {
        guard isUsable(timed.map { $0.text }) else { return nil }

        var lines = timed.map { LyricsLineDto(content: $0.text.lyricsNoteIfEmpty, offsetMs: $0.offsetMs) }
        // The last entry is normally an empty marker for where the lyrics end; it stays empty.
        if let last = timed.last, last.text.isEmpty, !lines.isEmpty {
            lines[lines.count - 1].content = ""
        }

        return LyricsDto(
            lines: lines,
            timeSynced: true,
            romanization: romanization(of: lines.map { $0.content }, language: language)
        )
    }

    /// Richsync first, then the LRC subtitles: the plugin's order.
    private func syncedLyrics(from calls: MacroCalls) -> LyricsDto? {
        if let richsync = calls.body("track.richsync.get")?["richsync"] as? [String: Any],
           let body = richsync["richsync_body"] as? String,
           let timed = Parse.richsync(body),
           let dto = syncedDto(timed, language: richsync["richsync_language"] as? String) {
            return dto
        }

        if let list = calls.body("track.subtitles.get")?["subtitle_list"] as? [[String: Any]],
           let subtitle = list.first?["subtitle"] as? [String: Any],
           let body = subtitle["subtitle_body"] as? String,
           let dto = syncedDto(Parse.lrc(body), language: subtitle["subtitle_language"] as? String) {
            return dto
        }

        return nil
    }

    private func plainLyrics(from calls: MacroCalls) -> LyricsDto? {
        guard let lyrics = calls.body("track.lyrics.get")?["lyrics"] as? [String: Any],
              let body = lyrics["lyrics_body"] as? String else {
            return nil
        }

        let lines = Parse.plain(body)
        guard isUsable(lines) else { return nil }

        return LyricsDto(
            lines: lines.map { LyricsLineDto(content: $0) },
            timeSynced: false,
            romanization: romanization(of: lines, language: lyrics["lyrics_language"] as? String)
        )
    }

    // MARK: - Lyrics

    func getLyrics(_ query: LyricsSearchQuery, options: LyricsOptions) throws -> LyricsDto {
        guard !query.title.isEmpty, !query.primaryArtist.isEmpty else {
            throw LyricsError.noSuchSong
        }

        let hits = try search(query)
        let candidates = MusixmatchTrackMatching.filter(
            hits,
            title: query.title,
            artist: query.primaryArtist,
            limit: Config.candidateLimit
        )
        writeDebugLog("[Musixmatch] \(hits.count) hits, \(candidates.count) match \(query.title) / \(query.primaryArtist)")

        var plain: LyricsDto?
        var answered = false

        for candidate in candidates {
            guard let calls = try macro(["track_id": candidate.trackId]) else { continue }
            answered = true

            if let synced = syncedLyrics(from: calls) {
                return synced
            }
            if plain == nil {
                plain = plainLyrics(from: calls)
            }
        }

        if answered {
            if let plain = plain { return plain }
            throw LyricsError.noSuchSong
        }

        // Nothing to look up by id, or no lookup answered: let Musixmatch match by name.
        if let calls = try macro(["q_artist": query.primaryArtist, "q_track": query.title]),
           matchedRequestedSong(calls, query) {
            if let synced = syncedLyrics(from: calls) { return synced }
            if let plain = plainLyrics(from: calls) { return plain }
        }

        throw LyricsError.noSuchSong
    }

    // MARK: - Text formats

    private enum Parse {
        /// One or more `[mm:ss.xx]` stamps, then the text.
        private static let lrcLine = try! NSRegularExpression(
            pattern: #"^((?:\s*\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\])+)\s?(.*)$"#
        )
        private static let timestamp = try! NSRegularExpression(
            pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#
        )
        private static let trackIdLine = try! NSRegularExpression(pattern: #"^\(\d+\)$"#)

        private static func sorted(_ lines: [TimedLine]) -> [TimedLine] {
            lines.enumerated()
                .sorted { ($0.element.offsetMs, $0.offset) < ($1.element.offsetMs, $1.offset) }
                .map { $0.element }
        }

        private static func milliseconds(_ match: NSTextCheckingResult, in text: String) -> Int? {
            func group(_ index: Int) -> String? {
                let range = match.range(at: index)
                guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return nil }
                return String(text[swiftRange])
            }

            guard let minutes = group(1).flatMap({ Int($0) }),
                  let seconds = group(2).flatMap({ Int($0) }) else {
                return nil
            }
            // ".5" is half a second, ".05" and ".050" are not: the digits are a decimal fraction.
            let fraction = group(3).flatMap { Double("0.\($0)") } ?? 0
            return (minutes * 60 + seconds) * 1000 + Int((fraction * 1000).rounded())
        }

        /// LRC text (`subtitle_format=lrc`). Lines without a stamp, such as `[ar:...]`, are ignored.
        static func lrc(_ text: String) -> [TimedLine] {
            var result: [TimedLine] = []

            for rawLine in text.components(separatedBy: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let match = lrcLine.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      let stampsRange = Range(match.range(at: 1), in: line),
                      let textRange = Range(match.range(at: 2), in: line) else {
                    continue
                }

                let stamps = String(line[stampsRange])
                let content = String(line[textRange]).trimmingCharacters(in: .whitespacesAndNewlines)

                for stamp in timestamp.matches(in: stamps, range: NSRange(stamps.startIndex..., in: stamps)) {
                    if let offset = milliseconds(stamp, in: stamps) {
                        result.append(TimedLine(offsetMs: offset, text: content))
                    }
                }
            }
            return sorted(result)
        }

        /// `richsync_body`: a JSON array of `{ts, te, x, l}`. Only the line start `ts` (seconds)
        /// and the line text `x` are used; `l` holds the word offsets.
        static func richsync(_ body: String) -> [TimedLine]? {
            guard let data = body.data(using: .utf8),
                  let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                return nil
            }

            let lines = entries.compactMap { entry -> TimedLine? in
                guard let start = MusixmatchLyricsRepository.number(entry["ts"]) else { return nil }
                let text = (entry["x"] as? String) ?? ""
                return TimedLine(
                    offsetMs: Int((start * 1000).rounded()),
                    text: text.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            return sorted(lines)
        }

        /// `lyrics_body`, without Musixmatch's copyright footer:
        /// `******* This Lyrics is NOT for Commercial use *******` and a `(1234567890)` line.
        static func plain(_ body: String) -> [String] {
            var lines = body.components(separatedBy: "\n").map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            }

            if let footer = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("*******") }) {
                lines = Array(lines[..<footer])
            } else if let last = lines.last,
                      trackIdLine.firstMatch(in: last, range: NSRange(last.startIndex..., in: last)) != nil {
                lines.removeLast()
            }

            while let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.removeLast()
            }
            return lines
        }
    }
}
