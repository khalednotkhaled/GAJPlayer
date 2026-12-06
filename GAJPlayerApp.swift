import SwiftUI
import AVFoundation
import MediaPlayer
import CoreImage
import UniformTypeIdentifiers

// MARK: - App Entry Point
@main
struct MusiQApp: App {
    @StateObject private var player = MusiQEngine()
    
    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(player)
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Haptics
enum Haptics {
    static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}

// MARK: - Models
enum TrackSource: String, Codable {
    case local
    case audius
    case itunes
}

struct Track: Identifiable, Codable, Equatable, Hashable {
    let id: String
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var source: TrackSource
    var streamURLString: String?
    var localFileName: String?
    var artworkURLString: String?
    var localCoverFileName: String?
    var dateAdded: Date
    
    var playbackURL: URL? {
        if source == .local, let localFileName {
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(localFileName)
        }
        if let streamURLString { return URL(string: streamURLString) }
        return nil
    }
    
    var localCoverURL: URL? {
        guard let localCoverFileName else { return nil }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Covers", isDirectory: true)
            .appendingPathComponent(localCoverFileName)
    }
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

enum OnlineProvider: String, CaseIterable {
    case audius = "Full Streams"
    case itunes = "Catalog"
}

// MARK: - Online API DTOs
private struct AudiusSearchResponse: Decodable {
    let data: [AudiusTrack]
}

private struct AudiusTrack: Decodable {
    let id: String
    let title: String
    let duration: Double?
    let user: AudiusUser
    let artwork: AudiusArtwork?
    
    struct AudiusUser: Decodable { let name: String }
    struct AudiusArtwork: Decodable {
        let size480: String?
        let size150: String?
        enum CodingKeys: String, CodingKey {
            case size480 = "480x480"
            case size150 = "150x150"
        }
    }
}

private struct ITunesSearchResponse: Decodable {
    let results: [ITunesTrack]
}

private struct ITunesTrack: Decodable {
    let trackId: Int?
    let trackName: String?
    let artistName: String?
    let collectionName: String?
    let previewUrl: String?
    let artworkUrl100: String?
    let trackTimeMillis: Double?
}

private struct LRCLibResponse: Decodable {
    let syncedLyrics: String?
    let plainLyrics: String?
}

// MARK: - Core Audio, Search & Library Engine
@MainActor
final class MusiQEngine: ObservableObject {
    @Published var libraryTracks: [Track] = []
    @Published var trendingTracks: [Track] = []
    @Published var searchResults: [Track] = []
    @Published var isSearching: Bool = false
    @Published var isLoadingTrending: Bool = false
    
    @Published var queue: [Track] = []
    @Published var currentTrack: Track?
    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 1
    @Published var isShuffle: Bool = false
    @Published var isRepeat: Bool = false
    @Published var visualizerMode: VisualizerMode = .sleeve
    @Published var accentColor: Color = Color(red: 0.32, green: 0.22, blue: 0.48)
    @Published var lyrics: [LyricLine] = []
    @Published var isLoadingLyrics: Bool = false
    @Published var toastMessage: String?
    
    private var avPlayer: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    
    private var docsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var coversURL: URL {
        docsURL.appendingPathComponent("Covers", isDirectory: true)
    }
    private var storeURL: URL {
        docsURL.appendingPathComponent("musiq_v2_library.json")
    }
    
