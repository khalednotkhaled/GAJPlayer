import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers
import CoreImage
import AuthenticationServices
import CryptoKit

// MARK: - App Entry Point
@main
struct MusiQApp: App {
    @StateObject private var engine = MusiQEngine()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(engine)
                .preferredColorScheme(.dark)
                .tint(Theme.purpleBright)
        }
    }
}

// MARK: - Theme
enum Theme {
    static let bg = Color(red: 0.027, green: 0.027, blue: 0.039)            // #07070A
    static let surface = Color(red: 0.075, green: 0.067, blue: 0.110)       // #13111C
    static let surfaceHigh = Color(red: 0.118, green: 0.102, blue: 0.173)
    static let purple = Color(red: 0.576, green: 0.200, blue: 0.918)        // #9333EA
    static let purpleBright = Color(red: 0.659, green: 0.333, blue: 0.969)  // #A855F7
    static let purpleDeep = Color(red: 0.196, green: 0.078, blue: 0.345)
    static let border = Color.white.opacity(0.08)
    static let textDim = Color.white.opacity(0.6)
    /// Space kept free at the bottom of scrolling pages for the mini player and tab bar.
    static let bottomInset: CGFloat = 170
}

enum Haptics {
    static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}

// MARK: - Models
enum TrackSource: String, Codable {
    case local       // imported audio file
    case ytBackend   // legacy: YouTube pick from the old server; now matched on Spotify
    case itunes      // legacy: 30s iTunes preview
    case catalog     // Apple catalog (or Spotify) metadata; audio plays through Spotify
}

struct Track: Identifiable, Codable, Equatable, Hashable {
    let id: String
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var source: TrackSource
    var videoId: String?
    var streamURLString: String?
    var localFileName: String?
    var artworkURLString: String?
    var localCoverFileName: String?
    var dateAdded: Date
    // Catalog metadata (optional so libraries saved by older builds still load)
    var artistId: Int? = nil
    var collectionId: Int? = nil
    var releaseYear: String? = nil
    var genre: String? = nil
    var trackNumber: Int? = nil
    var isExplicit: Bool? = nil
    var spotifyURI: String? = nil

    var localAudioURL: URL? {
        guard source == .local, let localFileName else { return nil }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(localFileName)
    }

    var localCoverURL: URL? {
        guard let localCoverFileName else { return nil }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Covers", isDirectory: true)
            .appendingPathComponent(localCoverFileName)
    }

    /// One key for both remote artwork and imported cover files (file:// URLs load the same way).
    var artworkKey: String? { localCoverURL?.absoluteString ?? artworkURLString }
}

struct CatalogArtist: Identifiable, Hashable {
    let id: Int
    let name: String
    let genre: String?
}

struct CatalogAlbum: Identifiable, Hashable {
    let id: Int
    let name: String
    let artistName: String
    let artistId: Int?
    let artworkURL: String?
    let releaseDate: String?
    let trackCount: Int
    let genre: String?
    let kind: String          // Album / EP / Single
    let isExplicit: Bool

    var year: String? { releaseDate.map { String($0.prefix(4)) } }
}

struct CatalogResults {
    var songs: [Track] = []
    var albums: [CatalogAlbum] = []
    var artists: [CatalogArtist] = []
    var isEmpty: Bool { songs.isEmpty && albums.isEmpty && artists.isEmpty }
}

struct TrackGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let artworkKey: String?
    let tracks: [Track]
    let isArtist: Bool
}

enum BrowsePriority: String, CaseIterable {
    case songs = "Songs"
    case artists = "Artists"
    case albums = "Albums"
}

struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    let time: Double
    let text: String
}

enum VisualizerMode: String, CaseIterable {
    case sleeve = "Sleeve"
    case vinyl = "Vinyl"
    case cassette = "Cassette"

    func shifted(by step: Int) -> VisualizerMode {
        let all = VisualizerMode.allCases
        let idx = all.firstIndex(of: self) ?? 0
        return all[(idx + step + all.count) % all.count]
    }
}

struct Storefront: Hashable {
    let code: String
    let name: String
    static let all: [Storefront] = [
        Storefront(code: "us", name: "United States"),
        Storefront(code: "sa", name: "Saudi Arabia"),
        Storefront(code: "ae", name: "United Arab Emirates"),
        Storefront(code: "eg", name: "Egypt"),
        Storefront(code: "gb", name: "United Kingdom"),
        Storefront(code: "jp", name: "Japan"),
        Storefront(code: "kr", name: "South Korea")
    ]
}

enum Route: Hashable {
    case album(CatalogAlbum)
    case artist(CatalogArtist)
    case group(TrackGroup)
}

// MARK: - API DTOs
struct ITunesResponse: Decodable {
    let results: [ITunesItem]
}

struct ITunesItem: Decodable {
    let wrapperType: String?
    let kind: String?
    let trackId: Int?
    let artistId: Int?
    let collectionId: Int?
    let trackName: String?
    let artistName: String?
    let collectionName: String?
    let previewUrl: String?
    let artworkUrl100: String?
    let trackTimeMillis: Double?
    let releaseDate: String?
    let primaryGenreName: String?
    let trackNumber: Int?
    let discNumber: Int?
    let trackExplicitness: String?
    let collectionExplicitness: String?
    let trackCount: Int?
}

struct RSSFeed: Decodable {
    let feed: Feed
    struct Feed: Decodable { let results: [Item] }
    struct Item: Decodable {
        let id: String
        let name: String
        let artistName: String?
        let artistId: String?
        let artworkUrl100: String?
        let releaseDate: String?
    }
}

struct LRCLibEntry: Decodable {
    let syncedLyrics: String?
    let plainLyrics: String?
    let duration: Double?
}

// MARK: - Image Cache & Artwork Colors
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() { cache.countLimit = 300 }

    func cached(_ key: String) -> UIImage? { cache.object(forKey: key as NSString) }

    func image(for key: String) async -> UIImage? {
        if let hit = cached(key) { return hit }
        guard let url = URL(string: key) else { return nil }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let decoded = UIImage(data: data) else { return nil }
            let prepared = await decoded.byPreparingForDisplay() ?? decoded
            cache.setObject(prepared, forKey: key as NSString)
            return prepared
        } catch {
            return nil
        }
    }
}

actor ArtCache {
    static let shared = ArtCache()
    private var store: [String: String] = [:]
    func get(_ key: String) -> String? { store[key] }
    func set(_ key: String, _ value: String) { store[key] = value }
}

enum Palette {
    private static let context = CIContext(options: [.workingColorSpace: NSNull()])

    /// Average artwork color, pushed into a saturated-but-dark range so white text stays readable.
    static func tint(for key: String?) async -> Color? {
        guard let key, let image = await ImageCache.shared.image(for: key) else { return nil }
        return tint(from: image)
    }

    static func tint(from image: UIImage) -> Color {
        guard let ci = CIImage(image: image),
              let filter = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent)]),
              let output = filter.outputImage else { return Theme.purpleDeep }
        var px = [UInt8](repeating: 0, count: 4)
        context.render(output, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        let avg = UIColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        avg.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        if s < 0.1 { return Color(hue: 0.75, saturation: 0.35, brightness: 0.32) }
        return Color(hue: Double(h),
                     saturation: Double(min(max(s * 1.25, 0.45), 0.9)),
                     brightness: Double(min(max(b * 0.9, 0.32), 0.55)))
    }
}

// MARK: - Apple Catalog (search, artists, albums, charts)
enum CatalogAPI {
    static func artURL(_ s: String?, size: Int = 800) -> String? {
        s?.replacingOccurrences(of: "100x100bb", with: "\(size)x\(size)bb")
    }

    static func get<T: Decodable>(_ url: URL, as type: T.Type) async -> T? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("MusiQ/2.0 (iOS personal player)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            return nil
        }
    }

    static func itunes(_ endpoint: String, _ params: [String: String]) async -> [ITunesItem] {
        var comps = URLComponents(string: "https://itunes.apple.com/\(endpoint)")
        comps?.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps?.url else { return [] }
        return await get(url, as: ITunesResponse.self)?.results ?? []
    }

    static func cleanCollection(_ name: String) -> (name: String, kind: String) {
        if name.hasSuffix(" - Single") { return (String(name.dropLast(9)), "Single") }
        if name.hasSuffix(" - EP") { return (String(name.dropLast(5)), "EP") }
        return (name, "Album")
    }

    static func track(from i: ITunesItem) -> Track? {
        guard let tid = i.trackId, let name = i.trackName else { return nil }
        if let kind = i.kind, kind != "song" { return nil }
        return Track(
            id: "cat_\(tid)",
            title: name,
            artist: i.artistName ?? "Unknown Artist",
            album: cleanCollection(i.collectionName ?? "Single").name,
            duration: (i.trackTimeMillis ?? 0) / 1000.0,
            source: .catalog,
            videoId: nil,
            streamURLString: i.previewUrl,
            localFileName: nil,
            artworkURLString: artURL(i.artworkUrl100),
            localCoverFileName: nil,
            dateAdded: Date(),
            artistId: i.artistId,
            collectionId: i.collectionId,
            releaseYear: i.releaseDate.map { String($0.prefix(4)) },
            genre: i.primaryGenreName,
            trackNumber: i.trackNumber,
            isExplicit: i.trackExplicitness == "explicit"
        )
    }

    static func album(from i: ITunesItem) -> CatalogAlbum? {
        guard let id = i.collectionId, let raw = i.collectionName else { return nil }
        let cleaned = cleanCollection(raw)
        return CatalogAlbum(
            id: id,
            name: cleaned.name,
            artistName: i.artistName ?? "Unknown Artist",
            artistId: i.artistId,
            artworkURL: artURL(i.artworkUrl100),
            releaseDate: i.releaseDate,
            trackCount: i.trackCount ?? 0,
            genre: i.primaryGenreName,
            kind: cleaned.kind,
            isExplicit: i.collectionExplicitness == "explicit"
        )
    }

    static func artist(from i: ITunesItem) -> CatalogArtist? {
        guard let id = i.artistId, let name = i.artistName else { return nil }
        return CatalogArtist(id: id, name: name, genre: i.primaryGenreName)
    }

    /// Drops clean/explicit duplicates of the same song.
    static func dedupe(_ tracks: [Track]) -> [Track] {
        var seen = Set<String>()
        return tracks.filter { seen.insert("\($0.title.lowercased())|\($0.artist.lowercased())").inserted }
    }

    static func search(_ term: String, country: String) async -> CatalogResults {
        async let songs = itunes("search", ["term": term, "media": "music", "entity": "song", "limit": "40", "country": country])
        async let albums = itunes("search", ["term": term, "media": "music", "entity": "album", "limit": "20", "country": country])
        async let artists = itunes("search", ["term": term, "media": "music", "entity": "musicArtist", "limit": "10", "country": country])
        let (s, al, ar) = await (songs, albums, artists)
        return CatalogResults(
            songs: dedupe(s.compactMap { track(from: $0) }),
            albums: al.compactMap { album(from: $0) },
            artists: ar.compactMap { artist(from: $0) }
        )
    }

    static func albumTracks(_ id: Int, country: String) async -> [Track] {
        let items = await itunes("lookup", ["id": String(id), "entity": "song", "country": country])
        return items
            .filter { $0.wrapperType == "track" }
            .sorted { ($0.discNumber ?? 1, $0.trackNumber ?? 0) < ($1.discNumber ?? 1, $1.trackNumber ?? 0) }
            .compactMap { track(from: $0) }
    }

    static func artistDetail(_ id: Int, country: String) async -> (top: [Track], albums: [CatalogAlbum]) {
        async let songs = itunes("lookup", ["id": String(id), "entity": "song", "limit": "25", "country": country])
        async let albums = itunes("lookup", ["id": String(id), "entity": "album", "limit": "100", "country": country])
        let (s, a) = await (songs, albums)
        let top = dedupe(s.filter { $0.wrapperType == "track" }.compactMap { track(from: $0) })
        var seen = Set<String>()
        let albs = a.filter { $0.wrapperType == "collection" }
            .compactMap { album(from: $0) }
            .sorted { ($0.releaseDate ?? "") > ($1.releaseDate ?? "") }
            .filter { seen.insert($0.name.lowercased()).inserted }
        return (Array(top.prefix(10)), albs)
    }

    /// The catalog has no artist photos, so artists borrow their newest album cover.
    static func artistArtwork(_ id: Int, country: String) async -> String? {
        let key = "artist_\(id)"
        if let hit = await ArtCache.shared.get(key) { return hit }
        let items = await itunes("lookup", ["id": String(id), "entity": "album", "limit": "1", "country": country])
        guard let art = artURL(items.first(where: { $0.wrapperType == "collection" })?.artworkUrl100) else { return nil }
        await ArtCache.shared.set(key, art)
        return art
    }

    static func termArtwork(_ term: String, country: String) async -> String? {
        let key = "term_\(term.lowercased())"
        if let hit = await ArtCache.shared.get(key) { return hit }
        let items = await itunes("search", ["term": term, "media": "music", "entity": "album", "limit": "1", "country": country])
        guard let art = artURL(items.first?.artworkUrl100) else { return nil }
        await ArtCache.shared.set(key, art)
        return art
    }

    static func topSongs(country: String) async -> [Track] {
        guard let url = URL(string: "https://rss.applemarketingtools.com/api/v2/\(country)/music/most-played/25/songs.json"),
              let feed = await get(url, as: RSSFeed.self) else { return [] }
        let ids = feed.feed.results.map(\.id)
        guard !ids.isEmpty else { return [] }
        // One lookup call fills in duration, album, preview and explicit flags for the whole chart.
        let items = await itunes("lookup", ["id": ids.joined(separator: ","), "country": country])
        var byId: [String: Track] = [:]
        for item in items {
            if let tid = item.trackId, let t = track(from: item) { byId[String(tid)] = t }
        }
        return ids.compactMap { byId[$0] }
    }

    static func topAlbums(country: String) async -> [CatalogAlbum] {
        guard let url = URL(string: "https://rss.applemarketingtools.com/api/v2/\(country)/music/most-played/25/albums.json"),
              let feed = await get(url, as: RSSFeed.self) else { return [] }
        return feed.feed.results.compactMap { item in
            guard let id = Int(item.id) else { return nil }
            let cleaned = cleanCollection(item.name)
            return CatalogAlbum(
                id: id,
                name: cleaned.name,
                artistName: item.artistName ?? "Unknown Artist",
                artistId: item.artistId.flatMap { Int($0) },
                artworkURL: artURL(item.artworkUrl100),
                releaseDate: item.releaseDate,
                trackCount: 0,
                genre: nil,
                kind: cleaned.kind,
                isExplicit: false
            )
        }
    }
}

