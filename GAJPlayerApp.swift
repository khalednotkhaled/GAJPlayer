import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

// MARK: - App Entry Point
@main
struct MusiQApp: App {
    @StateObject private var engine = MusiQEngine()
    
    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(engine)
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Purple & Black OLED Theme
enum Theme {
    static let bg = Color(red: 0.031, green: 0.031, blue: 0.047)          // #08080C
    static let surface = Color(red: 0.075, green: 0.067, blue: 0.110)     // #13111C
    static let surfaceHigh = Color(red: 0.118, green: 0.102, blue: 0.173)
    static let purple = Color(red: 0.576, green: 0.200, blue: 0.918)      // #9333EA
    static let purpleBright = Color(red: 0.659, green: 0.333, blue: 0.969) // #A855F7
    static let purpleDeep = Color(red: 0.196, green: 0.078, blue: 0.345)
    static let border = Color.white.opacity(0.08)
}

enum Haptics {
    static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}

// MARK: - Models
enum TrackSource: String, Codable {
    case local
    case ytBackend
    case itunes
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
}

struct TrackGroup: Identifiable {
    let id: String
    let name: String
    let subtitle: String
    let artworkURLString: String?
    let tracks: [Track]
}

enum BrowsePriority: String, CaseIterable {
    case songs = "Songs"
    case artists = "By Artist"
    case albums = "By Album"
}

struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    let time: Double
    let text: String
}

enum VisualizerMode: String, CaseIterable {
    case sleeve = "Sleeve"
    case cassette = "Cassette"
    case vinyl = "Side Vinyl"
}

// MARK: - API DTOs
private struct BackendSearchResponse: Decodable {
    let results: [BackendTrack]
    struct BackendTrack: Decodable {
        let id: String
        let title: String
        let artist: String
        let album: String?
        let duration: Double?
        let artwork: String?
    }
}

private struct BackendStreamResponse: Decodable {
    let stream_url: String
}

private struct ITunesSearchResponse: Decodable {
    let results: [ITunesItem]
    struct ITunesItem: Decodable {
        let trackId: Int?
        let trackName: String?
        let artistName: String?
        let collectionName: String?
        let previewUrl: String?
        let artworkUrl100: String?
        let trackTimeMillis: Double?
    }
}

private struct LRCLibResponse: Decodable {
    let syncedLyrics: String?
    let plainLyrics: String?
}

// MARK: - Core Engine
@MainActor
final class MusiQEngine: ObservableObject {
    @Published var libraryTracks: [Track] = []
    @Published var searchResults: [Track] = []
    @Published var isSearching: Bool = false
    
    @Published var queue: [Track] = []
    @Published var currentTrack: Track?
    @Published var isPlaying: Bool = false
    @Published var isBuffering: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 1
    
    @Published var isShuffle: Bool = false
    @Published var isRepeat: Bool = false
    @Published var visualizerMode: VisualizerMode = .vinyl
    
    // A-B Loop
    @Published var loopA: Double? = nil
    @Published var loopB: Double? = nil
    
    // Lyrics
    @Published var lyrics: [LyricLine] = []
    @Published var isLoadingLyrics: Bool = false
    
    // Stats & Render Server URL
    @Published var totalSecondsListened: Double = 0
    @Published var streamServerURL: String = "https://musiq-server-v76h.onrender.com" {
        didSet { UserDefaults.standard.set(streamServerURL, forKey: "musiq_stream_server") }
    }
    @Published var toastMessage: String?
    
    private var avPlayer: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    
    private var docsURL: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private var coversURL: URL { docsURL.appendingPathComponent("Covers", isDirectory: true) }
    private var tracksURL: URL { docsURL.appendingPathComponent("musiq_v4_tracks.json") }
    
    var activeLyricLine: LyricLine? {
        guard !lyrics.isEmpty else { return nil }
        return lyrics.last(where: { $0.time <= currentTime }) ?? lyrics.first
    }
    