    init() {
        try? FileManager.default.createDirectory(at: coversURL, withIntermediateDirectories: true)
        configureAudioSession()
        configureRemoteCommands()
        loadLibrary()
        Task { await fetchTrendingOnline() }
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
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playNext() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playPrevious() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: e.positionTime) }
            return .success
        }
    }
    
    // MARK: Toast
    func showToast(_ message: String) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            toastMessage = message
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toastMessage == message {
                withAnimation(.easeOut(duration: 0.25)) { toastMessage = nil }
            }
        }
    }
    
    // MARK: Persistence
    func loadLibrary() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([Track].self, from: data) else { return }
        libraryTracks = decoded.filter { track in
            if track.source == .local {
                return track.playbackURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            }
            return true
        }
    }
    
    func saveLibrary() {
        if let data = try? JSONEncoder().encode(libraryTracks) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }
    
    func isSaved(_ track: Track) -> Bool {
        libraryTracks.contains(where: { $0.id == track.id })
    }
    
    func toggleSaveToLibrary(_ track: Track) {
        Haptics.light()
        if let idx = libraryTracks.firstIndex(where: { $0.id == track.id }) {
            let removed = libraryTracks.remove(at: idx)
            if removed.source == .local, let url = removed.playbackURL {
                try? FileManager.default.removeItem(at: url)
            }
            showToast("Removed from Library")
        } else {
            var saved = track
            saved.dateAdded = Date()
            libraryTracks.insert(saved, at: 0)
            showToast("Saved to Library")
        }
        saveLibrary()
    }
    
    // MARK: Online Search & Trending
    func fetchTrendingOnline() async {
        isLoadingTrending = true
        defer { isLoadingTrending = false }
        guard let url = URL(string: "https://discoveryprovider.audius.co/v1/tracks/trending?limit=15&app_name=MusiQ") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(AudiusSearchResponse.self, from: data)
            trendingTracks = decoded.data.map { mapAudiusTrack($0) }
        } catch {
            print("Trending fetch failed:", error)
        }
    }
    
    func searchOnline(query: String, provider: OnlineProvider) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            return
        }
        isSearching = true
        defer { isSearching = false }
        
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return }
        
        do {
            switch provider {
            case .audius:
                guard let url = URL(string: "https://discoveryprovider.audius.co/v1/tracks/search?query=\(encoded)&limit=25&app_name=MusiQ") else { return }
                let (data, _) = try await URLSession.shared.data(from: url)
                let decoded = try JSONDecoder().decode(AudiusSearchResponse.self, from: data)
                searchResults = decoded.data.map { mapAudiusTrack($0) }
                
            case .itunes:
                guard let url = URL(string: "https://itunes.apple.com/search?term=\(encoded)&media=music&entity=song&limit=25") else { return }
                let (data, _) = try await URLSession.shared.data(from: url)
                let decoded = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
                searchResults = decoded.results.compactMap { item in
                    guard let preview = item.previewUrl, let title = item.trackName else { return nil }
                    let highResArt = item.artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
                    return Track(
                        id: "itunes_\(item.trackId ?? Int.random(in: 1...999999))",
                        title: title,
                        artist: item.artistName ?? "Unknown Artist",
                        album: item.collectionName ?? "Single",
                        duration: (item.trackTimeMillis ?? 30000) / 1000.0,
                        source: .itunes,
                        streamURLString: preview,
                        localFileName: nil,
                        artworkURLString: highResArt,
                        localCoverFileName: nil,
                        dateAdded: Date()
                    )
                }
            }
        } catch {
            print("Search error:", error)
        }
    }
    
    private func mapAudiusTrack(_ t: AudiusTrack) -> Track {
        Track(
            id: "audius_\(t.id)",
            title: t.title,
            artist: t.user.name,
            album: "Audius",
            duration: t.duration ?? 180,
            source: .audius,
            streamURLString: "https://discoveryprovider.audius.co/v1/tracks/\(t.id)/stream?app_name=MusiQ",
            localFileName: nil,
            artworkURLString: t.artwork?.size480 ?? t.artwork?.size150,
            localCoverFileName: nil,
            dateAdded: Date()
        )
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
            print("Local import failed:", error)
        }
    }
    
    // MARK: Playback
    func play(_ track: Track) {
        guard let url = track.playbackURL else { return }
        Haptics.light()
        cleanupPlayerObservers()
        
        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        avPlayer = newPlayer
        
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            currentTrack = track
        }
        currentTime = 0
        duration = max(track.duration, 1)
        isPlaying = true
        lyrics = []
        
        newPlayer.play()
        attachPlayerObservers(to: newPlayer, item: item)
        updateNowPlayingInfo()
        
        Task {
            await extractDominantColor(for: track)
            await fetchLyrics(for: track)
        }
    }
    
    private func attachPlayerObservers(to player: AVPlayer, item: AVPlayerItem) {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let secs = time.seconds
                if secs.isFinite { self.currentTime = secs }
                if let itemDur = player.currentItem?.duration.seconds, itemDur.isFinite, itemDur > 0 {
                    self.duration = itemDur
                }
            }
        }
        
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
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
    
    private func cleanupPlayerObservers() {
        if let timeObserver, let avPlayer {
            avPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
    }
    
    func togglePlayPause() {
        Haptics.medium()
        isPlaying ? pause() : resume()
    }
    
    func pause() {
        avPlayer?.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }
    
    func resume() {
        avPlayer?.play()
        isPlaying = true
        updateNowPlayingInfo()
    }
    
    func seek(to time: Double) {
        let target = CMTime(seconds: time, preferredTimescale: 600)
        avPlayer?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
        updateNowPlayingInfo()
    }
    
    func addToQueue(_ track: Track, playNext: Bool = false) {
        Haptics.success()
        if playNext {
            queue.insert(track, at: 0)
            showToast("Playing Next: \(track.title)")
        } else {
            queue.append(track)
            showToast("Added to Queue")
        }
    }
    
    func playNext() {
        if !queue.isEmpty {
            play(queue.removeFirst())
            return
        }
        let pool = !libraryTracks.isEmpty ? libraryTracks : trendingTracks
        guard !pool.isEmpty else { return }
        if isShuffle, let random = pool.randomElement() {
            play(random)
            return
        }
        if let current = currentTrack, let idx = pool.firstIndex(where: { $0.id == current.id }) {
            play(pool[(idx + 1) % pool.count])
        } else if let first = pool.first {
            play(first)
        }
    }
    
    func playPrevious() {
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        let pool = !libraryTracks.isEmpty ? libraryTracks : trendingTracks
        guard !pool.isEmpty, let current = currentTrack,
              let idx = pool.firstIndex(where: { $0.id == current.id }) else { return }
        play(pool[(idx - 1 + pool.count) % pool.count])
    }
    
    // MARK: Dynamic Artwork Color Extraction (Muted Apple Music Style)
    private func extractDominantColor(for track: Track) async {
        var uiImage: UIImage?
        if let local = track.localCoverURL {
            uiImage = UIImage(contentsOfFile: local.path)
        } else if let str = track.artworkURLString, let url = URL(string: str),
                  let (data, _) = try? await URLSession.shared.data(from: url) {
            uiImage = UIImage(data: data)
        }
        guard let image = uiImage, let ciImage = CIImage(image: image) else {
            withAnimation(.easeInOut(duration: 0.6)) {
                accentColor = Color(red: 0.28, green: 0.20, blue: 0.44)
            }
            return
        }
        let extent = CIVector(x: ciImage.extent.origin.x, y: ciImage.extent.origin.y, z: ciImage.extent.size.width, w: ciImage.extent.size.height)
        guard let filter = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: ciImage, kCIInputExtentKey: extent]),
              let output = filter.outputImage else { return }
        var bitmap = [UInt8](repeating: 0, count: 4)
        CIContext().render(output, toBitmap: &bitmap, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(red: CGFloat(bitmap[0])/255, green: CGFloat(bitmap[1])/255, blue: CGFloat(bitmap[2])/255, alpha: 1)
            .getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        
        let tuned = UIColor(hue: h, saturation: min(s, 0.58), brightness: min(max(b, 0.25), 0.45), alpha: 1)
        withAnimation(.easeInOut(duration: 0.7)) {
            accentColor = Color(uiColor: tuned)
        }
    }
    
    // MARK: Synced Lyrics (LRCLIB)
    func fetchLyrics(for track: Track) async {
        isLoadingLyrics = true
        defer { isLoadingLyrics = false }
        var comps = URLComponents(string: "https://lrclib.net/api/get")
        comps?.queryItems = [
            URLQueryItem(name: "artist_name", value: track.artist),
            URLQueryItem(name: "track_name", value: track.title)
        ]
        guard let url = comps?.url else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(LRCLibResponse.self, from: data)
            if let synced = decoded.syncedLyrics {
                lyrics = parseLRC(synced)
            } else if let plain = decoded.plainLyrics {
                lyrics = plain.components(separatedBy: .newlines).map { LyricLine(time: 0, text: $0) }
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
                let min = Double(ns.substring(with: match.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: match.range(at: 2))) ?? 0
                let text = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { result.append(LyricLine(time: min * 60 + sec, text: text)) }
            }
        }
        return result
    }
    
    private func updateNowPlayingInfo() {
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
                HomeDiscoverView()
                    .tabItem { Label("Home", systemImage: "house.fill") }
                    .tag(0)
                
                OnlineSearchView()
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
                    .tag(1)
                
                LibraryView(showFileImporter: $showFileImporter)
                    .tabItem { Label("Library", systemImage: "music.note.list") }
                    .tag(2)
            }
            .tint(.white)
            
            // Floating Glass Mini-Player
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
            
            // Top Floating Toast
            if let toast = engine.toastMessage {
                VStack {
                    Text(toast)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .shadow(radius: 10)
                        .padding(.top, 8)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(100)
            }
        }
        .fullScreenCover(isPresented: $showFullPlayer) {
            FullPlayerView()
                .environmentObject(engine)
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task {
                    for url in urls { await engine.importLocalAudio(from: url) }
                }
            }
        }
    }
}

