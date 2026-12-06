import Foundation

// Host substitutes for the app's localized UI and protobuf payload.
enum EeveeSpotify { static let version = "test" }
enum URLSessionHelper { static let CFNetworkVersion = "test", DarwinVersion = "test" }
func writeDebugLog(_ value: String) {}
func eeveeLog(_ format: String, _ args: CVarArg...) {}
extension String {
    var localized: String { self }
    var strippedTrackTitle: String { components(separatedBy: " (").first ?? self }
    var lyricsNoteIfEmpty: String { isEmpty ? "♪" : self }
    var isCanBeRomanizedLanguage: Bool { false }
    func firstMatch(_ pattern: String) -> NSTextCheckingResult? {
        try! NSRegularExpression(pattern: pattern).firstMatch(in: self, range: NSRange(startIndex..., in: self))
    }
    static func ~= (lhs: String, rhs: String) -> Bool { lhs.firstMatch(rhs) != nil }
    func containsInsensitive(_ other: String) -> Bool { localizedCaseInsensitiveContains(other) }
}
extension Array where Element == String { var canBeRomanized: Bool { false } }
extension UserDefaults {
    static let lyricsOptions = LyricsOptions(romanization: false, lrclibUrl: "https://127.0.0.1/api",
        geniusFallback: false, showFallbackReasons: false, hideOnError: false)
    static let effectiveSpicyLyricsApiKey = "test"
}
struct LyricsDto {
    var lines: [LyricsLineDto]
    var timeSynced: Bool
    var romanization: LyricsRomanizationStatus
    var providerCredit: String?
}

final class KaraokeLyricsStore {
    static let shared = KaraokeLyricsStore()
    private(set) var publications = 0
    func set(trackId: String, lyrics: KaraokeLyricsDto) { publications += 1 }
}