    init() {
        try? FileManager.default.createDirectory(at: coversURL, withIntermediateDirectories: true)
        if let savedServer = UserDefaults.standard.string(forKey: "musiq_stream_server"), !savedServer.isEmpty {
            streamServerURL = savedServer
        }
        totalSecondsListened = UserDefaults.standard.double(forKey: "musiq_total_seconds")
        configureAudioSession()
        configureRemoteCommands()
        loadLibrary()
    }
    
    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            print("AudioSession error:", error)
        }
    }
    
    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        center.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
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
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toastMessage == text {
                withAnimation(.easeOut(duration: 0.2)) { toastMessage = nil }
            }
        }
    }
    
    // MARK: Grouping Helpers (Artist & Album Priority)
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
                    artworkURLString: items.first?.artworkURLString,
                    tracks: items
                )
            }
        case .albums:
            let grouped = Dictionary(grouping: tracks) { track in
                let trimmed = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "Singles & Other" : trimmed
            }
            return grouped.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { album in
                let items = grouped[album] ?? []
                let primaryArtist = items.first?.artist ?? "Various Artists"
                return TrackGroup(
                    id: "album_\(album)_\(primaryArtist)",
                    name: album,
                    subtitle: "\(primaryArtist) • \(items.count) \(items.count == 1 ? "track" : "tracks")",
                    artworkURLString: items.first?.artworkURLString,
                    tracks: items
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
            libraryTracks.insert(t, at: 0)
            showToast("Saved to Library")
        }
        saveLibrary()
    }
    
    // MARK: Online Search (Render Server First, iTunes Catalog Fallback)
    func searchOnline(query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            searchResults = []
            return
        }
        isSearching = true
        defer { isSearching = false }
        
        let base = streamServerURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        
        if !base.isEmpty, let url = URL(string: "\(base)/search?q=\(encoded)&limit=25") {
            do {
                let (data, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    let decoded = try JSONDecoder().decode(BackendSearchResponse.self, from: data)
                    searchResults = decoded.results.map { item in
                        Track(
                            id: "yt_\(item.id)",
                            title: item.title,
                            artist: item.artist,
                            album: item.album ?? "Single",
                            duration: item.duration ?? 180,
                            source: .ytBackend,
                            videoId: item.id,
                            streamURLString: nil,
                            localFileName: nil,
                            artworkURLString: item.artwork,
                            localCoverFileName: nil,
                            dateAdded: Date()
                        )
                    }
                    return
                }
            } catch {
                showToast("Server waking up — using Catalog preview")
            }
        }
        
        guard let url = URL(string: "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=song&limit=30") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
            searchResults = decoded.results.compactMap { item in
                guard let preview = item.previewUrl, let title = item.trackName else { return nil }
                return Track(
                    id: "itunes_\(item.trackId ?? Int.random(in: 1...999999))",
                    title: title,
                    artist: item.artistName ?? "Unknown Artist",
                    album: item.collectionName ?? "Single",
                    duration: (item.trackTimeMillis ?? 30000) / 1000.0,
                    source: .itunes,
                    videoId: nil,
                    streamURLString: preview,
                    localFileName: nil,
                    artworkURLString: item.artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "600x600bb"),
                    localCoverFileName: nil,
                    dateAdded: Date()
                )
            }
        } catch {
            print("Search error:", error)
        }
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
    func play(_ track: Track) {
        Haptics.light()
        cleanupObservers()
        loopA = nil
        loopB = nil
        lyrics = []
        
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            currentTrack = track
        }
        currentTime = 0
        duration = max(track.duration, 1)
        isBuffering = true
        
        Task {
            let resolvedURL: URL?
            if track.source == .local {
                resolvedURL = track.localAudioURL
            } else if track.source == .ytBackend, let vid = track.videoId {
                let base = streamServerURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if let endpoint = URL(string: "\(base)/stream/\(vid)"),
                   let (data, _) = try? await URLSession.shared.data(from: endpoint),
                   let res = try? JSONDecoder().decode(BackendStreamResponse.self, from: data) {
                    resolvedURL = URL(string: res.stream_url)
                } else {
                    resolvedURL = nil
                }
            } else if let str = track.streamURLString {
                resolvedURL = URL(string: str)
            } else {
                resolvedURL = nil
            }
            
            isBuffering = false
            guard let url = resolvedURL else {
                showToast("Could not load audio stream")
                return
            }
            
            let item = AVPlayerItem(url: url)
            let player = AVPlayer(playerItem: item)
            avPlayer = player
            isPlaying = true
            player.play()
            attachObservers(to: player, item: item)
            updateNowPlaying()
            await fetchLyrics(for: track)
        }
    }
    
    func playGroup(_ tracks: [Track]) {
        guard let first = tracks.first else { return }
        queue = Array(tracks.dropFirst())
        play(first)
    }
    
    private func attachObservers(to player: AVPlayer, item: AVPlayerItem) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let secs = time.seconds
                if secs.isFinite {
                    self.currentTime = secs
                    if self.isPlaying {
                        self.totalSecondsListened += 0.25
                        UserDefaults.standard.set(self.totalSecondsListened, forKey: "musiq_total_seconds")
                    }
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
    }
    
    private func cleanupObservers() {
        if let timeObserver, let avPlayer { avPlayer.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }
    
    func togglePlayPause() { Haptics.medium(); isPlaying ? pause() : resume() }
    func pause() { avPlayer?.pause(); isPlaying = false; updateNowPlaying() }
    func resume() { avPlayer?.play(); isPlaying = true; updateNowPlaying() }
    
    func seek(to time: Double) {
        avPlayer?.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
        updateNowPlaying()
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
        if playNext { queue.insert(track, at: 0) } else { queue.append(track) }
        showToast(playNext ? "Playing Next" : "Added to Queue")
    }
    
    func playNext() {
        if !queue.isEmpty { play(queue.removeFirst()); return }
        guard !libraryTracks.isEmpty else { return }
        if isShuffle, let rand = libraryTracks.randomElement() { play(rand); return }
        if let cur = currentTrack, let idx = libraryTracks.firstIndex(where: { $0.id == cur.id }) {
            play(libraryTracks[(idx + 1) % libraryTracks.count])
        } else if let first = libraryTracks.first {
            play(first)
        }
    }
    
    func playPrevious() {
        if currentTime > 3 { seek(to: 0); return }
        guard !libraryTracks.isEmpty, let cur = currentTrack,
              let idx = libraryTracks.firstIndex(where: { $0.id == cur.id }) else { return }
        play(libraryTracks[(idx - 1 + libraryTracks.count) % libraryTracks.count])
    }
    
    // MARK: Synced Lyrics (LRCLIB)
    func fetchLyrics(for track: Track) async {
        isLoadingLyrics = true
        defer { isLoadingLyrics = false }
        let cleanTitle = track.title.replacingOccurrences(of: #"\(.*?\)|\[.*?\]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        var comps = URLComponents(string: "https://lrclib.net/api/get")
        comps?.queryItems = [
            URLQueryItem(name: "artist_name", value: track.artist),
            URLQueryItem(name: "track_name", value: cleanTitle)
        ]
        guard let url = comps?.url else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(LRCLibResponse.self, from: data)
            if let synced = decoded.syncedLyrics {
                lyrics = parseLRC(synced)
            } else if let plain = decoded.plainLyrics {
                lyrics = plain.components(separatedBy: .newlines).filter { !$0.isEmpty }.map { LyricLine(time: 0, text: $0) }
            }
        } catch {
            lyrics = []
        }
    }
    
    private func parseLRC(_ lrc: String) -> [LyricLine] {
        var result: [LyricLine] = []
        let regex = try? NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\](.*)"#)
        for line in lrc.components(separatedBy: .newlines) {
            let ns = line as NSString
            if let match = regex?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let m = Double(ns.substring(with: match.range(at: 1))) ?? 0
                let s = Double(ns.substring(with: match.range(at: 2))) ?? 0
                let txt = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
                if !txt.isEmpty { result.append(LyricLine(time: m * 60 + s, text: txt)) }
            }
        }
        return result
    }
    
    private func updateNowPlaying() {
        guard let track = currentTrack else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
    }
}