// MARK: - Text Matching Helpers
enum TextMatch {
    static func cleanTitle(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s*[\(\[].*?[\)\]]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func primaryArtist(_ s: String) -> String {
        (s.components(separatedBy: CharacterSet(charactersIn: ",&")).first ?? s).trimmingCharacters(in: .whitespaces)
    }

    static func tokens(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Words that mark a different version of a song; penalized unless the user asked for them.
    static let unwantedVersions = ["live", "remix", "cover", "sped", "slowed", "nightcore", "karaoke", "instrumental",
                                   "acapella", "acoustic", "reverb", "8d", "mashup", "remastered", "demo"]
}

// MARK: - Keychain (Spotify tokens)
enum Keychain {
    private static func baseQuery(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "musiq.spotify",
         kSecAttrAccount as String: key]
    }

    static func set(_ value: String?, for key: String) {
        SecItemDelete(baseQuery(key) as CFDictionary)
        guard let value, let data = value.data(using: .utf8) else { return }
        var add = baseQuery(key)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Spotify DTOs
struct SpotifyTokenResponse: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Int
}

struct SpImage: Decodable { let url: String; let width: Int? }
struct SpArtist: Decodable { let id: String?; let name: String }
struct SpAlbum: Decodable { let id: String?; let name: String; let images: [SpImage]; let release_date: String? }

struct SpTrack: Decodable {
    let id: String?
    let uri: String
    let name: String
    let duration_ms: Double
    let explicit: Bool?
    let artists: [SpArtist]?
    let album: SpAlbum?
}

struct SpSearch: Decodable {
    let tracks: Page
    struct Page: Decodable { let items: [SpTrack] }
}

struct SpDevices: Decodable {
    let devices: [Device]
    struct Device: Decodable {
        let id: String?
        let is_active: Bool
        let is_restricted: Bool?
        let type: String
    }
}

struct SpPlayback: Decodable {
    let is_playing: Bool
    let progress_ms: Double?
    let shuffle_state: Bool?
    let repeat_state: String?
    let item: SpTrack?
}

struct SpProfile: Decodable {
    let display_name: String?
    let product: String?
}

enum SpotifyError: LocalizedError {
    case missingClientId
    case denied
    case tokenFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingClientId: return "Paste your Spotify Client ID first."
        case .denied: return "Spotify login was cancelled or denied."
        case .tokenFailed(let body): return "Spotify login failed: \(body.prefix(160))"
        }
    }
}

// MARK: - Spotify Login (OAuth PKCE, no client secret)
@MainActor
final class SpotifyAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = SpotifyAuth()
    static let redirectURI = "musiq://callback"
    static let clientIdKey = "musiq_spotify_client_id"
    private static let scopes = "user-read-playback-state user-modify-playback-state user-read-currently-playing"

    private var accessToken: String?
    private var refreshToken: String?
    private var expiry = Date.distantPast
    private var session: ASWebAuthenticationSession?
    private var refreshing: Task<String?, Never>?

    var clientId: String {
        (UserDefaults.standard.string(forKey: Self.clientIdKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isLoggedIn: Bool { refreshToken != nil }

    private override init() {
        super.init()
        accessToken = Keychain.get("access")
        refreshToken = Keychain.get("refresh")
        expiry = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "musiq_spotify_expiry"))
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }

    func login() async throws {
        let clientId = self.clientId
        guard !clientId.isEmpty else { throw SpotifyError.missingClientId }
        let verifier = Self.randomVerifier()
        let state = UUID().uuidString
        var comps = URLComponents(string: "https://accounts.spotify.com/authorize")
        comps?.queryItems = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: Self.challenge(for: verifier)),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "state", value: state)
        ]
        guard let authURL = comps?.url else { throw SpotifyError.denied }

        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: authURL, callbackURLScheme: "musiq") { url, error in
                if let url { cont.resume(returning: url) } else { cont.resume(throwing: error ?? SpotifyError.denied) }
            }
            s.presentationContextProvider = self
            self.session = s
            s.start()
        }
        session = nil

        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value else { throw SpotifyError.denied }
        try await exchange([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": clientId,
            "code_verifier": verifier
        ])
    }

    func logout() {
        accessToken = nil
        refreshToken = nil
        expiry = .distantPast
        Keychain.set(nil, for: "access")
        Keychain.set(nil, for: "refresh")
    }

    /// A non-expired access token, refreshing it when needed.
    func validToken() async -> String? {
        if let accessToken, Date() < expiry { return accessToken }
        guard let refreshToken else { return nil }
        if let refreshing { return await refreshing.value }
        let clientId = self.clientId
        let task = Task<String?, Never> {
            do {
                try await self.exchange(["grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": clientId])
                return self.accessToken
            } catch {
                return nil
            }
        }
        refreshing = task
        let token = await task.value
        refreshing = nil
        return token
    }

    private func exchange(_ form: [String: String]) async throws {
        guard let url = URL(string: "https://accounts.spotify.com/api/token") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formEncode(form).data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw SpotifyError.tokenFailed(String(data: data, encoding: .utf8) ?? "HTTP error")
        }
        let token = try JSONDecoder().decode(SpotifyTokenResponse.self, from: data)
        accessToken = token.access_token
        if let newRefresh = token.refresh_token { refreshToken = newRefresh }
        expiry = Date().addingTimeInterval(TimeInterval(max(token.expires_in - 60, 30)))
        Keychain.set(accessToken, for: "access")
        Keychain.set(refreshToken, for: "refresh")
        UserDefaults.standard.set(expiry.timeIntervalSince1970, forKey: "musiq_spotify_expiry")
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func formEncode(_ form: [String: String]) -> String {
        form.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value)"
        }.joined(separator: "&")
    }

    private static func randomVerifier() -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return String((0..<64).map { _ in chars.randomElement() ?? "a" })
    }

    private static func challenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Spotify Web API
struct SpResponse {
    let data: Data
    let status: Int
    var ok: Bool { (200...204).contains(status) }
}