// MARK: - Home / Discover View (Spotify + Apple Music Hybrid)
struct HomeDiscoverView: View {
    @EnvironmentObject var engine: MusiQEngine
    
    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        if hour < 12 { return "Good Morning" }
        if hour < 18 { return "Good Afternoon" }
        return "Good Evening"
    }
    
    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 26) {
                    // Quick Picks Grid (Spotify Style)
                    if !engine.libraryTracks.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Jump Back In")
                                .font(.title3.bold())
                            
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                ForEach(engine.libraryTracks.prefix(6)) { track in
                                    Button { engine.play(track) } label: {
                                        HStack(spacing: 10) {
                                            ArtworkView(track: track, size: 52, radius: 6)
                                            Text(track.title)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Spacer(minLength: 4)
                                        }
                                        .background(Color.white.opacity(0.08))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                }
                            }
                        }
                    }
                    
                    // Trending Full Streams (Apple Music Horizontal Cards)
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Trending Online")
                                .font(.title3.bold())
                            Spacer()
                            if engine.isLoadingTrending {
                                ProgressView().scaleEffect(0.8)
                            }
                        }
                        
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 16) {
                                ForEach(engine.trendingTracks) { track in
                                    VStack(alignment: .leading, spacing: 8) {
                                        ArtworkView(track: track, size: 156, radius: 14)
                                            .shadow(color: .black.opacity(0.4), radius: 8, y: 4)
                                        Text(track.title)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        Text(track.artist)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    .frame(width: 156)
                                    .onTapGesture { engine.play(track) }
                                    .contextMenu {
                                        Button { engine.addToQueue(track, playNext: true) } label: {
                                            Label("Play Next", systemImage: "text.insert")
                                        }
                                        Button { engine.toggleSaveToLibrary(track) } label: {
                                            Label(engine.isSaved(track) ? "Remove from Library" : "Save to Library", systemImage: engine.isSaved(track) ? "checkmark.circle.fill" : "plus.circle")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 120)
            }
            .background(Color(red: 0.06, green: 0.06, blue: 0.08).ignoresSafeArea())
            .navigationTitle(greeting)
        }
    }
}