// MARK: - Main Tab View
struct MainTabView: View {
    @EnvironmentObject var engine: MusiQEngine
    @State private var selectedTab = 0
    @State private var showFullPlayer = false
    @State private var showFileImporter = false
    
    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                SearchStreamView()
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
                    .tag(0)
                
                LibraryView(showFileImporter: $showFileImporter)
                    .tabItem { Label("Library", systemImage: "music.note.list") }
                    .tag(1)
                
                SettingsStatsView()
                    .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
                    .tag(2)
            }
            .tint(Theme.purpleBright)
            
            if let track = engine.currentTrack {
                MiniPlayerBar(track: track)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 58)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture {
                        Haptics.light()
                        showFullPlayer = true
                    }
            }
            
            if let toast = engine.toastMessage {
                VStack {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Theme.surfaceHigh)
                        .overlay(Capsule().stroke(Theme.purple.opacity(0.6), lineWidth: 1))
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.6), radius: 10)
                        .padding(.top, 10)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(100)
            }
        }
        .fullScreenCover(isPresented: $showFullPlayer) {
            FullPlayerView().environmentObject(engine)
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true) { res in
            if case .success(let urls) = res {
                Task { for url in urls { await engine.importLocalAudio(from: url) } }
            }
        }
    }
}

// MARK: - Search View (Render Link Box + Artist / Album Priority)
struct SearchStreamView: View {
    @EnvironmentObject var engine: MusiQEngine
    @State private var query = ""
    @State private var priority: BrowsePriority = .songs
    @State private var serverDraft = ""
    private let quickArtists = ["Kanye West", "Drake", "Kendrick Lamar", "Travis Scott", "Frank Ocean", "The Weeknd"]
    
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                
                VStack(spacing: 10) {
                    // Paste Render Server Link Bar
                    HStack(spacing: 8) {
                        Image(systemName: "server.rack")
                            .foregroundStyle(Theme.purpleBright)
                        TextField("Paste Render URL (e.g. https://...onrender.com)", text: $serverDraft)
                            .font(.caption)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Save") {
                            engine.streamServerURL = serverDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            engine.showToast("Render server saved")
                            Haptics.success()
                        }
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.purple)
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                    }
                    .padding(10)
                    .background(Theme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.purple.opacity(0.3), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 16)
                    
                    // Priority Switcher (Songs / By Artist / By Album)
                    Picker("Priority", selection: $priority) {
                        ForEach(BrowsePriority.allCases, id: \.self) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    
                    if engine.isSearching {
                        Spacer()
                        ProgressView("Searching...")
                            .tint(Theme.purpleBright)
                        Spacer()
                    } else if engine.searchResults.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                Text("Quick Search Artists")
                                    .font(.headline)
                                    .foregroundStyle(.white.opacity(0.85))
                                
                                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                                    ForEach(quickArtists, id: \.self) { artist in
                                        Button {
                                            query = artist
                                            Task { await engine.searchOnline(query: artist) }
                                        } label: {
                                            HStack {
                                                Text(artist)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                Spacer()
                                                Image(systemName: "arrow.up.right")
                                                    .font(.caption)
                                                    .foregroundStyle(Theme.purpleBright)
                                            }
                                            .padding(16)
                                            .background(LinearGradient(colors: [Theme.surfaceHigh, Theme.surface], startPoint: .topLeading, endPoint: .bottomTrailing))
                                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.purple.opacity(0.28), lineWidth: 1))
                                            .clipShape(RoundedRectangle(cornerRadius: 14))
                                        }
                                    }
                                }
                            }
                            .padding(16)
                            .padding(.bottom, 90)
                        }
                    } else {
                        GroupedTrackContent(tracks: engine.searchResults, priority: priority)
                    }
                }
            }
            .onAppear { serverDraft = engine.streamServerURL }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Search artists, albums, songs...")
            .onSubmit(of: .search) {
                Task { await engine.searchOnline(query: query) }
            }
        }
    }
}