@MainActor
enum SpotifyAPI {
    static func request(_ method: String, _ path: String, query: [String: String] = [:], body: [String: Any]? = nil) async -> SpResponse? {
        guard let token = await SpotifyAuth.shared.validToken() else { return nil }
        var comps = URLComponents(string: "https://api.spotify.com/v1\(path)")
        if !query.isEmpty { comps?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if method != "GET" {
            req.httpBody = Data()
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            return SpResponse(data: data, status: (resp as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            return nil
        }
    }

    /// Fire-and-check player command; returns the HTTP status (nil = no network / not logged in).
    @discardableResult
    static func command(_ method: String, _ path: String, query: [String: String] = [:]) async -> Int? {
        await request(method, path, query: query)?.status
    }

    static func profile() async -> SpProfile? {
        guard let r = await request("GET", "/me"), r.ok else { return nil }
        return try? JSONDecoder().decode(SpProfile.self, from: r.data)
    }

    static func playbackState() async -> SpPlayback? {
        guard let r = await request("GET", "/me/player"), r.status == 200 else { return nil }
        return try? JSONDecoder().decode(SpPlayback.self, from: r.data)
    }

    /// Active device first, then this phone, then anything controllable.
    static func pickDevice() async -> String? {
        guard let r = await request("GET", "/me/player/devices"), r.ok,
              let list = try? JSONDecoder().decode(SpDevices.self, from: r.data) else { return nil }
        let usable = list.devices.filter { $0.id != nil && $0.is_restricted != true }
        return (usable.first { $0.is_active } ?? usable.first { $0.type == "Smartphone" } ?? usable.first)?.id
    }

    static func play(uris: [String], offset: Int, deviceId: String) async -> Int? {
        await request("PUT", "/me/player/play", query: ["device_id": deviceId],
                      body: ["uris": uris, "offset": ["position": offset], "position_ms": 0])?.status
    }

    static func track(from s: SpTrack) -> Track {
        let art = s.album?.images.max(by: { ($0.width ?? 0) < ($1.width ?? 0) })?.url
        return Track(
            id: "sp_\(s.id ?? s.uri)",
            title: s.name,
            artist: (s.artists ?? []).map(\.name).joined(separator: ", "),
            album: s.album?.name ?? "Single",
            duration: s.duration_ms / 1000,
            source: .catalog,
            videoId: nil,
            streamURLString: nil,
            localFileName: nil,
            artworkURLString: art,
            localCoverFileName: nil,
            dateAdded: Date(),
            releaseYear: s.album?.release_date.map { String($0.prefix(4)) },
            isExplicit: s.explicit,
            spotifyURI: s.uri
        )
    }

    /// Finds the Spotify version of a catalog/library song: exact field search first, then free text.
    static func findURI(for t: Track, excluding: Set<String>) async -> String? {
        let title = TextMatch.cleanTitle(t.title)
        let artist = TextMatch.primaryArtist(t.artist)
        for q in ["track:\(title) artist:\(artist)", "\(title) \(artist)"] {
            guard let r = await request("GET", "/search", query: ["q": q, "type": "track", "limit": "10", "market": "from_token"]),
                  r.ok,
                  let found = try? JSONDecoder().decode(SpSearch.self, from: r.data) else { continue }
            let candidates = found.tracks.items.filter { !excluding.contains($0.uri) }
            if let best = candidates.max(by: { score($0, for: t) < score($1, for: t) }), score(best, for: t) >= 40 {
                return best.uri
            }
        }
        return nil
    }

    static func score(_ c: SpTrack, for t: Track) -> Double {
        let artistNames = (c.artists ?? []).map(\.name).joined(separator: " ")
        let candidateWords = Set(TextMatch.tokens(c.name + " " + artistNames))
        let candidateTitle = Set(TextMatch.tokens(c.name))
        let wantedTitle = TextMatch.tokens(TextMatch.cleanTitle(t.title))
        let wantedArtist = TextMatch.tokens(TextMatch.primaryArtist(t.artist))
        let requested = Set(TextMatch.tokens(t.title))
        var s = 0.0
        if !wantedTitle.isEmpty {
            s += Double(wantedTitle.filter { candidateWords.contains($0) }.count) / Double(wantedTitle.count) * 45
        }
        if !wantedArtist.isEmpty {
            s += Double(wantedArtist.filter { candidateWords.contains($0) }.count) / Double(wantedArtist.count) * 35
        }
        for p in TextMatch.unwantedVersions where candidateTitle.contains(p) && !requested.contains(p) { s -= 25 }
        if t.duration > 1 { s -= min(abs(c.duration_ms / 1000 - t.duration), 60) * 0.4 }
        return s
    }
}

// MARK: - Lyrics (LRCLIB)
enum LyricsAPI {
    static func fetch(title: String, artist: String, duration: Double) async -> [LyricLine] {
        let clean = TextMatch.cleanTitle(title)

        var get = URLComponents(string: "https://lrclib.net/api/get")
        var items = [URLQueryItem(name: "artist_name", value: artist), URLQueryItem(name: "track_name", value: clean)]
        if duration > 1 { items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
        get?.queryItems = items
        if let url = get?.url, let entry = await CatalogAPI.get(url, as: LRCLibEntry.self) {
            let lines = parse(entry)
            if !lines.isEmpty { return lines }
        }

        // Fallback: fuzzy search, prefer synced lyrics with the closest duration.
        var search = URLComponents(string: "https://lrclib.net/api/search")
        search?.queryItems = [URLQueryItem(name: "track_name", value: clean),
                              URLQueryItem(name: "artist_name", value: TextMatch.primaryArtist(artist))]
        guard let url = search?.url, let list = await CatalogAPI.get(url, as: [LRCLibEntry].self) else { return [] }
        let ranked = list.sorted { a, b in
            let aSynced = a.syncedLyrics != nil, bSynced = b.syncedLyrics != nil
            if aSynced != bSynced { return aSynced }
            return abs((a.duration ?? 0) - duration) < abs((b.duration ?? 0) - duration)
        }
        for entry in ranked {
            let lines = parse(entry)
            if !lines.isEmpty { return lines }
        }
        return []
    }

    static func parse(_ entry: LRCLibEntry) -> [LyricLine] {
        if let synced = entry.syncedLyrics, !synced.isEmpty { return parseLRC(synced) }
        if let plain = entry.plainLyrics {
            return plain.components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { LyricLine(time: 0, text: $0) }
        }
        return []
    }

    static func parseLRC(_ lrc: String) -> [LyricLine] {
        var result: [LyricLine] = []
        let regex = try? NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\](.*)"#)
        for line in lrc.components(separatedBy: .newlines) {
            let ns = line as NSString
            guard let match = regex?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            let m = Double(ns.substring(with: match.range(at: 1))) ?? 0
            let s = Double(ns.substring(with: match.range(at: 2))) ?? 0
            let text = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
            result.append(LyricLine(time: m * 60 + s, text: text.isEmpty ? "♪" : text))
        }
        // Collapse runs of instrumental markers.
        return result.enumerated().filter { idx, line in
            !(line.text == "♪" && idx > 0 && result[idx - 1].text == "♪")
        }.map { $0.element }
    }
}

// MARK: - Core Engine
@MainActor
final class MusiQEngine: ObservableObject {
    enum Backend { case none, local, spotify }

    // Library
    @Published var libraryTracks: [Track] = []
    @Published var recentlyPlayed: [Track] = []

    // Search
    @Published var results = CatalogResults()
    @Published var isSearching = false
    @Published var recentSearches: [String] = []

    // Home
    @Published var chartSongs: [Track] = []
    @Published var chartAlbums: [CatalogAlbum] = []
    @Published var isLoadingCharts = false

    // Playback
    @Published var queue: [Track] = []
    @Published var currentTrack: Track?
    @Published var playingFrom: String?
    @Published var isPlaying = false
    @Published var isBuffering = false
    @Published var statusText: String?
    @Published var currentTime: Double = 0
    @Published var duration: Double = 1
    @Published var isShuffle = false
    @Published var isRepeat = false
    @Published private(set) var backend: Backend = .none
    @Published var nowPlayingTint: Color = Theme.purpleDeep
    @Published var visualizerMode: VisualizerMode = .vinyl {
        didSet { UserDefaults.standard.set(visualizerMode.rawValue, forKey: "musiq_visualizer") }
    }

    // A-B Loop
    @Published var loopA: Double?
    @Published var loopB: Double?

    // Lyrics
    @Published var lyrics: [LyricLine] = []
    @Published var isLoadingLyrics = false

    // Spotify account
    @Published var spotifyClientId: String = "" {
        didSet { UserDefaults.standard.set(spotifyClientId.trimmingCharacters(in: .whitespacesAndNewlines), forKey: SpotifyAuth.clientIdKey) }
    }
    @Published private(set) var spotifyConnected = false
    @Published private(set) var spotifyUser: String?
    @Published private(set) var spotifyIsPremium = false
    @Published private(set) var isConnectingSpotify = false

    // Settings & stats
    @Published var totalSecondsListened: Double = 0
    @Published var storefront: String = "us" {
        didSet {
            UserDefaults.standard.set(storefront, forKey: "musiq_storefront")
            chartsLoadedFor = nil
        }
    }
    @Published var toastMessage: String?

    private var avPlayer: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var playToken = UUID()
    private var history: [Track] = []
    private var uriCache: [String: String] = [:]
    private var rejectedURIs: [String: Set<String>] = [:]
    private var uriToTrack: [String: Track] = [:]
    private var currentSpotifyURI: String?
    private var ignoreSpotifyTrackUntil = Date.distantPast
    private var userQueuedCount = 0
    private var pollTask: Task<Void, Never>?
    private var searchToken = 0
    private var chartsLoadedFor: String?
    private var nowPlayingArtwork: UIImage?
    private var listenTicks = 0

    private var docsURL: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private var coversURL: URL { docsURL.appendingPathComponent("Covers", isDirectory: true) }
    private var tracksURL: URL { docsURL.appendingPathComponent("musiq_v4_tracks.json") }
    private var recentURL: URL { docsURL.appendingPathComponent("musiq_recent.json") }

    var progress: Double { min(max(currentTime / max(duration, 1), 0), 1) }

    var lyricsAreSynced: Bool { lyrics.contains { $0.time > 0 } }

    var activeLyricIndex: Int? {
        guard lyricsAreSynced else { return nil }
        return lyrics.lastIndex(where: { $0.time <= currentTime + 0.25 })
    }

    /// Spotify owns its own queue, so MusiQ's copy is display-only there.
    var queueIsEditable: Bool { backend != .spotify }

    init() {
        let d = UserDefaults.standard
        try? FileManager.default.createDirectory(at: coversURL, withIntermediateDirectories: true)
        if let sf = d.string(forKey: "musiq_storefront"), !sf.isEmpty { storefront = sf }
        if let raw = d.string(forKey: "musiq_visualizer"), let mode = VisualizerMode(rawValue: raw) { visualizerMode = mode }
        spotifyClientId = d.string(forKey: SpotifyAuth.clientIdKey) ?? ""
        totalSecondsListened = d.double(forKey: "musiq_total_seconds")
        recentSearches = d.stringArray(forKey: "musiq_recent_searches") ?? []
        uriCache = (d.dictionary(forKey: "musiq_spotify_uris") as? [String: String]) ?? [:]
        spotifyConnected = SpotifyAuth.shared.isLoggedIn
        configureRemoteCommands()
        loadLibrary()
        loadRecent()
        if spotifyConnected {
            Task { await refreshSpotifyProfile() }
        }
    }

    // Activated only for local playback, so opening MusiQ never pauses Spotify.
    private func activateAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            print("AudioSession error:", error)
        }
    }

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        center.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.togglePlayPause() }; return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.playNext() }; return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.playPrevious() }; return .success }
        center.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let ev = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: ev.positionTime) }
            return .success
        }
    }

    func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { toastMessage = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if toastMessage == text {
                withAnimation(.easeOut(duration: 0.2)) { toastMessage = nil }
            }
        }
    }

    // MARK: Spotify Account
    func connectSpotify() async {
        isConnectingSpotify = true
        defer { isConnectingSpotify = false }
        do {
            try await SpotifyAuth.shared.login()
            spotifyConnected = true
            await refreshSpotifyProfile()
            showToast(spotifyIsPremium ? "Spotify connected ✓" : "Connected — full playback needs Spotify Premium")
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return }
            showToast(error.localizedDescription)
        }
    }

    func disconnectSpotify() {
        SpotifyAuth.shared.logout()
        spotifyConnected = false
        spotifyUser = nil
        spotifyIsPremium = false
        if backend == .spotify {
            stopPolling()
            backend = .none
            isPlaying = false
        }
        showToast("Spotify disconnected")
    }

    private func refreshSpotifyProfile() async {
        guard let profile = await SpotifyAPI.profile() else { return }
        spotifyUser = profile.display_name
        spotifyIsPremium = profile.product == "premium"
    }

    /// Called when MusiQ comes to the foreground: pick up whatever Spotify is playing right now.
    func appBecameActive() {
        guard spotifyConnected, backend != .local else { return }
        Task {
            guard let state = await SpotifyAPI.playbackState(), state.item != nil else { return }
            if backend == .none {
                backend = .spotify
                currentSpotifyURI = nil
                if playingFrom == nil { playingFrom = "Spotify" }
            }
            if backend == .spotify { startPolling() }
        }
    }

    // MARK: Grouping (Artist & Album)
    func groupTracks(_ tracks: [Track], by priority: BrowsePriority) -> [TrackGroup] {
        switch priority {
        case .songs:
            return []
        case .artists:
            let grouped = Dictionary(grouping: tracks) { track in
                let trimmed = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "Unknown Artist" : trimmed
            }
            return grouped.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { artist in
                let items = grouped[artist] ?? []
                let albumCount = Set(items.map(\.album)).count
                return TrackGroup(
                    id: "artist_\(artist)",
                    name: artist,
                    subtitle: "\(items.count) \(items.count == 1 ? "song" : "songs") • \(albumCount) \(albumCount == 1 ? "album" : "albums")",
                    artworkKey: items.first?.artworkKey,
                    tracks: items,
                    isArtist: true
                )
            }
        case .albums:
            let grouped = Dictionary(grouping: tracks) { track in
                let trimmed = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "Singles & Other" : trimmed
            }
            return grouped.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { album in
                let items = (grouped[album] ?? []).sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
                let primaryArtist = items.first?.artist ?? "Various Artists"
                return TrackGroup(
                    id: "album_\(album)_\(primaryArtist)",
                    name: album,
                    subtitle: "\(primaryArtist) • \(items.count) \(items.count == 1 ? "track" : "tracks")",
                    artworkKey: items.first?.artworkKey,
                    tracks: items,
                    isArtist: false
                )
            }
        }
    }

    // MARK: Persistence
    func loadLibrary() {
        guard let data = try? Data(contentsOf: tracksURL),
              let decoded = try? JSONDecoder().decode([Track].self, from: data) else { return }
        libraryTracks = decoded.filter {
            $0.source != .local || ($0.localAudioURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
        }
    }

    func saveLibrary() {
        if let data = try? JSONEncoder().encode(libraryTracks) {
            try? data.write(to: tracksURL, options: .atomic)
        }
    }

    private func loadRecent() {
        guard let data = try? Data(contentsOf: recentURL),
              let decoded = try? JSONDecoder().decode([Track].self, from: data) else { return }
        recentlyPlayed = decoded
    }

    private func saveRecent() {
        if let data = try? JSONEncoder().encode(recentlyPlayed) {
            try? data.write(to: recentURL, options: .atomic)
        }
    }

    private func noteRecentlyPlayed(_ track: Track) {
        recentlyPlayed.removeAll { $0.id == track.id }
        recentlyPlayed.insert(track, at: 0)
        if recentlyPlayed.count > 30 { recentlyPlayed = Array(recentlyPlayed.prefix(30)) }
        saveRecent()
    }

    private func saveURICache() {
        UserDefaults.standard.set(uriCache, forKey: "musiq_spotify_uris")
    }

    func isSaved(_ track: Track) -> Bool {
        libraryTracks.contains(where: { $0.id == track.id })
    }

    func toggleSave(_ track: Track) {
        Haptics.light()
        if let idx = libraryTracks.firstIndex(where: { $0.id == track.id }) {
            let removed = libraryTracks.remove(at: idx)
            if let url = removed.localAudioURL { try? FileManager.default.removeItem(at: url) }
            showToast("Removed from Library")
        } else {
            var t = track
            t.dateAdded = Date()
            if t.spotifyURI == nil { t.spotifyURI = uriCache[t.id] }
            libraryTracks.insert(t, at: 0)
            showToast("Saved to Library")
        }
        saveLibrary()
    }

    func saveAll(_ tracks: [Track]) {
        let fresh = tracks.filter { !isSaved($0) }
        guard !fresh.isEmpty else { showToast("Already in your Library"); return }
        Haptics.success()
        for var t in fresh.reversed() {
            t.dateAdded = Date()
            libraryTracks.insert(t, at: 0)
        }
        saveLibrary()
        showToast("Saved \(fresh.count) \(fresh.count == 1 ? "song" : "songs")")
    }

    // MARK: Search
    func search(_ query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchToken += 1
        let token = searchToken
        guard !q.isEmpty else {
            results = CatalogResults()
            isSearching = false
            return
        }
        isSearching = true
        let found = await CatalogAPI.search(q, country: storefront)
        guard token == searchToken else { return }
        results = found
        isSearching = false
    }

    func rememberSearch(_ query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        recentSearches.removeAll { $0.caseInsensitiveCompare(q) == .orderedSame }
        recentSearches.insert(q, at: 0)
        recentSearches = Array(recentSearches.prefix(10))
        UserDefaults.standard.set(recentSearches, forKey: "musiq_recent_searches")
    }

    func clearRecentSearches() {
        recentSearches = []
        UserDefaults.standard.removeObject(forKey: "musiq_recent_searches")
    }

    func loadCharts(force: Bool = false) async {
        if !force, chartsLoadedFor == storefront, !chartSongs.isEmpty { return }
        let country = storefront
        isLoadingCharts = true
        async let songs = CatalogAPI.topSongs(country: country)
        async let albums = CatalogAPI.topAlbums(country: country)
        let (s, a) = await (songs, albums)
        isLoadingCharts = false
        guard country == storefront else { return }
        if !s.isEmpty { chartSongs = s }
        if !a.isEmpty { chartAlbums = a }
        chartsLoadedFor = country
    }

    func resetMatches() {
        uriCache = [:]
        rejectedURIs = [:]
        saveURICache()
        for i in libraryTracks.indices where libraryTracks[i].source != .local {
            libraryTracks[i].spotifyURI = nil
        }
        saveLibrary()
        showToast("Spotify matches reset")
    }

    // MARK: Local File Import
    func importLocalAudio(from sourceURL: URL) async {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }

        let safeName = "\(UUID().uuidString)_\(sourceURL.lastPathComponent)"
        let destination = docsURL.appendingPathComponent(safeName)

        do {
            try FileManager.default.copyItem(at: sourceURL, to: destination)
            let asset = AVURLAsset(url: destination)
            let secs = (try? await asset.load(.duration).seconds) ?? 0
            let metadata = (try? await asset.load(.commonMetadata)) ?? []

            var title = sourceURL.deletingPathExtension().lastPathComponent
            var artist = "Unknown Artist"
            var album = "Local Import"
            var coverName: String?

            for item in metadata {
                guard let key = item.commonKey else { continue }
                if key == .commonKeyTitle, let v = try? await item.load(.stringValue), !v.isEmpty { title = v }
                if key == .commonKeyArtist, let v = try? await item.load(.stringValue), !v.isEmpty { artist = v }
                if key == .commonKeyAlbumName, let v = try? await item.load(.stringValue), !v.isEmpty { album = v }
                if key == .commonKeyArtwork, let data = try? await item.load(.dataValue) {
                    let name = "\(UUID().uuidString).jpg"
                    try? data.write(to: coversURL.appendingPathComponent(name), options: .atomic)
                    coverName = name
                }
            }

            let track = Track(
                id: "local_\(UUID().uuidString)",
                title: title,
                artist: artist,
                album: album,
                duration: secs.isFinite ? secs : 0,
                source: .local,
                videoId: nil,
                streamURLString: nil,
                localFileName: safeName,
                artworkURLString: nil,
                localCoverFileName: coverName,
                dateAdded: Date()
            )
            libraryTracks.insert(track, at: 0)
            saveLibrary()
            showToast("Imported \(title)")
        } catch {
            print("Import error:", error)
        }
    }

    // MARK: Playback
    /// Plays `track`. With a `context` (album, chart, search results…) the songs after it play next.
    /// Imported files play in MusiQ; everything else plays through Spotify when connected.
    func play(_ track: Track, from context: [Track]? = nil, contextName: String? = nil) {
        var list = [track]
        if let context, let idx = context.firstIndex(where: { $0.id == track.id }) {
            list = Array(context[idx...])
            playingFrom = contextName
        }
        if let cur = currentTrack, cur.id != track.id {
            history.append(cur)
            if history.count > 50 { history.removeFirst() }
        }
        if track.source != .local && spotifyConnected {
            startSpotify(Array(list.filter { $0.source != .local }.prefix(30)))
        } else {
            queue = Array(list.dropFirst())
            startLocal(track)
        }
    }

    func playAll(_ tracks: [Track], shuffled: Bool = false, name: String? = nil) {
        guard !tracks.isEmpty else { return }
        isShuffle = false
        let ordered = shuffled ? tracks.shuffled() : tracks
        play(ordered[0], from: ordered, contextName: name)
    }

    /// Shared reset for any newly started song.
    @discardableResult
    private func beginTrack(_ track: Track) -> UUID {
        Haptics.light()
        let token = UUID()
        playToken = token
        avPlayer?.pause()
        cleanupObservers()
        avPlayer = nil
        loopA = nil
        loopB = nil
        nowPlayingArtwork = nil
        statusText = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { currentTrack = track }
        currentTime = 0
        duration = max(track.duration, 1)
        isPlaying = false
        trackDidChange(track)
        return token
    }

    private func trackDidChange(_ track: Track) {
        lyrics = []
        noteRecentlyPlayed(track)
        Task { await refreshArtwork(for: track) }
        Task { await fetchLyrics(for: track) }
    }

    private func startLocal(_ track: Track) {
        if backend == .spotify {
            stopPolling()
            Task { await SpotifyAPI.command("PUT", "/me/player/pause") }
        }
        beginTrack(track)
        backend = .local
        isBuffering = false

        let url: URL?
        if track.source == .local {
            url = track.localAudioURL
        } else {
            url = track.streamURLString.flatMap { URL(string: $0) }
            if url != nil { showToast("30s preview — connect Spotify in Settings for full songs") }
        }
        guard let url else {
            showToast(spotifyConnected ? "No audio for this track" : "Connect Spotify in Settings to play this")
            return
        }
        activateAudioSession()
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        avPlayer = player
        player.play()
        isPlaying = true
        attachObservers(to: player, item: item)
        updateNowPlaying()
    }

    private func startSpotify(_ list: [Track]) {
        guard let first = list.first else { return }
        let token = beginTrack(first)
        backend = .spotify
        stopPolling()
        deactivateAudioSession()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        queue = Array(list.dropFirst())
        userQueuedCount = 0
        isBuffering = true
        statusText = "Finding on Spotify…"

        Task {
            // Keeps this alive for a few seconds if Spotify has to be opened.
            let bgTask = UIApplication.shared.beginBackgroundTask(withName: "spotify-start")
            defer { UIApplication.shared.endBackgroundTask(bgTask) }

            let resolved = await resolveURIs(list)
            guard token == playToken else { return }
            guard let firstURI = resolved.first(where: { $0.0.id == first.id })?.1 else {
                isBuffering = false
                statusText = nil
                showToast("Couldn't find this song on Spotify")
                return
            }
            for (track, uri) in resolved {
                var t = track
                t.spotifyURI = uri
                uriToTrack[uri] = t
            }
            let uris = resolved.map { $0.1 }
            queue = resolved.filter { $0.0.id != first.id }.map { $0.0 }

            statusText = "Starting Spotify…"
            let started = await startOnDevice(uris: uris, offset: uris.firstIndex(of: firstURI) ?? 0)
            guard token == playToken else { return }
            isBuffering = false
            statusText = nil
            guard started else { return }
            currentSpotifyURI = firstURI
            ignoreSpotifyTrackUntil = Date().addingTimeInterval(2)
            isPlaying = true
            startPolling()
        }
    }

    /// Sends the songs to a Spotify device, launching the Spotify app first if none is available.
    private func startOnDevice(uris: [String], offset: Int) async -> Bool {
        var device = await SpotifyAPI.pickDevice()
        if device == nil {
            statusText = "Opening Spotify…"
            guard let url = URL(string: "spotify:"), await UIApplication.shared.open(url) else {
                showToast("Install the Spotify app to play full songs")
                return false
            }
            var attempts = 0
            while device == nil && attempts < 12 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                device = await SpotifyAPI.pickDevice()
                attempts += 1
            }
        }
        guard let device else {
            showToast("Spotify didn't respond — open it once, then tap play again")
            return false
        }
        switch await SpotifyAPI.play(uris: uris, offset: offset, deviceId: device) {
        case .some(200...204):
            return true
        case .some(403):
            showToast("Spotify Premium is required to play full songs")
        case .some(401):
            showToast("Spotify session expired — reconnect in Settings")
        default:
            showToast("Spotify couldn't start playback")
        }
        return false
    }

    /// Spotify URIs for `list`, in order; songs with no match are dropped. Results are cached.
    private func resolveURIs(_ list: [Track]) async -> [(Track, String)] {
        var found: [String: String] = [:]
        var missing: [Track] = []
        for t in list {
            if let uri = t.spotifyURI ?? uriCache[t.id], !(rejectedURIs[t.id]?.contains(uri) ?? false) {
                found[t.id] = uri
            } else {
                missing.append(t)
            }
        }

        let rejected = rejectedURIs
        await withTaskGroup(of: (String, String?).self) { group in
            var pending = ArraySlice(missing)
            for _ in 0..<min(8, pending.count) {
                let t = pending.removeFirst()
                group.addTask { (t.id, await SpotifyAPI.findURI(for: t, excluding: rejected[t.id] ?? [])) }
            }
            for await (id, uri) in group {
                if let uri { found[id] = uri }
                if !pending.isEmpty {
                    let t = pending.removeFirst()
                    group.addTask { (t.id, await SpotifyAPI.findURI(for: t, excluding: rejected[t.id] ?? [])) }
                }
            }
        }

        var libraryChanged = false
        for (id, uri) in found {
            uriCache[id] = uri
            if let i = libraryTracks.firstIndex(where: { $0.id == id }), libraryTracks[i].spotifyURI != uri {
                libraryTracks[i].spotifyURI = uri
                libraryChanged = true
            }
        }
        saveURICache()
        if libraryChanged { saveLibrary() }
        return list.compactMap { t in found[t.id].map { (t, $0) } }
    }

    /// The matcher picked the wrong version: forget it and try the next best Spotify result.
    func rematchCurrentAudio() {
        guard var track = currentTrack, track.source != .local, spotifyConnected else {
            showToast("Connect Spotify to re-match songs")
            return
        }
        if let bad = track.spotifyURI ?? uriCache[track.id] {
            rejectedURIs[track.id, default: []].insert(bad)
        }
        uriCache[track.id] = nil
        saveURICache()
        if let i = libraryTracks.firstIndex(where: { $0.id == track.id }) {
            libraryTracks[i].spotifyURI = nil
            saveLibrary()
        }
        track.spotifyURI = nil
        startSpotify([track] + queue.filter { $0.source != .local })
        showToast("Finding a better match…")
    }

    // MARK: Spotify state sync
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                if tick % 4 == 0 {
                    await self.pollSpotify()
                } else if self.isPlaying {
                    self.currentTime = min(self.currentTime + 0.25, self.duration)
                }
                if self.isPlaying { self.countListening(0.25) }
                tick += 1
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func pollSpotify() async {
        guard let state = await SpotifyAPI.playbackState(), backend == .spotify else { return }
        // Right after starting a song Spotify may still report the previous one.
        if let item = state.item, item.uri != currentSpotifyURI, Date() < ignoreSpotifyTrackUntil { return }

        isPlaying = state.is_playing
        currentTime = (state.progress_ms ?? 0) / 1000
        if let shuffle = state.shuffle_state { isShuffle = shuffle }
        if let repeatState = state.repeat_state { isRepeat = repeatState == "track" }
        guard let item = state.item else { return }
        if item.duration_ms > 0 { duration = item.duration_ms / 1000 }

        if item.uri != currentSpotifyURI {
            currentSpotifyURI = item.uri
            let track = uriToTrack[item.uri] ?? SpotifyAPI.track(from: item)
            if currentTrack?.id != track.id {
                if let cur = currentTrack {
                    history.append(cur)
                    if history.count > 50 { history.removeFirst() }
                }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { currentTrack = track }
                if let idx = queue.firstIndex(where: { $0.id == track.id }) {
                    queue.removeFirst(idx + 1)
                    userQueuedCount = max(0, userQueuedCount - (idx + 1))
                }
                loopA = nil
                loopB = nil
                trackDidChange(track)
            }
        }

        if let a = loopA, let b = loopB, currentTime >= b { seek(to: a) }
    }

    private func countListening(_ seconds: Double) {
        totalSecondsListened += seconds
        listenTicks += 1
        if listenTicks % 40 == 0 {
            UserDefaults.standard.set(totalSecondsListened, forKey: "musiq_total_seconds")
        }
    }

    private func refreshArtwork(for track: Track) async {
        let tint = await Palette.tint(for: track.artworkKey) ?? Theme.purpleDeep
        guard currentTrack?.id == track.id else { return }
        nowPlayingArtwork = track.artworkKey.flatMap { ImageCache.shared.cached($0) }
        withAnimation(.easeInOut(duration: 0.6)) { nowPlayingTint = tint }
        updateNowPlaying()
    }

    // MARK: Local playback observers
    private func attachObservers(to player: AVPlayer, item: AVPlayerItem) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let secs = time.seconds
                if secs.isFinite {
                    self.currentTime = secs
                    if self.isPlaying { self.countListening(0.25) }
                    if let a = self.loopA, let b = self.loopB, secs >= b {
                        self.seek(to: a)
                    }
                }
                if let dur = player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                    self.duration = dur
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isRepeat {
                    self.seek(to: 0)
                    self.resume()
                } else {
                    self.playNext()
                }
            }
        }

        statusObservation = item.observe(\.status) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = false
                self.showToast("Playback failed")
            }
        }
    }

    private func cleanupObservers() {
        if let timeObserver, let avPlayer { avPlayer.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
    }

    // MARK: Transport controls
    func togglePlayPause() { Haptics.medium(); isPlaying ? pause() : resume() }

    func pause() {
        isPlaying = false
        UserDefaults.standard.set(totalSecondsListened, forKey: "musiq_total_seconds")
        if backend == .spotify {
            Task { await SpotifyAPI.command("PUT", "/me/player/pause") }
        } else {
            avPlayer?.pause()
            updateNowPlaying()
        }
    }

    func resume() {
        switch backend {
        case .spotify:
            isPlaying = true
            Task {
                let status = await SpotifyAPI.command("PUT", "/me/player/play")
                // Spotify was closed: start the current song again on a fresh device.
                if !((200...204).contains(status ?? 0)), let track = currentTrack {
                    play(track, from: [track] + queue, contextName: playingFrom)
                }
            }
        case .local:
            if avPlayer == nil {
                if let currentTrack { startLocal(currentTrack) }
                return
            }
            avPlayer?.play()
            isPlaying = true
            updateNowPlaying()
        case .none:
            if let track = currentTrack { play(track, from: [track] + queue, contextName: playingFrom) }
        }
    }

    func seek(to time: Double) {
        currentTime = time
        if backend == .spotify {
            Task { await SpotifyAPI.command("PUT", "/me/player/seek", query: ["position_ms": String(Int(time * 1000))]) }
        } else {
            avPlayer?.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            updateNowPlaying()
        }
    }

    func toggleShuffle() {
        Haptics.light()
        isShuffle.toggle()
        if backend == .spotify {
            let state = isShuffle
            Task { await SpotifyAPI.command("PUT", "/me/player/shuffle", query: ["state": state ? "true" : "false"]) }
        }
    }

    func toggleRepeat() {
        Haptics.light()
        isRepeat.toggle()
        if backend == .spotify {
            let state = isRepeat
            Task { await SpotifyAPI.command("PUT", "/me/player/repeat", query: ["state": state ? "track" : "off"]) }
        }
    }

    func toggleABLoop() {
        Haptics.light()
        if loopA == nil {
            loopA = currentTime
            showToast("Loop A set at \(formatTime(currentTime))")
        } else if loopB == nil {
            if currentTime > (loopA ?? 0) + 1 {
                loopB = currentTime
                showToast("Looping A → B")
            } else {
                loopA = nil
                showToast("Loop cleared")
            }
        } else {
            loopA = nil
            loopB = nil
            showToast("Loop cleared")
        }
    }

    func addToQueue(_ track: Track, playNext: Bool = false) {
        Haptics.success()
        guard backend == .spotify, track.source != .local else {
            if playNext { queue.insert(track, at: 0) } else { queue.append(track) }
            showToast(playNext ? "Playing Next" : "Added to Queue")
            return
        }
        // Spotify plays queued songs (first in, first out) before the rest of the album/playlist.
        Task {
            guard let match = await resolveURIs([track]).first else {
                showToast("Couldn't find this song on Spotify")
                return
            }
            let status = await SpotifyAPI.command("POST", "/me/player/queue", query: ["uri": match.1])
            guard (200...204).contains(status ?? 0) else {
                showToast("Spotify couldn't queue that")
                return
            }
            var t = match.0
            t.spotifyURI = match.1
            uriToTrack[match.1] = t
            queue.insert(t, at: min(userQueuedCount, queue.count))
            userQueuedCount += 1
            showToast("Added to Spotify queue")
        }
    }

    func playNext() {
        if backend == .spotify {
            Haptics.light()
            Task {
                await SpotifyAPI.command("POST", "/me/player/next")
                try? await Task.sleep(nanoseconds: 400_000_000)
                await pollSpotify()
            }
            return
        }
        if !queue.isEmpty {
            let next = isShuffle ? queue.remove(at: Int.random(in: 0..<queue.count)) : queue.removeFirst()
            play(next)
            return
        }
        // Queue finished: keep going through the library.
        guard !libraryTracks.isEmpty else {
            pause()
            return
        }
        if isShuffle, let rand = libraryTracks.randomElement() { play(rand); return }
        if let cur = currentTrack, let idx = libraryTracks.firstIndex(where: { $0.id == cur.id }) {
            play(libraryTracks[(idx + 1) % libraryTracks.count])
        } else if let first = libraryTracks.first {
            playingFrom = "Your Library"
            play(first)
        }
    }

    func playPrevious() {
        if currentTime > 3 { seek(to: 0); return }
        if backend == .spotify {
            Haptics.light()
            Task {
                await SpotifyAPI.command("POST", "/me/player/previous")
                try? await Task.sleep(nanoseconds: 400_000_000)
                await pollSpotify()
            }
            return
        }
        guard let previous = history.popLast() else { seek(to: 0); return }
        if let cur = currentTrack { queue.insert(cur, at: 0) }
        play(previous)
        _ = history.popLast()  // play() pushed the song we just left; it is already back in the queue
    }

    // MARK: Lyrics
    func fetchLyrics(for track: Track) async {
        isLoadingLyrics = true
        let found = await LyricsAPI.fetch(title: track.title, artist: track.artist, duration: track.duration)
        guard currentTrack?.id == track.id else { return }
        lyrics = found
        isLoadingLyrics = false
    }

    func refetchLyrics() async {
        if let track = currentTrack { await fetchLyrics(for: track) }
    }

    // MARK: Now Playing (Lock Screen) — Spotify shows its own for Spotify playback
    private func updateNowPlaying() {
        guard backend == .local, let track = currentTrack else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let art = nowPlayingArtwork { info[MPMediaItemPropertyArtwork] = MusiQEngine.makeArtwork(art) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Built outside the main actor: MediaPlayer calls this handler on a background queue.
    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}

// MARK: - Shared Components
extension View {
    func tabLayer(_ active: Bool) -> some View {
        self.opacity(active ? 1 : 0)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
    }

    func musiqDestinations() -> some View {
        navigationDestination(for: Route.self) { route in
            switch route {
            case .album(let album): AlbumDetailView(album: album)
            case .artist(let artist): ArtistDetailView(artist: artist)
            case .group(let group): LibraryGroupView(group: group)
            }
        }
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

struct GradientPlaceholder: View {
    let seed: String

    var body: some View {
        let hue = Double(seed.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % 360 }) / 360
        LinearGradient(
            colors: [Color(hue: hue, saturation: 0.55, brightness: 0.45),
                     Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.6, brightness: 0.18)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .overlay(
            Image(systemName: "music.note")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white.opacity(0.5))
        )
    }
}

/// Cached remote (or file://) image that fills its frame.
struct RemoteImage: View {
    let key: String?
    let seed: String
    @State private var image: UIImage?

    init(key: String?, seed: String) {
        self.key = key
        self.seed = seed
        _image = State(initialValue: key.flatMap { ImageCache.shared.cached($0) })
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                GradientPlaceholder(seed: seed)
            }
        }
        .task(id: key) {
            guard let key else { image = nil; return }
            if let hit = ImageCache.shared.cached(key) { image = hit; return }
            let loaded = await ImageCache.shared.image(for: key)
            withAnimation(.easeOut(duration: 0.25)) { image = loaded }
        }
    }
}

/// Square artwork. Pass `size: nil` to fill the available width.
struct ArtworkView: View {
    let key: String?
    let seed: String
    let size: CGFloat?
    let radius: CGFloat

    init(track: Track, size: CGFloat? = nil, radius: CGFloat = 8) {
        self.key = track.artworkKey
        self.seed = track.album + track.artist
        self.size = size
        self.radius = radius
    }

    init(urlString: String?, seed: String, size: CGFloat? = nil, radius: CGFloat = 8) {
        self.key = urlString
        self.seed = seed
        self.size = size
        self.radius = radius
    }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .frame(width: size, height: size)
            .overlay(RemoteImage(key: key, seed: seed))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

struct ExplicitBadge: View {
    var body: some View {
        Text("E")
            .font(.system(size: 9, weight: .black))
            .foregroundStyle(.black)
            .frame(width: 14, height: 14)
            .background(Color.white.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
    }
}

struct Chip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .foregroundStyle(.white)
                .background(selected ? Theme.purple : Color.white.opacity(0.1), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct SectionHeader: View {
    let title: String
    var eyebrow: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let eyebrow {
                Text(eyebrow.uppercased())
                    .font(.system(size: 11, weight: .black))
                    .tracking(1.6)
                    .foregroundStyle(Theme.purpleBright)
            }
            Text(title).font(.system(size: 22, weight: .heavy))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
    }
}

struct Shelf<Content: View>: View {
    let title: String
    var eyebrow: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title, eyebrow: eyebrow)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) { content() }
                    .padding(.horizontal, 20)
            }
        }
    }
}

