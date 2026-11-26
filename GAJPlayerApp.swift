import SwiftUI
import AVFoundation
import MediaPlayer
import UniformTypeIdentifiers

// MARK: - App Entry Point
@main
struct MusiQApp: App {
    @StateObject private var library = LibraryViewModel()
    
    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(library)
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Models
struct Track: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var artist: String
    var fileName: String
    var coverFileName: String?
    var duration: Double
    var dateAdded: Date
    
    var audioURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(fileName)
    }
    
    var coverURL: URL? {
        guard let coverFileName else { return nil }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Covers", isDirectory: true)
            .appendingPathComponent(coverFileName)
    }
}

struct Playlist: Identifiable, Codable {
    let id: UUID
    var name: String
    var trackIDs: [UUID]
}

struct SpotifyOEmbed: Decodable {
    let title: String
    let thumbnail_url: String?
    let provider_name: String?
}

enum VisualizerMode: String, CaseIterable {
    case sleeve = "Sleeve"
    case cassette = "Cassette"
    case vinyl = "Side Vinyl"
}

// MARK: - Library & Playback Engine
@MainActor
final class LibraryViewModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var tracks: [Track] = []
    @Published var playlists: [Playlist] = []
    @Published var queue: [Track] = []
    @Published var currentTrack: Track?
    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 1
    @Published var visualizerMode: VisualizerMode = .sleeve
    @Published var totalSecondsListened: Double = 0
    
    // Replace with your deployed spotDL / audio resolver endpoint
    @Published var spotifyDownloaderURL: String = "https://your-backend.vercel.app/api/spotify-download"
    
    private var player: AVAudioPlayer?
    private var timer: Timer?
    
    private var docsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var coversURL: URL {
        docsURL.appendingPathComponent("Covers", isDirectory: true)
    }
    private var tracksStoreURL: URL {
        docsURL.appendingPathComponent("musiq_tracks.json")
    }
    private var playlistsStoreURL: URL {
        docsURL.appendingPathComponent("musiq_playlists.json")
    }
    
    override init() {
        super.init()
        try? FileManager.default.createDirectory(at: coversURL, withIntermediateDirectories: true)
        configureAudioSession()
        configureRemoteCommands()
        loadLibrary()
        totalSecondsListened = UserDefaults.standard.double(forKey: "musiq_total_seconds")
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
            guard let pos = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: pos.positionTime) }
            return .success
        }
    }
    
    // MARK: Persistence
    func loadLibrary() {
        if let data = try? Data(contentsOf: tracksStoreURL),
           let decoded = try? JSONDecoder().decode([Track].self, from: data) {
            tracks = decoded.filter { FileManager.default.fileExists(atPath: $0.audioURL.path) }
        }
        if let data = try? Data(contentsOf: playlistsStoreURL),
           let decoded = try? JSONDecoder().decode([Playlist].self, from: data) {
            playlists = decoded
        }
    }
    
    func saveLibrary() {
        if let data = try? JSONEncoder().encode(tracks) {
            try? data.write(to: tracksStoreURL, options: .atomic)
        }
        if let data = try? JSONEncoder().encode(playlists) {
            try? data.write(to: playlistsStoreURL, options: .atomic)
        }
    }
    
    // MARK: Import Audio (Local File or Downloaded Spotify MP3)
    func importAudioFile(from sourceURL: URL, fallbackTitle: String? = nil, fallbackCoverData: Data? = nil) async {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }
        
        let safeName = "\(UUID().uuidString)_\(sourceURL.lastPathComponent)"
        let destination = docsURL.appendingPathComponent(safeName)
        
        do {
            if sourceURL.path != destination.path {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: sourceURL, to: destination)
            }
            
            let asset = AVURLAsset(url: destination)
            let rawDuration = (try? await asset.load(.duration).seconds) ?? 0
            let metadata = (try? await asset.load(.commonMetadata)) ?? []
            
            var title = fallbackTitle ?? sourceURL.deletingPathExtension().lastPathComponent
            var artist = "Unknown Artist"
            var artworkData: Data? = fallbackCoverData
            
            for item in metadata {
                guard let key = item.commonKey else { continue }
                if key == .commonKeyTitle, let val = try? await item.load(.stringValue), !val.isEmpty {
                    title = val
                } else if key == .commonKeyArtist, let val = try? await item.load(.stringValue), !val.isEmpty {
                    artist = val
                } else if key == .commonKeyArtwork, let data = try? await item.load(.dataValue) {
                    artworkData = data
                }
            }
            
            var coverName: String?
            if let artworkData {
                let name = "\(UUID().uuidString).jpg"
                try? artworkData.write(to: coversURL.appendingPathComponent(name), options: .atomic)
                coverName = name
            }
            
            let newTrack = Track(
                id: UUID(),
                title: title,
                artist: artist,
                fileName: safeName,
                coverFileName: coverName,
                duration: rawDuration.isFinite ? rawDuration : 0,
                dateAdded: Date()
            )
            
            tracks.insert(newTrack, at: 0)
            saveLibrary()
        } catch {
            print("Import error:", error)
        }
    }
    
    func deleteTrack(_ track: Track) {
        if currentTrack?.id == track.id {
            stop()
        }
        try? FileManager.default.removeItem(at: track.audioURL)
        if let coverURL = track.coverURL {
            try? FileManager.default.removeItem(at: coverURL)
        }
        tracks.removeAll { $0.id == track.id }
        queue.removeAll { $0.id == track.id }
        saveLibrary()
    }
    
    func createPlaylist(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        playlists.append(Playlist(id: UUID(), name: trimmed, trackIDs: []))
        saveLibrary()
    }
    
    // MARK: Playback Controls
    func play(_ track: Track) {
        do {
            player?.stop()
            let audioPlayer = try AVAudioPlayer(contentsOf: track.audioURL)
            audioPlayer.delegate = self
            audioPlayer.prepareToPlay()
            audioPlayer.play()
            
            player = audioPlayer
            currentTrack = track
            duration = max(audioPlayer.duration, 1)
            currentTime = 0
            isPlaying = true
            startTimer()
            updateNowPlayingInfo()
        } catch {
            print("Playback failed:", error)
        }
    }
    
    func togglePlayPause() {
        isPlaying ? pause() : resume()
    }
    
    func pause() {
        player?.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }
    
    func resume() {
        if player == nil, let first = tracks.first {
            play(first)
            return
        }
        player?.play()
        isPlaying = true
        updateNowPlayingInfo()
    }
    
    func stop() {
        player?.stop()
        player = nil
        currentTrack = nil
        isPlaying = false
        currentTime = 0
        timer?.invalidate()
    }
    
    func seek(to time: Double) {
        player?.currentTime = time
        currentTime = time
        updateNowPlayingInfo()
    }
    
    func playNext() {
        if !queue.isEmpty {
            let next = queue.removeFirst()
            play(next)
            return
        }
        guard let current = currentTrack,
              let idx = tracks.firstIndex(where: { $0.id == current.id }),
              !tracks.isEmpty else { return }
        let nextIdx = (idx + 1) % tracks.count
        play(tracks[nextIdx])
    }
    
    func playPrevious() {
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        guard let current = currentTrack,
              let idx = tracks.firstIndex(where: { $0.id == current.id }),
              !tracks.isEmpty else { return }
        let prevIdx = (idx - 1 + tracks.count) % tracks.count
        play(tracks[prevIdx])
    }
    
    func addToQueue(_ track: Track, playNext: Bool = false) {
        if playNext {
            queue.insert(track, at: 0)
        } else {
            queue.append(track)
        }
    }
    
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.playNext()
        }
    }
    
    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                if self.isPlaying {
                    self.totalSecondsListened += 0.5
                    UserDefaults.standard.set(self.totalSecondsListened, forKey: "musiq_total_seconds")
                }
            }
        }
    }
    
    private func updateNowPlayingInfo() {
        guard let track = currentTrack else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let coverURL = track.coverURL, let image = UIImage(contentsOfFile: coverURL.path) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

// MARK: - Root Tab View
struct RootTabView: View {
    @EnvironmentObject var library: LibraryViewModel
    @State private var selectedTab = 1
    @State private var showFullPlayer = false
    @State private var showFileImporter = false
    @State private var showSpotifySheet = false
    
    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                PlaylistsView()
                    .tabItem { Label("Playlists", systemImage: "music.note.list") }
                    .tag(0)
                
                SongsView(
                    showFileImporter: $showFileImporter,
                    showSpotifySheet: $showSpotifySheet
                )
                .tabItem { Label("Songs", systemImage: "music.note") }
                .tag(1)
                
                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .tag(2)
                
                StatsView()
                    .tabItem { Label("Stats", systemImage: "chart.bar.fill") }
                    .tag(3)
            }
            .tint(.purple)
            
            if let current = library.currentTrack {
                MiniPlayerBar(track: current)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 56)
                    .onTapGesture { showFullPlayer = true }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                Task {
                    for url in urls {
                        await library.importAudioFile(from: url)
                    }
                }
            }
        }
        .sheet(isPresented: $showSpotifySheet) {
            SpotifyImportSheet()
                .environmentObject(library)
        }
        .fullScreenCover(isPresented: $showFullPlayer) {
            FullPlayerView()
                .environmentObject(library)
        }
    }
}