// MARK: - Library View (Artist / Album Priority + Local Import)
struct LibraryView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Binding var showFileImporter: Bool
    @State private var priority: BrowsePriority = .artists
    
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                
                if engine.libraryTracks.isEmpty {
                    ContentUnavailableView {
                        Label("No Tracks Yet", systemImage: "music.note")
                    } description: {
                        Text("Save tracks from Search or import local MP3/M4A/FLAC files.")
                    } actions: {
                        Button("Import Audio Files") { showFileImporter = true }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.purple)
                    }
                } else {
                    VStack(spacing: 10) {
                        Picker("Priority", selection: $priority) {
                            ForEach(BrowsePriority.allCases, id: \.self) { p in
                                Text(p.rawValue).tag(p)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)
                        
                        GroupedTrackContent(tracks: engine.libraryTracks, priority: priority, allowDelete: true)
                    }
                }
            }
            .navigationTitle("Library")
            .toolbar {
                Button { showFileImporter = true } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.purpleBright)
                }
            }
        }
    }
}

// MARK: - Grouped Content (Songs, Artists, Albums)
struct GroupedTrackContent: View {
    @EnvironmentObject var engine: MusiQEngine
    let tracks: [Track]
    let priority: BrowsePriority
    var allowDelete: Bool = false
    