struct PlayButtons: View {
    let onShuffle: () -> Void
    let onPlay: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onShuffle) {
                Image(systemName: "shuffle")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
            .buttonStyle(PressableStyle())
            Button(action: onPlay) {
                Image(systemName: "play.fill")
                    .font(.system(size: 22, weight: .black))
                    .foregroundStyle(.white)
                    .offset(x: 2)
                    .frame(width: 56, height: 56)
                    .background(Theme.purple, in: Circle())
                    .shadow(color: Theme.purple.opacity(0.6), radius: 14, y: 6)
            }
            .buttonStyle(PressableStyle())
        }
    }
}

struct TrackMenuItems: View {
    @EnvironmentObject var engine: MusiQEngine
    let track: Track

    var body: some View {
        Button { engine.addToQueue(track, playNext: true) } label: { Label("Play Next", systemImage: "text.insert") }
        Button { engine.addToQueue(track) } label: { Label("Add to Queue", systemImage: "text.append") }
        Button { engine.toggleSave(track) } label: {
            engine.isSaved(track)
                ? Label("Remove from Library", systemImage: "heart.slash")
                : Label("Save to Library", systemImage: "heart")
        }
    }
}

struct TrackRow: View {
    @EnvironmentObject var engine: MusiQEngine
    let track: Track
    var index: Int? = nil
    var showArtwork: Bool = true
    var subtitle: String? = nil
    let onTap: () -> Void