// MARK: - Songs View
struct SongsView: View {
    @EnvironmentObject var library: LibraryViewModel
    @Binding var showFileImporter: Bool
    @Binding var showSpotifySheet: Bool
    @State private var searchText = ""
    
    var filteredTracks: [Track] {
        if searchText.isEmpty { return library.tracks }
        return library.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.artist.localizedCaseInsensitiveContains(searchText)
        }
    }
    
    var body: some View {
        NavigationStack {
            Group {
                if library.tracks.isEmpty {
                    ContentUnavailableView {
                        Label("No Songs Yet", systemImage: "music.note")
                    } description: {
                        Text("Import audio files from your device or download directly from Spotify.")
                    } actions: {
                        HStack(spacing: 12) {
                            Button("Import Files") { showFileImporter = true }
                                .buttonStyle(.borderedProminent)
                                .tint(.purple)
                            Button("From Spotify") { showSpotifySheet = true }
                                .buttonStyle(.borderedProminent)
                                .tint(.green)
                        }
                    }
                } else {
                    List {
                        ForEach(filteredTracks) { track in
                            TrackRow(track: track)
                                .contentShape(Rectangle())
                                .onTapGesture { library.play(track) }
                                .swipeActions(edge: .leading) {
                                    Button {
                                        library.addToQueue(track, playNext: true)
                                    } label: {
                                        Label("Play Next", systemImage: "text.insert")
                                    }
                                    .tint(.purple)
                                }
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        library.deleteTrack(track)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                        }
                    }
                    .listStyle(.plain)
                    .searchable(text: $searchText, prompt: "Search songs or artists")
                }
            }
            .navigationTitle("Songs")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showFileImporter = true
                        } label: {
                            Label("Import Audio Files", systemImage: "folder.badge.plus")
                        }
                        
                        Button {
                            showSpotifySheet = true
                        } label: {
                            Label("Import from Spotify", systemImage: "arrow.down.circle")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
        }
    }
}