    var body: some View {
        if priority == .songs {
            List {
                ForEach(tracks) { track in
                    TrackRow(track: track)
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(Theme.border)
                        .onTapGesture { engine.play(track) }
                        .swipeActions(edge: .leading) {
                            Button { engine.addToQueue(track, playNext: true) } label: {
                                Label("Play Next", systemImage: "text.insert")
                            }
                            .tint(Theme.purple)
                        }
                        .swipeActions(edge: .trailing) {
                            if allowDelete {
                                Button(role: .destructive) { engine.toggleSave(track) } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 84) }
        } else {
            let groups = engine.groupTracks(tracks, by: priority)
            List {
                ForEach(groups) { group in
                    NavigationLink {
                        GroupDetailView(group: group)
                    } label: {
                        HStack(spacing: 12) {
                            ArtworkView(track: group.tracks.first!, size: 52, radius: priority == .artists ? 26 : 10)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(group.name)
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(group.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(Theme.border)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 84) }
        }
    }
}

struct GroupDetailView: View {
    @EnvironmentObject var engine: MusiQEngine
    let group: TrackGroup
    
    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            List {
                Section {
                    Button { engine.playGroup(group.tracks) } label: {
                        HStack {
                            Image(systemName: "play.fill")
                            Text("Play All (\(group.tracks.count))")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Theme.purple)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .listRowBackground(Color.clear)
                }
                
                ForEach(group.tracks) { track in
                    TrackRow(track: track)
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(Theme.border)
                        .onTapGesture { engine.play(track) }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 84) }
        }
        .navigationTitle(group.name)
    }
}

// MARK: - Settings & Stats View
struct SettingsStatsView: View {
    @EnvironmentObject var engine: MusiQEngine
    
    var body: some View {
        NavigationStack {
            Form {
                Section("Render Stream Server URL") {
                    TextField("https://musiq-server-v76h.onrender.com", text: $engine.streamServerURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("Listening Stats") {
                    HStack {
                        Text("Minutes Listened")
                        Spacer()
                        Text("\(Int(engine.totalSecondsListened / 60)) min")
                            .foregroundStyle(Theme.purpleBright)
                    }
                    HStack {
                        Text("Saved Tracks")
                        Spacer()
                        Text("\(engine.libraryTracks.count)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Settings")
        }
    }
}

// MARK: - Track Row & Mini Player
struct TrackRow: View {
    @EnvironmentObject var engine: MusiQEngine
    let track: Track
    
    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(track: track, size: 50, radius: 10)
            
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(engine.currentTrack?.id == track.id ? Theme.purpleBright : .white)
                    .lineLimit(1)
                Text("\(track.artist) • \(track.album)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            
            Spacer()
            
            Button { engine.toggleSave(track) } label: {
                Image(systemName: engine.isSaved(track) ? "checkmark.circle.fill" : "plus.circle")
                    .font(.title3)
                    .foregroundStyle(engine.isSaved(track) ? Theme.purpleBright : .secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

struct MiniPlayerBar: View {
    @EnvironmentObject var engine: MusiQEngine
    let track: Track
    
    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(track: track, size: 42, radius: 8)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            
            Spacer()
            
            if engine.isBuffering {
                ProgressView().tint(Theme.purpleBright).padding(.trailing, 8)
            } else {
                Button { engine.togglePlayPause() } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }
            }
            
            Button { engine.playNext() } label: {
                Image(systemName: "forward.fill")
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.surfaceHigh.opacity(0.95))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.purple.opacity(0.35), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.6), radius: 14, y: 6)
    }
}

// MARK: - Full Player View
struct FullPlayerView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.dismiss) private var dismiss
    @State private var showLyricsSheet = false
    @State private var showQueueSheet = false
    @State private var isDragging = false
    @State private var dragTime: Double = 0
    
    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            RadialGradient(
                colors: [Theme.purpleDeep.opacity(0.85), Theme.bg],
                center: .top,
                startRadius: 20,
                endRadius: 520
            )
            .ignoresSafeArea()
            
            ScrollView(showsIndicators: false) {
                VStack(spacing: 20) {
                    HStack {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.down")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        Spacer()
                        Picker("Deck", selection: $engine.visualizerMode) {
                            ForEach(VisualizerMode.allCases, id: \.self) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 225)
                        Spacer()
                        Button { showQueueSheet = true } label: {
                            Image(systemName: "list.bullet")
                                .font(.title3)
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    
                    if let track = engine.currentTrack {
                        VisualizerDeckView(track: track, mode: engine.visualizerMode, isPlaying: engine.isPlaying)
                            .padding(.top, 8)
                        
                        VStack(spacing: 6) {
                            Text(track.title)
                                .font(.title2.bold())
                                .multilineTextAlignment(.center)
                                .lineLimit(1)
                            Text("\(track.artist) • \(track.album)")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.65))
                                .lineLimit(1)
                            
                            if let line = engine.activeLyricLine {
                                Text(line.text)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.purpleBright)
                                    .lineLimit(1)
                                    .padding(.top, 4)
                            }
                        }
                        .padding(.horizontal, 24)
                    }
                    
                    VStack(spacing: 8) {
                        GeometryReader { geo in
                            let val = isDragging ? dragTime : engine.currentTime
                            let ratio = min(max(val / max(engine.duration, 1), 0), 1)
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.16))
                                Capsule().fill(Theme.purpleBright).frame(width: geo.size.width * ratio)
                            }
                            .frame(height: isDragging ? 10 : 5)
                            .animation(.spring(response: 0.25), value: isDragging)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { g in
                                        isDragging = true
                                        dragTime = min(max(g.location.x / geo.size.width, 0), 1) * engine.duration
                                    }
                                    .onEnded { g in
                                        let target = min(max(g.location.x / geo.size.width, 0), 1) * engine.duration
                                        engine.seek(to: target)
                                        isDragging = false
                                    }
                            )
                        }
                        .frame(height: 16)
                        
                        HStack {
                            Text(formatTime(isDragging ? dragTime : engine.currentTime))
                            Spacer()
                            Text("-\(formatTime(max(engine.duration - (isDragging ? dragTime : engine.currentTime), 0)))")
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                    }
                    .padding(.horizontal, 26)
                    
                    Button { engine.toggleABLoop() } label: {
                        Text(engine.loopB != nil ? "Looping A-B" : (engine.loopA != nil ? "Set Point B" : "A-B Loop"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(engine.loopA != nil ? Theme.purple : Theme.surfaceHigh)
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                    
                    HStack(spacing: 32) {
                        Button { engine.isShuffle.toggle() } label: {
                            Image(systemName: "shuffle")
                                .foregroundStyle(engine.isShuffle ? Theme.purpleBright : .white.opacity(0.55))
                        }
                        Button { engine.playPrevious() } label: {
                            Image(systemName: "backward.fill").font(.title2)
                        }
                        Button { engine.togglePlayPause() } label: {
                            Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 66))
                                .foregroundStyle(Theme.purpleBright)
                        }
                        Button { engine.playNext() } label: {
                            Image(systemName: "forward.fill").font(.title2)
                        }
                        Button { engine.isRepeat.toggle() } label: {
                            Image(systemName: "repeat")
                                .foregroundStyle(engine.isRepeat ? Theme.purpleBright : .white.opacity(0.55))
                        }
                    }
                    .foregroundStyle(.white)
                    
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Lyrics").font(.headline)
                            Spacer()
                            Button {
                                if let track = engine.currentTrack {
                                    Task { await engine.fetchLyrics(for: track) }
                                }
                            } label: {
                                Label("Re-Fetch", systemImage: "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Theme.surfaceHigh)
                                    .clipShape(Capsule())
                            }
                            .foregroundStyle(Theme.purpleBright)
                            
                            Button { showLyricsSheet = true } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.caption.bold())
                                    .padding(7)
                                    .background(Theme.surfaceHigh)
                                    .clipShape(Circle())
                            }
                            .foregroundStyle(.white)
                        }
                        
                        if engine.isLoadingLyrics {
                            ProgressView("Fetching lyrics...").tint(Theme.purpleBright)
                        } else if engine.lyrics.isEmpty {
                            Text("No synced lyrics found for this track.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(engine.lyrics.prefix(5)) { line in
                                    Text(line.text)
                                        .font(.subheadline.weight(line.id == engine.activeLyricLine?.id ? .bold : .medium))
                                        .foregroundStyle(line.id == engine.activeLyricLine?.id ? .white : .white.opacity(0.5))
                                }
                            }
                        }
                    }
                    .padding(16)
                    .background(Theme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.purple.opacity(0.28), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .padding(.horizontal, 20)
                    .padding(.bottom, 30)
                }
            }
        }
        .sheet(isPresented: $showLyricsSheet) { LyricsSheetView().environmentObject(engine) }
        .sheet(isPresented: $showQueueSheet) { QueueSheetView().environmentObject(engine) }
    }
}