    var body: some View {
        let isCurrent = engine.currentTrack?.id == track.id
        HStack(spacing: 12) {
            if let index {
                Text("\(index)")
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isCurrent ? Theme.purpleBright : Theme.textDim)
                    .frame(width: 26)
            }
            if showArtwork {
                ArtworkView(track: track, size: 50, radius: 6)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if isCurrent {
                        Image(systemName: "waveform")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Theme.purpleBright)
                            .symbolEffect(.variableColor.iterative, isActive: engine.isPlaying)
                    }
                    Text(track.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isCurrent ? Theme.purpleBright : .white)
                        .lineLimit(1)
                }
                HStack(spacing: 5) {
                    if track.isExplicit == true { ExplicitBadge() }
                    if engine.isSaved(track) {
                        Image(systemName: "heart.fill").font(.system(size: 9)).foregroundStyle(Theme.purpleBright)
                    }
                    Text(subtitle ?? "\(track.artist) • \(track.album)")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textDim)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Menu {
                TrackMenuItems(track: track)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 34, height: 40)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .contextMenu { TrackMenuItems(track: track) }
    }
}

struct AlbumCard: View {
    let album: CatalogAlbum
    var size: CGFloat? = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkView(urlString: album.artworkURL, seed: album.name, size: size, radius: 8)
            Text(album.name)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text([album.year, album.kind == "Album" ? album.artistName : album.kind].compactMap { $0 }.joined(separator: " • "))
                .font(.system(size: 12))
                .foregroundStyle(Theme.textDim)
                .lineLimit(1)
        }
        .frame(width: size)
    }
}

struct ArtistAvatar: View {
    @EnvironmentObject var engine: MusiQEngine
    let artist: CatalogArtist
    let size: CGFloat
    @State private var art: String?

    var body: some View {
        ArtworkView(urlString: art, seed: artist.name, size: size, radius: size / 2)
            .task(id: artist.id) {
                art = await CatalogAPI.artistArtwork(artist.id, country: engine.storefront)
            }
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    return String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
}

// MARK: - Root & Tab Bar
enum AppTab: String, CaseIterable {
    case home = "Home"
    case search = "Search"
    case library = "Library"

    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .library: return "square.stack.fill"
        }
    }
}

struct RootView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: AppTab = .home
    @State private var showPlayer = false
    @State private var showImporter = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.bg.ignoresSafeArea()

            // All tabs stay alive so each keeps its scroll position and navigation stack.
            ZStack {
                HomeView().tabLayer(tab == .home)
                SearchView().tabLayer(tab == .search)
                LibraryView(showImporter: $showImporter).tabLayer(tab == .library)
            }

            VStack(spacing: 0) {
                if let track = engine.currentTrack {
                    MiniPlayerBar(track: track) { showPlayer = true }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                MusiQTabBar(selection: $tab)
            }
            .background(alignment: .bottom) {
                LinearGradient(colors: [Theme.bg.opacity(0), Theme.bg.opacity(0.92), Theme.bg],
                               startPoint: .top, endPoint: .bottom)
                    .padding(.top, -40)
                    .ignoresSafeArea(edges: .bottom)
                    .allowsHitTesting(false)
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
        }
        .overlay(alignment: .top) {
            if let toast = engine.toastMessage {
                Text(toast)
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Theme.surfaceHigh, in: Capsule())
                    .overlay(Capsule().stroke(Theme.purple.opacity(0.6), lineWidth: 1))
                    .shadow(color: .black.opacity(0.6), radius: 10)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .fullScreenCover(isPresented: $showPlayer) {
            FullPlayerView().environmentObject(engine)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { engine.appBecameActive() }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true) { res in
            if case .success(let urls) = res {
                Task { for url in urls { await engine.importLocalAudio(from: url) } }
            }
        }
    }
}

struct MusiQTabBar: View {
    @Binding var selection: AppTab
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 6) {
            ForEach(AppTab.allCases, id: \.self) { tab in
                Button {
                    Haptics.light()
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { selection = tab }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.icon).font(.system(size: 19, weight: .semibold))
                        Text(tab.rawValue).font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(selection == tab ? Color.white : Color.white.opacity(0.45))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background {
                        if selection == tab {
                            Capsule()
                                .fill(Theme.purple.opacity(0.25))
                                .matchedGeometryEffect(id: "tab", in: ns)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }
}

struct MiniPlayerBar: View {
    @EnvironmentObject var engine: MusiQEngine
    let track: Track
    let onOpen: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ArtworkView(track: track, size: 44, radius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                    Text(engine.statusText ?? track.artist)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button { engine.toggleSave(track) } label: {
                    Image(systemName: engine.isSaved(track) ? "heart.fill" : "heart")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(engine.isSaved(track) ? Theme.purpleBright : .white)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                Group {
                    if engine.isBuffering {
                        ProgressView().tint(.white)
                    } else {
                        Button { engine.togglePlayPause() } label: {
                            Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 36, height: 36)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.2))
                    Capsule().fill(Color.white).frame(width: geo.size.width * engine.progress)
                }
            }
            .frame(height: 2)
            .padding(.horizontal, 12)
            .padding(.bottom, 3)
        }
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(LinearGradient(colors: [engine.nowPlayingTint, engine.nowPlayingTint.opacity(0.75)],
                                     startPoint: .leading, endPoint: .trailing))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.2)))
        }
        .shadow(color: .black.opacity(0.5), radius: 14, y: 6)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .gesture(
            DragGesture(minimumDistance: 20).onEnded { v in
                if v.translation.height < -30 { onOpen() }
                else if v.translation.width < -60 { engine.playNext() }
                else if v.translation.width > 60 { engine.playPrevious() }
            }
        )
    }
}