// MARK: - Online Search View
struct OnlineSearchView: View {
    @EnvironmentObject var engine: MusiQEngine
    @State private var query = ""
    @State private var provider: OnlineProvider = .audius
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Source", selection: $provider) {
                    ForEach(OnlineProvider.allCases, id: \.self) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .onChange(of: provider) { _, _ in
                    Task { await engine.searchOnline(query: query, provider: provider) }
                }
                
                if engine.isSearching {
                    Spacer()
                    ProgressView("Searching \(provider.rawValue)...")
                    Spacer()
                } else if engine.searchResults.isEmpty {
                    Spacer()
                    ContentUnavailableView(
                        query.isEmpty ? "Search Any Song" : "No Results",
                        systemImage: "magnifyingglass",
                        description: Text(query.isEmpty ? "Stream full tracks instantly or browse the catalog." : "Try a different song title or artist.")
                    )
                    Spacer()
                } else {
                    List {
                        ForEach(engine.searchResults) { track in
                            TrackRowView(track: track)
                                .listRowBackground(Color.clear)
                                .onTapGesture { engine.play(track) }
                                .swipeActions(edge: .leading) {
                                    Button { engine.addToQueue(track, playNext: true) } label: {
                                        Label("Play Next", systemImage: "text.insert")
                                    }
                                    .tint(.purple)
                                }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 80) }
                }
            }
            .background(Color(red: 0.06, green: 0.06, blue: 0.08).ignoresSafeArea())
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Songs, artists, albums...")
            .onSubmit(of: .search) {
                Task { await engine.searchOnline(query: query, provider: provider) }
            }
        }
    }
}