// MARK: - 3-Way Visualizer Deck
struct VisualizerDeckView: View {
    let track: Track
    let mode: VisualizerMode
    let isPlaying: Bool
    @State private var spin: Double = 0
    
    var body: some View {
        ZStack {
            switch mode {
            case .sleeve:
                ArtworkView(track: track, size: 265, radius: 22)
                    .scaleEffect(isPlaying ? 1.0 : 0.94)
                    .shadow(color: Theme.purple.opacity(0.35), radius: 24, y: 12)
                    .animation(.spring(response: 0.4, dampingFraction: 0.75), value: isPlaying)
                
            case .vinyl:
                ZStack {
                    ZStack {
                        Circle()
                            .fill(RadialGradient(colors: [Color(white: 0.14), .black], center: .center, startRadius: 18, endRadius: 115))
                            .frame(width: 220, height: 220)
                        Circle().stroke(Color.white.opacity(0.08), lineWidth: 1).frame(width: 182, height: 182)
                        Circle().stroke(Color.white.opacity(0.08), lineWidth: 1).frame(width: 144, height: 144)
                        ArtworkView(track: track, size: 74, radius: 37)
                        Circle().fill(.black).frame(width: 12, height: 12)
                    }
                    .rotationEffect(.degrees(spin))
                    .offset(x: 60)
                    
                    ArtworkView(track: track, size: 220, radius: 16)
                        .offset(x: -40)
                        .shadow(color: .black.opacity(0.65), radius: 16, x: 8)
                }
                .frame(height: 265)
                
            case .cassette:
                ZStack {
                    RoundedRectangle(cornerRadius: 20)
                        .fill(Theme.surface)
                        .frame(width: 290, height: 180)
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Theme.purple.opacity(0.45), lineWidth: 1.5))
                    VStack(spacing: 14) {
                        Text(track.title)
                            .font(.caption.bold())
                            .lineLimit(1)
                            .padding(.horizontal, 16)
                        HStack(spacing: 54) {
                            ForEach(0..<2, id: \.self) { _ in
                                Circle()
                                    .strokeBorder(Theme.purpleBright, style: StrokeStyle(lineWidth: 4, dash: [6, 6]))
                                    .frame(width: 42, height: 42)
                                    .rotationEffect(.degrees(spin))
                            }
                        }
                        .padding(.horizontal, 26)
                        .padding(.vertical, 12)
                        .background(Color.black.opacity(0.75))
                        .clipShape(Capsule())
                    }
                }
                .frame(height: 265)
            }
        }
        .onAppear {
            if isPlaying {
                withAnimation(.linear(duration: 8).repeatForever(autoreverses: false)) { spin = 360 }
            }
        }
        .onChange(of: isPlaying) { _, playing in
            if playing {
                withAnimation(.linear(duration: 8).repeatForever(autoreverses: false)) { spin += 360 }
            } else {
                withAnimation(.easeOut(duration: 0.3)) { spin = spin }
            }
        }
    }
}