final class ProviderFixture: URLProtocol {
    enum Reply { case http(Int, String), offline }
    static var replies: [Reply] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        precondition(!Self.replies.isEmpty, "unexpected extra request to \(String(describing: request.url))")
        switch Self.replies.removeFirst() {
        case .offline: client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .http(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
// Upstream providers create their own sessions; route them to the fixture.
extension URLSessionConfiguration {
    @objc class func fixtureDefault() -> URLSessionConfiguration {
        let configuration = fixtureDefault()
        configuration.protocolClasses = [ProviderFixture.self]
        return configuration
    }
    @objc class func fixtureEphemeral() -> URLSessionConfiguration {
        let configuration = fixtureEphemeral()
        configuration.protocolClasses = [ProviderFixture.self]
        return configuration
    }
}
for (original, fixture) in [("defaultSessionConfiguration", #selector(URLSessionConfiguration.fixtureDefault)),
                            ("ephemeralSessionConfiguration", #selector(URLSessionConfiguration.fixtureEphemeral))] {
    method_exchangeImplementations(class_getClassMethod(URLSessionConfiguration.self, NSSelectorFromString(original))!,
                                   class_getClassMethod(URLSessionConfiguration.self, fixture)!)
}
let options = UserDefaults.lyricsOptions
let query = LyricsSearchQuery(title: "Song", primaryArtist: "Artist", spotifyTrackId: "0000000000000000000001")
let lrc = LrclibLyricsRepository.shared
let petit = PetitLyricsRepository()
let genius = GeniusLyricsRepository()
let spicy = SpicyLyricsRepository.shared
let musixmatch = MusixmatchLyricsRepository()

func fetch(_ repo: LyricsRepository, _ replies: [ProviderFixture.Reply]) throws -> LyricsDto {
    ProviderFixture.replies = replies
    defer { precondition(ProviderFixture.replies.isEmpty, "a reply was not requested") }
    return try repo.getLyrics(query, options: options)
}
func download(_ repo: LyricsRepository, _ replies: [ProviderFixture.Reply]) throws -> LyricsDto {
    try LyricsDownloadHTTP.perform(isCancelled: { false }) { try fetch(repo, replies) }
}

// Playback and downloads read the same provider answer the same way.
let lrcBody = #"{"name":"Song","instrumental":false,"plainLyrics":"first\nlast"}"#
let result1 = try fetch(lrc, [.http(200, lrcBody)])
precondition(result1.lines.map(\.content) == ["first"])
let result2 = try download(lrc, [.http(200, lrcBody)])
precondition(result2.lines.map(\.content) == ["first"])
let result3 = try fetch(lrc, [.http(200, #"{"name":"Song","instrumental":true}"#)])
precondition(result3.lines.isEmpty)

// Lrclib: a failed request stays "no such song" in playback, as upstream. A
// download sees the failure, and only LRCLIB's own 404 is a missing song.
do { _ = try fetch(lrc, [.http(500, "{}"), .http(500, "{}")]); fatalError("playback failure changed") } catch LyricsError.noSuchSong {}
do { _ = try download(lrc, [.http(404, "{}"), .http(404, "{}")]); fatalError("missing accepted") } catch LyricsError.noSuchSong {}
do { _ = try download(lrc, [.http(500, "{}"), .http(500, "{}")]); fatalError("server error accepted") }
catch let error as LyricsProviderHTTPError { precondition(error.status == 500) }

// Offline is a transport error for every provider, not a missing song.
for (repository, replies) in [(lrc, 2), (petit, 1), (genius, 1), (spicy, 1), (musixmatch, 1)] as [(LyricsRepository, Int)] {
    do { _ = try download(repository, Array(repeating: .offline, count: replies)); fatalError("offline accepted") }
    catch let error as URLError { precondition(error.code == .notConnectedToInternet) }
}

let search = #"{"response":{"sections":[{"hits":[{"result":{"id":12,"title":"Song","artist_names":"Artist"}}]}]}}"#
let song = #"{"response":{"song":{"language":"en","lyrics":{"plain":"[Verse]\nkeep this line"}}}}"#
let result4 = try download(genius, [.http(200, search), .http(200, song)])
precondition(result4.lines.map(\.content) == ["keep this line"])

func petitXML(_ text: String) -> String {
    let data = Data(text.utf8).base64EncodedString()
    return "<response><songs><song><lyricsId>1</lyricsId><title>Song</title><availableLyricsType>1</availableLyricsType><lyricsType>1</lyricsType><lyricsData>\(data)</lyricsData></song></songs></response>"
}
let xml = petitXML("first\nlast")
let result5 = try download(petit, [.http(200, xml), .http(200, xml)])
precondition(result5.lines.map(\.content) == ["first", "last"])

// Spicy publishes karaoke for the playing song only; a download leaves the
// small karaoke store to playback. A queued (503) download is retried later.
let spicyLine = #"{"Type":"Line","Content":[{"Type":"Vocal","Text":"words","StartTime":2.5,"EndTime":3}]}"#
let result6 = try fetch(spicy, [.http(200, spicyLine)])
precondition(result6.lines.first?.offsetMs == 2500 && KaraokeLyricsStore.shared.publications == 1)
let result7 = try download(spicy, [.http(200, spicyLine)])
precondition(result7.lines.first?.content == "words" && KaraokeLyricsStore.shared.publications == 1)
do { _ = try download(spicy, [.http(503, "")]); fatalError("queued accepted") }
catch let error as LyricsProviderHTTPError { precondition(error.status == 503) }
do { _ = try download(spicy, [.http(404, "")]); fatalError("missing accepted") } catch LyricsError.noSuchSong {}
do { _ = try fetch(spicy, [.http(500, "{}")]); fatalError("playback failure changed") } catch LyricsError.noSuchSong {}

// Musixmatch: an anonymous token, a search, then one macro call per hit that really is the song.
func mxmJSON(_ object: Any) -> String {
    String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
}
func mxmReply(_ body: Any, status: Int = 200) -> String {
    let header: [String: Any] = ["status_code": status]
    let message: [String: Any] = ["header": header, "body": body]
    return mxmJSON(["message": message])
}
func mxmCall(_ body: [String: Any]) -> [String: Any] {
    let header: [String: Any] = ["status_code": 200]
    let message: [String: Any] = ["header": header, "body": body]
    return ["message": message]
}
func mxmHit(_ title: String, _ artist: String, id: Int = 7, instrumental: Int = 0) -> [String: Any] {
    let track: [String: Any] = ["track_id": id, "track_name": title, "artist_name": artist,
                                "has_lyrics": 1, "instrumental": instrumental]
    return ["track": track]
}
func mxmSearch(_ hits: [[String: Any]]) -> String { mxmReply(["track_list": hits]) }
func mxmMacro(_ calls: [String: Any]) -> String { mxmReply(["macro_calls": calls]) }
func mxmSubtitle(_ lrc: String) -> [String: Any] {
    let subtitle: [String: Any] = ["subtitle_body": lrc, "subtitle_language": "en"]
    return mxmCall(["subtitle_list": [["subtitle": subtitle]]])
}
func mxmRichsync(_ lines: [[String: Any]]) -> [String: Any] {
    let richsync: [String: Any] = ["richsync_body": mxmJSON(lines), "richsync_language": "en"]
    return mxmCall(["richsync": richsync])
}
func mxmPlain(_ text: String) -> [String: Any] {
    let lyrics: [String: Any] = ["lyrics_body": text, "lyrics_language": "en"]
    return mxmCall(["lyrics": lyrics])
}
func mxmMatcher(_ title: String, _ artist: String) -> [String: Any] {
    let track: [String: Any] = ["track_name": title, "artist_name": artist]
    return mxmCall(["track": track])
}
let mxmToken = mxmReply(["user_token": "anonymous"])
let mxmGood = mxmSearch([mxmHit("Song", "Artist")])

// Time-synced subtitles (LRC); an empty line is a rest, the last empty line only ends the song.
let mxm1 = try fetch(musixmatch, [
    .http(200, mxmToken), .http(200, mxmGood),
    .http(200, mxmMacro(["track.subtitles.get": mxmSubtitle("[ar:Artist]\n[00:01.50] first line\n[00:03.00]\n[00:05.25]last words\n[00:07.00]\n")]))
])
precondition(mxm1.timeSynced)
precondition(mxm1.lines.map(\.content) == ["first line", "♪", "last words", ""])
precondition(mxm1.lines.map(\.offsetMs) == [1500, 3000, 5250, 7000])

// The token is kept: no second token.get. Richsync is preferred over the subtitles.
let mxm2 = try fetch(musixmatch, [
    .http(200, mxmGood),
    .http(200, mxmMacro([
        "track.richsync.get": mxmRichsync([
            ["ts": 2.0, "te": 4.0, "x": "rich one"], ["ts": 4.0, "te": 6.0, "x": "rich two"], ["ts": 6.0, "te": 8.0, "x": ""]
        ]),
        "track.subtitles.get": mxmSubtitle("[00:01.00]subtitle line\n")
    ]))
])
precondition(mxm2.timeSynced && mxm2.lines.map(\.content) == ["rich one", "rich two", ""])
precondition(mxm2.lines.map(\.offsetMs) == [2000, 4000, 6000])

// Plain lyrics when nothing is synced; Musixmatch's copyright footer is not part of them.
let mxm3 = try fetch(musixmatch, [
    .http(200, mxmGood),
    .http(200, mxmMacro(["track.lyrics.get": mxmPlain("first\nsecond\n\n******* This Lyrics is NOT for Commercial use *******\n(1409623456789)")]))
])
precondition(!mxm3.timeSynced && mxm3.lines.map(\.content) == ["first", "second"])

// Placeholder lyrics are not lyrics: the next best answer is used.
let mxm4 = try fetch(musixmatch, [
    .http(200, mxmGood),
    .http(200, mxmMacro([
        "track.subtitles.get": mxmSubtitle("[00:01.00]Wob gopini den tefe woxica fero gogoh vudob wiya\n[00:04.00]more\n"),
        "track.lyrics.get": mxmPlain("a real line")
    ]))
])
precondition(!mxm4.timeSynced && mxm4.lines.map(\.content) == ["a real line"])

// A hit that is another song is never asked for lyrics; Musixmatch's own match is checked too.
do {
    _ = try fetch(musixmatch, [
        .http(200, mxmSearch([mxmHit("Another Song", "Artist")])),
        .http(200, mxmMacro(["matcher.track.get": mxmMatcher("Another Song", "Other Artist"),
                             "track.subtitles.get": mxmSubtitle("[00:01.00]wrong song\n")]))
    ])
    fatalError("wrong song accepted")
} catch LyricsError.noSuchSong {}
let mxm5 = try fetch(musixmatch, [
    .http(200, mxmSearch([])),
    .http(200, mxmMacro(["matcher.track.get": mxmMatcher("Song - Remastered 2011", "Artist feat. Someone"),
                         "track.subtitles.get": mxmSubtitle("[00:01.00]by name\n")]))
])
precondition(mxm5.lines.map(\.content) == ["by name"])
// An instrumental hit is not asked for lyrics; Musixmatch is asked to match by name, and nothing matched.
do {
    _ = try fetch(musixmatch, [.http(200, mxmSearch([mxmHit("Song", "Artist", instrumental: 1)])),
                               .http(200, mxmMacro([:]))])
    fatalError("instrumental accepted")
} catch LyricsError.noSuchSong {}

// A rejected token (401) is replaced once; a second 401 is a refusal, not a missing song.
let mxm6 = try fetch(musixmatch, [
    .http(200, mxmReply("", status: 401)), .http(200, mxmToken), .http(200, mxmGood),
    .http(200, mxmMacro(["track.subtitles.get": mxmSubtitle("[00:01.00]after refresh\n")]))
])
precondition(mxm6.lines.map(\.content) == ["after refresh"])
do {
    _ = try fetch(musixmatch, [.http(200, mxmReply("", status: 401)), .http(200, mxmToken), .http(200, mxmReply("", status: 401))])
    fatalError("refusal accepted")
} catch let error as LyricsProviderHTTPError { precondition(error.status == 401) }
// The "UpgradeRequired" placeholder is a refusal, not a token.
do { _ = try fetch(MusixmatchLyricsRepository(), [.http(200, mxmReply(["user_token": "UpgradeRequired"]))]); fatalError("placeholder token accepted") }
catch let error as LyricsProviderHTTPError { precondition(error.status == 401) }
// A busy server is a failed request, not a missing song, in playback and in downloads.
do { _ = try fetch(musixmatch, [.http(200, mxmReply("", status: 503))]); fatalError("busy accepted") }
catch let error as LyricsProviderHTTPError { precondition(error.status == 503) }
do { _ = try download(musixmatch, [.http(500, "")]); fatalError("server error accepted") }
catch let error as LyricsProviderHTTPError { precondition(error.status == 500) }

// Which hits are the song: names compare without version tags, accents, case and extra artists.
precondition(MusixmatchTrackMatching.identityMatches(title: "Café del Mar (feat. X) - Remastered 2011", artist: "Artist, Other",
                                                     foundTitle: "cafe del mar", foundArtist: "Artist feat. Someone"))
precondition(!MusixmatchTrackMatching.identityMatches(title: "Song", artist: "Artist", foundTitle: "Another Song", foundArtist: "Artist"))
precondition(!MusixmatchTrackMatching.identityMatches(title: "Song", artist: "Artist", foundTitle: "Song", foundArtist: "Somebody Else"))
precondition(MusixmatchTrackMatching.isPoisoned("[00:01.00] Wob  gopini den tefe woxica fero gogoh vudob wiya"))
precondition(!MusixmatchTrackMatching.isPoisoned("[00:01.00] a real line"))
print("Providers: playback unchanged; downloads read the same text and keep failures apart from missing songs")