// MARK: - Home
struct HomeView: View {
    @EnvironmentObject var engine: MusiQEngine
    @State private var showSettings = false

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return "Good morning"
        case 12..<17: return "Good afternoon"
        case 17..<22: return "Good evening"
        default: return "Late night vibes"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 30) {
                    header
                    if !engine.spotifyConnected { connectBanner }
                    if !engine.recentlyPlayed.isEmpty { jumpBackIn }
                    topSongs
                    if !engine.chartAlbums.isEmpty { topAlbums }
                    yourArtists
                }
                .padding(.top, 8)
                .padding(.bottom, Theme.bottomInset)
            }
            .background {
                ZStack {
                    Theme.bg
                    LinearGradient(colors: [engine.nowPlayingTint.opacity(0.55), Theme.bg.opacity(0)],
                                   startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.4))
                }
                .ignoresSafeArea()
            }
            .toolbar(.hidden, for: .navigationBar)
            .refreshable { await engine.loadCharts(force: true) }
            .task(id: engine.storefront) { await engine.loadCharts() }
            .musiqDestinations()
            .sheet(isPresented: $showSettings) { SettingsView().environmentObject(engine) }
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("MUSIQ")
                    .font(.system(size: 11, weight: .black))
                    .tracking(3)
                    .foregroundStyle(Theme.purpleBright)
                Text(greeting).font(.system(size: 30, weight: .black))
            }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
    }

    private var connectBanner: some View {
        Button { showSettings = true } label: {
            HStack(spacing: 14) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 20, weight: .bold))
                    .frame(width: 44, height: 44)
                    .background(Color.white.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connect Spotify").font(.system(size: 16, weight: .heavy))
                    Text("Play full songs instead of 30-second previews")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.75))
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(14)
            .background(
                LinearGradient(colors: [Color(red: 0.11, green: 0.6, blue: 0.3), Theme.purple],
                               startPoint: .leading, endPoint: .trailing),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
        .buttonStyle(PressableStyle())
        .padding(.horizontal, 16)
    }

    private var jumpBackIn: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Jump back in")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(Array(engine.recentlyPlayed.prefix(6))) { track in
                    Button {
                        engine.play(track, from: engine.recentlyPlayed, contextName: "Recently Played")
                    } label: {
                        HStack(spacing: 10) {
                            ArtworkView(track: track, size: 56, radius: 0)
                            Text(track.title)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                        }
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(PressableStyle())
                    .contextMenu { TrackMenuItems(track: track) }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private var topSongs: some View {
        let region = Storefront.all.first { $0.code == engine.storefront }?.name ?? engine.storefront.uppercased()
        if engine.chartSongs.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "Top songs", eyebrow: region)
                HStack {
                    Spacer()
                    if engine.isLoadingCharts {
                        ProgressView().tint(Theme.purpleBright)
                    } else {
                        Button("Couldn't load charts — retry") { Task { await engine.loadCharts(force: true) } }
                            .font(.system(size: 14, weight: .semibold))
                    }
                    Spacer()
                }
                .frame(height: 160)
            }
        } else {
            Shelf(title: "Top songs", eyebrow: region) {
                ForEach(Array(engine.chartSongs.enumerated()), id: \.element.id) { idx, track in
                    Button {
                        engine.play(track, from: engine.chartSongs, contextName: "Top Songs • \(region)")
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            ArtworkView(track: track, size: 160, radius: 10)
                                .overlay(alignment: .bottomLeading) {
                                    Text("\(idx + 1)")
                                        .font(.system(size: 54, weight: .black))
                                        .foregroundStyle(.white)
                                        .shadow(color: .black.opacity(0.7), radius: 8)
                                        .padding(.leading, 8)
                                        .offset(y: 16)
                                }
                            Text(track.title)
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.top, 10)
                            Text(track.artist)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textDim)
                                .lineLimit(1)
                        }
                        .frame(width: 160)
                    }
                    .buttonStyle(PressableStyle())
                    .contextMenu { TrackMenuItems(track: track) }
                }
            }
        }
    }

    private var topAlbums: some View {
        Shelf(title: "Albums everyone's playing") {
            ForEach(engine.chartAlbums) { album in
                NavigationLink(value: Route.album(album)) {
                    AlbumCard(album: album, size: 150)
                }
                .buttonStyle(PressableStyle())
            }
        }
    }

    @ViewBuilder
    private var yourArtists: some View {
        let groups = Array(engine.groupTracks(engine.libraryTracks, by: .artists).prefix(12))
        if !groups.isEmpty {
            Shelf(title: "Your artists") {
                ForEach(groups) { group in
                    NavigationLink(value: Route.group(group)) {
                        VStack(spacing: 8) {
                            ArtworkView(urlString: group.artworkKey, seed: group.name, size: 110, radius: 55)
                            Text(group.name)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .frame(width: 110)
                    }
                    .buttonStyle(PressableStyle())
                }
            }
        }
    }
}

// MARK: - Search
enum SearchFilter: String, CaseIterable {
    case all = "All"
    case songs = "Songs"
    case artists = "Artists"
    case albums = "Albums"
}

struct SearchView: View {
    @EnvironmentObject var engine: MusiQEngine
    @State private var query = ""
    @State private var filter: SearchFilter = .all
    @FocusState private var focused: Bool

    private let browseArtists = ["Kanye West", "Drake", "Kendrick Lamar", "Travis Scott", "Frank Ocean", "The Weeknd", "Tyler, The Creator", "SZA"]

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchHeader
                ScrollView(showsIndicators: false) {
                    Group {
                        if trimmed.isEmpty { browse } else { resultsView }
                    }
                    .padding(.bottom, Theme.bottomInset)
                }
                .scrollDismissesKeyboard(.immediately)
            }
            .background(Theme.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .musiqDestinations()
            .task(id: query) {
                let q = query
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                await engine.search(q)
            }
        }
    }

    private var searchHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Search").font(.system(size: 30, weight: .black))
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(focused ? Theme.purpleBright : Theme.textDim)
                TextField("Songs, artists, albums", text: $query)
                    .font(.system(size: 16, weight: .medium))
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { engine.rememberSearch(query) }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textDim)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Theme.surfaceHigh, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(focused ? Theme.purpleBright.opacity(0.8) : Theme.border, lineWidth: 1.5)
            )
            .shadow(color: focused ? Theme.purple.opacity(0.35) : .clear, radius: 12)
            .animation(.easeOut(duration: 0.2), value: focused)

            if !trimmed.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(SearchFilter.allCases, id: \.self) { f in
                            Chip(title: f.rawValue, selected: filter == f) {
                                withAnimation(.easeOut(duration: 0.2)) { filter = f }
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    // Empty state: recent searches + artist tiles
    private var browse: some View {
        VStack(alignment: .leading, spacing: 24) {
            if !engine.recentSearches.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Recent searches").font(.system(size: 18, weight: .heavy))
                        Spacer()
                        Button("Clear") { engine.clearRecentSearches() }
                            .font(.system(size: 13, weight: .semibold))
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(engine.recentSearches, id: \.self) { term in
                                Chip(title: term, selected: false) { query = term }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("Browse artists").font(.system(size: 18, weight: .heavy)).padding(.horizontal, 20)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(browseArtists, id: \.self) { name in
                        BrowseTile(name: name) {
                            query = name
                            engine.rememberSearch(name)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.top, 6)
    }

    @ViewBuilder
    private var resultsView: some View {
        if engine.isSearching && engine.results.isEmpty {
            ProgressView().tint(Theme.purpleBright).padding(.top, 60)
        } else if engine.results.isEmpty {
            ContentUnavailableView.search(text: trimmed).padding(.top, 40)
        } else {
            switch filter {
            case .all: allResults
            case .songs: songList(engine.results.songs)
            case .artists: artistList
            case .albums: albumGrid
            }
        }
    }

    private var topArtist: CatalogArtist? {
        guard let first = engine.results.artists.first else { return nil }
        let q = trimmed.lowercased(), name = first.name.lowercased()
        return (name == q || name.hasPrefix(q) || q.hasPrefix(name)) ? first : nil
    }

    private var allResults: some View {
        VStack(alignment: .leading, spacing: 26) {
            topResult
            if !engine.results.songs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SectionHeader(title: "Songs")
                    songList(Array(engine.results.songs.prefix(5)))
                }
            }
            if !engine.results.artists.isEmpty {
                Shelf(title: "Artists") {
                    ForEach(engine.results.artists) { artist in
                        NavigationLink(value: Route.artist(artist)) {
                            VStack(spacing: 8) {
                                ArtistAvatar(artist: artist, size: 110)
                                Text(artist.name)
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            .frame(width: 110)
                        }
                        .buttonStyle(PressableStyle())
                    }
                }
            }
            if !engine.results.albums.isEmpty {
                Shelf(title: "Albums") {
                    ForEach(engine.results.albums) { album in
                        NavigationLink(value: Route.album(album)) { AlbumCard(album: album) }
                            .buttonStyle(PressableStyle())
                    }
                }
            }
        }
        .padding(.top, 6)
    }

    @ViewBuilder
    private var topResult: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Top result")
            Group {
                if let artist = topArtist {
                    NavigationLink(value: Route.artist(artist)) {
                        HStack(spacing: 16) {
                            ArtistAvatar(artist: artist, size: 92)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(artist.name).font(.system(size: 24, weight: .black)).foregroundStyle(.white).lineLimit(2)
                                Text(artist.genre.map { "Artist • \($0)" } ?? "Artist")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.textDim)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(16)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(PressableStyle())
                } else if let song = engine.results.songs.first {
                    Button {
                        engine.rememberSearch(query)
                        engine.play(song, from: engine.results.songs, contextName: "Search • \(trimmed)")
                    } label: {
                        HStack(spacing: 16) {
                            ArtworkView(track: song, size: 92, radius: 8)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(song.title).font(.system(size: 22, weight: .black)).foregroundStyle(.white).lineLimit(2)
                                Text("Song • \(song.artist)")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.textDim)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "play.fill")
                                .font(.system(size: 18, weight: .black))
                                .foregroundStyle(.white)
                                .frame(width: 46, height: 46)
                                .background(Theme.purple, in: Circle())
                        }
                        .padding(16)
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(PressableStyle())
                    .contextMenu { TrackMenuItems(track: song) }
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func songList(_ songs: [Track]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(songs) { track in
                TrackRow(track: track) {
                    engine.rememberSearch(query)
                    engine.play(track, from: engine.results.songs, contextName: "Search • \(trimmed)")
                }
            }
        }
    }

    private var artistList: some View {
        LazyVStack(spacing: 4) {
            ForEach(engine.results.artists) { artist in
                NavigationLink(value: Route.artist(artist)) {
                    HStack(spacing: 14) {
                        ArtistAvatar(artist: artist, size: 58)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(artist.name).font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                            Text(artist.genre ?? "Artist").font(.system(size: 13)).foregroundStyle(Theme.textDim)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.textDim)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var albumGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 18) {
            ForEach(engine.results.albums) { album in
                NavigationLink(value: Route.album(album)) { AlbumCard(album: album, size: nil) }
                    .buttonStyle(PressableStyle())
            }
        }
        .padding(.horizontal, 20)
    }
}

struct BrowseTile: View {
    @EnvironmentObject var engine: MusiQEngine
    let name: String
    let action: () -> Void
    @State private var art: String?

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topLeading) {
                GradientPlaceholder(seed: name + "tile").overlay(Color.black.opacity(0.1))
                ArtworkView(urlString: art, seed: name, size: 70, radius: 6)
                    .rotationEffect(.degrees(22))
                    .shadow(color: .black.opacity(0.5), radius: 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .offset(x: 14, y: 8)
                Text(name)
                    .font(.system(size: 16, weight: .black))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(12)
            }
            .frame(height: 100)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .task { art = await CatalogAPI.termArtwork(name, country: engine.storefront) }
    }
}

// MARK: - Album Page
struct AlbumDetailView: View {
    @EnvironmentObject var engine: MusiQEngine
    let album: CatalogAlbum
    @State private var tracks: [Track] = []
    @State private var loading = true
    @State private var tint: Color = Theme.purpleDeep

    private var meta: String {
        var parts = [album.kind]
        if let year = album.year { parts.append(year) }
        if !tracks.isEmpty {
            parts.append("\(tracks.count) \(tracks.count == 1 ? "song" : "songs")")
            let minutes = Int(tracks.reduce(0) { $0 + $1.duration } / 60)
            if minutes > 0 { parts.append("\(minutes) min") }
        }
        return parts.joined(separator: " • ")
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                VStack(spacing: 16) {
                    ArtworkView(urlString: album.artworkURL, seed: album.name, size: 250, radius: 8)
                        .shadow(color: .black.opacity(0.55), radius: 24, y: 14)
                    VStack(spacing: 6) {
                        Text(album.name)
                            .font(.system(size: 24, weight: .black))
                            .multilineTextAlignment(.center)
                        if let artistId = album.artistId {
                            NavigationLink(value: Route.artist(CatalogArtist(id: artistId, name: album.artistName, genre: album.genre))) {
                                Text(album.artistName).font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(album.artistName).font(.system(size: 15, weight: .bold))
                        }
                        Text(meta).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.textDim)
                    }
                    .padding(.horizontal, 24)

                    HStack {
                        Button { engine.saveAll(tracks) } label: {
                            Image(systemName: (!tracks.isEmpty && tracks.allSatisfy({ engine.isSaved($0) })) ? "heart.fill" : "heart")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(Theme.purpleBright)
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        PlayButtons(
                            onShuffle: { engine.playAll(tracks, shuffled: true, name: album.name) },
                            onPlay: { engine.playAll(tracks, name: album.name) }
                        )
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.top, 12)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(colors: [tint, Theme.bg], startPoint: .top, endPoint: .bottom)
                        .padding(.top, -400)
                )

                if loading {
                    ProgressView().tint(Theme.purpleBright).padding(.top, 40)
                } else if tracks.isEmpty {
                    Text("Couldn't load this album's songs.").foregroundStyle(Theme.textDim).padding(.top, 40)
                }
                LazyVStack(spacing: 0) {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, track in
                        TrackRow(track: track, index: track.trackNumber ?? idx + 1, showArtwork: false, subtitle: track.artist) {
                            engine.play(track, from: tracks, contextName: album.name)
                        }
                    }
                }
            }
            .padding(.bottom, Theme.bottomInset)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .task {
            async let loaded = CatalogAPI.albumTracks(album.id, country: engine.storefront)
            async let color = Palette.tint(for: album.artworkURL)
            let (t, c) = await (loaded, color)
            tracks = t
            loading = false
            if let c { withAnimation(.easeOut(duration: 0.5)) { tint = c } }
        }
    }
}

// MARK: - Artist Page
struct ArtistDetailView: View {
    @EnvironmentObject var engine: MusiQEngine
    let artist: CatalogArtist
    @State private var top: [Track] = []
    @State private var albums: [CatalogAlbum] = []
    @State private var heroArt: String?
    @State private var loading = true
    @State private var showAllTop = false

    private var fullAlbums: [CatalogAlbum] { albums.filter { $0.kind == "Album" } }
    private var singles: [CatalogAlbum] { albums.filter { $0.kind != "Album" } }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 26) {
                hero

                if loading {
                    ProgressView().tint(Theme.purpleBright).frame(maxWidth: .infinity)
                }

                if !top.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        SectionHeader(title: "Popular")
                        LazyVStack(spacing: 0) {
                            ForEach(Array(top.prefix(showAllTop ? 10 : 5).enumerated()), id: \.element.id) { idx, track in
                                TrackRow(track: track, index: idx + 1, subtitle: track.album) {
                                    engine.play(track, from: top, contextName: artist.name)
                                }
                            }
                        }
                        if top.count > 5 {
                            Button(showAllTop ? "Show less" : "See more") {
                                withAnimation(.easeOut(duration: 0.25)) { showAllTop.toggle() }
                            }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Theme.textDim)
                            .padding(.horizontal, 20)
                        }
                    }
                }

                if !fullAlbums.isEmpty {
                    Shelf(title: "Albums") {
                        ForEach(fullAlbums) { album in
                            NavigationLink(value: Route.album(album)) { AlbumCard(album: album) }
                                .buttonStyle(PressableStyle())
                        }
                    }
                }

                if !singles.isEmpty {
                    Shelf(title: "Singles & EPs") {
                        ForEach(singles) { album in
                            NavigationLink(value: Route.album(album)) { AlbumCard(album: album) }
                                .buttonStyle(PressableStyle())
                        }
                    }
                }
            }
            .padding(.bottom, Theme.bottomInset)
        }
        .background(Theme.bg.ignoresSafeArea())
        .ignoresSafeArea(.container, edges: .top)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .task {
            async let detail = CatalogAPI.artistDetail(artist.id, country: engine.storefront)
            async let art = CatalogAPI.artistArtwork(artist.id, country: engine.storefront)
            let (d, a) = await (detail, art)
            top = d.top
            albums = d.albums
            heroArt = a ?? d.albums.first?.artworkURL
            loading = false
        }
    }

    private var hero: some View {
        Color.clear
            .frame(height: 380)
            .overlay(RemoteImage(key: heroArt, seed: artist.name))
            .clipped()
            .overlay(
                LinearGradient(colors: [Theme.bg.opacity(0.1), Theme.bg.opacity(0.35), Theme.bg],
                               startPoint: .top, endPoint: .bottom)
            )
            .overlay(alignment: .bottomLeading) {
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let genre = artist.genre {
                            Text(genre.uppercased())
                                .font(.system(size: 11, weight: .black))
                                .tracking(1.6)
                                .foregroundStyle(Theme.purpleBright)
                        }
                        Text(artist.name)
                            .font(.system(size: 40, weight: .black))
                            .lineLimit(2)
                            .minimumScaleFactor(0.6)
                    }
                    Spacer()
                    PlayButtons(
                        onShuffle: { engine.playAll(top, shuffled: true, name: artist.name) },
                        onPlay: { engine.playAll(top, name: artist.name) }
                    )
                    .opacity(top.isEmpty ? 0.4 : 1)
                    .disabled(top.isEmpty)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }
    }
}