// MARK: - Full Lyrics & Queue Sheets
struct LyricsSheetView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if engine.lyrics.isEmpty {
                    ContentUnavailableView("No Lyrics", systemImage: "quote.bubble")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(engine.lyrics) { line in
                                let active = line.id == engine.activeLyricLine?.id
                                Text(line.text)
                                    .font(active ? .title2.bold() : .title3.weight(.semibold))
                                    .foregroundStyle(active ? Theme.purpleBright : .white.opacity(0.45))
                                    .onTapGesture {
                                        if line.time > 0 { engine.seek(to: line.time) }
                                    }
                            }
                        }
                        .padding(24)
                    }
                }
            }
            .navigationTitle("Lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Re-Fetch") {
                        if let t = engine.currentTrack { Task { await engine.fetchLyrics(for: t) } }
                    }
                    .foregroundStyle(Theme.purpleBright)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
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
                    Section("Now Playing") { TrackRow(track: current) }
                }
                Section("Up Next (\(engine.queue.count))") {
                    ForEach(engine.queue) { track in
                        TrackRow(track: track).onTapGesture { engine.play(track) }
                    }
                    .onDelete { engine.queue.remove(atOffsets: $0) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

// MARK: - Artwork & Time Helpers
struct ArtworkView: View {
    let track: Track
    let size: CGFloat
    let radius: CGFloat
    
    var body: some View {
        Group {
            if let local = track.localCoverURL, let img = UIImage(contentsOfFile: local.path) {
                Image(uiImage: img).resizable().scaledToFill()
            } else if let str = track.artworkURLString, let url = URL(string: str) {
                AsyncImage(url: url) { phase in
                    if let img = phase.image { img.resizable().scaledToFill() } else { placeholder }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
    
    private var placeholder: some View {
        ZStack {
            Theme.purpleDeep
            Image(systemName: "music.note")
                .font(.system(size: size * 0.34))
                .foregroundStyle(Theme.purpleBright)
        }
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    return String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
}