// MARK: - Library View
struct LibraryView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Binding var showFileImporter: Bool
    
    var body: some View {
        NavigationStack {
            Group {
                if engine.libraryTracks.isEmpty {
                    ContentUnavailableView {
                        Label("Your Library is Empty", systemImage: "music.note")
                    } description: {
                        Text("Save songs from Search or import local MP3/M4A/FLAC files.")
                    } actions: {
                        Button("Import Local Audio") { showFileImporter = true }
                            .buttonStyle(.borderedProminent)
                            .tint(.purple)
                    }
                } else {
                    List {
                        ForEach(engine.libraryTracks) { track in
                            TrackRowView(track: track)
                                .listRowBackground(Color.clear)
                                .onTapGesture { engine.play(track) }
                                .swipeActions(edge: .leading) {
                                    Button { engine.addToQueue(track, playNext: true) } label: {
                                        Label("Play Next", systemImage: "text.insert")
                                    }
                                    .tint(.purple)
                                }
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        engine.toggleSaveToLibrary(track)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 80) }
                }
            }
            .background(Color(red: 0.06, green: 0.06, blue: 0.08).ignoresSafeArea())
            .navigationTitle("Library")
            .toolbar {
                Button { showFileImporter = true } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                }
            }
        }
    }
}

// MARK: - Track Row
struct TrackRowView: View {
    @EnvironmentObject var engine: MusiQEngine
    let track: Track
    
    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(track: track, size: 50, radius: 8)
            
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(engine.currentTrack?.id == track.id ? .purple : .white)
                    .lineLimit(1)
                Text("\(track.artist) • \(formatTime(track.duration))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            
            Spacer()
            
            Button {
                engine.toggleSaveToLibrary(track)
            } label: {
                Image(systemName: engine.isSaved(track) ? "checkmark.circle.fill" : "plus.circle")
                    .font(.title3)
                    .foregroundStyle(engine.isSaved(track) ? .green : .secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

// MARK: - Floating Mini-Player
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
            
            Button { engine.togglePlayPause() } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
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
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }
}

// MARK: - Full Player View (Apple Music Ambient + 3-Way Deck)
struct FullPlayerView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.dismiss) private var dismiss
    @State private var showLyrics = false
    @State private var showQueue = false
    @State private var vinylAngle: Double = 0
    @State private var isDraggingSlider = false
    @State private var dragValue: Double = 0
    