// MARK: - Library
struct LibraryView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Binding var showImporter: Bool
    @State private var mode: BrowsePriority = .songs

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Your Library").font(.system(size: 30, weight: .black))
                        Spacer()
                        Button { showImporter = true } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(Color.white.opacity(0.1), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 20)

                    HStack(spacing: 8) {
                        ForEach(BrowsePriority.allCases, id: \.self) { p in
                            Chip(title: p.rawValue, selected: mode == p) {
                                withAnimation(.easeOut(duration: 0.2)) { mode = p }
                            }
                        }
                    }
                    .padding(.horizontal, 20)

                    if engine.libraryTracks.isEmpty {
                        ContentUnavailableView {
                            Label("Nothing saved yet", systemImage: "heart")
                        } description: {
                            Text("Tap ♡ on any song to save it here, or import your own MP3/M4A/FLAC files.")
                        } actions: {
                            Button("Import Audio Files") { showImporter = true }
                                .buttonStyle(.borderedProminent)
                                .tint(Theme.purple)
                        }
                        .padding(.top, 30)
                    } else {
                        switch mode {
                        case .songs: songs
                        case .artists: artists
                        case .albums: albums
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, Theme.bottomInset)
            }
            .background(Theme.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .musiqDestinations()
        }
    }

    private var songs: some View {
        VStack(spacing: 10) {
            HStack(spacing: 16) {
                ZStack {
                    LinearGradient(colors: [Theme.purple, Color(red: 0.25, green: 0.3, blue: 0.95)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "heart.fill").font(.system(size: 30, weight: .bold)).foregroundStyle(.white)
                }
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Liked Songs").font(.system(size: 20, weight: .black))
                    Text("\(engine.libraryTracks.count) songs").font(.system(size: 13)).foregroundStyle(Theme.textDim)
                }
                Spacer()
                PlayButtons(
                    onShuffle: { engine.playAll(engine.libraryTracks, shuffled: true, name: "Liked Songs") },
                    onPlay: { engine.playAll(engine.libraryTracks, name: "Liked Songs") }
                )
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6)

            LazyVStack(spacing: 0) {
                ForEach(engine.libraryTracks) { track in
                    TrackRow(track: track) {
                        engine.play(track, from: engine.libraryTracks, contextName: "Liked Songs")
                    }
                }
            }
        }
    }

    private var artists: some View {
        LazyVStack(spacing: 4) {
            ForEach(engine.groupTracks(engine.libraryTracks, by: .artists)) { group in
                NavigationLink(value: Route.group(group)) {
                    HStack(spacing: 14) {
                        ArtworkView(urlString: group.artworkKey, seed: group.name, size: 60, radius: 30)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(group.name).font(.system(size: 16, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                            Text(group.subtitle).font(.system(size: 13)).foregroundStyle(Theme.textDim).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.textDim)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var albums: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 18) {
            ForEach(engine.groupTracks(engine.libraryTracks, by: .albums)) { group in
                NavigationLink(value: Route.group(group)) {
                    VStack(alignment: .leading, spacing: 6) {
                        ArtworkView(urlString: group.artworkKey, seed: group.name, radius: 8)
                        Text(group.name).font(.system(size: 14, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                        Text(group.subtitle).font(.system(size: 12)).foregroundStyle(Theme.textDim).lineLimit(1)
                    }
                }
                .buttonStyle(PressableStyle())
            }
        }
        .padding(.horizontal, 20)
    }
}

struct LibraryGroupView: View {
    @EnvironmentObject var engine: MusiQEngine
    let group: TrackGroup
    @State private var tint: Color = Theme.purpleDeep

    /// Re-read from the library so removed songs disappear right away.
    private var tracks: [Track] {
        let ids = Set(group.tracks.map(\.id))
        return engine.libraryTracks.filter { ids.contains($0.id) }
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                VStack(spacing: 14) {
                    ArtworkView(urlString: group.artworkKey, seed: group.name, size: 220, radius: group.isArtist ? 110 : 8)
                        .shadow(color: .black.opacity(0.55), radius: 24, y: 14)
                    Text(group.name)
                        .font(.system(size: 26, weight: .black))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Text("In your library • \(tracks.count) \(tracks.count == 1 ? "song" : "songs")")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textDim)
                    if group.isArtist, let artistId = tracks.compactMap(\.artistId).first {
                        NavigationLink(value: Route.artist(CatalogArtist(id: artistId, name: group.name, genre: tracks.first?.genre))) {
                            Label("Full artist page", systemImage: "person.crop.circle")
                                .font(.system(size: 13, weight: .bold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.1), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    HStack {
                        Spacer()
                        PlayButtons(
                            onShuffle: { engine.playAll(tracks, shuffled: true, name: group.name) },
                            onPlay: { engine.playAll(tracks, name: group.name) }
                        )
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.top, 12)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(colors: [tint, Theme.bg], startPoint: .top, endPoint: .bottom)
                        .padding(.top, -400)
                )

                LazyVStack(spacing: 0) {
                    ForEach(tracks) { track in
                        TrackRow(track: track, subtitle: group.isArtist ? track.album : track.artist) {
                            engine.play(track, from: tracks, contextName: group.name)
                        }
                    }
                }
            }
            .padding(.bottom, Theme.bottomInset)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .task {
            if let c = await Palette.tint(for: group.artworkKey) {
                withAnimation(.easeOut(duration: 0.5)) { tint = c }
            }
        }
    }
}

// MARK: - Settings
struct SettingsView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if engine.spotifyConnected {
                        LabeledContent("Account", value: engine.spotifyUser ?? "Connected")
                        LabeledContent("Plan", value: engine.spotifyIsPremium ? "Premium ✓" : "Free — playback needs Premium")
                        Button("Disconnect Spotify", role: .destructive) { engine.disconnectSpotify() }
                    } else {
                        TextField("Client ID", text: $engine.spotifyClientId)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            Task { await engine.connectSpotify() }
                        } label: {
                            HStack {
                                Text("Connect Spotify")
                                Spacer()
                                if engine.isConnectingSpotify { ProgressView() }
                            }
                        }
                        .disabled(engine.spotifyClientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || engine.isConnectingSpotify)
                    }
                } header: {
                    Text("Spotify")
                } footer: {
                    Text("Full songs play through the Spotify app (Premium required). Create an app at developer.spotify.com, add the redirect URI \(SpotifyAuth.redirectURI), then paste its Client ID here.")
                }

                Section {
                    Picker("Catalog & charts", selection: $engine.storefront) {
                        ForEach(Storefront.all, id: \.code) { store in
                            Text(store.name).tag(store.code)
                        }
                    }
                } header: {
                    Text("Region")
                }

                Section {
                    LabeledContent("Minutes listened", value: "\(Int(engine.totalSecondsListened / 60))")
                    LabeledContent("Saved songs", value: "\(engine.libraryTracks.count)")
                } header: {
                    Text("Listening")
                }

                Section {
                    Button("Reset Spotify matches", role: .destructive) { engine.resetMatches() }
                    Button("Clear recent searches") { engine.clearRecentSearches() }
                } footer: {
                    Text("Reset matches if songs keep playing the wrong version. For one song, use “Re-match on Spotify” in the player menu.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }
}

// MARK: - Full Player
struct FullPlayerView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.dismiss) private var dismiss
    @State private var showLyrics = false
    @State private var showQueue = false
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        ZStack {
            background
            ScrollView(showsIndicators: false) {
                VStack(spacing: 22) {
                    topBar
                    if let track = engine.currentTrack {
                        VisualizerDeckView(track: track, mode: engine.visualizerMode, isPlaying: engine.isPlaying, tint: engine.nowPlayingTint)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 30).onEnded { v in
                                    guard abs(v.translation.width) > abs(v.translation.height) else { return }
                                    Haptics.light()
                                    engine.visualizerMode = engine.visualizerMode.shifted(by: v.translation.width < 0 ? 1 : -1)
                                }
                            )
                        modePicker
                        titleRow(track)
                        ScrubberView().padding(.horizontal, 26)
                        controls
                        utilityRow
                        lyricsCard
                    } else {
                        Text("Nothing playing").foregroundStyle(Theme.textDim).padding(.top, 120)
                    }
                }
                .padding(.bottom, 40)
            }
        }
        .offset(y: dragOffset)
        .sheet(isPresented: $showLyrics) { LyricsView().environmentObject(engine) }
        .sheet(isPresented: $showQueue) { QueueSheetView().environmentObject(engine) }
    }

    private var background: some View {
        ZStack {
            Theme.bg
            if let track = engine.currentTrack {
                GeometryReader { geo in
                    RemoteImage(key: track.artworkKey, seed: track.title)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .blur(radius: 70)
                        .opacity(0.55)
                }
            }
            LinearGradient(colors: [engine.nowPlayingTint.opacity(0.65), Theme.bg.opacity(0.85), Theme.bg],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }

    private var topBar: some View {
        VStack(spacing: 8) {
            Capsule().fill(Color.white.opacity(0.35)).frame(width: 40, height: 5)
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 18, weight: .bold))
                        .frame(width: 40, height: 40)
                }
                Spacer()
                VStack(spacing: 2) {
                    Text("PLAYING FROM")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(1.5)
                        .foregroundStyle(.white.opacity(0.6))
                    Text(engine.playingFrom ?? "Your Library")
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(1)
                }
                Spacer()
                Menu {
                    if let track = engine.currentTrack {
                        Button { engine.toggleSave(track) } label: {
                            engine.isSaved(track)
                                ? Label("Remove from Library", systemImage: "heart.slash")
                                : Label("Save to Library", systemImage: "heart")
                        }
                        Button { engine.rematchCurrentAudio() } label: {
                            Label("Wrong version? Re-match on Spotify", systemImage: "arrow.triangle.2.circlepath")
                        }
                        Button { Task { await engine.refetchLyrics() } } label: {
                            Label("Re-fetch lyrics", systemImage: "quote.bubble")
                        }
                    }
                    Picker("Visualizer", selection: $engine.visualizerMode) {
                        ForEach(VisualizerMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .bold))
                        .frame(width: 40, height: 40)
                }
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .contentShape(Rectangle())
        .gesture(
            DragGesture()
                .onChanged { v in dragOffset = max(v.translation.height, 0) }
                .onEnded { v in
                    if v.translation.height > 120 {
                        dismiss()
                    } else {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragOffset = 0 }
                    }
                }
        )
    }

    private var modePicker: some View {
        HStack(spacing: 6) {
            ForEach(VisualizerMode.allCases, id: \.self) { mode in
                Button {
                    Haptics.light()
                    engine.visualizerMode = mode
                } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 11, weight: .bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .foregroundStyle(engine.visualizerMode == mode ? Color.black : Color.white.opacity(0.7))
                        .background(engine.visualizerMode == mode ? Color.white : Color.white.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func titleRow(_ track: Track) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title)
                        .font(.system(size: 24, weight: .black))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if track.isExplicit == true { ExplicitBadge() }
                        Text(track.artist)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button { engine.toggleSave(track) } label: {
                    Image(systemName: engine.isSaved(track) ? "heart.fill" : "heart")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(engine.isSaved(track) ? Theme.purpleBright : .white)
                        .symbolEffect(.bounce, value: engine.isSaved(track))
                }
                .buttonStyle(.plain)
            }
            if let status = engine.statusText {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text(status).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .padding(.horizontal, 26)
    }

    private var controls: some View {
        HStack {
            Button { engine.toggleShuffle() } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(engine.isShuffle ? Theme.purpleBright : .white.opacity(0.7))
            }
            Spacer()
            Button { engine.playPrevious() } label: {
                Image(systemName: "backward.end.fill").font(.system(size: 30))
            }
            Spacer()
            Button { engine.togglePlayPause() } label: {
                ZStack {
                    Circle().fill(.white).frame(width: 78, height: 78)
                    if engine.isBuffering {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .black))
                            .foregroundStyle(.black)
                            .offset(x: engine.isPlaying ? 0 : 2)
                    }
                }
                .shadow(color: engine.nowPlayingTint.opacity(0.8), radius: 20)
            }
            .buttonStyle(PressableStyle())
            Spacer()
            Button { engine.playNext() } label: {
                Image(systemName: "forward.end.fill").font(.system(size: 30))
            }
            Spacer()
            Button { engine.toggleRepeat() } label: {
                Image(systemName: "repeat.1")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(engine.isRepeat ? Theme.purpleBright : .white.opacity(0.7))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 28)
    }

    private var utilityRow: some View {
        HStack {
            Button { showLyrics = true } label: {
                Image(systemName: "quote.bubble.fill").font(.system(size: 18, weight: .semibold))
            }
            Spacer()
            Button { engine.toggleABLoop() } label: {
                Text(engine.loopB != nil ? "Looping A–B" : (engine.loopA != nil ? "Set point B" : "A–B Loop"))
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(engine.loopA != nil ? Theme.purple : Color.white.opacity(0.12), in: Capsule())
            }
            Spacer()
            Button { showQueue = true } label: {
                Image(systemName: "list.bullet").font(.system(size: 18, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 30)
    }

    private struct IndexedLine: Identifiable {
        let id: Int
        let line: LyricLine
    }

    private var previewLines: [IndexedLine] {
        let all = engine.lyrics
        guard !all.isEmpty else { return [] }
        let start = max(0, (engine.activeLyricIndex ?? 0) - 1)
        let end = min(all.count, start + 4)
        return (start..<end).map { IndexedLine(id: $0, line: all[$0]) }
    }

    private var lyricsCard: some View {
        Button { showLyrics = true } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Lyrics").font(.system(size: 16, weight: .heavy))
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 12, weight: .bold))
                }
                if engine.isLoadingLyrics {
                    ProgressView().tint(.white)
                } else if engine.lyrics.isEmpty {
                    Text("No lyrics found for this track.")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                } else {
                    ForEach(previewLines) { item in
                        Text(item.line.text)
                            .font(.system(size: 20, weight: .heavy))
                            .foregroundStyle(item.id == engine.activeLyricIndex ? Color.white : Color.white.opacity(0.45))
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(engine.nowPlayingTint.opacity(0.8), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .padding(.horizontal, 20)
        .animation(.easeOut(duration: 0.25), value: engine.activeLyricIndex)
    }
}

struct ScrubberView: View {
    @EnvironmentObject var engine: MusiQEngine
    @State private var isDragging = false
    @State private var dragTime: Double = 0

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let dur = max(engine.duration, 1)
                let value = isDragging ? dragTime : engine.currentTime
                let ratio = min(max(value / dur, 0), 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.2))
                    if let a = engine.loopA {
                        let b = engine.loopB ?? engine.currentTime
                        Capsule()
                            .fill(Theme.purpleBright.opacity(0.7))
                            .frame(width: max(geo.size.width * (b - a) / dur, 2))
                            .offset(x: geo.size.width * a / dur)
                    }
                    Capsule().fill(Color.white).frame(width: geo.size.width * ratio)
                    Circle()
                        .fill(Color.white)
                        .frame(width: isDragging ? 16 : 10, height: isDragging ? 16 : 10)
                        .offset(x: geo.size.width * ratio - (isDragging ? 8 : 5))
                }
                .frame(height: isDragging ? 8 : 4)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .animation(.spring(response: 0.25), value: isDragging)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            isDragging = true
                            dragTime = min(max(g.location.x / geo.size.width, 0), 1) * dur
                        }
                        .onEnded { g in
                            engine.seek(to: min(max(g.location.x / geo.size.width, 0), 1) * dur)
                            isDragging = false
                        }
                )
            }
            .frame(height: 22)

            HStack {
                Text(formatTime(isDragging ? dragTime : engine.currentTime))
                Spacer()
                Text("-\(formatTime(max(engine.duration - (isDragging ? dragTime : engine.currentTime), 0)))")
            }
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
        }
    }
}