struct TrackRow: View {
    let track: Track
    
    var body: some View {
        HStack(spacing: 12) {
            TrackArtworkView(coverURL: track.coverURL, size: 48, cornerRadius: 8)
            
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.headline)
                    .lineLimit(1)
                Text("\(track.artist) • \(formatTime(track.duration))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Import from Spotify Sheet
struct SpotifyImportSheet: View {
    @EnvironmentObject var library: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    
    @State private var spotifyURL: String = ""
    @State private var preview: SpotifyOEmbed?
    @State private var isLoadingPreview: Bool = false
    @State private var isDownloading: Bool = false
    @State private var statusMessage: String = ""
    @State private var errorMessage: String?
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Spotify Track URL")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    
                    HStack {
                        TextField("https://open.spotify.com/track/...", text: $spotifyURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: spotifyURL) { _, newValue in
                                Task { await fetchPreviewIfValid(newValue) }
                            }
                        
                        if !spotifyURL.isEmpty {
                            Button {
                                spotifyURL = ""
                                preview = nil
                                errorMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                
                if isLoadingPreview {
                    ProgressView("Loading Spotify preview...")
                        .font(.caption)
                } else if let preview {
                    HStack(spacing: 14) {
                        if let thumb = preview.thumbnail_url, let url = URL(string: thumb) {
                            AsyncImage(url: url) { img in
                                img.resizable().scaledToFill()
                            } placeholder: {
                                Color.gray.opacity(0.2)
                            }
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        
                        VStack(alignment: .leading, spacing: 4) {
                            Text(preview.title)
                                .font(.headline)
                                .lineLimit(2)
                            Text("Spotify Track")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                
                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                
                if !statusMessage.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                
                Button {
                    Task { await downloadFromSpotify() }
                } label: {
                    HStack {
                        Image(systemName: "arrow.down.circle.fill")
                        Text(isDownloading ? "Downloading..." : "Download to Library")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(spotifyURL.isEmpty || isDownloading ? Color.gray.opacity(0.4) : Color.green)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .disabled(spotifyURL.isEmpty || isDownloading)
                
                Spacer()
            }
            .padding()
            .navigationTitle("Import from Spotify")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
    
    private func fetchPreviewIfValid(_ rawURL: String) async {
        guard rawURL.contains("spotify.com/"),
              let encoded = rawURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://open.spotify.com/oembed?url=\(encoded)") else {
            preview = nil
            return
        }
        isLoadingPreview = true
        defer { isLoadingPreview = false }
        
        if let (data, _) = try? await URLSession.shared.data(from: url),
           let decoded = try? JSONDecoder().decode(SpotifyOEmbed.self, from: data) {
            preview = decoded
        }
    }
    
    private func downloadFromSpotify() async {
        guard spotifyURL.contains("spotify.com/") else {
            errorMessage = "Please paste a valid Spotify link."
            return
        }
        guard let endpoint = URL(string: library.spotifyDownloaderURL) else {
            errorMessage = "Invalid downloader endpoint URL in Settings."
            return
        }
        
        errorMessage = nil
        isDownloading = true
        statusMessage = "Downloading audio & cover art..."
        
        do {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["url": spotifyURL])
            
            let (tempURL, response) = try await URLSession.shared.download(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            
            var coverData: Data?
            if let thumb = preview?.thumbnail_url, let thumbURL = URL(string: thumb) {
                coverData = try? await URLSession.shared.data(from: thumbURL).0
            }
            
            let suggestedName = http.suggestedFilename ?? "\(preview?.title ?? "spotify_track").mp3"
            let stagingURL = FileManager.default.temporaryDirectory.appendingPathComponent(suggestedName)
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try FileManager.default.removeItem(at: stagingURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: stagingURL)
            
            await library.importAudioFile(
                from: stagingURL,
                fallbackTitle: preview?.title,
                fallbackCoverData: coverData
            )
            
            isDownloading = false
            statusMessage = ""
            dismiss()
        } catch {
            isDownloading = false
            statusMessage = ""
            errorMessage = "Download failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - Mini Player & Full Player
struct MiniPlayerBar: View {
    @EnvironmentObject var library: LibraryViewModel
    let track: Track
    
    var body: some View {
        HStack(spacing: 12) {
            TrackArtworkView(coverURL: track.coverURL, size: 42, cornerRadius: 8)
            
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
            
            Button { library.togglePlayPause() } label: {
                Image(systemName: library.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
            }
            .padding(.trailing, 8)
            
            Button { library.playNext() } label: {
                Image(systemName: "forward.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(radius: 8)
    }
}

struct FullPlayerView: View {
    @EnvironmentObject var library: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.16, green: 0.12, blue: 0.24), Color(red: 0.06, green: 0.06, blue: 0.08)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            
            VStack(spacing: 24) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Picker("Mode", selection: $library.visualizerMode) {
                        ForEach(VisualizerMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                    Spacer()
                    Color.clear.frame(width: 24, height: 24)
                }
                .padding(.horizontal)
                
                Spacer()
                
                if let track = library.currentTrack {
                    TrackArtworkView(
                        coverURL: track.coverURL,
                        size: 270,
                        cornerRadius: library.visualizerMode == .vinyl ? 135 : 20
                    )
                    .shadow(radius: 20)
                    
                    VStack(spacing: 6) {
                        Text(track.title)
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                        Text(track.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)
                }
                
                VStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { library.currentTime },
                            set: { library.seek(to: $0) }
                        ),
                        in: 0...max(library.duration, 1)
                    )
                    .tint(.white)
                    
                    HStack {
                        Text(formatTime(library.currentTime))
                        Spacer()
                        Text("-\(formatTime(max(library.duration - library.currentTime, 0)))")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 28)
                
                HStack(spacing: 48) {
                    Button { library.playPrevious() } label: {
                        Image(systemName: "backward.fill").font(.title)
                    }
                    Button { library.togglePlayPause() } label: {
                        Image(systemName: library.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 64))
                    }
                    Button { library.playNext() } label: {
                        Image(systemName: "forward.fill").font(.title)
                    }
                }
                .foregroundStyle(.white)
                
                Spacer()
            }
            .padding(.top, 16)
        }
    }
}

// MARK: - Playlists, Settings & Stats Views
struct PlaylistsView: View {
    @EnvironmentObject var library: LibraryViewModel
    @State private var showNewAlert = false
    @State private var newName = ""
    
    var body: some View {
        NavigationStack {
            Group {
                if library.playlists.isEmpty {
                    ContentUnavailableView("No Playlists Yet", systemImage: "music.note.list", description: Text("Tap + to create a playlist."))
                } else {
                    List(library.playlists) { playlist in
                        Text(playlist.name)
                    }
                }
            }
            .navigationTitle("Playlists")
            .toolbar {
                Button { showNewAlert = true } label: {
                    Image(systemName: "plus")
                }
            }
            .alert("New Playlist", isPresented: $showNewAlert) {
                TextField("Playlist name", text: $newName)
                Button("Create") {
                    library.createPlaylist(name: newName)
                    newName = ""
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var library: LibraryViewModel
    
    var body: some View {
        NavigationStack {
            Form {
                Section("Spotify Importer Backend") {
                    TextField("Downloader API URL", text: $library.spotifyDownloaderURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle("Settings")
        }
    }
}

struct StatsView: View {
    @EnvironmentObject var library: LibraryViewModel
    
    var body: some View {
        NavigationStack {
            List {
                Section("Listening Time") {
                    HStack {
                        Text("Minutes Listened")
                        Spacer()
                        Text("\(Int(library.totalSecondsListened / 60)) min")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Total Tracks")
                        Spacer()
                        Text("\(library.tracks.count)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Stats")
        }
    }
}

// MARK: - Shared Helpers
struct TrackArtworkView: View {
    let coverURL: URL?
    let size: CGFloat
    let cornerRadius: CGFloat
    
    var body: some View {
        Group {
            if let coverURL, let uiImage = UIImage(contentsOfFile: coverURL.path) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.purple.opacity(0.25)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.35))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let mins = Int(seconds) / 60
    let secs = Int(seconds) % 60
    return String(format: "%d:%02d", mins, secs)
}