    var body: some View {
        ZStack {
            // Animated Artwork-Extracted Ambient Gradient
            LinearGradient(
                colors: [engine.accentColor, Color(red: 0.06, green: 0.06, blue: 0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            
            VStack(spacing: 22) {
                // Drag Handle + Visualizer Switcher
                Capsule()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 38, height: 5)
                    .padding(.top, 8)
                    .onTapGesture { dismiss() }
                
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    Spacer()
                    Picker("Deck", selection: $engine.visualizerMode) {
                        ForEach(VisualizerMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 230)
                    Spacer()
                    if let track = engine.currentTrack {
                        Button { engine.toggleSaveToLibrary(track) } label: {
                            Image(systemName: engine.isSaved(track) ? "heart.fill" : "heart")
                                .font(.title3)
                                .foregroundStyle(engine.isSaved(track) ? .pink : .white.opacity(0.85))
                        }
                    }
                }
                .padding(.horizontal, 22)
                
                Spacer()
                
                // 3-Way Hardware Visualizer Deck
                if let track = engine.currentTrack {
                    VisualizerDeckView(track: track, mode: engine.visualizerMode, isPlaying: engine.isPlaying)
                        .id(track.id)
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.92).combined(with: .opacity),
                            removal: .scale(scale: 0.92).combined(with: .opacity)
                        ))
                    
                    // Title & Artist
                    VStack(spacing: 5) {
                        Text(track.title)
                            .font(.title2.bold())
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 8)
                }
                
                // Apple Music-style Scrubber
                VStack(spacing: 8) {
                    GeometryReader { geo in
                        let progress = min(max((isDraggingSlider ? dragValue : engine.currentTime) / max(engine.duration, 1), 0), 1)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.22))
                            Capsule().fill(Color.white).frame(width: geo.size.width * progress)
                        }
                        .frame(height: isDraggingSlider ? 10 : 5)
                        .animation(.spring(response: 0.25), value: isDraggingSlider)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    isDraggingSlider = true
                                    let ratio = min(max(val.location.x / geo.size.width, 0), 1)
                                    dragValue = ratio * engine.duration
                                }
                                .onEnded { val in
                                    let ratio = min(max(val.location.x / geo.size.width, 0), 1)
                                    engine.seek(to: ratio * engine.duration)
                                    isDraggingSlider = false
                                }
                        )
                    }
                    .frame(height: 16)
                    
                    HStack {
                        Text(formatTime(isDraggingSlider ? dragValue : engine.currentTime))
                        Spacer()
                        Text("-\(formatTime(max(engine.duration - (isDraggingSlider ? dragValue : engine.currentTime), 0)))")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.horizontal, 28)
                
                // Transport Controls
                HStack(spacing: 34) {
                    Button {
                        Haptics.light()
                        engine.isShuffle.toggle()
                    } label: {
                        Image(systemName: "shuffle")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(engine.isShuffle ? .purple : .white.opacity(0.6))
                    }
                    
                    Button { engine.playPrevious() } label: {
                        Image(systemName: "backward.fill").font(.title)
                    }
                    
                    Button { engine.togglePlayPause() } label: {
                        Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 68))
                    }
                    
                    Button { engine.playNext() } label: {
                        Image(systemName: "forward.fill").font(.title)
                    }
                    
                    Button {
                        Haptics.light()
                        engine.isRepeat.toggle()
                    } label: {
                        Image(systemName: "repeat")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(engine.isRepeat ? .purple : .white.opacity(0.6))
                    }
                }
                .foregroundStyle(.white)
                
                Spacer()
                
                // Bottom Action Bar (Lyrics + Queue)
                HStack(spacing: 60) {
                    Button { showLyrics = true } label: {
                        Image(systemName: "quote.bubble")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    Button { showQueue = true } label: {
                        Image(systemName: "list.bullet")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                .padding(.bottom, 20)
            }
        }
        .sheet(isPresented: $showLyrics) {
            LyricsSheetView().environmentObject(engine)
        }
        .sheet(isPresented: $showQueue) {
            QueueSheetView().environmentObject(engine)
        }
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
                ArtworkView(track: track, size: 285, radius: 22)
                    .scaleEffect(isPlaying ? 1.0 : 0.94)
                    .shadow(color: .black.opacity(0.5), radius: 24, y: 14)
                    .animation(.spring(response: 0.45, dampingFraction: 0.72), value: isPlaying)
                
            case .vinyl:
                ZStack {
                    // Grooved Vinyl Disc Peeking Out
                    ZStack {
                        Circle()
                            .fill(RadialGradient(colors: [Color(white: 0.14), .black], center: .center, startRadius: 20, endRadius: 120))
                            .frame(width: 230, height: 230)
                        Circle().stroke(Color.white.opacity(0.08), lineWidth: 1).frame(width: 190, height: 190)
                        Circle().stroke(Color.white.opacity(0.08), lineWidth: 1).frame(width: 150, height: 150)
                        ArtworkView(track: track, size: 78, radius: 39)
                        Circle().fill(.black).frame(width: 12, height: 12)
                    }
                    .rotationEffect(.degrees(spin))
                    .offset(x: 62)
                    
                    // Front Sleeve
                    ArtworkView(track: track, size: 230, radius: 16)
                        .offset(x: -42)
                        .shadow(color: .black.opacity(0.6), radius: 16, x: 8)
                }
                .frame(height: 285)
                
            case .cassette:
                ZStack {
                    RoundedRectangle(cornerRadius: 20)
                        .fill(Color(white: 0.12))
                        .frame(width: 300, height: 190)
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.18), lineWidth: 1.5))
                        .shadow(color: .black.opacity(0.5), radius: 18, y: 10)
                    
                    VStack(spacing: 14) {
                        Text(track.title)
                            .font(.caption.weight(.bold))
                            .lineLimit(1)
                            .padding(.horizontal, 16)
                        
                        HStack(spacing: 56) {
                            ForEach(0..<2, id: \.self) { _ in
                                Circle()
                                    .strokeBorder(Color.white.opacity(0.8), style: StrokeStyle(lineWidth: 4, dash: [6, 6]))
                                    .frame(width: 44, height: 44)
                                    .rotationEffect(.degrees(spin))
                            }
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 14)
                        .background(Color.black.opacity(0.65))
                        .clipShape(Capsule())
                    }
                }
                .frame(height: 285)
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
                withAnimation(.easeOut(duration: 0.4)) { spin = spin }
            }
        }
    }
}