// MARK: - Visualizer Deck (Sleeve / Vinyl / Cassette)
struct VisualizerDeckView: View {
    let track: Track
    let mode: VisualizerMode
    let isPlaying: Bool
    let tint: Color
    @State private var angle: Double = 0

    var body: some View {
        ZStack {
            switch mode {
            case .sleeve: sleeve
            case .vinyl: vinyl
            case .cassette: cassette
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 320)
        .animation(.spring(response: 0.45, dampingFraction: 0.8), value: mode)
        .task(id: isPlaying) {
            // Manual spin so pausing stops the disc/reels exactly where they are.
            guard isPlaying else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 16_666_667)
                angle = (angle + 0.6).truncatingRemainder(dividingBy: 360)
            }
        }
    }

    private var sleeve: some View {
        ArtworkView(track: track, size: 300, radius: 10)
            .scaleEffect(isPlaying ? 1 : 0.88)
            .shadow(color: tint.opacity(0.7), radius: 40, y: 20)
            .animation(.spring(response: 0.5, dampingFraction: 0.7), value: isPlaying)
    }

    private var vinyl: some View {
        ZStack {
            ZStack {
                Circle().fill(RadialGradient(colors: [Color(white: 0.16), Color(white: 0.03)], center: .center, startRadius: 30, endRadius: 140))
                ForEach(0..<9, id: \.self) { i in
                    Circle()
                        .stroke(Color.white.opacity(0.05), lineWidth: 1)
                        .padding(CGFloat(14 + i * 9))
                }
                ArtworkView(track: track, size: 92, radius: 46)
                Circle().fill(Theme.bg).frame(width: 10, height: 10)
            }
            .frame(width: 270, height: 270)
            .rotationEffect(.degrees(angle))
            .overlay(
                Circle()
                    .fill(AngularGradient(colors: [.clear, .white.opacity(0.10), .clear, .clear, .white.opacity(0.07), .clear], center: .center))
                    .allowsHitTesting(false)
            )
            .offset(x: isPlaying ? 62 : 28)
            .animation(.spring(response: 0.6, dampingFraction: 0.75), value: isPlaying)

            ArtworkView(track: track, size: 250, radius: 6)
                .shadow(color: .black.opacity(0.6), radius: 18, x: 10)
                .offset(x: -44)
        }
    }

    private var cassette: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 15, weight: .heavy))
                    .lineLimit(1)
                Text(track.artist.uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.5)
                    .foregroundStyle(.black.opacity(0.6))
                    .lineLimit(1)
            }
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(LinearGradient(colors: [Color(white: 0.96), Color(white: 0.84)], startPoint: .top, endPoint: .bottom))
            .overlay(alignment: .bottom) { tint.frame(height: 6) }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 18)
            .padding(.top, 18)

            HStack(spacing: 70) { reel; reel }
                .padding(.horizontal, 30)
                .padding(.vertical, 12)
                .background(Color.black.opacity(0.8), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
                .padding(.top, 16)

            Spacer(minLength: 0)

            HStack(spacing: 40) {
                ForEach(0..<4, id: \.self) { _ in
                    Circle().fill(Color.black.opacity(0.6)).frame(width: 8, height: 8)
                }
            }
            .padding(.bottom, 14)
        }
        .frame(width: 320, height: 210)
        .background(
            LinearGradient(colors: [tint.opacity(0.95), Color(white: 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.15), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 12)
    }

    private var reel: some View {
        ZStack {
            Circle().fill(Color(white: 0.92)).frame(width: 46, height: 46)
            ForEach(0..<6, id: \.self) { i in
                Capsule()
                    .fill(Color.black.opacity(0.85))
                    .frame(width: 4, height: 14)
                    .offset(y: -12)
                    .rotationEffect(.degrees(Double(i) * 60))
            }
            Circle().fill(Color.black).frame(width: 10, height: 10)
        }
        .rotationEffect(.degrees(angle * 2))
    }
}

// MARK: - Full-Screen Lyrics & Queue
struct LyricsView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            LinearGradient(colors: [engine.nowPlayingTint, engine.nowPlayingTint.opacity(0.7), Theme.bg],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                header

                if engine.isLoadingLyrics {
                    Spacer()
                    ProgressView().tint(.white)
                    Spacer()
                } else if engine.lyrics.isEmpty {
                    Spacer()
                    VStack(spacing: 14) {
                        Image(systemName: "quote.bubble").font(.system(size: 40, weight: .semibold))
                        Text("No lyrics found").font(.system(size: 20, weight: .heavy))
                        Button("Try again") { Task { await engine.refetchLyrics() } }
                            .font(.system(size: 14, weight: .bold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.15), in: Capsule())
                    }
                    .foregroundStyle(.white)
                    Spacer()
                } else {
                    lyricsScroll
                }

                VStack(spacing: 14) {
                    ScrubberView()
                    HStack(spacing: 44) {
                        Button { engine.playPrevious() } label: { Image(systemName: "backward.end.fill").font(.system(size: 24)) }
                        Button { engine.togglePlayPause() } label: {
                            Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 56))
                        }
                        Button { engine.playNext() } label: { Image(systemName: "forward.end.fill").font(.system(size: 24)) }
                    }
                    .foregroundStyle(.white)
                }
                .padding(.horizontal, 26)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if let track = engine.currentTrack {
                ArtworkView(track: track, size: 44, radius: 6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).font(.system(size: 15, weight: .bold)).lineLimit(1)
                    Text(track.artist).font(.system(size: 13)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                }
            }
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.15), in: Circle())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 8)
    }

    private var lyricsScroll: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(Array(engine.lyrics.enumerated()), id: \.offset) { idx, line in
                        let active = idx == engine.activeLyricIndex
                        let past = engine.activeLyricIndex.map { idx < $0 } ?? false
                        Text(line.text)
                            .font(.system(size: 28, weight: .heavy))
                            .foregroundStyle(active ? Color.white : Color.white.opacity(past ? 0.35 : 0.55))
                            .scaleEffect(active ? 1.0 : 0.97, anchor: .leading)
                            .animation(.easeOut(duration: 0.25), value: active)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(idx)
                            .onTapGesture {
                                if engine.lyricsAreSynced { engine.seek(to: line.time) }
                            }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 40)
            }
            .onChange(of: engine.activeLyricIndex) { _, idx in
                guard let idx else { return }
                withAnimation(.easeInOut(duration: 0.45)) { proxy.scrollTo(idx, anchor: .center) }
            }
            .onAppear {
                if let idx = engine.activeLyricIndex { proxy.scrollTo(idx, anchor: .center) }
            }
        }
    }
}

struct QueueSheetView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let current = engine.currentTrack {
                    Section("Now Playing") {
                        TrackRow(track: current) {}
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                Section("Up Next (\(engine.queue.count))") {
                    ForEach(engine.queue) { track in
                        TrackRow(track: track) {
                            if let idx = engine.queue.firstIndex(where: { $0.id == track.id }) {
                                engine.queue.removeFirst(idx + 1)
                            }
                            engine.play(track)
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                    .onDelete(perform: engine.queueIsEditable ? { engine.queue.remove(atOffsets: $0) } : nil)
                    .onMove(perform: engine.queueIsEditable ? { engine.queue.move(fromOffsets: $0, toOffset: $1) } : nil)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if engine.queueIsEditable {
                    ToolbarItem(placement: .topBarLeading) { EditButton() }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }
}