// MARK: - Lyrics & Queue Sheets
struct LyricsSheetView: View {
    @EnvironmentObject var engine: MusiQEngine
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationStack {
            Group {
                if engine.isLoadingLyrics {
                    ProgressView("Fetching Lyrics...")
                } else if engine.lyrics.isEmpty {
                    ContentUnavailableView("No Lyrics Found", systemImage: "quote.bubble")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(engine.lyrics) { line in
                                let isActive = abs(engine.currentTime - line.time) < 2.5 && line.time > 0
                                Text(line.text)
                                    .font(isActive ? .title2.bold() : .title3.weight(.semibold))
                                    .foregroundStyle(isActive ? .white : .white.opacity(0.45))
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
                Button("Done") { dismiss() }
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
                        TrackRowView(track: current)
                    }
                }
                Section("Up Next (\(engine.queue.count))") {
                    if engine.queue.isEmpty {
                        Text("Queue is empty. Swipe right on any song to play it next.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(engine.queue) { track in
                            TrackRowView(track: track)
                                .onTapGesture { engine.play(track) }
                        }
                        .onDelete { offsets in
                            engine.queue.remove(atOffsets: offsets)
                        }
                    }
                }
            }
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") { dismiss() }
            }
        }
    }
}

// MARK: - Shared Artwork & Helpers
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
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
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
            Color.purple.opacity(0.28)
            Image(systemName: "music.note")
                .font(.system(size: size * 0.34))
                .foregroundStyle(.white.opacity(0.75))
        }
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let mins = Int(seconds) / 60
    let secs = Int(seconds) % 60
    return String(format: "%d:%02d", mins, secs)
}
