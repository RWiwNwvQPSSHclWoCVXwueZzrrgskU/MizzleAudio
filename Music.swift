
import SwiftUI
import Combine
import CryptoKit
import CommonCrypto
import ImageIO
import UniformTypeIdentifiers
import PDFKit
import Carbon.HIToolbox
import LocalAuthentication
import Security
import CoreImage
import AVKit
import PhotosUI
import Speech
import Vision
import AVFoundation
import CoreAudio
import MediaPlayer
import UserNotifications
import IOKit.pwr_mgt

// MARK: - Music player

/// One song in a music playlist.
struct MusicTrack: Identifiable, Equatable {
    let id = UUID()
    var url: URL
    var title: String
    var artist = ""
    var album = ""
    var duration: Double = 0
    var missing = false
    var rating = 0
    var plays = 0
    /// A song played from an attachment. Its decrypted copy lives in a private temporary folder, and it is not saved in any playlist.
    var temporary = false
    var attachmentID: UUID?

    var format: String { url.pathExtension.uppercased() }
}

/// The part of a song's tags that is kept between runs.
struct CachedTag: Codable {
    var t: String?
    var a: String?
    var b: String?
    var d: Double = 0
    var g: Double?
}

/// What is read from a song's tags.
struct MusicTags {
    var title: String?
    var artist: String?
    var album: String?
    var duration: Double = 0
    var artwork: Data?
    var lyrics: String?
    var replayGain: Double?      // dB, from a REPLAYGAIN_TRACK_GAIN tag when the song has one
}

/// Title, artist, album and cover that you changed inside Mizzle. The song file itself is never modified.
struct TrackEdit: Codable, Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var artwork: Data?          // a small JPEG
}

struct LyricLine: Identifiable {
    let id = UUID()
    var time: Double?
    var text: String
}

struct TrackStats: Codable, Equatable {
    var rating = 0
    var plays = 0
    var lastPlayed: Date?
    var added: Date?
}

struct PlaylistData: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var paths: [String]
    var lastUsed: Date?      // when it was last opened, so the ones you go back to come first
}

/// One song play, for the listening history. Kept with the music library (encrypted when the library is in the vault).
struct PlayEvent: Codable, Identifiable, Equatable {
    var id = UUID()
    var path: String
    var title: String
    var artist: String
    var date: Date
}

enum MusicHistory {
    /// Off until it is switched on in Music > Options.
    static let enabledKey = "musicHistoryOn"
    /// The newest plays that are kept; older ones are dropped.
    static let limit = 1000
    static var isOn: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
}

struct WatchedFolder: Codable, Equatable {
    var path: String
    var playlistID: UUID?
    var seen: [String]
}

/// Everything the music player remembers between launches (kept in the app's settings, or encrypted with the vault's key).
/// Where the music library details (playlists, ratings, play counts, watched folders and so on) are kept: in a file of
/// their own, not in the app's preferences, so a very large library stays fast. With "keep playlists in the vault"
/// on, the file is encrypted with the vault's key; otherwise it is plain JSON.
enum MusicLibraryFile {
    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Mizzle Music", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static var plainURL: URL { folder.appendingPathComponent("Music Library.json") }
    static var encryptedURL: URL { folder.appendingPathComponent("Music Library.enc") }
    /// What was read from the song files (title, artist, album, length), so it need not be read again.
    static var tagsPlainURL: URL { folder.appendingPathComponent("Music Tags.json") }
    static var tagsEncryptedURL: URL { folder.appendingPathComponent("Music Tags.enc") }
    static var allURLs: [URL] { [plainURL, encryptedURL, tagsPlainURL, tagsEncryptedURL] }

    /// First launch only: brings over the playlists and song details saved by the music player that used to be inside
    /// Mizzle (the plain copies; a library kept encrypted inside a Mizzle vault cannot be read from here).
    static func migrateFromMizzleIfNeeded() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: plainURL.path) else { return }
        let old = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mizzle", isDirectory: true)
        for name in ["Music Library.json", "Music Tags.json"] {
            let source = old.appendingPathComponent(name)
            if fm.fileExists(atPath: source.path) {
                try? fm.copyItem(at: source, to: folder.appendingPathComponent(name))
            }
        }
    }
    /// All writes happen here, one after another, off the main thread.
    static let queue = DispatchQueue(label: "mizzle.musiclibrary.write", qos: .utility)

    /// Waits until every pending write has finished (used when Mizzle quits).
    static func flush() { queue.sync {} }

    /// Set after library files are restored from a backup: nothing more is written until Mizzle is reopened,
    /// so the restored details are not overwritten by what the player still holds in memory.
    static var writesPaused = false

    /// Copies the library file(s) into a folder (for backups).
    static func copy(to directory: URL) {
        let fm = FileManager.default
        for url in allURLs where fm.fileExists(atPath: url.path) {
            let target = directory.appendingPathComponent(url.lastPathComponent)
            try? fm.removeItem(at: target)
            try? fm.copyItem(at: url, to: target)
        }
    }

    /// Puts library file(s) from a folder back. Returns how many were restored.
    @discardableResult
    static func restore(from directory: URL) -> Int {
        let fm = FileManager.default
        var n = 0
        queue.sync {
            for url in allURLs {
                let source = directory.appendingPathComponent(url.lastPathComponent)
                guard fm.fileExists(atPath: source.path) else { continue }
                try? fm.removeItem(at: url)
                if (try? fm.copyItem(at: source, to: url)) != nil { n += 1 }
            }
        }
        if n > 0 { writesPaused = true }
        return n
    }
}

struct MusicLibraryData: Codable {
    var playlists: [PlaylistData] = []
    var activeID: UUID?
    var currentPath: String?
    var currentPosition: Double = 0
    var stats: [String: TrackStats] = [:]
    var positions: [String: Double] = [:]
    var watched: [WatchedFolder] = []
    var eqMemory: [String: [Double]] = [:]
    var customPresets: [String: [Double]] = [:]
    var edits: [String: TrackEdit]? = nil
    var history: [PlayEvent]? = nil
}

/// Ready-made settings for the equalizer. They are written as ten bands (31 Hz up to 16 kHz) and spread across the 24 bands.
enum EQPreset: String, CaseIterable, Identifiable {
    case flat = "Flat"
    case bass = "Bass boost"
    case treble = "Treble boost"
    case vocal = "Vocal"
    case rock = "Rock"
    case pop = "Pop"
    case jazz = "Jazz"
    case classical = "Classical"
    case dance = "Dance"
    case loudness = "Loudness"

    var id: String { rawValue }

    var gains: [Double] {
        MusicPlayer.resample(tenBand) ?? Array(repeating: 0, count: MusicPlayer.bandCount)
    }

    private var tenBand: [Double] {
        switch self {
        case .flat:      return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .bass:      return [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]
        case .treble:    return [0, 0, 0, 0, 0, 1, 3, 5, 6, 7]
        case .vocal:     return [-2, -2, -1, 1, 3, 4, 3, 1, 0, -1]
        case .rock:      return [5, 4, 2, -1, -2, -1, 2, 4, 5, 6]
        case .pop:       return [-1, 1, 3, 4, 2, 0, -1, -1, 1, 2]
        case .jazz:      return [3, 2, 1, 2, -2, -2, 0, 1, 2, 3]
        case .classical: return [4, 3, 2, 1, -1, -1, 0, 2, 3, 4]
        case .dance:     return [6, 5, 2, 0, 0, -3, -4, -4, 0, 0]
        case .loudness:  return [6, 4, 0, 0, -2, 0, -1, -5, 5, 1]
        }
    }
}

enum MusicSortKey: String, CaseIterable, Identifiable {
    case title = "Title"
    case artist = "Artist"
    case album = "Album"
    case duration = "Length"
    case rating = "Rating"
    case plays = "Play count"
    case fileName = "File name"
    case format = "Format"
    var id: String { rawValue }
}

/// The playing position. Kept apart from the player so the playlist is not redrawn every tick.
final class MusicClock: ObservableObject {
    @Published var position: Double = 0
}

/// The output level, the spectrum bars (with falling peak caps) and a slice of the waveform. Kept apart for the same reason.
final class MusicMeter: ObservableObject {
    static let barCount = 24
    static let waveCount = 128
    @Published private(set) var level: Float = 0
    @Published private(set) var bars: [Float] = Array(repeating: 0, count: MusicMeter.barCount)
    @Published private(set) var peaks: [Float] = Array(repeating: 0, count: MusicMeter.barCount)
    @Published private(set) var wave: [Float] = Array(repeating: 0, count: MusicMeter.waveCount)
    private var hold = [Int](repeating: 0, count: MusicMeter.barCount)

    func update(level newLevel: Float, bars newBars: [Float], wave newWave: [Float]) {
        let waveQuiet = !newWave.contains { abs($0) > 0.004 } && !wave.contains { abs($0) > 0.004 }
        let silent = newLevel < 0.0005 && level < 0.0005 && waveQuiet
            && !bars.contains { $0 > 0.01 } && !peaks.contains { $0 > 0.01 }
        if silent { return }
        level = max(newLevel, level * 0.8)
        var merged = bars
        var caps = peaks
        for i in merged.indices where newBars.indices.contains(i) {
            merged[i] = max(newBars[i], merged[i] * 0.84)      // jumps up at once, falls away quickly
            if merged[i] >= caps[i] {
                caps[i] = merged[i]
                hold[i] = 22                                    // the cap hangs for about a third of a second
            } else if hold[i] > 0 {
                hold[i] -= 1
            } else {
                caps[i] = max(merged[i], caps[i] - 0.025)
            }
        }
        bars = merged
        peaks = caps
        if newWave.count == Self.waveCount { wave = newWave }
    }

    func reset() {
        level = 0
        bars = Array(repeating: 0, count: Self.barCount)
        peaks = Array(repeating: 0, count: Self.barCount)
        wave = Array(repeating: 0, count: Self.waveCount)
        hold = [Int](repeating: 0, count: Self.barCount)
    }
}

/// Small album-art thumbnails for the playlist rows, loaded when a row first appears.
final class MusicArtworkCache: ObservableObject {
    static let shared = MusicArtworkCache()
    @Published private(set) var version = 0
    private let cache = NSCache<NSString, NSImage>()
    private var inFlight = Set<String>()
    private var withoutArt = Set<String>()
    // Larger covers for the album view. Recent ones are kept in memory; all are also saved on disk (see Saved covers).
    private let coverCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 4000      // enough for a 4,000-album wall; macOS still empties it if memory runs short
        return c
    }()
    private var coverInFlight = Set<String>()
    private var coverWithout = Set<String>()
    // The saved covers' small JPEG files, kept in memory once read (about 25 KB each). When a decoded cover
    // has been dropped from `coverCache`, it is made again from these at once, instead of being read from
    // disk in the background, which made covers flash off and on while scrolling.
    private var coverJPEG: [String: Data] = [:]

    func cover(for url: URL) -> NSImage? {
        let key = url.path
        if let image = coverCache.object(forKey: key as NSString) { return image }
        if let data = coverJPEG[key], let image = NSImage(data: data) {
            coverCache.setObject(image, forKey: key as NSString)
            return image
        }
        if coverWithout.contains(key) || coverInFlight.contains(key) { return nil }
        if let data = MusicPlayer.shared.edit(forPath: key)?.artwork, let big = MusicArtworkCache.thumbnail(data, side: 320) {
            coverCache.setObject(big, forKey: key as NSString)
            return big
        }
        coverInFlight.insert(key)
        Task.detached {
            let data = await MusicArtworkCache.coverData(url)
            let big = data.flatMap { MusicArtworkCache.decoded(data: $0) }
            await MainActor.run { MusicArtworkCache.shared.finishCover(key, big, data) }
        }
        return nil
    }

    // MARK: Saved covers
    // The covers are kept as small pictures in the Mac's Caches folder so the album wall opens straight away.
    // They are NOT encrypted, on purpose: they are only album art, and the music itself is outside the vault too.

    private static var coverFolder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Mizzle Album Covers", isDirectory: true)
    }

    /// A name for a song's saved cover. It changes if the song file is replaced or edited, so a new cover is picked up.
    private static func coverKey(for url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let stamp = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let text = "\(url.path)|\(size)|\(Int(stamp))"
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The saved cover's JPEG if there is one; otherwise reads the cover from the song, saves it, and returns it.
    /// Songs with no cover are remembered with an empty ".none" file, so they are not read again.
    private static func coverData(_ url: URL) async -> Data? {
        let key = coverKey(for: url)
        let folder = coverFolder
        let saved = folder.appendingPathComponent(key + ".jpg")
        let none = folder.appendingPathComponent(key + ".none")
        if let data = try? Data(contentsOf: saved), !data.isEmpty { return data }
        if FileManager.default.fileExists(atPath: none.path) { return nil }
        let tags = await MusicPlayer.readTags(url: url, basic: false, artwork: true, lyrics: false)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let art = tags.artwork, let big = thumbnail(art, side: 320),
           let tiff = big.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) {
            try? jpeg.write(to: saved, options: .atomic)
            return jpeg
        }
        try? Data().write(to: none)
        return nil
    }

    // MARK: Getting every cover

    @Published private(set) var fetchingAll = false
    private var fetchAllTask: Task<Void, Never>?

    /// true: this song's cover is already saved. false: it is known to have none. nil: not looked at yet.
    /// (Used to skip songs with no cover quickly.)
    private static func savedCoverState(_ url: URL) -> Bool? {
        let key = coverKey(for: url)
        let fm = FileManager.default
        if fm.fileExists(atPath: coverFolder.appendingPathComponent(key + ".jpg").path) { return true }
        if fm.fileExists(atPath: coverFolder.appendingPathComponent(key + ".none").path) { return false }
        return nil
    }

    /// Reads and saves the cover of every album, a few albums at a time, into the usual covers folder
    /// (Library/Caches/Mizzle Album Covers), so the whole album wall shows its pictures straight away.
    /// Each album is given as its songs; the first of its first three songs that has a cover is used.
    /// Albums whose cover is already saved are skipped. Progress shows in the bottom bar.
    func fetchAllCovers(_ albums: [[URL]]) {
        guard fetchAllTask == nil, !albums.isEmpty else { return }
        let status = MusicLoadStatus.shared
        status.coverPercent = 0
        fetchingAll = true
        fetchAllTask = Task.detached(priority: .utility) {
            let total = albums.count
            var done = 0
            for start in stride(from: 0, to: total, by: 6) {
                if Task.isCancelled { break }
                let batch = Array(albums[start..<min(start + 6, total)])
                let got = await withTaskGroup(of: (String, Data)?.self) { group -> [(String, Data)] in
                    for urls in batch {
                        group.addTask {
                            for url in urls.prefix(3) {
                                // A song known to have no cover is skipped; otherwise its saved cover is read,
                                // or made now. Either way it is kept in memory for smooth scrolling.
                                if MusicArtworkCache.savedCoverState(url) == false { continue }
                                if let data = await MusicArtworkCache.coverData(url) { return (url.path, data) }
                            }
                            return nil
                        }
                    }
                    var found: [(String, Data)] = []
                    for await item in group { if let item { found.append(item) } }
                    return found
                }
                done += batch.count
                let p = min(99, done * 100 / total)
                await MainActor.run {
                    let art = MusicArtworkCache.shared
                    for (key, data) in got { art.coverJPEG[key] = data }
                    if status.coverPercent != p { status.coverPercent = p }
                }
            }
            await MainActor.run {
                let art = MusicArtworkCache.shared
                status.coverPercent = nil
                art.fetchAllTask = nil
                art.fetchingAll = false
                art.coverWithout.removeAll()      // look again: covers found now are on disk
                art.version += 1
            }
        }
    }

    func stopFetchingCovers() {
        fetchAllTask?.cancel()
    }

    /// Decodes a cover here, in the background, so scrolling doesn't have to decode it.
    private static func decoded(data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private var redrawScheduled = false
    /// Redraws the covers at most five times a second, however many arrive, instead of once per cover.
    private func scheduleRedraw() {
        guard !redrawScheduled else { return }
        redrawScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.redrawScheduled = false
            self?.version += 1
        }
    }

    /// Deletes the saved covers. They are made again the next time the album wall is opened.
    func clearSavedCovers() {
        try? FileManager.default.removeItem(at: MusicArtworkCache.coverFolder)
        coverCache.removeAllObjects()
        coverJPEG.removeAll()
        coverWithout.removeAll()
        version += 1
    }

    private func finishCover(_ key: String, _ image: NSImage?, _ data: Data? = nil) {
        coverInFlight.remove(key)
        if let data { coverJPEG[key] = data }
        if let image {
            coverCache.setObject(image, forKey: key as NSString)
            scheduleRedraw()
        } else {
            coverWithout.insert(key)
        }
    }

    func image(for url: URL) -> NSImage? {
        let key = url.path
        if let image = cache.object(forKey: key as NSString) { return image }
        if withoutArt.contains(key) || inFlight.contains(key) { return nil }
        if let data = MusicPlayer.shared.edit(forPath: key)?.artwork, let thumb = MusicArtworkCache.thumbnail(data) {
            cache.setObject(thumb, forKey: key as NSString)
            return thumb
        }
        inFlight.insert(key)
        Task.detached {
            let tags = await MusicPlayer.readTags(url: url, basic: false, artwork: true, lyrics: false)
            let thumb = tags.artwork.flatMap { MusicArtworkCache.thumbnail($0) }
            await MainActor.run { MusicArtworkCache.shared.finish(key, thumb) }
        }
        return nil
    }

    /// Drops what is remembered for a song, so a changed cover shows up.
    func forget(_ url: URL) {
        cache.removeObject(forKey: url.path as NSString)
        withoutArt.remove(url.path)
        coverCache.removeObject(forKey: url.path as NSString)
        coverJPEG[url.path] = nil
        coverWithout.remove(url.path)
        version += 1
    }

    private func finish(_ key: String, _ image: NSImage?) {
        inFlight.remove(key)
        if let image {
            cache.setObject(image, forKey: key as NSString)
            scheduleRedraw()
        } else {
            withoutArt.insert(key)
        }
    }

    private static func thumbnail(_ data: Data, side: CGFloat = 48) -> NSImage? {
        guard let source = NSImage(data: data) else { return nil }
        let size = NSSize(width: side, height: side)
        let out = NSImage(size: size)
        out.lockFocus()
        source.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        out.unlockFocus()
        return out
    }
}

/// One of the two "decks" the player uses, so the next song can start while the last one fades out.
private final class MusicDeck {
    let node = AVAudioPlayerNode()
    var file: AVAudioFile?
    var startFrame: AVAudioFramePosition = 0
    var generation = 0
    var trim: Float = 1      // volume levelling
    var fade: Float = 1      // crossfades and pause fades
    var sampleRate: Double { file?.processingFormat.sampleRate ?? 44100 }

    func applyVolume() { node.volume = trim * fade }
}

/// A music player built on AVAudioEngine: MP3, AAC/M4A, ALAC, FLAC, WAV and AIFF, with a ten-band equalizer,
/// crossfade, playlists, a queue, lyrics and more. Playback carries on while the vault is locked and while the player window is closed.
/// What the player is loading right now, shown in the middle of the bar at the bottom of the window.
/// Kept apart from MusicPlayer so the bar can update without redrawing the song list.
final class MusicLoadStatus: ObservableObject {
    static let shared = MusicLoadStatus()
    @Published fileprivate(set) var finding = false     // looking through folders for songs
    @Published fileprivate(set) var found = 0           // songs found so far while looking
    @Published fileprivate(set) var percent: Int?       // reading the songs' details; nil when nothing is loading
    @Published fileprivate(set) var coverPercent: Int?  // getting every album's cover; nil when not doing that
    var busy: Bool { finding || percent != nil || coverPercent != nil }
}

final class MusicPlayer: ObservableObject {
    static let shared = MusicPlayer()

    /// The equalizer has 24 bands, spaced evenly (on a musical scale) from 32 Hz to 16 kHz.
    static let bandCount = 24
    static let bandFrequencies: [Float] = (0..<24).map { (i: Int) -> Float in
        let raw = 32 * pow(500.0, Double(i) / 23)
        let step = raw >= 1000 ? 100.0 : (raw >= 100 ? 5.0 : 1.0)
        return Float((raw / step).rounded() * step)
    }
    static let bandLabels: [String] = bandFrequencies.map { (f: Float) -> String in
        if f < 1000 { return String(Int(f)) }
        let k = Double(f) / 1000
        return k.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(k))k" : String(format: "%.1fk", k)
    }
    /// The ten bands of the earlier equalizer, so saved settings can be carried over.
    static let legacyFrequencies: [Double] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    /// Turns saved gains into 24 bands: 24 values are used as they are, and the earlier ten are spread out smoothly.
    static func resample(_ g: [Double]) -> [Double]? {
        if g.count == bandCount { return g }
        guard g.count == legacyFrequencies.count else { return nil }
        let old = legacyFrequencies.map { log2($0) }
        return bandFrequencies.map { (f: Float) -> Double in
            let x = log2(Double(f))
            if x <= old[0] { return g[0] }
            if x >= old[old.count - 1] { return g[g.count - 1] }
            let hi = old.firstIndex { $0 >= x } ?? old.count - 1
            let lo = max(0, hi - 1)
            let t = (x - old[lo]) / (old[hi] - old[lo])
            return ((g[lo] + (g[hi] - g[lo]) * t) * 2).rounded() / 2
        }
    }
    static let knownExtensions: Set<String> = ["mp3", "aac", "m4a", "flac", "wav", "aiff", "aif", "caf", "alac", "m4b"]
    static let barFrequencies: [Double] = (0..<MusicMeter.barCount).map { 40 * pow(400.0, Double($0) / Double(MusicMeter.barCount - 1)) }

    let clock = MusicClock()
    let meter = MusicMeter()
    // Audio-thread state for the analyser: the last 2048 samples, a smoothing window, and what has not been shown yet.
    fileprivate var analysisWindow = [Float](repeating: 0, count: 2048)
    fileprivate let hann: [Double] = (0..<2048).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / 2047) }
    fileprivate var pendingLevel: Float = 0
    fileprivate var pendingBars = [Float](repeating: 0, count: MusicMeter.barCount)
    fileprivate var lastPublish = CFAbsoluteTimeGetCurrent()


    // MARK: Published state

    @Published private(set) var tracks: [MusicTrack] = [] { didSet { tracksRevision &+= 1; scheduleSave() } }
    /// Goes up by one every time `tracks` changes, so views can keep sorted and grouped copies until it does.
    private(set) var tracksRevision = 0
    @Published private(set) var playlists: [PlaylistData] = []
    @Published private(set) var activePlaylistID: UUID?
    @Published private(set) var queue: [MusicTrack] = []
    @Published private(set) var libraryHidden = false
    @Published private(set) var vaultLocked = false { didSet { updateNowPlayingInfo() } }

    @Published private(set) var nowPlaying: MusicTrack? { didSet { noteShuffleHistory() } }
    @Published private(set) var nowTint: NSColor?
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var nowArtwork: NSImage?
    @Published private(set) var lyrics: [LyricLine] = []
    @Published private(set) var lyricsSynced = false
    @Published var errorText: String?
    @Published var loopA: Double?
    @Published var loopB: Double?
    @Published private(set) var sleepEnd: Date?
    @Published private(set) var sleepAtEndOfTrack = false
    @Published private(set) var watched: [WatchedFolder] = [] { didSet { scheduleSave() } }
    /// Listening history, newest first (only recorded while it is switched on).
    @Published private(set) var history: [PlayEvent] = []
    @Published private(set) var customPresets: [String: [Double]] = [:] { didSet { scheduleSave() } }

    // Settings
    @Published var shuffle = false { didSet { setting(shuffle, "musicShuffle") } }
    @Published var shuffleSpread = true { didSet { setting(shuffleSpread, "musicShuffleSpread") } }
    /// The spectrum and waveform display. Off by default; when off nothing is analysed, which saves a little power.
    @Published var visualsOn = false {
        didSet {
            setting(visualsOn, "musicVisualOn")
            if !visualsOn { meter.reset() }
        }
    }
    @Published var repeatAll = false { didSet { setting(repeatAll, "musicRepeat") } }
    @Published var volume: Double = 0.8 { didSet { applyVolume(); setting(volume, "musicVolume") } }
    @Published var muted = false { didSet { applyVolume() } }
    @Published var crossfade: Double = 0 { didSet { setting(crossfade, "musicCrossfade") } }
    @Published var rate: Double = 1 { didSet { timePitch.rate = Float(rate); setting(rate, "musicRate"); updateNowPlayingInfo() } }
    @Published var balance: Double = 0 { didSet { for d in decks { d.node.pan = Float(balance) }; setting(balance, "musicBalance") } }
    @Published var mono = false { didSet { setting(mono, "musicMono"); if graphBuilt { connectChain() } } }
    @Published var bassBoost: Double = 0 { didSet { autoPreampFollow(); applyTone(); setting(bassBoost, "musicBass") } }
    @Published var trebleBoost: Double = 0 { didSet { autoPreampFollow(); applyTone(); setting(trebleBoost, "musicTreble") } }
    // Extras after the equalizer: compressor, limiter, loudness compensation and the A/B compare switch.
    /// While on, the preamp follows the sliders by itself so the loudest boost never goes above zero. Turning it off
    /// puts the preamp back to what you had set by hand.
    @Published var autoPreampOn = false {
        didSet {
            setting(autoPreampOn, "musicAutoPreamp")
            if autoPreampOn {
                if !oldValue { manualPreamp = preamp; setting(manualPreamp, "musicManualPreamp") }
                autoPreampFollow()
            } else if oldValue {
                preamp = manualPreamp
            }
        }
    }
    private var manualPreamp: Double = 0
    @Published var compressorOn = false { didSet { applyDynamics(); setting(compressorOn, "musicCompOn") } }
    @Published var compressorAmount: Double = 0.4 { didSet { applyDynamics(); setting(compressorAmount, "musicCompAmount") } }
    @Published var limiterOn = false { didSet { applyDynamics(); setting(limiterOn, "musicLimiterOn") } }
    @Published var loudComp: Double = 0 { didSet { applyLoudness(); setting(loudComp, "musicLoudComp") } }
    /// Not saved: when on, the equalizer and tone controls are bypassed and the level is matched so only the tone changes.
    @Published var compareFlat = false { didSet { applyEQ(); applyTone() } }
    @Published var levelling = false { didSet { setting(levelling, "musicLevelling") } }
    @Published var eqPerAlbum = false { didSet { setting(eqPerAlbum, "musicEQPerAlbum") } }
    @Published var titleInMenuBar = false { didSet { setting(titleInMenuBar, "musicTitleInMenuBar") } }
    @Published var notifyOnChange = false {
        didSet {
            setting(notifyOnChange, "musicNotify")
            if notifyOnChange { UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in } }
        }
    }
    @Published var hideWhenLocked = false { didSet { setting(hideWhenLocked, "musicHideWhenLocked"); updateNowPlayingInfo() } }
    @Published var pauseOnLock = false { didSet { setting(pauseOnLock, "musicPauseOnLock") } }
    @Published private(set) var inVault = false

    // Equalizer
    @Published var eqEnabled = true { didSet { applyEQ(); setting(eqEnabled, "musicEQEnabled") } }
    @Published var preamp: Double = 0 { didSet { applyEQ(); setting(preamp, "musicPreamp") } }
    @Published var gains: [Double] = Array(repeating: 0, count: MusicPlayer.bandCount) { didSet { autoPreampFollow(); applyEQ(); setting(gains, "musicEQGains") } }
    @Published var presetName = "Flat" { didSet { setting(presetName, "musicEQPreset") } }

    // MARK: Private state

    private let engine = AVAudioEngine()
    /// The speakers or headphones Mizzle Music plays through ("" = whatever the Mac is using).
    @Published var outputUID: String = UserDefaults.standard.string(forKey: "musicOutputUID") ?? ""
    @Published var outputDevices: [AudioOutput] = []
    fileprivate var switchingOutput = false
    /// Counts output switches, so only the newest one clears `switchingOutput`.
    private var outputSwitchGeneration = 0
    /// Levelling results by song path, so a song is only measured once per run.
    private var trimCache: [String: Float] = [:]
    private let submix = AVAudioMixerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let tone = AVAudioUnitEQ(numberOfBands: 2)
    // One equalizer unit handles at most 16 bands, so the 24 bands are split over two units in a row.
    private let eq = AVAudioUnitEQ(numberOfBands: 12)
    private let eq2 = AVAudioUnitEQ(numberOfBands: 12)
    private let loud = AVAudioUnitEQ(numberOfBands: 2)
    private let comp = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private let decks: [MusicDeck] = [MusicDeck(), MusicDeck()]
    private var active = 0
    private var graphBuilt = false

    private var timer: Timer?
    private var rampTimer: Timer?
    private var sleepTimer: Timer?
    private var watchTimer: Timer?
    private var saveWork: DispatchWorkItem?
    private var tickCount = 0
    private var playCounted = false

    private var plannedNext: MusicTrack?
    private var preloadedTrack: MusicTrack?
    private var preloadTried = false
    private var xfOld: MusicDeck?
    private var xfNew: MusicDeck?
    private var xfStart = Date()
    private var xfLength = 1.0
    private var xfTimer: Timer?

    private var stats: [String: TrackStats] = [:]
    private var positions: [String: Double] = [:]
    private var eqMemory: [String: [Double]] = [:]
    private var metaCache: [String: MusicTags] = [:]
    fileprivate var metaPending: [UUID: URL] = [:]       // songs whose tags are wanted and not read yet
    fileprivate var metaOrder: [UUID] = []               // the same songs, newest request last (read first)
    fileprivate var metaRunning = 0
    fileprivate var loadTotal = 0      // songs asked to be read since the bottom bar last showed the green light
    fileprivate var loadDone = 0       // how many of those are finished (or no longer wanted)
    fileprivate var scansRunning = 0   // folders being looked through for songs
    fileprivate var pendingTagResults: [(UUID, MusicTags)] = []   // tags read but not yet shown, applied in one batch
    fileprivate var tagFlushScheduled = false
    fileprivate var tagSaveWork: DispatchWorkItem?
    fileprivate var lastTagSave = Date()
    fileprivate var edits: [String: TrackEdit] = [:]
    fileprivate var recentShuffle: [UUID] = []
    fileprivate var addedFallback: [String: Date] = [:]
    private var applyingMemory = false
    private var libraryKey: SymmetricKey?
    private var libraryKeyData: Data?

    private func setting<T>(_ value: T, _ key: String) { UserDefaults.standard.set(value, forKey: key) }

    var privacyMasked: Bool { vaultLocked && (hideWhenLocked || inVault) }

    var currentName: String {
        if privacyMasked { return "Mizzle" }
        return nowPlaying?.title ?? "Nothing playing"
    }

    var currentTrack: MusicTrack? { nowPlaying }

    private init() {
        buildGraph()
        loadSettings()
        restoreLibrary()
        setupRemote()
        startWatching()
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.engineConfigChanged()
        }
    }
}

/// A speaker, headphone set or other sound output of the Mac.
struct AudioOutput: Identifiable, Hashable {
    let id: String               // the device's unique name (stable between launches)
    let name: String
    let deviceID: AudioObjectID
}

enum AudioOutputs {
    static func list() -> [AudioOutput] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [AudioOutput] = []
        for id in ids {
            guard hasOutput(id), let uid = text(id, kAudioDevicePropertyDeviceUID), let name = text(id, kAudioObjectPropertyName) else { continue }
            out.append(AudioOutput(id: uid, name: name, deviceID: id))
        }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func defaultDevice() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    private static func hasOutput(_ id: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func text(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

// MARK: Audio graph and settings

extension MusicPlayer {
    fileprivate func buildGraph() {
        for d in decks { engine.attach(d.node) }
        engine.attach(submix)
        engine.attach(timePitch)
        engine.attach(tone)
        engine.attach(eq)
        engine.attach(eq2)
        engine.attach(loud)
        engine.attach(comp)
        engine.attach(limiter)
        for i in 0..<Self.bandCount {
            let band = i < 12 ? eq.bands[i] : eq2.bands[i - 12]
            band.filterType = i == 0 ? .lowShelf : (i == Self.bandCount - 1 ? .highShelf : .parametric)
            band.frequency = Self.bandFrequencies[i]
            band.bandwidth = 0.5
            band.bypass = false
        }
        let bass = tone.bands[0]
        bass.filterType = .lowShelf
        bass.frequency = 100
        bass.gain = 0
        bass.bypass = false
        let treble = tone.bands[1]
        treble.filterType = .highShelf
        treble.frequency = 8000
        treble.gain = 0
        treble.bypass = false
        let lb = loud.bands[0]
        lb.filterType = .lowShelf
        lb.frequency = 90
        lb.gain = 0
        lb.bypass = false
        let lt = loud.bands[1]
        lt.filterType = .highShelf
        lt.frequency = 9000
        lt.gain = 0
        lt.bypass = false
        connectChain()
        graphBuilt = true
        applyTone()
        applyEQ()
        applyDynamics()
        applyLoudness()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { [weak self] buffer, _ in
            self?.analyse(buffer)
        }
    }

    /// Connects the effects in a row: songs -> mix -> speed -> bass -> equalizer -> output. Mono mode folds the mix down to one channel.
    fileprivate func connectChain() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: mono ? 1 : 2) else { return }
        engine.connect(submix, to: timePitch, format: format)
        engine.connect(timePitch, to: tone, format: format)
        engine.connect(tone, to: eq, format: format)
        engine.connect(eq, to: eq2, format: format)
        engine.connect(eq2, to: loud, format: format)
        engine.connect(loud, to: comp, format: format)
        engine.connect(comp, to: limiter, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, format: format)
        if let stereo = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) {
            for (i, d) in decks.enumerated() where d.file == nil {
                engine.connect(d.node, to: submix, fromBus: 0, toBus: i, format: stereo)
            }
        }
    }

    fileprivate func loadSettings() {
        let d = UserDefaults.standard
        shuffle = d.bool(forKey: "musicShuffle")
        shuffleSpread = d.object(forKey: "musicShuffleSpread") as? Bool ?? true
        visualsOn = d.bool(forKey: "musicVisualOn")
        repeatAll = d.bool(forKey: "musicRepeat")
        volume = d.object(forKey: "musicVolume") as? Double ?? 0.8
        crossfade = d.double(forKey: "musicCrossfade")
        rate = d.object(forKey: "musicRate") as? Double ?? 1
        balance = d.double(forKey: "musicBalance")
        mono = d.bool(forKey: "musicMono")
        bassBoost = d.double(forKey: "musicBass")
        trebleBoost = d.double(forKey: "musicTreble")
        levelling = d.bool(forKey: "musicLevelling")
        manualPreamp = d.double(forKey: "musicManualPreamp")
        compressorOn = d.bool(forKey: "musicCompOn")
        compressorAmount = d.object(forKey: "musicCompAmount") as? Double ?? 0.4
        limiterOn = d.bool(forKey: "musicLimiterOn")
        loudComp = d.double(forKey: "musicLoudComp")
        eqPerAlbum = d.bool(forKey: "musicEQPerAlbum")
        titleInMenuBar = d.bool(forKey: "musicTitleInMenuBar")
        hideWhenLocked = d.bool(forKey: "musicHideWhenLocked")
        pauseOnLock = d.bool(forKey: "musicPauseOnLock")
        inVault = false
        eqEnabled = d.object(forKey: "musicEQEnabled") as? Bool ?? true
        preamp = d.double(forKey: "musicPreamp")
        if let saved = (d.array(forKey: "musicEQGains") as? [Double]).flatMap(Self.resample) { gains = saved }
        presetName = d.string(forKey: "musicEQPreset") ?? "Flat"
        autoPreampOn = d.bool(forKey: "musicAutoPreamp")
        libraryHidden = inVault
        // Switched on last: asking for notification permission only makes sense once the user turned it on.
        if d.bool(forKey: "musicNotify") { notifyOnChange = true }
    }

    fileprivate func applyVolume() {
        engine.mainMixerNode.outputVolume = muted ? 0 : Float(volume)
    }

    fileprivate func applyEQ() {
        guard gains.count == Self.bandCount else { return }
        for i in 0..<Self.bandCount { (i < 12 ? eq.bands[i] : eq2.bands[i - 12]).gain = Float(gains[i]) }
        eq.globalGain = Float(preamp)
        eq.bypass = !eqEnabled || compareFlat
        eq2.bypass = !eqEnabled || compareFlat
        applyLoudness()
    }

    /// Bass and treble sliders (switched off while comparing with flat).
    fileprivate func applyTone() {
        tone.bands[0].gain = compareFlat ? 0 : Float(bassBoost)
        tone.bands[1].gain = compareFlat ? 0 : Float(trebleBoost)
        applyLoudness()
    }

    /// A rough guess of how much louder the equalizer makes the music overall, used to match the level in compare mode.
    var eqLevelChange: Double {
        let bandAverage = eqEnabled ? gains.reduce(0, +) / Double(max(1, gains.count)) : 0
        let pre = eqEnabled ? preamp : 0
        return max(-18, min(18, pre + bandAverage + (bassBoost + trebleBoost) * 0.25))
    }

    /// Loudness compensation lifts bass and treble more the lower the volume is. In compare mode the two shelves are
    /// off and the unit's overall gain stands in for the level the equalizer adds, so both versions sound equally loud.
    fileprivate func applyLoudness() {
        guard graphBuilt else { return }
        let quiet = max(0, 1 - volume)
        loud.bands[0].gain = compareFlat ? 0 : Float(loudComp * quiet * 9)
        loud.bands[1].gain = compareFlat ? 0 : Float(loudComp * quiet * 5)
        loud.globalGain = compareFlat ? Float(eqLevelChange) : 0
    }

    /// Compressor (evens out quiet and loud parts) and peak limiter (stops peaks clipping).
    fileprivate func applyDynamics() {
        guard graphBuilt else { return }
        comp.bypass = !compressorOn
        limiter.bypass = !limiterOn
        func set(_ unit: AVAudioUnitEffect, _ id: AudioUnitParameterID, _ v: Double) {
            AudioUnitSetParameter(unit.audioUnit, id, kAudioUnitScope_Global, 0, AudioUnitParameterValue(v), 0)
        }
        let a = max(0, min(1, compressorAmount))
        set(comp, kDynamicsProcessorParam_Threshold, -10 - 20 * a)
        set(comp, kDynamicsProcessorParam_HeadRoom, 15 - 12 * a)
        set(comp, kDynamicsProcessorParam_AttackTime, 0.01)
        set(comp, kDynamicsProcessorParam_ReleaseTime, 0.25)
        set(comp, kDynamicsProcessorParam_OverallGain, 4 * a)
        set(limiter, kLimiterParam_AttackTime, 0.002)
        set(limiter, kLimiterParam_DecayTime, 0.05)
        set(limiter, kLimiterParam_PreGain, 0)
    }

    /// The most the sliders can lift the loudest frequency, in dB. Above zero, loud songs may clip.
    var peakBoost: Double {
        guard eqEnabled else { return 0 }
        let band = max(0, gains.max() ?? 0)
        let tone = max(0, bassBoost, trebleBoost)
        return preamp + band + tone
    }

    fileprivate func autoPreampFollow() {
        guard autoPreampOn else { return }
        let needed = max(-12, min(0, -(max(0, gains.max() ?? 0) + max(0, bassBoost, trebleBoost))))
        if abs(preamp - needed) > 0.01 { preamp = needed }
    }

    fileprivate func ensureEngine() throws {
        if !engine.isRunning {
            if !outputUID.isEmpty { applyOutput() }
            engine.prepare()
            try engine.start()
        }
    }

    func refreshOutputs() { outputDevices = AudioOutputs.list() }

    /// Sends the music to another speaker or headphone set ("" = the Mac's own choice). Playback carries on from the same spot.
    func setOutput(_ uid: String) {
        guard uid != outputUID else { return }
        outputUID = uid
        UserDefaults.standard.set(uid, forKey: "musicOutputUID")
        let deck = decks[active]
        let wasPlaying = isPlaying
        let frame = wasPlaying ? frameOf(deck) : 0
        switchingOutput = true
        outputSwitchGeneration += 1
        let generation = outputSwitchGeneration
        engine.stop()
        applyOutput()
        if wasPlaying {
            do {
                try ensureEngine()
                scheduleAndPlay(deck, from: frame)
            } catch {
                isPlaying = false
                errorText = "The sound could not be moved to that output."
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.outputSwitchGeneration == generation else { return }     // a newer switch is under way
            self.switchingOutput = false
        }
    }

    /// Points the engine at the chosen device; if it is not there (unplugged), the Mac's own output is used.
    fileprivate func applyOutput() {
        let target = outputUID.isEmpty ? nil : AudioOutputs.list().first { $0.id == outputUID }?.deviceID
        guard let device = target ?? AudioOutputs.defaultDevice() else { return }
        do {
            try engine.outputNode.auAudioUnit.setDeviceID(device)
        } catch {
            // The chosen output refused: use the Mac's own output instead of staying silent.
            if let fallback = AudioOutputs.defaultDevice(), fallback != device {
                try? engine.outputNode.auAudioUnit.setDeviceID(fallback)
                errorText = "That output couldn't be used, so the Mac's own output is playing."
            }
        }
    }

    /// After the output device changes (headphones, a display, ...) the engine stops; start it again and carry on.
    fileprivate func engineConfigChanged() {
        guard isPlaying, !switchingOutput else { return }
        let deck = decks[active]
        let frame = frameOf(deck)
        do {
            try ensureEngine()
            scheduleAndPlay(deck, from: frame)
        } catch {
            isPlaying = false
            errorText = "The sound output changed and playback could not restart."
        }
    }

    /// A steady 128-point picture of the newest sound: it starts at a rising zero crossing so the line holds still.
    fileprivate func makeWave() -> [Float] {
        let count = MusicMeter.waveCount
        let span = count * 4
        let size = analysisWindow.count
        let tail = analysisWindow[(size - span - 256)..<size]
        let samples = Array(tail)
        var start = 0
        for i in 0..<256 where samples[i] < 0 && samples[i + 1] >= 0 { start = i; break }
        var out = [Float](repeating: 0, count: count)
        for k in 0..<count {
            var best: Float = 0
            for j in 0..<4 {
                let v = samples[start + k * 4 + j]
                if abs(v) > abs(best) { best = v }
            }
            out[k] = max(-1, min(1, best * 1.4))
        }
        return out
    }

    /// Runs on the audio thread, many times a second on small chunks: finds the peak level and a 24-band spectrum
    /// of the most recent 2048 samples. The screen is updated about 60 times a second with the strongest values
    /// seen since the last update, so quick hits are never missed.
    fileprivate func analyse(_ buffer: AVAudioPCMBuffer) {
        guard visualsOn, let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let channels = max(1, Int(buffer.format.channelCount))
        var peak: Float = 0
        var chunk = [Float](repeating: 0, count: frames)
        for c in 0..<channels {
            let p = data[c]
            for i in 0..<frames {
                let v = p[i]
                peak = max(peak, abs(v))
                chunk[i] += v / Float(channels)
            }
        }
        let size = analysisWindow.count
        if frames >= size {
            analysisWindow = Array(chunk.suffix(size))
        } else {
            analysisWindow.removeFirst(frames)
            analysisWindow.append(contentsOf: chunk)
        }
        let sampleRate = buffer.format.sampleRate
        var bars = [Float](repeating: 0, count: Self.barFrequencies.count)
        if peak > 0.0005 || pendingLevel > 0.0005 {
            for (k, f) in Self.barFrequencies.enumerated() where f < sampleRate / 2 {
                let coeff = 2 * cos(2 * Double.pi * f / sampleRate)
                var s1 = 0.0
                var s2 = 0.0
                for i in 0..<size {
                    let s = Double(analysisWindow[i]) * hann[i] + coeff * s1 - s2
                    s2 = s1
                    s1 = s
                }
                let power = max(0, s1 * s1 + s2 * s2 - coeff * s1 * s2)
                let magnitude = sqrt(power) / Double(size) * 4      // x4 makes up for the window's average loss
                let db = 20 * log10(magnitude + 1e-9)
                bars[k] = Float(min(1, max(0, (db + 66) / 60)))
            }
        }
        pendingLevel = max(pendingLevel, peak)
        for i in bars.indices { pendingBars[i] = max(pendingBars[i], bars[i]) }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastPublish >= 1.0 / 60.0 else { return }
        lastPublish = now
        let level = pendingLevel
        let shown = pendingBars
        pendingLevel = 0
        pendingBars = [Float](repeating: 0, count: Self.barFrequencies.count)
        let wave = makeWave()
        DispatchQueue.main.async { [weak self] in self?.meter.update(level: level, bars: shown, wave: wave) }
    }

    // MARK: Equalizer

    func applyPreset(_ preset: EQPreset) {
        gains = preset.gains
        presetName = preset.rawValue
        rememberEQ()
    }

    func applyCustomPreset(_ name: String) {
        guard let saved = customPresets[name], let g = Self.resample(saved) else { return }
        gains = g
        presetName = name
        rememberEQ()
    }

    func saveCustomPreset(_ name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, EQPreset(rawValue: clean) == nil, clean != "Custom" else { return }
        customPresets[clean] = gains
        presetName = clean
    }

    func deleteCustomPreset(_ name: String) {
        customPresets[name] = nil
        if presetName == name { presetName = "Custom" }
    }

    func setGain(_ index: Int, _ value: Double) {
        guard gains.indices.contains(index), gains[index] != value else { return }
        gains[index] = value
        presetName = "Custom"
        rememberEQ()
    }

    func resetEQ() {
        gains = Array(repeating: 0, count: Self.bandCount)
        preamp = 0
        presetName = "Flat"
        rememberEQ()
    }

    fileprivate func eqKey(_ t: MusicTrack) -> String { t.album.isEmpty ? t.url.path : "album:" + t.album }

    fileprivate func applyEQMemory(for t: MusicTrack) {
        guard eqPerAlbum, let saved = eqMemory[eqKey(t)], let g = Self.resample(saved) else { return }
        applyingMemory = true
        gains = g
        presetName = "Custom"
        applyingMemory = false
    }

    fileprivate func rememberEQ() {
        guard eqPerAlbum, !applyingMemory, let t = nowPlaying else { return }
        eqMemory[eqKey(t)] = gains
        scheduleSave()
    }
}

// MARK: Playback

extension MusicPlayer {
    fileprivate func lookup(_ id: UUID) -> MusicTrack? {
        tracks.first(where: { $0.id == id }) ?? queue.first(where: { $0.id == id })
            ?? (nowPlaying?.id == id ? nowPlaying : nil)
    }

    fileprivate func frameOf(_ d: MusicDeck) -> AVAudioFramePosition {
        guard let f = d.file else { return 0 }
        if d.node.isPlaying, let nodeTime = d.node.lastRenderTime, let playerTime = d.node.playerTime(forNodeTime: nodeTime) {
            return min(f.length, max(0, d.startFrame + playerTime.sampleTime))
        }
        return d.startFrame
    }

    /// Opens the file on a deck and works out the volume trim for levelling.
    fileprivate func load(_ f: AVAudioFile, track: MusicTrack, on deck: MusicDeck) {
        let index = decks.firstIndex(where: { $0 === deck }) ?? 0
        deck.generation += 1
        deck.node.stop()
        engine.connect(deck.node, to: submix, fromBus: 0, toBus: index, format: f.processingFormat)
        deck.file = f
        if !levelling {
            deck.trim = 1
        } else if let known = knownTrim(for: track) {
            deck.trim = known
        } else if deck !== decks[active] {
            // The next song (not playing yet): measure it in the background while this one plays.
            deck.trim = 1
            let generation = deck.generation, url = track.url
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                let trim = self.loudnessTrim(url: url)
                DispatchQueue.main.async {
                    self.trimCache[url.path] = trim
                    if deck.generation == generation { deck.trim = trim; deck.applyVolume() }
                }
            }
        } else {
            deck.trim = levelTrim(for: track)
        }
        deck.fade = 1
        deck.applyVolume()
        deck.node.pan = Float(balance)
    }

    /// Uses the song's ReplayGain tag when it has one, otherwise measures a sample of the song.
    fileprivate func levelTrim(for track: MusicTrack) -> Float {
        if let known = knownTrim(for: track) { return known }
        let trim = loudnessTrim(url: track.url)
        trimCache[track.url.path] = trim
        return trim
    }

    /// The levelling trim if it is already known (from a ReplayGain tag, or measured earlier), without reading the file.
    fileprivate func knownTrim(for track: MusicTrack) -> Float? {
        if let gain = metaCache[track.url.path]?.replayGain {
            return Float(pow(10, min(3, max(-15, gain)) / 20))
        }
        return trimCache[track.url.path]
    }

    /// How much to turn a song up or down so quiet and loud songs come out about as loud as each other.
    fileprivate func loudnessTrim(url: URL) -> Float {
        guard let f = try? AVAudioFile(forReading: url) else { return 1 }
        let total = f.length
        let rate = f.processingFormat.sampleRate
        let want = AVAudioFrameCount(min(Double(total), rate * 15))
        guard want > 4000 else { return 1 }
        f.framePosition = max(0, min(AVAudioFramePosition(Double(total) * 0.2), total - AVAudioFramePosition(want)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: want) else { return 1 }
        do { try f.read(into: buffer, frameCount: want) } catch { return 1 }
        guard let data = buffer.floatChannelData else { return 1 }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return 1 }
        var sum = 0.0
        for c in 0..<channels {
            let p = data[c]
            for i in 0..<frames {
                let v = Double(p[i])
                sum += v * v
            }
        }
        let rms = sqrt(sum / Double(frames * channels))
        guard rms > 0.00001 else { return 1 }
        let db = 20 * log10(rms)
        let gainDB = min(3, max(-12, -16 - db))
        return Float(pow(10, gainDB / 20))
    }

    func play(_ id: UUID, startAt: Double? = nil, autostart: Bool = true) {
        guard let track = lookup(id) else { return }
        do {
            let f = try AVAudioFile(forReading: track.url)
            abortCrossfade()
            invalidatePreload()
            cancelRamp()
            for d in decks {
                d.generation += 1
                d.node.stop()
            }
            let deck = decks[active]
            load(f, track: track, on: deck)
            beginTrack(track, file: f, deck: deck, startAt: startAt, autostart: autostart)
        } catch {
            errorText = "Could not play \(track.url.lastPathComponent)."
            nowPlaying = track
            isPlaying = false
            if let i = tracks.firstIndex(where: { $0.id == id }) {
                tracks[i].missing = !FileManager.default.fileExists(atPath: track.url.path)
            }
        }
    }

    fileprivate func beginTrack(_ track: MusicTrack, file f: AVAudioFile, deck: MusicDeck, startAt: Double?, autostart: Bool) {
        let sr = f.processingFormat.sampleRate
        duration = Double(f.length) / sr
        var start = startAt ?? savedResume(for: track)
        if start >= duration - 1 || start < 0 { start = 0 }
        deck.startFrame = AVAudioFramePosition(start * sr)
        nowPlaying = track
        plannedNext = nil
        preloadedTrack = nil
        preloadTried = false
        clock.position = start
        loopA = nil
        loopB = nil
        playCounted = false
        errorText = nil
        loadExtras(for: track)
        applyEQMemory(for: track)
        if autostart {
            do {
                try ensureEngine()
                scheduleAndPlay(deck, from: deck.startFrame)
                notifyChange(track)
            } catch {
                isPlaying = false
                errorText = "Could not start the sound output."
            }
        } else {
            isPlaying = false
        }
        updateNowPlayingInfo()
        scheduleSave()
    }

    fileprivate func savedResume(for track: MusicTrack) -> Double {
        if !track.temporary, duration > 600, let p = positions[track.url.path], p > 5, p < duration - 15 { return p }
        return 0
    }

    fileprivate func scheduleAndPlay(_ d: MusicDeck, from frame: AVAudioFramePosition) {
        guard let f = d.file else { return }
        d.generation += 1
        let gen = d.generation
        d.node.stop()
        let remaining = f.length - frame
        guard remaining > 0 else {
            DispatchQueue.main.async { [weak self] in self?.trackEnded() }
            return
        }
        d.startFrame = frame
        d.node.scheduleSegment(f, startingFrame: frame, frameCount: AVAudioFrameCount(remaining), at: nil,
                               completionCallbackType: .dataPlayedBack) { [weak self, weak d] _ in
            DispatchQueue.main.async {
                guard let self = self, let d = d, d.generation == gen else { return }
                if d === self.decks[self.active] { self.trackEnded() }
            }
        }
        d.node.play()
        if d === decks[active] {
            isPlaying = true
            startTimer()
        }
    }

    func togglePlay() {
        if isPlaying { pause() } else { resume() }
    }

    func pause() {
        guard isPlaying else { return }
        abortCrossfade()
        invalidatePreload()
        let d = decks[active]
        d.startFrame = frameOf(d)
        clock.position = Double(d.startFrame) / d.sampleRate
        isPlaying = false
        timer?.invalidate()
        timer = nil
        meter.reset()
        savePositionNow()
        ramp(d, to: 0, over: 0.12) { [weak d] in
            d?.generation += 1
            d?.node.stop()
            d?.fade = 1
            d?.applyVolume()
        }
        updateNowPlayingInfo()
    }

    func resume() {
        guard !isPlaying else { return }
        let d = decks[active]
        guard let f = d.file else {
            if let id = nowPlaying?.id ?? tracks.first?.id { play(id) }
            return
        }
        cancelRamp()
        do {
            try ensureEngine()
            d.fade = 0
            d.applyVolume()
            scheduleAndPlay(d, from: d.startFrame >= f.length ? 0 : d.startFrame)
            ramp(d, to: 1, over: 0.12)
            updateNowPlayingInfo()
        } catch {
            errorText = "Could not start playback."
        }
    }

    func seek(to seconds: Double) {
        let d = decks[active]
        guard nowPlaying != nil, let f = d.file else { return }
        abortCrossfade()
        invalidatePreload()
        let frame = AVAudioFramePosition(max(0, min(seconds, duration)) * d.sampleRate)
        let clamped = min(frame, max(0, f.length - 1))
        if isPlaying { scheduleAndPlay(d, from: clamped) } else { d.startFrame = clamped }
        clock.position = Double(clamped) / d.sampleRate
        updateNowPlayingInfo()
    }

    func next() { advance() }

    func previous() {
        guard !tracks.isEmpty || nowPlaying != nil else { return }
        if clock.position > 3 { seek(to: 0); return }
        let index = tracks.firstIndex(where: { $0.id == nowPlaying?.id }) ?? 0
        if let t = tracks[safe: max(0, index - 1)] { play(t.id) }
    }

    /// Stops the sound and goes back to the start of the song, keeping the playlist.
    func stopPlayback() {
        abortCrossfade()
        invalidatePreload()
        cancelRamp()
        for d in decks {
            d.generation += 1
            d.node.stop()
            d.fade = 1
            d.applyVolume()
        }
        decks[active].startFrame = 0
        isPlaying = false
        clock.position = 0
        timer?.invalidate()
        timer = nil
        meter.reset()
        updateNowPlayingInfo()
    }

    fileprivate func trackEnded() {
        if let t = nowPlaying {
            positions[t.url.path] = nil
            if !playCounted { playCounted = true; bumpPlays(t) }
        }
        if sleepAtEndOfTrack {
            sleepAtEndOfTrack = false
            stopPlayback()
            return
        }
        advance()
    }

    fileprivate func chooseNext() -> MusicTrack? {
        if let q = queue.first { return q }
        guard !tracks.isEmpty else { return nil }
        let index = tracks.firstIndex(where: { $0.id == nowPlaying?.id })
        if shuffle {
            if tracks.count == 1 { return repeatAll ? tracks[0] : nil }
            let currentArtist = nowPlaying?.artist.lowercased() ?? ""
            var pool = tracks.indices.filter { $0 != index && !recentShuffle.contains(tracks[$0].id) }
            if shuffleSpread, !currentArtist.isEmpty {
                let apart = pool.filter { tracks[$0].artist.lowercased() != currentArtist }
                if !apart.isEmpty { pool = apart }
            }
            if pool.isEmpty { pool = tracks.indices.filter { $0 != index } }
            return tracks[pool.randomElement() ?? 0]
        }
        let n = (index ?? -1) + 1
        if n < tracks.count { return tracks[n] }
        return repeatAll ? tracks[0] : nil
    }

    /// Remembers the last few songs so shuffle doesn't come straight back to them.
    fileprivate func noteShuffleHistory() {
        guard let id = nowPlaying?.id, recentShuffle.last != id else { return }
        recentShuffle.append(id)
        let keep = max(1, min(20, tracks.count / 2))
        if recentShuffle.count > keep { recentShuffle.removeFirst(recentShuffle.count - keep) }
    }

    fileprivate func consume(_ t: MusicTrack) {
        if queue.first?.id == t.id { queue.removeFirst() }
    }

    fileprivate func advance() {
        let target = plannedNext ?? chooseNext()
        plannedNext = nil
        guard let t = target else { stopPlayback(); return }
        play(t.id, startAt: 0)
        consume(t)
    }

    // MARK: Timer, preloading and crossfade

    fileprivate func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
        if let t = timer { RunLoop.main.add(t, forMode: .common) }      // keep running while a menu is open or a list is scrolling
    }

    fileprivate func tick() {
        guard isPlaying else { return }
        let d = decks[active]
        let pos = Double(frameOf(d)) / d.sampleRate
        clock.position = pos
        if let a = loopA, let b = loopB, pos >= b { seek(to: a); return }
        if !playCounted, let t = nowPlaying, pos >= min(30, duration / 2) {
            playCounted = true
            bumpPlays(t)
        }
        tickCount += 1
        if tickCount % 200 == 0 { savePositionNow() }
        let remaining = duration - pos
        if xfOld == nil, loopB == nil, !sleepAtEndOfTrack {
            if remaining <= max(6, crossfade + 2), !preloadTried { preloadNext() }
            if remaining <= max(crossfade, 0.1), preloadedTrack != nil, pos > 1 { startCrossfade() }
        }
    }

    fileprivate func preloadNext() {
        preloadTried = true
        guard let t = chooseNext() else { return }
        guard let f = try? AVAudioFile(forReading: t.url) else { return }
        plannedNext = t
        preloadedTrack = t
        load(f, track: t, on: decks[1 - active])
    }

    fileprivate func invalidatePreload() {
        if preloadedTrack != nil {
            let other = decks[1 - active]
            other.generation += 1
            other.node.stop()
            other.file = nil
        }
        preloadedTrack = nil
        plannedNext = nil
        preloadTried = false
    }

    fileprivate func startCrossfade() {
        guard let t = preloadedTrack, let f = decks[1 - active].file else { return }
        let old = decks[active]
        let new = decks[1 - active]
        let length = max(crossfade, 0.1)
        consume(t)
        preloadedTrack = nil
        plannedNext = nil
        new.fade = crossfade > 0 ? 0 : 1
        new.applyVolume()
        active = 1 - active
        beginTrack(t, file: f, deck: new, startAt: 0, autostart: true)
        xfOld = old
        xfNew = new
        xfStart = Date()
        xfLength = length
        xfTimer?.invalidate()
        xfTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in self?.xfTick() }
        if let t = xfTimer { RunLoop.main.add(t, forMode: .common) }      // keep running while a menu is open or a list is scrolling
    }

    fileprivate func xfTick() {
        guard let old = xfOld, let new = xfNew else { xfTimer?.invalidate(); return }
        let t = min(1, Date().timeIntervalSince(xfStart) / xfLength)
        if crossfade > 0 {
            old.fade = Float(1 - t)
            new.fade = Float(t)
            old.applyVolume()
            new.applyVolume()
        }
        if t >= 1 { finishCrossfade() }
    }

    fileprivate func finishCrossfade() {
        xfTimer?.invalidate()
        xfTimer = nil
        if let old = xfOld {
            old.generation += 1
            old.node.stop()
            old.fade = 1
            old.applyVolume()
        }
        xfNew?.fade = 1
        xfNew?.applyVolume()
        xfOld = nil
        xfNew = nil
    }

    /// Cuts a crossfade short (when you pause, seek or pick another song): the old song stops at once.
    fileprivate func abortCrossfade() {
        guard xfOld != nil else { return }
        finishCrossfade()
    }

    fileprivate func ramp(_ d: MusicDeck, to target: Float, over seconds: Double, done: (() -> Void)? = nil) {
        rampTimer?.invalidate()
        let from = d.fade
        let start = Date()
        rampTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self, weak d] timer in
            guard let d = d else { timer.invalidate(); return }
            let t = Float(min(1, Date().timeIntervalSince(start) / seconds))
            d.fade = from + (target - from) * t
            d.applyVolume()
            if t >= 1 {
                timer.invalidate()
                self?.rampTimer = nil
                done?()
            }
        }
        if let t = rampTimer { RunLoop.main.add(t, forMode: .common) }      // keep running while a menu is open or a list is scrolling
    }

    fileprivate func cancelRamp() {
        rampTimer?.invalidate()
        rampTimer = nil
    }

    // MARK: Sleep timer and loop

    func setSleep(minutes: Int?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepAtEndOfTrack = false
        guard let minutes else { sleepEnd = nil; return }
        sleepEnd = Date().addingTimeInterval(Double(minutes) * 60)
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkSleep() }
        if let t = sleepTimer { RunLoop.main.add(t, forMode: .common) }      // keep running while a menu is open or a list is scrolling
    }

    func sleepAfterSong() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepEnd = nil
        sleepAtEndOfTrack = true
        invalidatePreload()
    }

    fileprivate func checkSleep() {
        guard let end = sleepEnd, Date() >= end else { return }
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepEnd = nil
        pause()
    }

    func setLoopA() { loopA = clock.position; if let b = loopB, b <= clock.position { loopB = nil } }
    func setLoopB() {
        guard let a = loopA, clock.position > a else { return }
        loopB = clock.position
        invalidatePreload()
    }
    func clearLoop() { loopA = nil; loopB = nil }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: Library: playlists, queue, stats, files

extension MusicPlayer {
    // MARK: Tags

    static func readTags(url: URL, basic: Bool = true, artwork: Bool = false, lyrics: Bool = false) async -> MusicTags {
        var tags = MusicTags()
        let asset = AVURLAsset(url: url)
        if basic {
            // Cheap: read the length from the container instead of opening a decoder; fall back only if that fails.
            if let d = try? await asset.load(.duration), d.isNumeric, d.seconds > 0 {
                tags.duration = d.seconds
            } else if let f = try? AVAudioFile(forReading: url) {
                tags.duration = Double(f.length) / f.processingFormat.sampleRate
            }
        }
        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                if basic && item.commonKey == .commonKeyTitle {
                    tags.title = (try? await item.load(.stringValue)) ?? nil
                } else if basic && item.commonKey == .commonKeyArtist {
                    tags.artist = (try? await item.load(.stringValue)) ?? nil
                } else if basic && item.commonKey == .commonKeyAlbumName {
                    tags.album = (try? await item.load(.stringValue)) ?? nil
                } else if artwork && item.commonKey == .commonKeyArtwork {
                    tags.artwork = (try? await item.load(.dataValue)) ?? nil
                }
            }
        }
        if basic, let all = try? await asset.load(.metadata) {
            for item in all {
                // Skip items that cannot be a ReplayGain tag before paying for an async load on each one.
                if item.commonKey != nil { continue }
                let rawID = (item.identifier?.rawValue ?? "").lowercased()
                if rawID.hasPrefix("id3/") && !rawID.contains("txxx") { continue }
                let attributes = (try? await item.load(.extraAttributes)) ?? nil
                let info = (attributes?[.info] as? String) ?? ""
                let name = ((item.key as? String) ?? "") + " " + info + " " + (item.identifier?.rawValue ?? "")
                guard name.lowercased().contains("replaygain_track_gain") else { continue }
                if let text = (try? await item.load(.stringValue)) ?? nil {
                    let digits = text.filter { "-+.0123456789".contains($0) }
                    if let value = Double(digits) { tags.replayGain = value; break }
                }
            }
        }
        if lyrics, let all = try? await asset.load(.metadata) {
            for item in all {
                let identifier = (item.identifier?.rawValue ?? "").lowercased()
                if identifier.contains("lyr") || identifier.contains("uslt") {
                    if let text = (try? await item.load(.stringValue)) ?? nil, !text.isEmpty {
                        tags.lyrics = text
                        break
                    }
                }
            }
        }
        return tags
    }

    /// With a library bigger than this, song tags are read only for the part of the list on screen and a little
    /// above and below it, instead of for every song at once. It is set high so that every song's length,
    /// title and artist are read even in a very big library (the bottom bar shows the progress). What has been
    /// read is remembered, so this only takes a while the first time.
    static let lazyThreshold = 250_000
    /// How many song files are read for tags at once.
    static let maxTagReads = min(8, max(4, ProcessInfo.processInfo.activeProcessorCount))
    var lazyMode: Bool { tracks.count > Self.lazyThreshold }
    func hasTags(_ t: MusicTrack) -> Bool { metaCache[t.url.path] != nil }
    func prefetchTracks(_ list: [MusicTrack]) { requestTags(list.reversed()) }

    /// Asks for the tags of songs to be read, a few at a time, newest request first.
    fileprivate func requestTags(_ list: [MusicTrack], trim: Bool = true) {
        for t in list where !t.missing && !t.temporary && metaCache[t.url.path] == nil && metaPending[t.id] == nil {
            metaPending[t.id] = t.url
            metaOrder.append(t.id)
            loadTotal += 1
        }
        // Requests the list has scrolled far away from are dropped; they are asked for again if they come back.
        if trim && metaOrder.count > 800 {
            let dropped = metaOrder.count - 800
            for id in metaOrder.prefix(dropped) { metaPending[id] = nil }
            metaOrder.removeFirst(dropped)
            loadDone += dropped
        }
        pumpTags()
        updateLoadStatus()
    }

    /// Called as rows appear: reads the tags of the songs around `id` (some above, more below) in `list`.
    func prefetchTags(around id: UUID, in list: [MusicTrack], before: Int = 100, after: Int = 100) {
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        let lo = max(0, i - before), hi = min(list.count, i + after)
        guard lo < hi else { return }
        // Farthest first, so the songs nearest the row are read first.
        let order = Array(lo..<hi).sorted { abs($0 - i) > abs($1 - i) }
        requestTags(order.map { list[$0] })
    }

    /// Small libraries read every song's tags (a few at a time); big ones wait until the songs come into view.
    fileprivate func requestAllIfSmall(_ list: [MusicTrack]) {
        if tracks.count <= Self.lazyThreshold { requestTags(list.reversed(), trim: false) }
    }

    private func pumpTags() {
        while metaRunning < Self.maxTagReads, let id = metaOrder.popLast() {
            guard let url = metaPending[id] else { continue }
            metaRunning += 1
            Task.detached {
                let tags = await MusicPlayer.readTags(url: url)
                await MainActor.run {
                    let player = MusicPlayer.shared
                    player.metaPending[id] = nil
                    player.metaRunning -= 1
                    player.loadDone += 1
                    player.applyMetadata(id: id, path: url.path, tags: tags)
                    player.pumpTags()
                    player.updateLoadStatus()
                }
            }
        }
    }

    /// Updates the percentage at the bottom of the window. It only changes when the whole number changes,
    /// so reading thousands of songs doesn't redraw the bar thousands of times.
    fileprivate func updateLoadStatus() {
        let status = MusicLoadStatus.shared
        if metaPending.isEmpty && metaRunning == 0 {
            loadTotal = 0
            loadDone = 0
            if status.percent != nil { status.percent = nil }
        } else {
            let p = loadTotal > 0 ? min(99, loadDone * 100 / loadTotal) : 0
            if status.percent != p { status.percent = p }
        }
    }

    /// Looks through folders for songs away from the main thread, so the window keeps working and the
    /// bottom bar can count the songs found. `done` runs on the main thread with every song found.
    fileprivate func findSongs(in urls: [URL], done: @escaping ([URL]) -> Void) {
        let status = MusicLoadStatus.shared
        scansRunning += 1
        status.finding = true
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [URL] = []
            for url in urls {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    let before = found.count
                    found += MusicPlayer.audioFiles(in: url) { count in
                        let total = before + count
                        DispatchQueue.main.async { if status.finding && total > status.found { status.found = total } }
                    }
                } else if MusicPlayer.knownExtensions.contains(url.pathExtension.lowercased()) {
                    found.append(url)
                }
            }
            DispatchQueue.main.async {
                let player = MusicPlayer.shared
                player.scansRunning -= 1
                if player.scansRunning == 0 {
                    status.finding = false
                    status.found = 0
                }
                done(found)
            }
        }
    }

    fileprivate func scheduleTagSave() {
        tagSaveWork?.cancel()
        // While a big library is being read, save what has been read at least every 30 seconds,
        // so quitting part way through doesn't lose it.
        if Date().timeIntervalSince(lastTagSave) > 30 {
            lastTagSave = Date()
            writeTagCache()
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.writeTagCache() }
        tagSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    /// Keeps what has been read from the song files, in the library's own style: plain, or encrypted when the library is kept in the vault.
    fileprivate func writeTagCache() {
        if libraryHidden || MusicLibraryFile.writesPaused { return }
        let encrypted = inVault
        let key = libraryKey
        if encrypted && key == nil { return }
        let snapshot = metaCache
        MusicLibraryFile.queue.async {
            var out: [String: CachedTag] = [:]
            out.reserveCapacity(snapshot.count)
            for (path, tags) in snapshot {
                out[path] = CachedTag(t: tags.title, a: tags.artist, b: tags.album, d: tags.duration, g: tags.replayGain)
            }
            guard let json = try? JSONEncoder().encode(out) else { return }
            let fm = FileManager.default
            if encrypted {
                guard let key, let sealed = try? AES.GCM.seal(json, using: key), let blob = sealed.combined,
                      (try? blob.write(to: MusicLibraryFile.tagsEncryptedURL, options: .atomic)) != nil else { return }
                try? fm.removeItem(at: MusicLibraryFile.tagsPlainURL)
            } else {
                guard (try? json.write(to: MusicLibraryFile.tagsPlainURL, options: .atomic)) != nil else { return }
                try? fm.removeItem(at: MusicLibraryFile.tagsEncryptedURL)
            }
        }
    }

    fileprivate func loadTagCache() {
        let url = inVault ? MusicLibraryFile.tagsEncryptedURL : MusicLibraryFile.tagsPlainURL
        guard var data = try? Data(contentsOf: url) else { return }
        if inVault {
            guard let key = libraryKey, let box = try? AES.GCM.SealedBox(combined: data),
                  let plain = try? AES.GCM.open(box, using: key) else { return }
            data = plain
        }
        guard let dict = try? JSONDecoder().decode([String: CachedTag].self, from: data) else { return }
        for (path, c) in dict where metaCache[path] == nil {
            var tags = MusicTags()
            tags.title = c.t; tags.artist = c.a; tags.album = c.b; tags.duration = c.d; tags.replayGain = c.g
            metaCache[path] = tags
        }
    }

    fileprivate func loadMetadata(for id: UUID, url: URL) {
        Task.detached {
            let tags = await MusicPlayer.readTags(url: url)
            await MainActor.run { MusicPlayer.shared.applyMetadata(id: id, path: url.path, tags: tags) }
        }
    }

    fileprivate func applyMetadata(id: UUID, path: String, tags: MusicTags) {
        metaCache[path] = tags
        scheduleTagSave()
        pendingTagResults.append((id, tags))
        guard !tagFlushScheduled else { return }
        tagFlushScheduled = true
        // A big list is redrawn less often while songs are being read, so the window stays quick.
        let wait = tracks.count > 5000 ? 2.0 : 0.25
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.flushTagResults() }
    }

    /// Shows all the tags read since the last flush with a single change to `tracks`,
    /// instead of one change (and one redraw and one save) per song.
    fileprivate func flushTagResults() {
        tagFlushScheduled = false
        let batch = pendingTagResults
        pendingTagResults.removeAll(keepingCapacity: true)
        guard !batch.isEmpty else { return }
        var index: [UUID: Int] = [:]
        index.reserveCapacity(tracks.count)
        for (i, t) in tracks.enumerated() { index[t.id] = i }
        var copy = tracks
        var touchedNowPlaying = false
        for (id, tags) in batch {
            if let i = index[id] { fill(&copy[i], from: tags) }
            if nowPlaying?.id == id, var t = nowPlaying { fill(&t, from: tags); nowPlaying = t; touchedNowPlaying = true }
        }
        tracks = copy
        if touchedNowPlaying { updateNowPlayingInfo() }
    }

    fileprivate func fill(_ track: inout MusicTrack, from tags: MusicTags) {
        if let title = tags.title, !title.isEmpty { track.title = title }
        if let artist = tags.artist { track.artist = artist }
        if let album = tags.album { track.album = album }
        if tags.duration > 0 { track.duration = tags.duration }
        applyEdit(&track)
    }

    fileprivate func applyEdit(_ track: inout MusicTrack) {
        guard let e = edits[track.url.path] else { return }
        if let v = e.title, !v.isEmpty { track.title = v }
        if let v = e.artist { track.artist = v }
        if let v = e.album { track.album = v }
    }

    /// Changes how a song is shown in Mizzle. Pass nil for `artwork` to keep it, or `clearArt` to drop an edited cover.
    func editTags(for id: UUID, title: String, artist: String, album: String, artwork: Data?, clearArt: Bool) {
        guard let i = tracks.firstIndex(where: { $0.id == id }) else { return }
        let path = tracks[i].url.path
        var e = edits[path] ?? TrackEdit()
        e.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        e.artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        e.album = album.trimmingCharacters(in: .whitespacesAndNewlines)
        if clearArt { e.artwork = nil } else if let artwork { e.artwork = artwork }
        edits[path] = e
        applyEdit(&tracks[i])
        if nowPlaying?.id == id, var t = nowPlaying {
            applyEdit(&t)
            nowPlaying = t
            loadExtras(for: t)
        }
        MusicArtworkCache.shared.forget(tracks[i].url)
        updateNowPlayingInfo()
        scheduleSave()
    }

    /// Goes back to what the song file says.
    func revertTags(for id: UUID) {
        guard let i = tracks.firstIndex(where: { $0.id == id }) else { return }
        let url = tracks[i].url
        edits[url.path] = nil
        var fresh = MusicTrack(url: url, title: url.deletingPathExtension().lastPathComponent)
        if let tags = metaCache[url.path] { fill(&fresh, from: tags) }
        tracks[i].title = fresh.title
        tracks[i].artist = fresh.artist
        tracks[i].album = fresh.album
        if nowPlaying?.id == id, var t = nowPlaying {
            t.title = fresh.title; t.artist = fresh.artist; t.album = fresh.album
            nowPlaying = t
            loadExtras(for: t)
        }
        MusicArtworkCache.shared.forget(url)
        updateNowPlayingInfo()
        scheduleSave()
    }

    func edit(for track: MusicTrack) -> TrackEdit? { edits[track.url.path] }
    func edit(forPath path: String) -> TrackEdit? { edits[path] }
    func hasEdit(_ track: MusicTrack) -> Bool { edits[track.url.path] != nil }

    // MARK: Smart lists

    func addedDate(_ t: MusicTrack) -> Date {
        if let d = stats[t.url.path]?.added { return d }
        if let d = addedFallback[t.url.path] { return d }
        let d = (try? t.url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
        addedFallback[t.url.path] = d
        return d
    }

    func lastPlayedDate(_ t: MusicTrack) -> Date? { stats[t.url.path]?.lastPlayed }

    /// Plays these songs now, in this order: the first starts, the rest go into the queue.
    func playList(_ ids: [UUID]) {
        let chosen = ids.compactMap { id in tracks.first { $0.id == id } }
        guard let first = chosen.first else { return }
        queue = Array(chosen.dropFirst())
        invalidatePreload()
        play(first.id)
    }

    // MARK: Lyrics and artwork of the song that is playing

    fileprivate func loadExtras(for track: MusicTrack) {
        nowArtwork = nil
        lyrics = []
        lyricsSynced = false
        let url = track.url
        let id = track.id
        let editedCover = edits[url.path]?.artwork
        nowTint = nil
        Task.detached {
            let tags = await MusicPlayer.readTags(url: url, basic: false, artwork: true, lyrics: true)
            let lrcText = try? String(contentsOf: url.deletingPathExtension().appendingPathExtension("lrc"), encoding: .utf8)
            let image = (editedCover ?? tags.artwork).flatMap { NSImage(data: $0) }
            let text = lrcText ?? tags.lyrics
            await MainActor.run { MusicPlayer.shared.applyExtras(id: id, image: image, lyricsText: text) }
        }
    }

    fileprivate func applyExtras(id: UUID, image: NSImage?, lyricsText: String?) {
        guard nowPlaying?.id == id else { return }
        nowArtwork = image
        nowTint = image.flatMap { Self.dominantColor($0) }
        if let text = lyricsText {
            if let lines = Self.parseLRC(text) {
                lyrics = lines
                lyricsSynced = true
            } else {
                lyrics = text.components(separatedBy: .newlines).map { LyricLine(time: nil, text: $0) }
                lyricsSynced = false
            }
        }
        updateNowPlayingInfo()
    }

    /// A lively colour taken from the cover, for tinting the visualisation and lyrics.
    static func dominantColor(_ image: NSImage) -> NSColor? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let color = NSColor(srgbRed: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255,
                            blue: CGFloat(pixel[2]) / 255, alpha: 1)
        var h: CGFloat = 0, sat: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getHue(&h, saturation: &sat, brightness: &b, alpha: &a)
        return NSColor(hue: h, saturation: max(sat, 0.5), brightness: max(b, 0.8), alpha: 1)
    }

    /// Reads "[01:23.45] words" lines. Returns nil when the text has no time stamps.
    static func parseLRC(_ text: String) -> [LyricLine]? {
        var out: [LyricLine] = []
        for raw in text.components(separatedBy: .newlines) {
            var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
            var times: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                let parts = tag.split(separator: ":")
                if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
                    times.append(m * 60 + s)
                    rest = rest[rest.index(after: close)...]
                } else {
                    break
                }
            }
            if !times.isEmpty {
                let words = rest.trimmingCharacters(in: .whitespaces)
                for t in times { out.append(LyricLine(time: t, text: words)) }
            }
        }
        guard !out.isEmpty else { return nil }
        return out.sorted { ($0.time ?? 0) < ($1.time ?? 0) }
    }

    // MARK: Adding files

    static func audioFiles(in folder: URL, progress: ((Int) -> Void)? = nil) -> [URL] {
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var found: [URL] = []
        while let item = walker?.nextObject() as? URL {
            if knownExtensions.contains(item.pathExtension.lowercased()) {
                found.append(item)
                if found.count % 200 == 0 { progress?(found.count) }
            }
        }
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static let fileTypes: [UTType] = {
        var types: [UTType] = [.mp3, .mpeg4Audio, .audio]
        if let flac = UTType(filenameExtension: "flac") { types.append(flac) }
        if let aac = UTType(filenameExtension: "aac") { types.append(aac) }
        return types
    }()

    func chooseFiles() {
        guard !libraryHidden else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.fileTypes
        panel.message = "Choose MP3, AAC, M4A (including ALAC), FLAC, WAV or AIFF files"
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    func chooseFolder() {
        guard !libraryHidden else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "Choose a folder; its audio files (and those in folders inside it) are added"
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    func add(_ urls: [URL], autoplay: Bool = true) {
        guard !libraryHidden else { return }
        // Folders are looked through in the background, with a count in the bottom bar.
        if urls.contains(where: { $0.hasDirectoryPath || (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) {
            findSongs(in: urls) { [weak self] found in self?.finishAdding(found, autoplay: autoplay) }
            return
        }
        let found = urls.filter { Self.knownExtensions.contains($0.pathExtension.lowercased()) }
        finishAdding(found, autoplay: autoplay)
    }

    fileprivate func finishAdding(_ found: [URL], autoplay: Bool) {
        guard !libraryHidden else { return }
        guard !found.isEmpty else {
            if autoplay { errorText = "No playable audio files were found." }
            return
        }
        errorText = nil
        let nothingPlaying = nowPlaying == nil
        var added: [MusicTrack] = []
        for url in found { added.append(makeTrack(path: url.path, checkExists: false)) }   // just found, so they exist
        let now = Date()
        for t in added {
            var s = stats[t.url.path] ?? TrackStats()
            if s.added == nil { s.added = now; stats[t.url.path] = s }
        }
        tracks += added
        requestAllIfSmall(added)
        if autoplay, nothingPlaying, let first = added.first { play(first.id) }
    }

    fileprivate func makeTrack(path: String, checkExists: Bool = true) -> MusicTrack {
        let url = URL(fileURLWithPath: path)
        var t = MusicTrack(url: url, title: url.deletingPathExtension().lastPathComponent)
        if let tags = metaCache[path] { fill(&t, from: tags) }
        applyEdit(&t)
        t.missing = checkExists ? !FileManager.default.fileExists(atPath: path) : false
        if let s = stats[path] { t.rating = s.rating; t.plays = s.plays }
        return t
    }

    // MARK: Editing the playlist

    func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if let c = nowPlaying?.id, ids.contains(c), !queue.contains(where: { $0.id == c }) {
            stopPlayback()
            decks[active].file = nil
            nowPlaying = nil
            duration = 0
        }
        tracks.removeAll { ids.contains($0.id) }
        cleanupTemp()
    }

    func move(from source: IndexSet, to destination: Int) {
        var copy = tracks
        copy.move(fromOffsets: source, toOffset: destination)
        tracks = copy
        invalidatePreload()
    }

    func moveToTop(_ ids: Set<UUID>) {
        tracks = tracks.filter { ids.contains($0.id) } + tracks.filter { !ids.contains($0.id) }
        invalidatePreload()
    }

    func moveToBottom(_ ids: Set<UUID>) {
        tracks = tracks.filter { !ids.contains($0.id) } + tracks.filter { ids.contains($0.id) }
        invalidatePreload()
    }

    /// Puts the chosen songs at the front of the queue, so they play next.
    func playNext(_ ids: Set<UUID>) {
        let chosen = tracks.filter { ids.contains($0.id) }
        queue.insert(contentsOf: chosen, at: 0)
        invalidatePreload()
    }

    func enqueue(_ ids: Set<UUID>) {
        queue += tracks.filter { ids.contains($0.id) }
        invalidatePreload()
    }

    func removeFromQueue(at offsets: IndexSet) {
        queue.remove(atOffsets: offsets)
        invalidatePreload()
    }

    func moveInQueue(from source: IndexSet, to destination: Int) {
        queue.move(fromOffsets: source, toOffset: destination)
        invalidatePreload()
    }

    func clearQueue() {
        queue = []
        invalidatePreload()
    }

    func sort(by key: MusicSortKey, ascending: Bool) {
        func text(_ t: MusicTrack) -> String {
            switch key {
            case .title: return t.title
            case .artist: return t.artist
            case .album: return t.album
            case .fileName: return t.url.lastPathComponent
            case .format: return t.format
            case .duration, .rating, .plays: return ""
            }
        }
        func number(_ t: MusicTrack) -> Double {
            switch key {
            case .duration: return t.duration
            case .rating: return Double(t.rating)
            case .plays: return Double(t.plays)
            default: return 0
            }
        }
        let numeric = key == .duration || key == .rating || key == .plays
        tracks = tracks.sorted { a, b in
            let before = numeric ? number(a) < number(b)
                : text(a).localizedStandardCompare(text(b)) == .orderedAscending
            return ascending ? before : !before
        }
        invalidatePreload()
    }

    func shuffleOrder() {
        tracks = tracks.shuffled()
        invalidatePreload()
    }

    func removeDuplicates() {
        var seen = Set<String>()
        tracks = tracks.filter { track in
            if track.id == nowPlaying?.id { seen.insert(track.url.path); return true }
            return seen.insert(track.url.path).inserted
        }
    }

    func removeMissing() {
        let gone = Set(tracks.filter { !FileManager.default.fileExists(atPath: $0.url.path) }.map(\.id))
        remove(gone)
    }

    func clearAll() {
        stopPlayback()
        decks[active].file = nil
        nowPlaying = nil
        duration = 0
        queue = []
        tracks = []
        cleanupTemp()
    }

    // MARK: Ratings and counts

    func setRating(_ n: Int, for ids: Set<UUID>) {
        for i in tracks.indices where ids.contains(tracks[i].id) && !tracks[i].temporary {
            tracks[i].rating = n
            var s = stats[tracks[i].url.path] ?? TrackStats()
            s.rating = n
            stats[tracks[i].url.path] = s
        }
        if let c = nowPlaying, ids.contains(c.id), !c.temporary {
            nowPlaying?.rating = n
            var s = stats[c.url.path] ?? TrackStats()
            s.rating = n
            stats[c.url.path] = s
        }
        scheduleSave()
    }

    fileprivate func bumpPlays(_ t: MusicTrack) {
        guard !t.temporary else { return }
        var s = stats[t.url.path] ?? TrackStats()
        s.plays += 1
        s.lastPlayed = Date()
        stats[t.url.path] = s
        if let i = tracks.firstIndex(where: { $0.id == t.id }) { tracks[i].plays = s.plays }
        if nowPlaying?.id == t.id { nowPlaying?.plays = s.plays }
        if MusicHistory.isOn {
            history.insert(PlayEvent(path: t.url.path, title: t.title, artist: t.artist, date: Date()), at: 0)
            if history.count > MusicHistory.limit { history.removeLast(history.count - MusicHistory.limit) }
        }
        scheduleSave()
    }

    func clearHistory() {
        history = []
        scheduleSave()
    }

    /// Plays a song from the history: from the open playlist if it is there, otherwise from the first playlist
    /// that has it. Returns a message if it can't be played.
    func playFromHistory(_ path: String) -> String? {
        func playHere() -> Bool {
            guard let t = tracks.first(where: { $0.url.path == path && !$0.missing }) else { return false }
            play(t.id)
            return true
        }
        if playHere() { return nil }
        guard FileManager.default.fileExists(atPath: path) else { return "That song's file can't be found." }
        if let list = playlists.first(where: { $0.paths.contains(path) && $0.id != activePlaylistID }) {
            selectPlaylist(list.id)
            if playHere() { return nil }
        }
        return "That song isn't in any playlist now."
    }

    fileprivate func savePositionNow() {
        guard let t = nowPlaying, !t.temporary else { return }
        if duration > 600 { positions[t.url.path] = clock.position }
        scheduleSave()
    }

    // MARK: Several playlists

    func newPlaylist(named name: String) {
        guard !libraryHidden else { return }
        syncActivePaths()
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = PlaylistData(name: clean.isEmpty ? "Playlist \(playlists.count + 1)" : clean, paths: [])
        playlists.append(list)
        selectPlaylist(list.id)
    }

    /// Keeps a copy of the playlist you are looking at, under a new name.
    func duplicateActivePlaylist(named name: String) {
        guard !libraryHidden else { return }
        syncActivePaths()
        guard let id = activePlaylistID, let source = playlists.first(where: { $0.id == id }) else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = PlaylistData(name: clean.isEmpty ? source.name + " copy" : clean, paths: source.paths)
        playlists.append(list)
        selectPlaylist(list.id)
    }

    /// Makes a new playlist from every song in a folder, named after the folder.
    func newPlaylistFromFolder() {
        guard !libraryHidden else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder; its songs (and those in folders inside it) become a new playlist"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let files = Self.audioFiles(in: folder)
        guard !files.isEmpty else { errorText = "There are no songs in that folder."; return }
        syncActivePaths()
        let list = PlaylistData(name: folder.lastPathComponent, paths: files.map(\.path))
        playlists.append(list)
        selectPlaylist(list.id)
    }

    func renamePlaylist(_ id: UUID, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[i].name = clean
        scheduleSave()
    }

    func deletePlaylist(_ id: UUID) {
        guard playlists.count > 1, let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        let wasActive = id == activePlaylistID
        playlists.remove(at: i)
        if wasActive, let first = playlists.first {
            activePlaylistID = nil
            selectPlaylist(first.id)
        }
        scheduleSave()
    }

    fileprivate func syncActivePaths() {
        guard let id = activePlaylistID, let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[i].paths = tracks.filter { !$0.temporary }.map { $0.url.path }
    }

    func selectPlaylist(_ id: UUID) {
        guard id != activePlaylistID, let target = playlists.first(where: { $0.id == id }) else { return }
        syncActivePaths()
        activePlaylistID = id
        if let k = playlists.firstIndex(where: { $0.id == id }) { playlists[k].lastUsed = Date() }
        invalidatePreload()
        loadTracks(from: target.paths)
        scheduleSave()
    }

    /// Opens a playlist and starts it from its first song that can be found.
    func openAndPlay(_ id: UUID) {
        selectPlaylist(id)
        guard activePlaylistID == id else { return }
        if let first = tracks.first(where: { !$0.missing }) {
            play(first.id)
        } else {
            errorText = "None of the songs in this playlist can be found. Is the music folder available?"
        }
    }

    func copyTracks(_ ids: Set<UUID>, toPlaylist id: UUID) {
        let paths = tracks.filter { ids.contains($0.id) && !$0.temporary }.map { $0.url.path }
        addPaths(paths, toPlaylist: id)
    }

    fileprivate func addPaths(_ paths: [String], toPlaylist id: UUID?) {
        guard !paths.isEmpty else { return }
        if id == nil || id == activePlaylistID {
            add(paths.map { URL(fileURLWithPath: $0) }, autoplay: false)
        } else if let i = playlists.firstIndex(where: { $0.id == id }) {
            let existing = Set(playlists[i].paths)
            playlists[i].paths += paths.filter { !existing.contains($0) }
            scheduleSave()
        }
    }

    fileprivate func loadTracks(from paths: [String]) {
        // No disk access here: on a big or slow drive, checking every file on the main thread froze the window.
        let list = paths.map { makeTrack(path: $0, checkExists: false) }
        tracks = list
        requestAllIfSmall(list)
        DispatchQueue.global(qos: .utility).async {
            let gone = Set(paths.filter { !FileManager.default.fileExists(atPath: $0) })
            guard !gone.isEmpty else { return }
            DispatchQueue.main.async {
                let player = MusicPlayer.shared
                var copy = player.tracks
                var changed = false
                for i in copy.indices where !copy[i].temporary && gone.contains(copy[i].url.path) && !copy[i].missing {
                    copy[i].missing = true
                    changed = true
                }
                if changed { player.tracks = copy }
            }
        }
    }

    // MARK: Playlist files (.m3u)

    func savePlaylistFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u") ?? .plainText]
        panel.nameFieldStringValue = (playlists.first(where: { $0.id == activePlaylistID })?.name ?? "Mizzle playlist") + ".m3u"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var lines = ["#EXTM3U"]
        for t in tracks where !t.temporary {
            let label = t.artist.isEmpty ? t.title : "\(t.artist) - \(t.title)"
            lines.append("#EXTINF:\(t.duration.isFinite ? Int(max(0, t.duration)) : 0),\(label)")
            lines.append(t.url.path)
        }
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorText = "Could not save the playlist."
        }
    }

    func openPlaylistFile() {
        guard !libraryHidden else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u") ?? .plainText,
                                     UTType(filenameExtension: "m3u8") ?? .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let base = url.deletingLastPathComponent()
        var urls: [URL] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            urls.append(line.hasPrefix("/") ? URL(fileURLWithPath: line) : base.appendingPathComponent(line))
        }
        add(urls)
    }

    // MARK: Watched folders

    func addWatchedFolder() {
        guard !libraryHidden else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "New songs that appear in this folder are added to the playlist you are looking at"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        guard !watched.contains(where: { $0.path == folder.path }) else { return }
        let playlistID = activePlaylistID
        findSongs(in: [folder]) { [weak self] files in
            guard let self, !self.watched.contains(where: { $0.path == folder.path }) else { return }
            self.watched.append(WatchedFolder(path: folder.path, playlistID: playlistID, seen: files.map(\.path)))
            self.addPaths(files.map(\.path), toPlaylist: playlistID)
            self.startWatching()
        }
    }

    func stopWatching(_ path: String) {
        watched.removeAll { $0.path == path }
    }

    fileprivate func startWatching() {
        watchTimer?.invalidate()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in self?.scanWatched() }
    }

    func scanWatched() {
        guard !libraryHidden, !watched.isEmpty else { return }
        let folders = watched
        DispatchQueue.global(qos: .utility).async {
            var results: [(String, [URL])] = []
            for w in folders {
                let seen = Set(w.seen)
                let fresh = MusicPlayer.audioFiles(in: URL(fileURLWithPath: w.path)).filter { !seen.contains($0.path) }
                if !fresh.isEmpty { results.append((w.path, fresh)) }
            }
            guard !results.isEmpty else { return }
            DispatchQueue.main.async {
                let player = MusicPlayer.shared
                for (path, fresh) in results {
                    guard let i = player.watched.firstIndex(where: { $0.path == path }) else { continue }
                    player.watched[i].seen += fresh.map(\.path)
                    player.addPaths(fresh.map(\.path), toPlaylist: player.watched[i].playlistID)
                }
            }
        }
    }

    // MARK: Songs played from attachments

    fileprivate static var tempFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MizzleMusicTemp", isDirectory: true)
    }

    /// Plays a song that is stored (encrypted) as an attachment. It is decrypted into a private temporary folder
    /// (only this user can read it) that is emptied when the song leaves the playlist and when Mizzle quits.
    func playAttachment(id: UUID, name: String, data: Data) {
        if let existing = tracks.first(where: { $0.attachmentID == id }) {
            play(existing.id)
            return
        }
        let dir = Self.tempFolder.appendingPathComponent(id.uuidString, isDirectory: true)
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: Self.tempFolder, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let fileName = URL(fileURLWithPath: name).lastPathComponent
            let url = dir.appendingPathComponent(fileName)
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            var track = MusicTrack(url: url, title: URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent)
            track.temporary = true
            track.attachmentID = id
            tracks.append(track)
            loadMetadata(for: track.id, url: url)
            play(track.id)
        } catch {
            errorText = "Could not open \(name) for playing."
        }
    }

    /// Deletes decrypted copies that no song in the playlist needs any more.
    func cleanupTemp() {
        var keep = Set(tracks.compactMap { $0.attachmentID?.uuidString })
        if let a = nowPlaying?.attachmentID { keep.insert(a.uuidString) }
        for t in queue { if let a = t.attachmentID { keep.insert(a.uuidString) } }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: Self.tempFolder, includingPropertiesForKeys: nil) else { return }
        for child in children where !keep.contains(child.lastPathComponent) {
            try? fm.removeItem(at: child)
        }
    }

    /// Called when Mizzle quits.
    func shutdown() {
        saveWork?.cancel()
        writeLibrary()
        tagSaveWork?.cancel()
        writeTagCache()
        MusicLibraryFile.flush()
        try? FileManager.default.removeItem(at: Self.tempFolder)
    }
}

// MARK: Saving, the vault link, and system integration

extension MusicPlayer {
    fileprivate func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeLibrary() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Saves the playlists and statistics: in the app's settings, or encrypted with the vault's key when "keep playlists in the vault" is on.
    fileprivate func writeLibrary() {
        if libraryHidden { return }
        syncActivePaths()
        var lib = MusicLibraryData()
        lib.playlists = playlists
        lib.activeID = activePlaylistID
        lib.currentPath = (nowPlaying?.temporary == false) ? nowPlaying?.url.path : nil
        lib.currentPosition = clock.position
        lib.stats = stats
        lib.positions = positions
        lib.watched = watched
        lib.eqMemory = eqMemory
        lib.customPresets = customPresets
        lib.edits = edits.isEmpty ? nil : edits
        lib.history = history.isEmpty ? nil : history
        let encrypted = inVault
        let key = libraryKey
        if encrypted && key == nil { return }
        if MusicLibraryFile.writesPaused { return }
        let snapshot = lib
        // Encoding, sealing and writing happen in the background, so a big library never stalls the player.
        MusicLibraryFile.queue.async {
            guard let json = try? JSONEncoder().encode(snapshot) else { return }
            let fm = FileManager.default
            let d = UserDefaults.standard
            if encrypted {
                guard let key, let sealed = try? AES.GCM.seal(json, using: key), let blob = sealed.combined else { return }
                guard (try? blob.write(to: MusicLibraryFile.encryptedURL, options: .atomic)) != nil else { return }
                try? fm.removeItem(at: MusicLibraryFile.plainURL)
            } else {
                guard (try? json.write(to: MusicLibraryFile.plainURL, options: .atomic)) != nil else { return }
                try? fm.removeItem(at: MusicLibraryFile.encryptedURL)
            }
            // The details used to live in the app's preferences; once the file is safely written they are removed from there.
            d.removeObject(forKey: "musicLibrary")
            d.removeObject(forKey: "musicLibraryEnc")
            d.removeObject(forKey: "musicPlaylist")
            d.removeObject(forKey: "musicCurrentPath")
        }
    }

    fileprivate func restoreLibrary() {
        if libraryHidden { return }
        let d = UserDefaults.standard
        var lib = MusicLibraryData()
        loadTagCache()
        if inVault {
            MusicLibraryFile.flush()
            guard let key = libraryKey,
                  let blob = (try? Data(contentsOf: MusicLibraryFile.encryptedURL)) ?? d.data(forKey: "musicLibraryEnc"),
                  let box = try? AES.GCM.SealedBox(combined: blob),
                  let plain = try? AES.GCM.open(box, using: key),
                  let decoded = try? JSONDecoder().decode(MusicLibraryData.self, from: plain) else {
                applyLibrary(lib)
                return
            }
            lib = decoded
        } else if let json = (try? Data(contentsOf: MusicLibraryFile.plainURL)) ?? d.data(forKey: "musicLibrary"), let decoded = try? JSONDecoder().decode(MusicLibraryData.self, from: json) {
            lib = decoded
        } else {
            // The earlier version kept one playlist as a plain list of paths.
            let paths = d.stringArray(forKey: "musicPlaylist") ?? []
            if !paths.isEmpty {
                lib.playlists = [PlaylistData(name: "Main", paths: paths)]
                lib.currentPath = d.string(forKey: "musicCurrentPath")
            }
        }
        applyLibrary(lib)
    }

    fileprivate func applyLibrary(_ lib: MusicLibraryData) {
        stats = lib.stats
        positions = lib.positions
        eqMemory = lib.eqMemory
        customPresets = lib.customPresets
        edits = lib.edits ?? [:]
        history = lib.history ?? []
        watched = lib.watched
        playlists = lib.playlists.isEmpty ? [PlaylistData(name: "Main", paths: [])] : lib.playlists
        var activeID = playlists[0].id
        if let saved = lib.activeID, playlists.contains(where: { $0.id == saved }) { activeID = saved }
        activePlaylistID = activeID
        loadTracks(from: playlists.first(where: { $0.id == activeID })?.paths ?? [])
        if nowPlaying == nil, let path = lib.currentPath,
           let t = tracks.first(where: { $0.url.path == path }), !t.missing {
            play(t.id, startAt: lib.currentPosition, autostart: false)
        }
        cleanupTemp()
    }

    // MARK: Now Playing, media keys and notifications

    fileprivate func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        for command in [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.nextTrackCommand,
                        c.previousTrackCommand, c.changePlaybackPositionCommand] as [MPRemoteCommand] {
            command.isEnabled = true
        }
        _ = c.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.resume() }
            return .success
        }
        _ = c.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.pause() }
            return .success
        }
        _ = c.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.togglePlay() }
            return .success
        }
        _ = c.nextTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.next() }
            return .success
        }
        _ = c.previousTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.previous() }
            return .success
        }
        _ = c.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                let t = e.positionTime
                DispatchQueue.main.async { self?.seek(to: t) }
            }
            return .success
        }
    }

    fileprivate func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard let t = nowPlaying else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [:]
        if privacyMasked {
            info[MPMediaItemPropertyTitle] = "Mizzle"
        } else {
            info[MPMediaItemPropertyTitle] = t.title
            if !t.artist.isEmpty { info[MPMediaItemPropertyArtist] = t.artist }
            if !t.album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = t.album }
            if let image = nowArtwork {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            }
        }
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = clock.position
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? rate : 0.0
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    fileprivate func notifyChange(_ t: MusicTrack) {
        guard notifyOnChange, !privacyMasked else { return }
        let content = UNMutableNotificationContent()
        content.title = t.title
        content.body = [t.artist, t.album].filter { !$0.isEmpty }.joined(separator: " \u{2014} ")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "mizzle-music", content: content, trigger: nil))
    }

    /// The song name for the menu bar, when that option is on and something is playing.
    var menuBarTitle: String? {
        guard titleInMenuBar, isPlaying, !privacyMasked, let t = nowPlaying else { return nil }
        let name = t.artist.isEmpty ? t.title : "\(t.artist) \u{2013} \(t.title)"
        return name.count > 32 ? String(name.prefix(31)) + "\u{2026}" : name
    }
}

// MARK: Windows

/// The separate window that holds the music player. It works whether or not the main window is open or the vault is locked.
final class MusicWindowController: NSObject {
    static let shared = MusicWindowController()
    private var panel: NSPanel?

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle() {
        if let panel, panel.isVisible { panel.orderOut(nil) } else { show() }
    }

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 640),
                            styleMask: [.titled, .closable, .resizable, .miniaturizable],
                            backing: .buffered, defer: false)
            p.title = "Mizzle Audio"
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.contentView = NSHostingView(rootView: MusicPlayerPanel(player: MusicPlayer.shared))
            p.minSize = NSSize(width: 600, height: 480)
            p.center()
            p.setFrameAutosaveName("MizzleMusicWindow")
            panel = p
        }
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
    }
}

/// A small always-on-top window with just the controls.
final class MiniPlayerController: NSObject {
    static let shared = MiniPlayerController()
    private var panel: NSPanel?

    func hide() { panel?.orderOut(nil) }

    func toggle() {
        if let panel, panel.isVisible { panel.orderOut(nil) } else { show() }
    }

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: MiniPlayerView.side, height: MiniPlayerView.side),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
                            backing: .buffered, defer: false)
            p.title = "Mizzle Mini"
            // No title bar: the picture goes right to the top. The window's own buttons are hidden; the mini
            // player shows its own close button when the pointer is over it. Drag the window by the top strip.
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                p.standardWindowButton(kind)?.isHidden = true
            }
            p.isMovableByWindowBackground = true
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.animationBehavior = .none        // no fade or zoom when it closes, so it goes at once
            let hosting = NSHostingView(rootView: MiniPlayerView(player: MusicPlayer.shared))
            // The window, not the SwiftUI view, decides the size: the playlist part grows when you drag the bottom edge.
            hosting.sizingOptions = []
            p.contentView = hosting
            p.center()
            p.setFrameAutosaveName("MizzleMiniPlayerSquare")
            panel = p
            // Remember how tall the playlist was dragged to.
            NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: p, queue: .main) { [weak p] _ in
                guard let p, UserDefaults.standard.object(forKey: "miniShowPlaylist") as? Bool ?? true else { return }
                let content = p.contentRect(forFrameRect: p.frame).height
                UserDefaults.standard.set(Double(max(160, content - MiniPlayerView.side)), forKey: "miniPlaylistHeight")
            }
        }
        applyPlaylistVisibility(animate: false)
        applyOnTop()
        panel?.orderFrontRegardless()
    }

    /// Makes the window tall enough to show the playlist under the picture, or just the square when it is hidden.
    func applyPlaylistVisibility(animate: Bool = true) {
        guard let panel else { return }
        let on = UserDefaults.standard.object(forKey: "miniShowPlaylist") as? Bool ?? true
        let side = MiniPlayerView.side
        let saved = CGFloat(UserDefaults.standard.double(forKey: "miniPlaylistHeight"))
        let listHeight = saved >= 160 ? saved : 300
        let contentHeight = on ? side + listHeight : side
        // Loosen the limits first, so the window is never pushed back by the old ones while it changes size.
        panel.contentMinSize = NSSize(width: side, height: side)
        panel.contentMaxSize = NSSize(width: side, height: 2000)
        let target = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: side, height: contentHeight))
        var frame = panel.frame
        frame.origin.y += frame.height - target.height     // the top edge stays where it is
        frame.size = target.size
        // No animation: the playlist part of the picture changes at once, so an animated resize makes the window bounce.
        panel.setFrame(frame, display: true, animate: false)
        panel.contentMinSize = NSSize(width: side, height: on ? side + 160 : side)
        panel.contentMaxSize = NSSize(width: side, height: on ? 2000 : side)
    }

    /// Keeps the mini player above other windows, or lets it sit behind them (the pin button in the mini player).
    func applyOnTop() {
        let on = UserDefaults.standard.object(forKey: "miniOnTop") as? Bool ?? true
        panel?.isFloatingPanel = on
        panel?.level = on ? .floating : .normal
    }
}


/// A length in words, such as "2 days 3 hrs 12 mins 5 secs". Units that would be zero at the front are left out.
private func musicLongTime(_ t: Double) -> String {
    let total = Int(max(0, t.isFinite ? min(t, 31_536_000) : 0))
    let d = total / 86400, h = (total / 3600) % 24, m = (total / 60) % 60, sec = total % 60
    var parts: [String] = []
    if d > 0 { parts.append("\(d) day\(d == 1 ? "" : "s")") }
    if d > 0 || h > 0 { parts.append("\(h) hr\(h == 1 ? "" : "s")") }
    if d > 0 || h > 0 || m > 0 { parts.append("\(m) min\(m == 1 ? "" : "s")") }
    parts.append("\(sec) sec\(sec == 1 ? "" : "s")")
    return parts.joined(separator: " ")
}

private func musicTime(_ t: Double) -> String {
    let total = Int(max(0, t.isFinite ? min(t, 31_536_000) : 0))
    if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60) }
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: Views

/// The contents of the music window.
/// Type part of a title, artist or album to find a song and jump straight to it.
struct MusicGoToSong: View {
    @ObservedObject var player: MusicPlayer
    var onDone: () -> Void
    @State private var query = ""
    @FocusState private var focused: Bool

    private var results: [MusicTrack] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        return Array(player.tracks.filter { t in
            let hay = (t.title + " " + t.artist + " " + t.album).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }.prefix(40))
    }

    private func go(_ t: MusicTrack) {
        player.play(t.id)
        onDone()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Go to song\u{2026}", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { if let first = results.first { go(first) } }
            if query.isEmpty {
                Text("Type part of a title, artist or album. Return plays the first match.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if results.isEmpty {
                Text("No songs match.").font(.footnote).foregroundStyle(.secondary)
            } else {
                List(results) { t in
                    Button { go(t) } label: {
                        HStack {
                            Text(t.title).lineLimit(1)
                            Spacer()
                            Text(t.artist).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .frame(height: 220)
            }
        }
        .padding(12)
        .frame(width: 360)
        .onAppear { focused = true }
    }
}

struct MusicPlayerPanel: View {
    @ObservedObject var player: MusicPlayer
    @State private var tab = 0
    @State private var showGoTo = false
    @AppStorage("musicShowLyricsTab") private var showLyricsTab = false
    @AppStorage(MusicHistory.enabledKey) private var historyOn = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $tab) {
                    Text("Player").tag(0)
                    Text("Library").tag(1)
                    if historyOn { Text("History").tag(6) }
                    if showLyricsTab { Text("Lyrics").tag(2) }
                    Text("Equalizer").tag(3)
                    Text("Visuals").tag(5)
                    Text("Alarms").tag(7)
                    Text("Options").tag(4)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button("Mini player") { MiniPlayerController.shared.toggle() }
                    .help("Show or hide the small always-on-top player (\(QuickMiniHotKey.label))")
                Button { showGoTo = true } label: { Image(systemName: "magnifyingglass") }
                    .help("Go to song (\u{2325}\u{2318}G)")
                    .disabled(player.libraryHidden || (player.privacyMasked && player.vaultLocked))
                    .popover(isPresented: $showGoTo, arrowEdge: .bottom) {
                        MusicGoToSong(player: player) { showGoTo = false }
                    }
                Button("Close") { MusicWindowController.shared.toggle() }
                    .buttonStyle(.borderedProminent)          // blue, like Close in the Videos window
                    .help("Close the music window. The music keeps playing.")
            }
            .padding(10)
            Divider()
            Group {
                switch tab {
                case 0: MusicNowPlayingView(player: player)
                case 1: MusicPlaylistView(player: player)
                case 2 where showLyricsTab: MusicLyricsView(player: player, clock: player.clock)
                case 6 where historyOn: MusicHistoryView(player: player)
                case 3: MusicEqualizerView(player: player)
                case 5: MusicVisualsView(player: player)
                case 7: MusicAlarmsView(player: player)
                default: MusicOptionsView(player: player)
                }
            }
        }
        .frame(minWidth: 600, minHeight: 480)
        .background { shortcuts }
    }

    private var shortcuts: some View {
        Group {
            Button("Play or pause") { player.togglePlay() }
                .keyboardShortcut("p", modifiers: [.option, .command])
            Button("Next") { player.next() }
                .keyboardShortcut(.rightArrow, modifiers: [.option, .command])
            Button("Previous") { player.previous() }
                .keyboardShortcut(.leftArrow, modifiers: [.option, .command])
            Button("Volume up") { player.volume = min(1, player.volume + 0.05) }
                .keyboardShortcut(.upArrow, modifiers: [.option, .command])
            Button("Volume down") { player.volume = max(0, player.volume - 0.05) }
                .keyboardShortcut(.downArrow, modifiers: [.option, .command])
            Button("Mute") { player.muted.toggle() }
                .keyboardShortcut("k", modifiers: [.option, .command])
            Button("Go to song") { showGoTo = true }
                .keyboardShortcut("g", modifiers: [.option, .command])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
    }
}

/// Recently played: each song play, newest first, with a button to play it again.
struct MusicHistoryView: View {
    @ObservedObject var player: MusicPlayer
    @State private var note: String?
    @State private var confirmClear = false

    var body: some View {
        if player.libraryHidden || (player.privacyMasked && player.vaultLocked) {
            MusicHiddenNotice()
        } else if player.history.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath").font(.largeTitle).foregroundStyle(.secondary)
                Text("Nothing played yet").font(.headline)
                Text("Songs you listen to for 30 seconds (or half of a short song) appear here.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(player.history.count == 1 ? "1 play, newest first" : "\(player.history.count) plays, newest first")
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    if let note { Text(note).font(.footnote).foregroundStyle(.red) }
                    Button("Clear history\u{2026}") { confirmClear = true }
                }
                .padding(10)
                Divider()
                List(player.history) { e in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.title).lineLimit(1)
                            if !e.artist.isEmpty {
                                Text(e.artist).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        Text(e.date, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
                            .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                        Button { note = player.playFromHistory(e.path) } label: { Image(systemName: "play.fill") }
                            .buttonStyle(.borderless)
                            .help("Play again")
                    }
                }
            }
            .confirmationDialog("Clear the listening history?", isPresented: $confirmClear) {
                Button("Clear history", role: .destructive) { player.clearHistory(); note = nil }
            } message: {
                Text("Removes every song from the history. Play counts and ratings are kept.")
            }
        }
    }
}

// MARK: - Music alarms

/// A music alarm: at a set time (on chosen days), Mizzle starts a playlist, fading in gently.
struct MusicAlarm: Codable, Identifiable, Equatable {
    var id = UUID()
    var label = "Alarm"
    var hour = 7
    var minute = 0
    /// Calendar weekdays (1 = Sunday … 7 = Saturday). Empty means it rings once, at the next matching time.
    var days: [Int] = []
    var enabled = true
    var playlistID: UUID?
    var shuffle = true
    var fadeSeconds: Double = 60
    var keepAwake = true
    var lastFired: Date?
    /// How long the music plays before it stops by itself. nil = until you stop it.
    var playMinutes: Int?

    /// The next time this alarm rings after `date`, or nil if it is switched off.
    func nextFire(after date: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        var comps = DateComponents()
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        if days.isEmpty {
            return calendar.nextDate(after: date, matching: comps, matchingPolicy: .nextTime)
        }
        return days.compactMap { day -> Date? in
            var c = comps
            c.weekday = day
            return calendar.nextDate(after: date, matching: c, matchingPolicy: .nextTime)
        }.min()
    }

    var timeText: String {
        let date = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    var daysText: String {
        if days.isEmpty { return "Once" }
        let set = Set(days)
        if set == Set(1...7) { return "Every day" }
        if set == Set(2...6) { return "Weekdays" }
        if set == Set([1, 7]) { return "Weekends" }
        let symbols = Calendar.current.shortWeekdaySymbols
        return days.filter { (1...7).contains($0) }
            .sorted { ($0 + 5) % 7 < ($1 + 5) % 7 }          // Monday first
            .map { symbols[$0 - 1] }
            .joined(separator: " ")
    }
}

/// Keeps the alarms, checks every 10 seconds whether one is due, and holds off idle sleep before alarms that ask for it.
final class MusicAlarmCenter: ObservableObject {
    static let shared = MusicAlarmCenter()
    static let storeKey = "musicAlarms"
    /// An alarm missed by more than this (the Mac was asleep) is skipped, not rung late.
    static let lateLimit: TimeInterval = 30 * 60
    /// "Keep the Mac awake" holds off idle sleep from this long before the alarm.
    static let awakeWindow: TimeInterval = 12 * 60 * 60

    @Published private(set) var alarms: [MusicAlarm] = []
    /// Why the last alarm couldn't start the music (shown in the Alarms tab), or nil.
    @Published private(set) var lastProblem: String?
    private var timer: Timer?
    private var lastCheck = Date()
    private var sleepAssertion: IOPMAssertionID = 0
    private var holdingAwake = false

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storeKey),
           let saved = try? JSONDecoder().decode([MusicAlarm].self, from: data) {
            alarms = saved
        }
    }

    /// Called once when Mizzle starts.
    func start() {
        guard timer == nil else { return }
        lastCheck = Date()
        let t = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(t, forMode: .common)      // keeps running while a menu is open
        timer = t
        updateAwake()
    }

    /// The soonest alarm that is switched on.
    var nextAlarm: (alarm: MusicAlarm, date: Date)? {
        let now = Date()
        return alarms.compactMap { a in a.nextFire(after: now).map { (alarm: a, date: $0) } }
            .min { $0.date < $1.date }
    }

    /// Adds or updates an alarm. Saving switches it on.
    func save(_ alarm: MusicAlarm) {
        var a = alarm
        a.enabled = true
        if let i = alarms.firstIndex(where: { $0.id == a.id }) { alarms[i] = a } else { alarms.append(a) }
        alarms.sort { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
        lastProblem = nil
        persist()
    }

    func remove(_ id: UUID) {
        alarms.removeAll { $0.id == id }
        persist()
    }

    func setEnabled(_ id: UUID, _ on: Bool) {
        guard let i = alarms.firstIndex(where: { $0.id == id }) else { return }
        alarms[i].enabled = on
        persist()
    }

    func clearProblem() { lastProblem = nil }

    private func persist() {
        if let data = try? JSONEncoder().encode(alarms) { UserDefaults.standard.set(data, forKey: Self.storeKey) }
        updateAwake()
    }

    private func check() {
        let now = Date()
        defer {
            lastCheck = now
            updateAwake()
        }
        for alarm in alarms where alarm.enabled {
            guard let due = alarm.nextFire(after: lastCheck), due <= now else { continue }
            if let i = alarms.firstIndex(where: { $0.id == alarm.id }) {
                alarms[i].lastFired = now
                if alarm.days.isEmpty { alarms[i].enabled = false }       // a one-off alarm switches itself off
            }
            persist()
            if now.timeIntervalSince(due) > Self.lateLimit {
                notify("Alarm missed", "\u{201C}\(alarm.label)\u{201D} at \(alarm.timeText) didn't ring because the Mac was asleep.")
                continue
            }
            ring(alarm)
        }
    }

    private func ring(_ alarm: MusicAlarm) {
        let problem = MusicPlayer.shared.startAlarm(playlist: alarm.playlistID, shuffle: alarm.shuffle,
                                                    fadeSeconds: alarm.fadeSeconds, playMinutes: alarm.playMinutes)
        lastProblem = problem
        if let problem {
            NSSound(named: NSSound.Name("Glass"))?.play()        // so the alarm is still heard
            notify("Alarm: \(alarm.label)", problem)
        }
    }

    private func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: "mizzle-alarm-" + UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// Holds off idle system sleep while an alarm that asks for it is due within the next 12 hours.
    /// The display can still sleep, and closing the lid still sleeps the Mac.
    private func updateAwake() {
        let now = Date()
        let want = alarms.contains { a in
            a.keepAwake && (a.nextFire(after: now).map { $0.timeIntervalSince(now) <= Self.awakeWindow } ?? false)
        }
        if want && !holdingAwake {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     "Mizzle music alarm" as CFString, &id)
            if result == kIOReturnSuccess {
                sleepAssertion = id
                holdingAwake = true
            }
        } else if !want && holdingAwake {
            IOPMAssertionRelease(sleepAssertion)
            holdingAwake = false
        }
    }
}

extension MusicPlayer {
    /// Starts a playlist for a music alarm, rising gently from silence. Returns a problem to show, or nil.
    func startAlarm(playlist: UUID?, shuffle: Bool, fadeSeconds: Double, playMinutes: Int?) -> String? {
        if libraryHidden {
            return "Your playlists are kept inside the vault, so the alarm couldn't start the music while Mizzle is locked."
        }
        if let playlist, playlist != activePlaylistID, playlists.contains(where: { $0.id == playlist }) {
            selectPlaylist(playlist)
        }
        if shuffle { self.shuffle = true }
        let candidates = tracks.filter { !$0.missing }
        guard let first = shuffle ? candidates.randomElement() : candidates.first else {
            return "None of the songs in the alarm's playlist can be found."
        }
        play(first.id, startAt: 0, autostart: false)
        resume()
        guard isPlaying else { return errorText ?? "The music couldn't start." }
        if fadeSeconds > 0 { ramp(decks[active], to: 1, over: fadeSeconds) }
        // "Play for": the music sleep timer stops it after that long (it shows in the player like any sleep timer).
        if let playMinutes, playMinutes > 0 { setSleep(minutes: playMinutes) }
        return nil
    }
}

/// The Alarms tab: the list of music alarms.
struct MusicAlarmsView: View {
    @ObservedObject var player: MusicPlayer
    @ObservedObject private var center = MusicAlarmCenter.shared
    @State private var editing: MusicAlarm?

    private var namesHidden: Bool { player.libraryHidden || (player.privacyMasked && player.vaultLocked) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if let next = center.nextAlarm {
                    Text("Next: \(next.alarm.label), \(next.date.formatted(.dateTime.weekday(.wide).hour().minute()))")
                } else {
                    Text("No alarms switched on")
                }
                Spacer()
                Button("Add alarm\u{2026}") { editing = MusicAlarm(playlistID: player.activePlaylistID) }
            }
            .font(.callout)
            .padding(10)
            if let problem = center.lastProblem {
                HStack(alignment: .top) {
                    Text(problem).font(.footnote).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("OK") { center.clearProblem() }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
            Divider()
            if center.alarms.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "alarm").font(.largeTitle).foregroundStyle(.secondary)
                    Text("No alarms yet").font(.headline)
                    Text("An alarm starts a playlist at the time you choose, fading in gently. Mizzle needs to be running and the Mac awake.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(center.alarms) { alarm in
                    HStack(spacing: 12) {
                        Toggle("", isOn: Binding(get: { alarm.enabled }, set: { center.setEnabled(alarm.id, $0) }))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(alarm.timeText).font(.title3.monospacedDigit())
                                .foregroundStyle(alarm.enabled ? Color.primary : Color.secondary)
                            Text("\(alarm.label) \u{00B7} \(alarm.daysText) \u{00B7} \(playlistName(alarm.playlistID))\(alarm.shuffle ? ", shuffled" : "")\(MusicAlarmEditor.playForText(alarm.playMinutes))")
                                .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button("Edit\u{2026}") { editing = alarm }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .sheet(item: $editing) { alarm in
            MusicAlarmEditor(alarm: alarm,
                             playlists: namesHidden ? [] : player.playlists,
                             isNew: !center.alarms.contains { $0.id == alarm.id },
                             onSave: { saved in center.save(saved); editing = nil },
                             onDelete: { center.remove(alarm.id); editing = nil },
                             onCancel: { editing = nil })
        }
    }

    private func playlistName(_ id: UUID?) -> String {
        if namesHidden { return "a playlist" }
        return player.playlists.first { $0.id == id }?.name ?? "the open playlist"
    }
}

/// Adding or changing one music alarm.
struct MusicAlarmEditor: View {
    @State var alarm: MusicAlarm
    let playlists: [PlaylistData]
    let isNew: Bool
    var onSave: (MusicAlarm) -> Void
    var onDelete: () -> Void
    var onCancel: () -> Void

    private static let fadeChoices: [(name: String, seconds: Double)] = [
        ("No fade", 0), ("30 seconds", 30), ("1 minute", 60), ("2 minutes", 120), ("5 minutes", 300)
    ]
    private static let dayOrder = [2, 3, 4, 5, 6, 7, 1]       // Monday first
    private static let playChoices: [(name: String, minutes: Int?)] = [
        ("Until I stop it", nil), ("15 minutes", 15), ("30 minutes", 30), ("45 minutes", 45),
        ("1 hour", 60), ("1\u{00BD} hours", 90), ("2 hours", 120)
    ]

    /// ", for 30 min" for the alarm list, or nothing when it plays until stopped.
    static func playForText(_ minutes: Int?) -> String {
        guard let minutes, minutes > 0 else { return "" }
        return minutes < 60 ? ", for \(minutes) min" : (minutes % 60 == 0 ? ", for \(minutes / 60)h" : ", for \(minutes / 60)h \(minutes % 60) min")
    }

    private var time: Binding<Date> {
        Binding(
            get: { Calendar.current.date(bySettingHour: alarm.hour, minute: alarm.minute, second: 0, of: Date()) ?? Date() },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                alarm.hour = c.hour ?? 7
                alarm.minute = c.minute ?? 0
            })
    }

    private func dayBinding(_ day: Int) -> Binding<Bool> {
        Binding(
            get: { alarm.days.contains(day) },
            set: { on in
                if on { if !alarm.days.contains(day) { alarm.days.append(day) } } else { alarm.days.removeAll { $0 == day } }
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "New alarm" : "Edit alarm").font(.headline)
            Form {
                DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
                TextField("Label", text: $alarm.label)
                HStack(spacing: 4) {
                    Text("Repeat")
                    Spacer()
                    ForEach(Self.dayOrder, id: \.self) { day in
                        Toggle(Calendar.current.shortWeekdaySymbols[day - 1], isOn: dayBinding(day))
                            .toggleStyle(.button)
                    }
                }
                Text(alarm.days.isEmpty ? "No days ticked: it rings once, then switches itself off." : "Rings on the ticked days.")
                    .font(.footnote).foregroundStyle(.secondary)
                if playlists.isEmpty {
                    Text("Unlock Mizzle to choose a playlist. Until then the alarm keeps the one it has.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Picker("Playlist", selection: $alarm.playlistID) {
                        ForEach(playlists) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
                Toggle("Shuffle", isOn: $alarm.shuffle)
                Picker("Fade in", selection: $alarm.fadeSeconds) {
                    ForEach(Self.fadeChoices.indices, id: \.self) { i in
                        Text(Self.fadeChoices[i].name).tag(Self.fadeChoices[i].seconds)
                    }
                }
                Picker("Play for", selection: $alarm.playMinutes) {
                    ForEach(Self.playChoices.indices, id: \.self) { i in
                        Text(Self.playChoices[i].name).tag(Self.playChoices[i].minutes)
                    }
                }
                Toggle("Keep the Mac from going to sleep on its own before this alarm", isOn: $alarm.keepAwake)
                Text("Holds off idle sleep for up to 12 hours before the alarm. The screen can still turn off. A Mac with its lid closed still sleeps, and then the alarm can't ring.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !isNew { Button("Delete", role: .destructive, action: onDelete) }
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    var a = alarm
                    let name = a.label.trimmingCharacters(in: .whitespacesAndNewlines)
                    a.label = name.isEmpty ? "Alarm" : name
                    onSave(a)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 520)
    }
}

struct MusicStars: View {
    let rating: Int
    let onChange: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { i in
                Button { onChange(i == rating ? 0 : i) } label: {
                    Image(systemName: i <= rating ? "star.fill" : "star")
                        .foregroundStyle(i <= rating ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .help("Rate this song. Click the same star again to clear the rating.")
    }
}

enum MusicVisualStyle: String, CaseIterable, Identifiable {
    case bars = "Bars"
    case mirrored = "Mirrored"
    case circular = "Circular"
    case wave = "Waveform"
    case area = "Mountains"
    case led = "LED meter"
    case dots = "Dot matrix"
    case ring = "Ring wave"
    case pulse = "Pulse"
    var id: String { rawValue }
}

/// Colour schemes for the visualisation.
enum MusicPalette: String, CaseIterable, Identifiable {
    case auto = "Automatic"
    case rainbow = "Rainbow"
    case fire = "Fire"
    case ocean = "Ocean"
    case neon = "Neon"
    case mono = "White"
    var id: String { rawValue }

    /// `position` runs 0...1 across the display, `level` 0...1 with how loud that part is.
    func color(position: Double, level: Double) -> Color {
        switch self {
        case .auto: return Color.accentColor
        case .rainbow: return Color(hue: position * 0.85, saturation: 0.75, brightness: 0.95)
        case .fire: return Color(hue: min(0.15, level * 0.15), saturation: 1, brightness: 1)
        case .ocean: return Color(hue: 0.48 + position * 0.17, saturation: 0.7, brightness: 0.95)
        case .neon: return Color(hue: 0.78 + position * 0.2, saturation: 0.85, brightness: 1)
        case .mono: return Color.white
        }
    }
}

/// The spectrum and waveform display. Click it to change style (or right-click to pick one).
struct MusicSpectrumView: View {
    @ObservedObject var player: MusicPlayer
    @ObservedObject var meter: MusicMeter
    var tint: Color? = nil
    var showControls = true
    @AppStorage("musicVisualStyle") private var styleRaw = MusicVisualStyle.bars.rawValue
    @AppStorage("musicPalette") private var paletteRaw = MusicPalette.auto.rawValue

    private var style: MusicVisualStyle { MusicVisualStyle(rawValue: styleRaw) ?? .bars }

    private func cycle() {
        let all = MusicVisualStyle.allCases
        let next = all[((all.firstIndex(of: style) ?? 0) + 1) % all.count]
        styleRaw = next.rawValue
    }

    var body: some View {
        if player.visualsOn {
            visual.overlay(alignment: .topTrailing) {
                if showControls {
                    Button { player.visualsOn = false } label: {
                        Image(systemName: "eye.slash")
                            .font(.caption)
                            .padding(5)
                            .background(Circle().fill(Color.black.opacity(0.25)))
                    }
                    .buttonStyle(.plain)
                    .help("Turn the visualisation off")
                }
            }
        } else {
            HStack {
                Spacer()
                Button { player.visualsOn = true } label: {
                    Label("Show visualisation", systemImage: "waveform")
                }
                .controlSize(.small)
                Spacer()
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var visual: some View {
        let color = tint ?? Color.accentColor
        let bars = meter.bars
        let peaks = meter.peaks
        let wave = meter.wave
        let kind = style
        let palette = MusicPalette(rawValue: paletteRaw) ?? .auto
        let hasTint = tint != nil
        Canvas { ctx, size in
            let n = bars.count
            guard n > 1, size.width > 4, size.height > 4 else { return }
            let hot = Color.red.opacity(0.85)
            let base: Color = palette == .auto ? color : palette.color(position: 0.4, level: 0.6)
            let paint: (Int, Float) -> Color = { i, v in
                if palette == .auto { return v > 0.85 ? hot : color.opacity(0.85) }
                return palette.color(position: Double(i) / Double(n - 1), level: Double(v)).opacity(0.92)
            }
            switch kind {
            case .bars:
                let gap: CGFloat = 2
                let w = (size.width - gap * CGFloat(n - 1)) / CGFloat(n)
                for i in 0..<n {
                    let x = CGFloat(i) * (w + gap)
                    let h = max(2, size.height * CGFloat(bars[i]))
                    let rect = CGRect(x: x, y: size.height - h, width: w, height: h)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(paint(i, bars[i])))
                    let cap = size.height - size.height * CGFloat(peaks[i]) - 3
                    if peaks[i] > 0.03 {
                        ctx.fill(Path(CGRect(x: x, y: max(0, cap), width: w, height: 2)), with: .color(.white.opacity(0.9)))
                    }
                }
            case .mirrored:
                let gap: CGFloat = 2
                let w = (size.width - gap * CGFloat(n - 1)) / CGFloat(n)
                let mid = size.height / 2
                for i in 0..<n {
                    let x = CGFloat(i) * (w + gap)
                    let h = max(1, mid * CGFloat(bars[i]))
                    let c = paint(i, bars[i])
                    ctx.fill(Path(roundedRect: CGRect(x: x, y: mid - h, width: w, height: h), cornerRadius: 1.5), with: .color(c))
                    ctx.fill(Path(roundedRect: CGRect(x: x, y: mid, width: w, height: h), cornerRadius: 1.5), with: .color(c.opacity(0.55)))
                    if peaks[i] > 0.03 {
                        let ph = mid * CGFloat(peaks[i])
                        ctx.fill(Path(CGRect(x: x, y: max(0, mid - ph - 2), width: w, height: 2)), with: .color(.white.opacity(0.9)))
                        ctx.fill(Path(CGRect(x: x, y: min(size.height - 2, mid + ph), width: w, height: 2)), with: .color(.white.opacity(0.5)))
                    }
                }
            case .circular:
                let centre = CGPoint(x: size.width / 2, y: size.height / 2)
                let outer = min(size.width, size.height) / 2 - 2
                let inner = outer * 0.38
                let total = n * 2                          // each side mirrors the other
                for k in 0..<total {
                    let i = k < n ? k : total - 1 - k
                    let angle = (Double(k) / Double(total)) * 2 * Double.pi - Double.pi / 2
                    let length = (outer - inner) * CGFloat(max(0.04, bars[i]))
                    let dx = CGFloat(cos(angle)), dy = CGFloat(sin(angle))
                    var path = Path()
                    path.move(to: CGPoint(x: centre.x + dx * inner, y: centre.y + dy * inner))
                    path.addLine(to: CGPoint(x: centre.x + dx * (inner + length), y: centre.y + dy * (inner + length)))
                    ctx.stroke(path, with: .color(paint(i, bars[i])),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    if peaks[i] > 0.05 {
                        let pr = inner + (outer - inner) * CGFloat(peaks[i])
                        let dot = CGRect(x: centre.x + dx * pr - 1.5, y: centre.y + dy * pr - 1.5, width: 3, height: 3)
                        ctx.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.9)))
                    }
                }
            case .area:
                let step = size.width / CGFloat(n - 1)
                var points: [CGPoint] = []
                for i in 0..<n {
                    points.append(CGPoint(x: CGFloat(i) * step, y: size.height - size.height * CGFloat(bars[i])))
                }
                var line = Path()
                line.move(to: points[0])
                for i in 1..<n {
                    let a = points[i - 1], b = points[i]
                    line.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
                }
                line.addLine(to: points[n - 1])
                var filled = line
                filled.addLine(to: CGPoint(x: size.width, y: size.height))
                filled.addLine(to: CGPoint(x: 0, y: size.height))
                filled.closeSubpath()
                ctx.fill(filled, with: .linearGradient(Gradient(colors: [base.opacity(0.85), base.opacity(0.06)]),
                                                       startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                ctx.stroke(line, with: .color(base), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                for i in 0..<n where peaks[i] > 0.05 {
                    let dot = CGRect(x: CGFloat(i) * step - 2, y: size.height - size.height * CGFloat(peaks[i]) - 5, width: 4, height: 4)
                    ctx.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.75)))
                }
            case .led, .dots:
                let rows = 12
                let gap: CGFloat = 2
                let w = (size.width - gap * CGFloat(n - 1)) / CGFloat(n)
                let segH = (size.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
                for i in 0..<n {
                    let lit = Int((Float(rows) * bars[i]).rounded())
                    let capRow = Int((Float(rows) * peaks[i]).rounded()) - 1
                    for r in 0..<rows {
                        let y = size.height - CGFloat(r + 1) * segH - CGFloat(r) * gap
                        let frac = Double(r) / Double(rows - 1)
                        let zone: Color = palette == .auto
                            ? (frac > 0.8 ? .red : (frac > 0.6 ? .yellow : (hasTint ? color : .green)))
                            : palette.color(position: Double(i) / Double(n - 1), level: frac)
                        let isCap = r == capRow && peaks[i] > 0.05
                        let on = r < lit || isCap
                        let rect = CGRect(x: CGFloat(i) * (w + gap), y: y, width: w, height: segH)
                        let colour = zone.opacity(on ? (r < lit ? 0.95 : 0.7) : 0.12)
                        if kind == .dots {
                            let d = min(w, segH)
                            let dot = CGRect(x: rect.midX - d / 2, y: rect.midY - d / 2, width: d, height: d)
                            ctx.fill(Path(ellipseIn: dot), with: .color(colour))
                        } else {
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(colour))
                        }
                    }
                }
            case .ring:
                let centre = CGPoint(x: size.width / 2, y: size.height / 2)
                let r0 = min(size.width, size.height) / 2 * 0.55
                let count = wave.count
                guard count > 1 else { return }
                var path = Path()
                for k in 0...count {
                    let angle = Double(k) / Double(count) * 2 * Double.pi - Double.pi / 2
                    let radius = r0 + CGFloat(wave[k % count]) * r0 * 0.7
                    let point = CGPoint(x: centre.x + CGFloat(cos(angle)) * radius, y: centre.y + CGFloat(sin(angle)) * radius)
                    if k == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                path.closeSubpath()
                ctx.stroke(Path(ellipseIn: CGRect(x: centre.x - r0, y: centre.y - r0, width: r0 * 2, height: r0 * 2)),
                           with: .color(base.opacity(0.2)), lineWidth: 1)
                ctx.stroke(path, with: .color(base), style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
            case .pulse:
                let centre = CGPoint(x: size.width / 2, y: size.height / 2)
                let maxR = min(size.width, size.height) / 2 - 2
                func mean(_ lo: Int, _ hi: Int) -> CGFloat {
                    let slice = bars[lo..<min(hi, n)]
                    return CGFloat(slice.reduce(0, +)) / CGFloat(max(1, slice.count))
                }
                let layers: [(CGFloat, Double, Double)] = [
                    (maxR * (0.30 + 0.70 * mean(15, 24)), 0.85, 0.20),
                    (maxR * (0.20 + 0.60 * mean(6, 15)), 0.5, 0.35),
                    (maxR * (0.10 + 0.50 * mean(0, 6)), 0.15, 0.9)
                ]
                for (radius, position, opacity) in layers {
                    let c: Color = palette == .auto ? base : palette.color(position: position, level: 0.7)
                    ctx.fill(Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)),
                             with: .color(c.opacity(opacity)))
                }
            case .wave:
                let mid = size.height / 2
                let count = wave.count
                guard count > 1 else { return }
                var line = Path()
                for k in 0..<count {
                    let x = size.width * CGFloat(k) / CGFloat(count - 1)
                    let y = mid - CGFloat(wave[k]) * (mid - 2)
                    if k == 0 { line.move(to: CGPoint(x: x, y: y)) } else { line.addLine(to: CGPoint(x: x, y: y)) }
                }
                var axis = Path()
                axis.move(to: CGPoint(x: 0, y: mid))
                axis.addLine(to: CGPoint(x: size.width, y: mid))
                ctx.stroke(axis, with: .color(base.opacity(0.2)), lineWidth: 1)
                ctx.stroke(line, with: .color(base.opacity(0.95)), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { cycle() }
        .contextMenu {
            Section("Style") {
                ForEach(MusicVisualStyle.allCases) { option in
                    Button(option.rawValue) { styleRaw = option.rawValue }
                }
            }
            Section("Colours") {
                ForEach(MusicPalette.allCases) { option in
                    Button(option.rawValue) { paletteRaw = option.rawValue }
                }
            }
        }
        .help("Click to change the visualisation. Right-click to pick a style and colours.")
    }
}

/// Builds a compact peak waveform from the actual audio file without loading the whole track into memory.
@MainActor
final class MusicWaveformModel: ObservableObject {
    @Published private(set) var samples: [Float] = []
    private var loadedPath = ""

    func load(_ url: URL?) {
        guard let url else { samples = []; loadedPath = ""; return }
        let path = url.path
        guard path != loadedPath else { return }
        loadedPath = path
        samples = []
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let count = 180
            var peaks = [Float](repeating: 0, count: count)
            do {
                let file = try AVAudioFile(forReading: url)
                let total = max(1, Int64(file.length))
                let chunk: AVAudioFrameCount = 8192
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { return }
                var offset: Int64 = 0
                while offset < total {
                    let wanted = AVAudioFrameCount(min(Int64(chunk), total - offset))
                    try file.read(into: buffer, frameCount: wanted)
                    let frames = Int(buffer.frameLength)
                    guard frames > 0 else { break }
                    for frame in 0..<frames {
                        let bin = min(count - 1, Int((Double(offset + Int64(frame)) / Double(total)) * Double(count)))
                        var value: Float = 0
                        if let channels = buffer.floatChannelData {
                            for channel in 0..<Int(buffer.format.channelCount) { value = max(value, abs(channels[channel][frame])) }
                        } else if let channels = buffer.int16ChannelData {
                            for channel in 0..<Int(buffer.format.channelCount) { value = max(value, abs(Float(channels[channel][frame])) / 32768) }
                        } else if let channels = buffer.int32ChannelData {
                            for channel in 0..<Int(buffer.format.channelCount) { value = max(value, abs(Float(channels[channel][frame]) / 2147483648)) }
                        }
                        peaks[bin] = max(peaks[bin], value)
                    }
                    offset += Int64(frames)
                }
                let normalized = peaks.map { min(1, max(0.035, pow($0, 0.72))) }
                Task { @MainActor [weak self] in
                    guard self?.loadedPath == path else { return }
                    self?.samples = normalized
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard self?.loadedPath == path else { return }
                    self?.samples = []
                }
            }
        }
    }
}

struct MusicSeekBar: View {
    @ObservedObject var player: MusicPlayer
    @ObservedObject var clock: MusicClock
    @StateObject private var waveform = MusicWaveformModel()
    @State private var scrubbing = false
    @State private var scrubValue = 0.0

    private var position: Double { scrubbing ? scrubValue : clock.position }
    private var progress: CGFloat { CGFloat(min(1, max(0, position / max(player.duration, 1)))) }

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                ZStack(alignment: .leading) {
                    Canvas { context, size in
                        let values = player.privacyMasked ? [] : waveform.samples
                        let n = max(1, values.count)
                        let gap: CGFloat = 1.5
                        let barWidth = max(1, (size.width - CGFloat(n - 1) * gap) / CGFloat(n))
                        for i in 0..<n {
                            let value = values.indices.contains(i) ? values[i] : 0.12
                            let h = max(3, CGFloat(value) * size.height * 0.9)
                            let rect = CGRect(x: CGFloat(i) * (barWidth + gap), y: (size.height - h) / 2, width: barWidth, height: h)
                            let played = CGFloat(i) / CGFloat(max(1, n - 1)) <= progress
                            context.fill(Path(roundedRect: rect, cornerRadius: min(2, barWidth / 2)),
                                         with: .color(played ? Color.accentColor : Color.secondary.opacity(0.32)))
                        }
                    }
                    .frame(height: 42)
                    Rectangle().fill(Color.primary.opacity(0.8)).frame(width: 1.5, height: 46)
                        .offset(x: min(width - 1.5, max(0, width * progress)))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard player.nowPlaying != nil else { return }
                        if !scrubbing { scrubbing = true; scrubValue = clock.position }
                        let fraction = min(1, max(0, value.location.x / width))
                        scrubValue = fraction * player.duration
                    }
                    .onEnded { _ in
                        player.seek(to: scrubValue)
                        scrubbing = false
                    })
                .help("Drag or click the waveform to seek")
            }
            .frame(height: 46)
            HStack {
                Text(musicTime(position)).foregroundStyle(.secondary)
                Spacer()
                Text("−\(musicTime(max(0, player.duration - position)))").foregroundStyle(.secondary)
            }
            .font(.caption.monospacedDigit())
        }
        .onAppear { waveform.load(player.nowPlaying?.url) }
        .onChange(of: player.nowPlaying?.url) { url in waveform.load(url) }
        .disabled(player.nowPlaying == nil)
    }
}

/// File-level technical information: format, sample rate, bit depth, bitrate and channels, where the file reveals them.
/// Lossy formats (MP3, AAC) have no bit depth. The bitrate is the average, worked out from file size and length.
struct MusicAudioInfoView: View {
    let track: MusicTrack
    @State private var facts: [(title: String, value: String)] = []
    @State private var loaded = false

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                VStack(alignment: .leading, spacing: 1) {
                    Text(fact.title.uppercased()).font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                    Text(fact.value).font(.caption.monospacedDigit()).lineLimit(1)
                }
            }
            if !loaded {
                Text("Reading audio details…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: track.url) {
            loaded = false
            let url = track.url
            let duration = track.duration
            let name = track.format
            let result = await Task.detached(priority: .utility) { () -> [AudioFact] in
                var out: [AudioFact] = []
                if !name.isEmpty { out.append(AudioFact(title: "Format", value: name)) }
                var bits = 0
                var rate = 0.0
                var channels = 0
                if let audio = try? AVAudioFile(forReading: url) {
                    let file = audio.fileFormat
                    rate = file.sampleRate
                    channels = Int(file.channelCount)
                    let d = file.streamDescription.pointee
                    if d.mBitsPerChannel > 0 {
                        bits = Int(d.mBitsPerChannel)
                    } else if d.mFormatID == kAudioFormatAppleLossless || d.mFormatID == kAudioFormatFLAC {
                        switch d.mFormatFlags & 0x7 {
                        case 1: bits = 16
                        case 2: bits = 20
                        case 3: bits = 24
                        case 4: bits = 32
                        default: bits = 0
                        }
                    }
                    if bits == 0, let n = file.settings[AVLinearPCMBitDepthKey] as? Int { bits = n }
                }
                if rate > 0 {
                    let khz = rate / 1000
                    out.append(AudioFact(title: "Sample rate", value: khz == khz.rounded() ? String(format: "%.0f kHz", khz) : String(format: "%.1f kHz", khz)))
                }
                if bits > 0 { out.append(AudioFact(title: "Bit depth", value: "\(bits)-bit")) }
                if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let bytes = attrs[.size] as? NSNumber, duration > 0 {
                    let kbps = Double(bytes.int64Value) * 8 / duration / 1000
                    if kbps.isFinite && kbps > 0 { out.append(AudioFact(title: "Bitrate (avg)", value: String(format: "%.0f kb/s", kbps))) }
                }
                if channels > 0 {
                    out.append(AudioFact(title: "Channels", value: channels == 1 ? "Mono" : (channels == 2 ? "Stereo" : "\(channels) channels")))
                }
                return out
            }.value
            facts = result.map { ($0.title, $0.value) }
            loaded = true
        }
    }
}

/// One line of audio information, passed back from a background task.
struct AudioFact: Sendable {
    let title: String
    let value: String
}

/// The "Visuals" tab: the display at a large size, with its controls and a full screen button.
struct MusicVisualsView: View {
    @ObservedObject var player: MusicPlayer
    @AppStorage("musicVisualStyle") private var styleRaw = MusicVisualStyle.bars.rawValue
    @AppStorage("musicPalette") private var paletteRaw = MusicPalette.auto.rawValue
    @AppStorage("musicTintFromArt") private var tintFromArt = true

    private var glowColor: Color {
        if tintFromArt, let tint = player.nowTint { return Color(nsColor: tint) }
        return Color.accentColor
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Toggle("On", isOn: $player.visualsOn).toggleStyle(.switch).controlSize(.small)
                Picker("Style", selection: $styleRaw) {
                    ForEach(MusicVisualStyle.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                .fixedSize()
                Picker("Colours", selection: $paletteRaw) {
                    ForEach(MusicPalette.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                .fixedSize()
                Spacer()
                Button {
                    VisualizerWindowController.shared.show()
                } label: {
                    Label("Full screen", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .help("Fill the screen with the visualisation. Esc leaves.")
            }
            .padding(10)
            Divider()
            ZStack {
                LinearGradient(colors: [Color.black, glowColor.opacity(0.16), Color.black], startPoint: .topLeading, endPoint: .bottomTrailing)
                MusicSpectrumView(player: player, meter: player.meter,
                                  tint: tintFromArt ? player.nowTint.map { Color(nsColor: $0) } : nil,
                                  showControls: false)
                    .padding(16)
                    .shadow(color: glowColor, radius: 18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let t = player.nowPlaying, !player.privacyMasked {
                    Text(t.title).font(.callout).lineLimit(1)
                    Text(t.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text("Nothing playing").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Text("Click the picture to change style").font(.caption).foregroundStyle(.secondary)
            }
            .padding(8)
        }
    }
}

/// The visualisation filling the whole screen. Click or the arrow keys change style, C changes colours, Space plays or pauses, Esc leaves.
struct MusicFullVisualizerView: View {
    @ObservedObject var player: MusicPlayer
    var onClose: () -> Void
    var onToggleFullScreen: () -> Void
    @AppStorage("musicVisualStyle") private var styleRaw = MusicVisualStyle.bars.rawValue
    @AppStorage("musicPalette") private var paletteRaw = MusicPalette.auto.rawValue
    @AppStorage("musicTintFromArt") private var tintFromArt = true

    private var glowColor: Color {
        if tintFromArt, let tint = player.nowTint { return Color(nsColor: tint) }
        return Color.accentColor
    }
    @State private var hintVisible = true

    private func shiftStyle(_ delta: Int) {
        let all = MusicVisualStyle.allCases
        let i = all.firstIndex { $0.rawValue == styleRaw } ?? 0
        styleRaw = all[(i + delta + all.count) % all.count].rawValue
    }

    private func nextPalette() {
        let all = MusicPalette.allCases
        let i = all.firstIndex { $0.rawValue == paletteRaw } ?? 0
        paletteRaw = all[(i + 1) % all.count].rawValue
    }

    var body: some View {
        ZStack {
            Color.black
            MusicSpectrumView(player: player, meter: player.meter,
                              tint: tintFromArt ? player.nowTint.map { Color(nsColor: $0) } : nil,
                              showControls: false)
                .padding(40)
                .shadow(color: glowColor, radius: 28)
            VStack {
                Spacer()
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let t = player.nowPlaying, !player.privacyMasked {
                            Text(t.title).font(.title3.weight(.semibold))
                            Text(t.artist).font(.callout).foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    Spacer()
                    Text("Click or \u{2190} \u{2192} style \u{00B7} C colours \u{00B7} Space play/pause \u{00B7} Esc leave")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                        .opacity(hintVisible ? 1 : 0)
                }
                .foregroundStyle(.white)
                .padding(24)
            }
        }
        .ignoresSafeArea()
        .task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            withAnimation(.easeOut(duration: 1)) { hintVisible = false }
        }
        .background(PhotoViewerKeys(onLeft: { shiftStyle(-1) }, onRight: { shiftStyle(1) }, onEscape: onClose, onChar: { ch in
            switch ch {
            case "c": nextPalette()
            case "f": onToggleFullScreen()
            case " ": player.togglePlay()
            default: return false
            }
            return true
        }))
    }
}

/// The big visualiser window. It opens in full screen; Esc leaves full screen, and Esc again closes it.
final class VisualizerWindowController: NSObject {
    static let shared = VisualizerWindowController()
    private var window: NSWindow?

    func show() {
        MusicPlayer.shared.visualsOn = true
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Mizzle Visualiser"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.backgroundColor = .black
            w.collectionBehavior = [.fullScreenPrimary]
            w.contentMinSize = NSSize(width: 400, height: 260)
            w.contentView = NSHostingView(rootView: MusicFullVisualizerView(
                player: MusicPlayer.shared,
                onClose: { [weak self] in self?.close() },
                onToggleFullScreen: { [weak self] in self?.window?.toggleFullScreen(nil) }))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if let w = window, !w.styleMask.contains(.fullScreen) {
            DispatchQueue.main.async { w.toggleFullScreen(nil) }
        }
    }

    private func close() {
        guard let w = window else { return }
        if w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) } else { w.orderOut(nil) }
    }
}

struct MusicNowPlayingView: View {
    @ObservedObject var player: MusicPlayer
    @AppStorage("musicTintFromArt") private var tintFromArt = true
    @State private var showQueue = true
    @State private var showTechnical = true

    private var accent: Color {
        tintFromArt ? player.nowTint.map { Color(nsColor: $0) } ?? Color.accentColor : Color.accentColor
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                HStack(alignment: .top, spacing: 22) {
                    artwork
                        .frame(width: 220, height: 220)
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("NOW PLAYING").font(.caption2.weight(.bold)).tracking(1.8).foregroundStyle(accent)
                            Text(player.currentName).font(.system(size: 25, weight: .bold, design: .rounded))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            if let t = player.nowPlaying, !player.privacyMasked {
                                Text(t.artist.isEmpty ? "Unknown artist" : t.artist).font(.title3).foregroundStyle(.secondary).lineLimit(1)
                                if !t.album.isEmpty { Text(t.album).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                            }
                        }
                        if let t = player.nowPlaying, !player.privacyMasked {
                            HStack(spacing: 9) {
                                MusicStars(rating: t.rating) { n in player.setRating(n, for: [t.id]) }
                                if t.plays > 0 { Text("\(t.plays) plays").font(.caption).foregroundStyle(.secondary) }
                            }
                            MusicAudioInfoView(track: t)
                        } else if player.nowPlaying == nil {
                            Text("Choose a song from your library to begin.").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        transport
                        volumeRow
                    }
                    .frame(maxWidth: .infinity, minHeight: 220, alignment: .leading)
                }
                .padding(18)
                .background {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(LinearGradient(colors: [accent.opacity(0.17), Color(nsColor: .windowBackgroundColor).opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(accent.opacity(0.18), lineWidth: 1))
                }

                MusicSeekBar(player: player, clock: player.clock)
                    .padding(.horizontal, 5)

                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Playback", systemImage: "slider.horizontal.3").font(.headline)
                            Spacer()
                            Text("\(player.rate, specifier: "%.2g")×").font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        extras
                        if let error = player.errorText {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                        if player.tracks.isEmpty && !player.libraryHidden {
                            Text("Open the Library tab to add audio files.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if showQueue {
                        queuePanel
                            .frame(width: 245)
                    }
                }
                .padding(.top, 2)
                HStack {
                    Toggle("Up next", isOn: $showQueue).toggleStyle(.switch).controlSize(.mini)
                    Spacer()
                    Toggle("Audio details", isOn: $showTechnical).toggleStyle(.switch).controlSize(.mini)
                }
                .font(.caption)
                if showTechnical, let t = player.nowPlaying, !player.privacyMasked {
                    HStack {
                        Label("Source file", systemImage: "doc.audio")
                        Spacer()
                        Text(t.url.lastPathComponent).lineLimit(1).foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .padding(10)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
                }
                Text("⌥⌘P play/pause  ·  ⌥⌘← / → previous/next  ·  ⌥⌘G go to song")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(18)
            .frame(maxWidth: .infinity)
        }
    }

    private var artwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16).fill(LinearGradient(colors: [accent.opacity(0.35), Color.black.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !player.isPlaying)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate
                Group {
                    if let image = player.nowArtwork, !player.privacyMasked {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: player.isPlaying ? "waveform" : "music.note")
                            .font(.system(size: 72, weight: .light)).foregroundStyle(.white.opacity(0.8))
                    }
                }
                .scaleEffect(player.isPlaying ? 1.015 + 0.012 * sin(phase * 1.1) : 1)
                .rotationEffect(.degrees(player.isPlaying ? 0.35 * sin(phase * 0.45) : 0))
            }
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .padding(5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: accent.opacity(player.isPlaying ? 0.28 : 0.08), radius: 18, y: 7)
        .overlay(alignment: .bottomTrailing) {
            if player.isPlaying {
                Image(systemName: "waveform")
                    .font(.caption.weight(.bold)).foregroundStyle(.white)
                    .padding(8).background(.black.opacity(0.55), in: Circle()).padding(12)
            }
        }
    }

    private var transport: some View {
        HStack(spacing: 18) {
            Button { player.shuffle.toggle() } label: { Image(systemName: "shuffle").foregroundStyle(player.shuffle ? accent : Color.secondary) }.help("Shuffle")
            Button { player.previous() } label: { Image(systemName: "backward.fill").font(.title2) }
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 48)).symbolRenderingMode(.hierarchical).foregroundStyle(accent)
            }
            .keyboardShortcut(.space, modifiers: [])
            Button { player.next() } label: { Image(systemName: "forward.fill").font(.title2) }
            Button { player.repeatAll.toggle() } label: { Image(systemName: "repeat").foregroundStyle(player.repeatAll ? accent : Color.secondary) }.help("Repeat playlist")
        }
        .buttonStyle(.borderless)
        .disabled(player.tracks.isEmpty && player.nowPlaying == nil)
    }

    private var volumeRow: some View {
        HStack(spacing: 8) {
            Button { player.muted.toggle() } label: {
                Image(systemName: player.muted ? "speaker.slash.fill" : "speaker.fill").foregroundStyle(player.muted ? .red : .secondary)
            }.buttonStyle(.borderless)
            Slider(value: $player.volume, in: 0...1).disabled(player.muted)
            Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
        }
        .controlSize(.small)
    }

    private var queuePanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Up Next", systemImage: "text.line.first.and.arrowtriangle.forward").font(.headline)
                Spacer()
                if !player.queue.isEmpty {
                    Button("Clear") { player.clearQueue() }.font(.caption).buttonStyle(.borderless)
                }
            }
            if player.queue.isEmpty {
                Text("Your queue is empty. Use Play Next or Add to Queue from the Library tab.")
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
            } else {
                List {
                    ForEach(player.queue) { track in
                        Button { player.play(track.id) } label: {
                            HStack(spacing: 7) {
                                Text("\((player.queue.firstIndex(where: { $0.id == track.id }) ?? 0) + 1)").font(.caption2.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 16)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.title).font(.caption.weight(.medium)).lineLimit(1)
                                    Text(track.artist.isEmpty ? track.format : track.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 3, leading: 4, bottom: 3, trailing: 4))
                    }
                    .onMove { player.moveInQueue(from: $0, to: $1) }
                    .onDelete { player.removeFromQueue(at: $0) }
                }
                .listStyle(.plain)
                .frame(minHeight: 90, maxHeight: 190)
            }
            Text("Drag to reorder · select a song to play").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(10)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 12))
    }

    private var extras: some View {
        HStack(spacing: 10) {
            Menu {
                Button("Off") { player.setSleep(minutes: nil) }
                ForEach([15, 30, 45, 60, 90], id: \.self) { m in Button("\(m) minutes") { player.setSleep(minutes: m) } }
                Button("At the end of this song") { player.sleepAfterSong() }
            } label: { Label("Sleep", systemImage: "moon.zzz") }.fixedSize()
            if let end = player.sleepEnd {
                TimelineView(.periodic(from: .now, by: 1)) { _ in Text(musicTime(end.timeIntervalSinceNow)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            } else if player.sleepAtEndOfTrack { Text("after this song").font(.caption).foregroundStyle(.secondary) }
            Divider().frame(height: 16)
            Button("A") { player.setLoopA() }.help("Set loop start")
            Button("B") { player.setLoopB() }.help("Set loop end")
            if player.loopA != nil {
                Text("A \(player.loopA.map { musicTime($0) } ?? "-")  B \(player.loopB.map { musicTime($0) } ?? "-")").font(.caption.monospacedDigit())
                Button("Clear") { player.clearLoop() }
            }
            Menu {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                    Button { player.rate = rate } label: {
                        if player.rate == rate { Label(speedText(rate), systemImage: "checkmark") } else { Text(speedText(rate)) }
                    }
                }
            } label: { Label("Speed", systemImage: "speedometer") }
        }
        .controlSize(.small)
    }

    private func speedText(_ rate: Double) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : String(format: "%.2g×", rate)
    }
}

struct MusicTrackRow: View {
    let track: MusicTrack
    let isCurrent: Bool
    let isPlaying: Bool
    var art: MusicArtworkCache      // not used for drawing: the list shows no album art
    var onPlayNext: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                // No album art in the list: just a note (or a warning for a missing file).
                Color.secondary.opacity(0.15)
                Image(systemName: track.missing ? "exclamationmark.triangle.fill" : "music.note")
                    .font(.caption)
                    .foregroundStyle(track.missing ? Color.orange : Color.secondary)
                if isCurrent {
                    Color.black.opacity(0.35)
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 24, height: 24)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            Text(track.title).lineLimit(1).truncationMode(.tail)
                .strikethrough(track.missing)
                .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(track.artist).lineLimit(1).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
            Text(track.album).lineLimit(1).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
            Text(track.rating > 0 ? String(repeating: "\u{2605}", count: track.rating) : "")
                .font(.caption).foregroundStyle(.yellow).frame(width: 52, alignment: .leading)
            Text(track.plays > 0 ? "\(track.plays)" : "").foregroundStyle(.secondary).frame(width: 26, alignment: .trailing)
            Text(track.duration > 0 ? musicTime(track.duration) : "").monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 46, alignment: .trailing)
            Text(track.format).font(.caption2).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
            Button { onPlayNext?() } label: { Image(systemName: "text.insert") }
                .buttonStyle(.borderless)
                .help("Play next")
                .frame(width: 22)
                .opacity(onPlayNext == nil ? 0 : 1)
        }
    }
}

struct MusicHiddenNotice: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary)
            Text("Hidden while the vault is locked")
                .font(.headline)
            Text("Unlock the vault to see and change your playlists.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum MusicBrowse: Equatable {
    case all
    case artist(String)
    case album(String)
    case mostPlayed, neverPlayed, recentlyAdded, recentlyPlayed, topRated

    var title: String {
        switch self {
        case .all: return "All songs"
        case .artist(let n): return "Artist \u{201C}\(n)\u{201D}"
        case .album(let n): return "Album \u{201C}\(n)\u{201D}"
        case .mostPlayed: return "Most played"
        case .neverPlayed: return "Never played"
        case .recentlyAdded: return "Recently added"
        case .recentlyPlayed: return "Recently played"
        case .topRated: return "Top rated"
        }
    }
}

/// Change a song's title, artist, album or cover as Mizzle shows them. The song file itself is not touched.
struct MusicTagEditor: View {
    @ObservedObject var player: MusicPlayer
    let track: MusicTrack
    var onClose: () -> Void
    @State private var title = ""
    @State private var artist = ""
    @State private var album = ""
    @State private var newArt: Data?
    @State private var clearArt = false
    @ObservedObject private var art = MusicArtworkCache.shared

    private var coverImage: NSImage? {
        if clearArt { return nil }
        if let newArt { return NSImage(data: newArt) }
        if let data = player.edit(for: track)?.artwork { return NSImage(data: data) }
        return art.image(for: track.url)
    }

    private func chooseCover() {
        let panel = NSOpenPanel()
        panel.title = "Choose a cover picture"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url), let image = NSImage(data: data) else { return }
        // Keep it small: 500 pixels on the long side, as a JPEG.
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, 500 / max(longest, 1))
        let size = NSSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
        let out = NSImage(size: size)
        out.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        out.unlockFocus()
        if let tiff = out.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) {
            newArt = jpeg
            clearArt = false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit tags").font(.headline)
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 6) {
                    ZStack {
                        Color.secondary.opacity(0.15)
                        if let cover = coverImage {
                            Image(nsImage: cover).resizable().scaledToFill()
                        } else {
                            Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 120, height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    Button("Choose cover\u{2026}") { chooseCover() }.controlSize(.small)
                    Button("Remove cover") { newArt = nil; clearArt = true }.controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Title", text: $title).textFieldStyle(.roundedBorder)
                    TextField("Artist", text: $artist).textFieldStyle(.roundedBorder)
                    TextField("Album", text: $album).textFieldStyle(.roundedBorder)
                }
            }
            Text("These changes are kept inside Mizzle (and inside the vault if you keep playlists there). The song file itself is not changed.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button("Use the file's tags") {
                    player.revertTags(for: track.id)
                    onClose()
                }
                .disabled(!player.hasEdit(track))
                Spacer()
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Button("Save") {
                    player.editTags(for: track.id, title: title, artist: artist, album: album,
                                    artwork: newArt, clearArt: clearArt)
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 440)
        .onAppear {
            title = track.title
            artist = track.artist
            album = track.album
        }
    }
}

/// Keeps the filtered, grouped and sorted copies of a big song list until the list actually changes,
/// instead of working them out again every time the window redraws (which made scrolling slow).
final class MusicViewMemo {
    private var keys: [String: String] = [:]
    private var values: [String: Any] = [:]
    func get<T>(_ name: String, key: String, _ make: () -> T) -> T {
        if keys[name] == key, let value = values[name] as? T { return value }
        let value = make()
        keys[name] = key
        values[name] = value
        return value
    }
}

struct MusicPlaylistView: View {
    @ObservedObject var player: MusicPlayer
    // Not observed here: only the cover pictures and the cover buttons redraw when a cover arrives.
    private let art = MusicArtworkCache.shared
    @State private var memo = MusicViewMemo()
    @State private var selection = Set<UUID>()
    @State private var showClearAll = false
    @State private var filter = ""
    @State private var ascending = true
    @State private var groupBy = 0
    @State private var showNew = false
    @State private var showRename = false
    @State private var showDelete = false
    @State private var showCopy = false
    @State private var nameDraft = ""
    @State private var browse: MusicBrowse = .all
    @State private var editing: MusicTrack?
    @AppStorage("musicLibraryView") private var viewMode = 0          // 0 = list, 1 = albums
    @AppStorage("musicAlbumSort") private var albumSort = 0           // 0 = by album, 1 = by artist
    @State private var openAlbum: String?
    @AppStorage("musicCoverSize") private var coverSize = 150.0       // how big the covers are in the album wall

    /// The songs after the Browse choice (artist, album or a smart list).
    private var browsed: [MusicTrack] {
        let all = player.tracks
        switch browse {
        case .all: return all
        case .artist(let name): return all.filter { $0.artist == name }
        case .album(let name): return all.filter { $0.album == name }
        case .mostPlayed:
            return Array(all.filter { $0.plays > 0 }.sorted { $0.plays > $1.plays }.prefix(100))
        case .neverPlayed: return all.filter { $0.plays == 0 }
        case .recentlyAdded:
            return Array(all.sorted { player.addedDate($0) > player.addedDate($1) }.prefix(100))
        case .topRated:
            return all.filter { $0.rating >= 4 }.sorted { $0.rating > $1.rating }
        case .recentlyPlayed:
            let played = all.compactMap { t in player.lastPlayedDate(t).map { (t, $0) } }
            return Array(played.sorted { $0.1 > $1.1 }.prefix(100).map { $0.0 })
        }
    }

    private var artistNames: [String] {
        memo.get("artists", key: "\(player.tracksRevision)") { computeArtistNames }
    }

    private var computeArtistNames: [String] {
        Array(Set(player.tracks.map { $0.artist }.filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var albumNames: [String] {
        memo.get("albumNames", key: "\(player.tracksRevision)") { computeAlbumNames }
    }

    private var computeAlbumNames: [String] {
        Array(Set(player.tracks.map { $0.album }.filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var shown: [MusicTrack] {
        memo.get("shown", key: "\(player.tracksRevision)|\(filter)|\(browse)") { computeShown }
    }

    private var computeShown: [MusicTrack] {
        let q = filter.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return browsed }
        return browsed.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.artist.localizedCaseInsensitiveContains(q)
                || $0.album.localizedCaseInsensitiveContains(q) || $0.url.lastPathComponent.localizedCaseInsensitiveContains(q)
        }
    }

    private var groups: [(key: String, tracks: [MusicTrack])] {
        memo.get("groups", key: "\(player.tracksRevision)|\(filter)|\(browse)|\(groupBy)") { computeGroups }
    }

    private var computeGroups: [(key: String, tracks: [MusicTrack])] {
        let dict = Dictionary(grouping: shown) { (t: MusicTrack) -> String in
            if groupBy == 1 { return t.album.isEmpty ? "Unknown album" : t.album }
            return t.artist.isEmpty ? "Unknown artist" : t.artist
        }
        let keys = dict.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return keys.map { (key: $0, tracks: dict[$0] ?? []) }
    }

    private var activeName: String {
        player.playlists.first(where: { $0.id == player.activePlaylistID })?.name ?? "Playlist"
    }

    private func targets(_ t: MusicTrack) -> Set<UUID> { selection.contains(t.id) ? selection : [t.id] }

    var body: some View {
        if player.libraryHidden || (player.privacyMasked && player.vaultLocked) {
            MusicHiddenNotice()
        } else {
            VStack(spacing: 0) {
                playlistBar
                Divider()
                toolbar
                Divider()
                if browse != .all {
                    browseBanner
                    Divider()
                }
                if viewMode == 1 {
                    albumArea
                } else {
                    header
                    Divider()
                    list
                }
                Divider()
                queueSection
                Divider()
                footer
            }
            .sheet(item: $editing) { t in
                MusicTagEditor(player: player, track: t) { editing = nil }
            }
            .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                var urls: [URL] = []
                let group = DispatchGroup()
                for provider in providers {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                            DispatchQueue.main.async { urls.append(url); group.leave() }
                        } else {
                            group.leave()
                        }
                    }
                }
                group.notify(queue: .main) { player.add(urls) }
                return true
            }
        }
    }

    private var playlistBar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(player.playlists.enumerated().sorted {
                    ($0.element.lastUsed ?? .distantPast, -$0.offset) > ($1.element.lastUsed ?? .distantPast, -$1.offset)
                }.map(\.element)) { p in
                    Button {
                        player.openAndPlay(p.id)
                        selection = []
                    } label: {
                        if p.id == player.activePlaylistID { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
                    }
                }
                Divider()
                Button("New playlist\u{2026}") { nameDraft = ""; showNew = true }
                Button("New playlist from a folder\u{2026}") { player.newPlaylistFromFolder(); selection = [] }
                Button("Save a copy of this playlist\u{2026}") { nameDraft = activeName + " copy"; showCopy = true }
                Button("Rename this playlist\u{2026}") { nameDraft = activeName; showRename = true }
                Button("Delete this playlist\u{2026}", role: .destructive) { showDelete = true }
                    .disabled(player.playlists.count < 2)
            } label: {
                Label(activeName, systemImage: "music.note.list")
            }
            .fixedSize()
            Menu {
                Button("All songs") { browse = .all }
                Menu("Smart lists") {
                    Button("Most played") { browse = .mostPlayed }
                    Button("Never played") { browse = .neverPlayed }
                    Button("Recently added") { browse = .recentlyAdded }
                    Button("Recently played") { browse = .recentlyPlayed }
                    Button("Top rated (4\u{2605} and up)") { browse = .topRated }
                }
                Menu("Artists") {
                    ForEach(artistNames, id: \.self) { name in Button(name) { browse = .artist(name) } }
                }
                .disabled(artistNames.isEmpty)
                Menu("Albums") {
                    ForEach(albumNames, id: \.self) { name in Button(name) { browse = .album(name) } }
                }
                .disabled(albumNames.isEmpty)
            } label: {
                Label("Browse", systemImage: "square.grid.2x2")
            }
            .fixedSize()
            Picker("View", selection: $viewMode) {
                Image(systemName: "list.bullet").tag(0)
                Image(systemName: "square.grid.2x2.fill").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 80)
            .help("List or album covers")
            Spacer()
            if viewMode == 1 {
                Picker("Sort albums", selection: $albumSort) {
                    Text("Albums A\u{2013}Z").tag(0)
                    Text("By artist").tag(1)
                }
                .labelsHidden()
                .frame(width: 130)
            } else {
                Picker("Group", selection: $groupBy) {
                    Text("No grouping").tag(0)
                    Text("By album").tag(1)
                    Text("By artist").tag(2)
                }
                .labelsHidden()
                .frame(width: 130)
            }
        }
        .padding(8)
        .alert("New playlist", isPresented: $showNew) {
            TextField("Name", text: $nameDraft)
            Button("Create") { player.newPlaylist(named: nameDraft); selection = [] }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Save a copy of this playlist", isPresented: $showCopy) {
            TextField("Name", text: $nameDraft)
            Button("Save") { player.duplicateActivePlaylist(named: nameDraft); selection = [] }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename playlist", isPresented: $showRename) {
            TextField("Name", text: $nameDraft)
            Button("Rename") {
                if let id = player.activePlaylistID { player.renamePlaylist(id, to: nameDraft) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete \(activeName)?", isPresented: $showDelete) {
            Button("Delete", role: .destructive) {
                if let id = player.activePlaylistID { player.deletePlaylist(id); selection = [] }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only the playlist is deleted. Your music files stay where they are.")
        }
    }

    private var browseBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(Color.accentColor)
            Text("Showing: \(browse.title) \u{00B7} \(shown.count) song\(shown.count == 1 ? "" : "s")")
                .font(.footnote)
            Spacer()
            Button("Play these") { player.playList(shown.map(\.id)) }
                .controlSize(.small)
                .disabled(shown.isEmpty)
            Button("Show all") { browse = .all }
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.08))
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Menu {
                Button("Add files\u{2026}") { player.chooseFiles() }
                Button("Add folder\u{2026}") { player.chooseFolder() }
                Divider()
                Button("Open playlist file\u{2026}") { player.openPlaylistFile() }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .fixedSize()
            TextField("Filter", text: $filter)
                .textFieldStyle(.roundedBorder)
            Menu {
                ForEach(MusicSortKey.allCases) { key in
                    Button("By \(key.rawValue.lowercased())") { player.sort(by: key, ascending: ascending) }
                }
                Divider()
                Toggle("Ascending", isOn: $ascending)
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
            .fixedSize()
            Menu {
                Button("Shuffle the order") { player.shuffleOrder() }
                Button("Remove duplicates") { player.removeDuplicates() }
                Button("Remove missing files") { player.removeMissing() }
                Divider()
                Button("Save playlist file\u{2026}") { player.savePlaylistFile() }
                Divider()
                Button("Clear playlist", role: .destructive) { player.clearAll(); selection = [] }
            } label: {
                Label("Tidy", systemImage: "wand.and.stars")
            }
            .fixedSize()
        }
        .padding(8)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("").frame(width: 24)
            Text("Title").frame(maxWidth: .infinity, alignment: .leading)
            Text("Artist").frame(width: 90, alignment: .leading)
            Text("Album").frame(width: 90, alignment: .leading)
            Text("Rating").frame(width: 52, alignment: .leading)
            Text("Plays").frame(width: 26, alignment: .trailing)
            Text("Length").frame(width: 46, alignment: .trailing)
            Text("Type").frame(width: 34, alignment: .leading)
            Text("").frame(width: 22)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func rowView(_ t: MusicTrack, near list: [MusicTrack] = []) -> some View {
        MusicTrackRow(track: t, isCurrent: player.nowPlaying?.id == t.id, isPlaying: player.isPlaying, art: art,
                      onPlayNext: { player.playNext(targets(t)) })
            .tag(t.id)
            .contentShape(Rectangle())
            .onAppear { if !list.isEmpty { player.prefetchTags(around: t.id, in: list) } }
            .onTapGesture(count: 2) { player.play(t.id) }
            .contextMenu {
                Button("Play") { player.play(t.id) }
                Button("Play next") { player.playNext(targets(t)) }
                Button("Add to queue") { player.enqueue(targets(t)) }
                Button("Edit tags\u{2026}") { editing = t }
                Menu("Rate") {
                    ForEach(0...5, id: \.self) { n in
                        Button(n == 0 ? "No rating" : String(repeating: "\u{2605}", count: n)) {
                            player.setRating(n, for: targets(t))
                        }
                    }
                }
                Menu("Add to playlist") {
                    ForEach(player.playlists.filter { $0.id != player.activePlaylistID }) { p in
                        Button(p.name) { player.copyTracks(targets(t), toPlaylist: p.id) }
                    }
                }
                .disabled(player.playlists.count < 2)
                Divider()
                Button("Move to top") { player.moveToTop(targets(t)) }
                Button("Move to bottom") { player.moveToBottom(targets(t)) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([t.url]) }
                Divider()
                Button("Remove from playlist", role: .destructive) {
                    player.remove(targets(t))
                    selection = []
                }
            }
    }

    private var list: some View {
        let rows = shown
        return List(selection: $selection) {
            if groupBy == 0 || browse != .all {
                ForEach(rows) { t in rowView(t, near: rows) }
                    .onMove { from, to in
                        if filter.isEmpty && browse == .all { player.move(from: from, to: to) }
                    }
            } else {
                ForEach(groups, id: \.key) { group in
                    Section(group.key) {
                        ForEach(group.tracks) { t in rowView(t, near: group.tracks) }
                    }
                }
            }
        }
        .listStyle(.inset)
        .onDeleteCommand {
            player.remove(selection)
            selection = []
        }
    }

    // MARK: Album view

    private struct AlbumGroup: Identifiable {
        let id: String            // the album name ("" for songs with no album)
        let artist: String
        let tracks: [MusicTrack]
        var title: String { id.isEmpty ? "Unknown album" : id }
    }

    private var albums: [AlbumGroup] {
        memo.get("albums", key: "\(player.tracksRevision)|\(filter)|\(browse)|\(albumSort)|\(player.lazyMode)") { computeAlbums }
    }

    private var computeAlbums: [AlbumGroup] {
        let lazy = player.lazyMode
        let dict = Dictionary(grouping: shown) { (t: MusicTrack) -> String in
            // In a big library most songs have not been read yet; until they are, they sit under their folder's name.
            if lazy && t.album.isEmpty && !player.hasTags(t) { return t.url.deletingLastPathComponent().lastPathComponent }
            return t.album
        }
        var list: [AlbumGroup] = dict.map { key, tracks in
            let artists = Set(tracks.map { $0.artist }.filter { !$0.isEmpty })
            let artist = artists.count == 1 ? (artists.first ?? "") : (artists.isEmpty ? "" : "Various artists")
            return AlbumGroup(id: key, artist: artist, tracks: tracks)
        }
        list.sort { a, b in
            if albumSort == 1, a.artist != b.artist {
                return a.artist.localizedStandardCompare(b.artist) == .orderedAscending
            }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
        return list
    }

    @ViewBuilder
    private var albumArea: some View {
        if let id = openAlbum, let album = albums.first(where: { $0.id == id }) {
            albumDetail(album)
        } else {
            albumGrid
        }
    }

    private var albumGrid: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("\(albums.count) album\(albums.count == 1 ? "" : "s")").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "square.grid.3x3").foregroundStyle(.secondary)
                Slider(value: $coverSize, in: 80...280)
                    .frame(width: 140)
                    .help("Cover size")
                Image(systemName: "square.grid.2x2").foregroundStyle(.secondary)
                MusicCoverButtons(albums: { albums.map { $0.tracks.map(\.url) } }, empty: albums.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            Divider()
            ScrollView {
                if albums.isEmpty {
                    Text("No songs to show.").foregroundStyle(.secondary).padding(30)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: CGFloat(coverSize), maximum: CGFloat(coverSize) * 1.3), spacing: 14)],
                              alignment: .leading, spacing: 16) {
                        let all = albums
                        ForEach(all) { album in albumTile(album, in: all) }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func albumCover(_ album: AlbumGroup) -> some View {
        MusicAlbumCover(urls: album.tracks.prefix(3).map(\.url))
    }
}

/// One album's cover in the album wall. It watches the cover store itself, so a cover arriving redraws
/// only the covers on screen, not the whole window.
struct MusicAlbumCover: View {
    let urls: [URL]
    @ObservedObject private var art = MusicArtworkCache.shared

    var body: some View {
        let image = urls.lazy.compactMap { art.cover(for: $0) }.first
        return Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                ZStack {
                    LinearGradient(colors: [Color.gray.opacity(0.35), Color.gray.opacity(0.12)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    if let image {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "music.note").font(.system(size: 34)).foregroundStyle(.secondary)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            // A thin edge instead of a drop shadow: shadows on hundreds of covers made scrolling slow.
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12), lineWidth: 1))
    }
}

/// "Get all covers" / "Stop getting covers" and "Clear saved covers" above the album wall.
struct MusicCoverButtons: View {
    let albums: () -> [[URL]]
    let empty: Bool
    @ObservedObject private var art = MusicArtworkCache.shared

    var body: some View {
        if art.fetchingAll {
            Button("Stop getting covers") { art.stopFetchingCovers() }
                .controlSize(.small)
                .help("Stops after the albums it is reading now. Covers already got are kept.")
        } else {
            Button("Get all covers") { art.fetchAllCovers(albums()) }
                .controlSize(.small)
                .disabled(empty)
                .help("Reads the cover of every album in this list and saves it on this Mac, so the whole wall shows its pictures straight away. Progress shows at the bottom.")
        }
        Button("Clear saved covers") { art.clearSavedCovers() }
            .controlSize(.small)
            .disabled(art.fetchingAll)
            .help("Covers are saved on this Mac, unencrypted, so the wall opens quickly. This deletes them; they are made again when needed.")
    }
}

extension MusicPlaylistView {
    private func albumTile(_ album: AlbumGroup, in all: [AlbumGroup]) -> some View {
        let playing = !album.id.isEmpty && player.nowPlaying?.album == album.id
        let ids = Set(album.tracks.map(\.id))
        return VStack(alignment: .leading, spacing: 4) {
            albumCover(album)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: playing ? 3 : 0))
            Text(album.title).font(.callout.weight(.medium)).lineLimit(1)
            Text(album.artist.isEmpty ? " " : album.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .onAppear {
            // Read the songs of this album and of the ones just before and after it.
            guard player.lazyMode, let i = all.firstIndex(where: { $0.id == album.id }) else { return }
            let near = all[max(0, i - 20)..<min(all.count, i + 21)]
            player.prefetchTracks(Array(near.flatMap(\.tracks).prefix(800)))
        }
        .onTapGesture(count: 2) { player.playList(album.tracks.map(\.id)) }
        .onTapGesture { openAlbum = album.id }
        .help("\(album.title) \u{00B7} \(album.tracks.count) song\(album.tracks.count == 1 ? "" : "s"). Click to open, double-click to play.")
        .contextMenu {
            Button("Play album") { player.playList(album.tracks.map(\.id)) }
            Button("Play next") { player.playNext(ids) }
            Button("Add to queue") { player.enqueue(ids) }
            Button("Show songs") { openAlbum = album.id }
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(album.tracks.map(\.url)) }
        }
    }

    private func albumDetail(_ album: AlbumGroup) -> some View {
        let total = album.tracks.reduce(0) { $0 + $1.duration }
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                Button { openAlbum = nil } label: { Label("Albums", systemImage: "chevron.left") }
                    .controlSize(.small)
                albumCover(album).frame(width: 110, height: 110)
                VStack(alignment: .leading, spacing: 4) {
                    Text(album.title).font(.title3.weight(.semibold)).lineLimit(2)
                    if !album.artist.isEmpty { Text(album.artist).foregroundStyle(.secondary) }
                    Text("\(album.tracks.count) song\(album.tracks.count == 1 ? "" : "s") \u{00B7} \(musicTime(total))")
                        .font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        Button { player.playList(album.tracks.map(\.id)) } label: { Label("Play", systemImage: "play.fill") }
                        Button { player.playList(album.tracks.map(\.id).shuffled()) } label: { Label("Shuffle", systemImage: "shuffle") }
                        Button("Add to queue") { player.enqueue(Set(album.tracks.map(\.id))) }
                    }
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                Spacer()
            }
            .padding(12)
            Divider()
            List(selection: $selection) {
                ForEach(album.tracks) { t in rowView(t) }
            }
            .listStyle(.inset)
            .onDeleteCommand {
                player.remove(selection)
                selection = []
            }
        }
    }

    private var queueSection: some View {
        DisclosureGroup("Up next (\(player.queue.count))") {
            if player.queue.isEmpty {
                Text("Right-click songs and choose Play next or Add to queue. The queue plays before the rest of the playlist.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(Array(player.queue.enumerated()), id: \.offset) { _, t in
                        HStack {
                            Text(t.title).lineLimit(1)
                            Spacer()
                            Text(t.artist).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([t.url]) }
                        }
                    }
                    .onMove { from, to in player.moveInQueue(from: from, to: to) }
                    .onDelete { offsets in player.removeFromQueue(at: offsets) }
                }
                .frame(height: 100)
                Button("Clear queue") { player.clearQueue() }.controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var footer: some View {
        let total = player.tracks.reduce(0) { $0 + $1.duration }
        return HStack(spacing: 12) {
            Text("\(player.tracks.count) track\(player.tracks.count == 1 ? "" : "s") \u{00B7} \(musicTime(total)) \u{00B7} \(musicLongTime(total))"
                 + (selection.isEmpty ? "" : " \u{00B7} \(selection.count) selected"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            // Middle of the bar: progress while music is being added, then a green light.
            MusicLoadIndicator()
            VStack(alignment: .trailing, spacing: 6) {
                Button("Clear all") { showClearAll = true }
                    .disabled(player.tracks.isEmpty)
                    .controlSize(.small)
                    .help("Take every song out of this list. The music files themselves are not deleted.")
                Button("Remove selected") {
                    player.remove(selection)
                    selection = []
                }
                .disabled(selection.isEmpty)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(8)
        .alert("Clear the whole list?", isPresented: $showClearAll) {
            Button("Clear all", role: .destructive) {
                player.clearAll()
                selection = []
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All \(player.tracks.count) songs are taken out of this list and the music stops. Your music files are not deleted.")
        }
    }
}

/// The middle of the bottom bar. While songs are being found or read it shows how far along it is as a
/// percentage; once nothing is loading, a small green light comes on and stays on.
struct MusicLoadIndicator: View {
    @ObservedObject private var status = MusicLoadStatus.shared

    var body: some View {
        HStack(spacing: 6) {
            if let c = status.coverPercent, !status.finding && status.percent == nil {
                ProgressView(value: Double(c), total: 100)
                    .progressViewStyle(.linear)
                    .frame(width: 110)
                Text("Getting album covers \(c)%")
                    .monospacedDigit()
            } else if status.finding {
                ProgressView().progressViewStyle(.circular).controlSize(.small)
                Text(status.found > 0 ? "Finding songs\u{2026} \(status.found) found" : "Finding songs\u{2026}")
                    .monospacedDigit()
            } else if let p = status.percent {
                ProgressView(value: Double(p), total: 100)
                    .progressViewStyle(.linear)
                    .frame(width: 110)
                Text("Loading music \(p)%")
                    .monospacedDigit()
            } else {
                Circle()
                    .fill(Color.green)
                    .frame(width: 9, height: 9)
                    .shadow(color: .green.opacity(0.7), radius: 3)
                    .help("Nothing is loading")
                    .accessibilityLabel("Nothing is loading")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize()
    }
}

struct MusicLyricsView: View {
    @ObservedObject var player: MusicPlayer
    @ObservedObject var clock: MusicClock
    @AppStorage("musicTintFromArt") private var tintFromArt = true

    private var currentIndex: Int? {
        guard player.lyricsSynced else { return nil }
        var found: Int?
        for (i, line) in player.lyrics.enumerated() {
            if let t = line.time, t <= clock.position + 0.2 { found = i } else { break }
        }
        return found
    }

    var body: some View {
        if player.privacyMasked {
            MusicHiddenNotice()
        } else if player.lyrics.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "text.quote").font(.largeTitle).foregroundStyle(.secondary)
                Text("No lyrics for this song").font(.headline)
                Text("Put a .lrc file next to the song (same name) for lyrics that follow the music, or embed lyrics in the song's tags.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: player.lyricsSynced ? 18 : 8) {
                        if player.lyricsSynced { Color.clear.frame(height: 120) }
                        ForEach(Array(player.lyrics.enumerated()), id: \.offset) { i, line in
                            lyricLine(i, line)
                                .id(i)
                                .onTapGesture {
                                    if let t = line.time { player.seek(to: t) }
                                }
                        }
                        if player.lyricsSynced { Color.clear.frame(height: 160) }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: currentIndex) { index in
                    if let index { withAnimation(.easeInOut(duration: 0.4)) { proxy.scrollTo(index, anchor: .center) } }
                }
            }
        }
    }

    private var tint: Color {
        tintFromArt ? (player.nowTint.map { Color(nsColor: $0) } ?? Color.accentColor) : Color.accentColor
    }

    /// How far through the current line we are (0 to 1), for the karaoke fill.
    private func progress(_ i: Int) -> Double {
        guard let start = player.lyrics[i].time else { return 0 }
        let end = player.lyrics[safe: i + 1]?.time ?? min(player.duration, start + 5)
        guard end > start else { return 1 }
        return min(1, max(0, (clock.position - start) / (end - start)))
    }

    @ViewBuilder
    private func lyricLine(_ i: Int, _ line: LyricLine) -> some View {
        let text = line.text.isEmpty ? " " : line.text
        if !player.lyricsSynced {
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
        } else if i == currentIndex {
            ZStack {
                Text(text).foregroundStyle(Color.secondary.opacity(0.55))
                Text(text).foregroundStyle(tint)
                    .mask(alignment: .leading) {
                        GeometryReader { g in
                            Rectangle().frame(width: g.size.width * CGFloat(progress(i)))
                        }
                    }
            }
            .font(.system(size: 28, weight: .bold))
            .multilineTextAlignment(.center)
        } else {
            let distance = abs(i - (currentIndex ?? 0))
            Text(text)
                .font(.system(size: 20, weight: .medium))
                .multilineTextAlignment(.center)
                .foregroundStyle((currentIndex ?? 0) > i ? Color.secondary.opacity(0.5)
                                 : Color.primary.opacity(max(0.35, 0.8 - Double(distance) * 0.12)))
        }
    }
}

/// A vertical slider for one equalizer band. Double-click it to put it back to zero.
struct VerticalGainSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = -12...12
    var height: CGFloat = 150
    var width: CGFloat = 30
    var knob: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let span = range.upperBound - range.lowerBound
            let y = h * CGFloat(1 - (value - range.lowerBound) / span)
            ZStack {
                Capsule().fill(Color.secondary.opacity(0.25))
                    .frame(width: 4, height: h)
                    .position(x: w / 2, y: h / 2)
                Rectangle().fill(Color.secondary.opacity(0.6))
                    .frame(width: 14, height: 1)
                    .position(x: w / 2, y: h / 2)
                Capsule().fill(Color.accentColor.opacity(0.7))
                    .frame(width: 4, height: abs(h / 2 - y))
                    .position(x: w / 2, y: (h / 2 + y) / 2)
                Circle().fill(Color.accentColor)
                    .frame(width: knob, height: knob)
                    .position(x: w / 2, y: y)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let fraction = 1 - Double(min(max(g.location.y / h, 0), 1))
                let raw = range.lowerBound + fraction * span
                value = (raw * 2).rounded() / 2
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { value = 0 })
        }
        .frame(width: width, height: height)
    }
}

struct MusicEqualizerView: View {
    @ObservedObject var player: MusicPlayer
    @State private var showSave = false
    @State private var presetDraft = ""
    @State private var showDynamicsHelp = false
    @AppStorage("eqCurveDrag") private var curveDrag = false

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                HStack {
                    Toggle("Equalizer on", isOn: $player.eqEnabled)
                    Spacer()
                    Picker("Preset", selection: Binding(
                        get: { player.presetName },
                        set: { name in
                            if let p = EQPreset(rawValue: name) { player.applyPreset(p) } else { player.applyCustomPreset(name) }
                        })) {
                        if player.presetName == "Custom" { Text("Custom").tag("Custom") }
                        ForEach(EQPreset.allCases) { p in Text(p.rawValue).tag(p.rawValue) }
                        ForEach(player.customPresets.keys.sorted(), id: \.self) { name in Text(name).tag(name) }
                    }
                    .frame(width: 220)
                    Button("Save as\u{2026}") { presetDraft = ""; showSave = true }
                    if player.customPresets[player.presetName] != nil {
                        Button("Delete") { player.deleteCustomPreset(player.presetName) }
                    }
                    Button("Reset") { player.resetEQ() }
                }
                MusicSpectrumView(player: player, meter: player.meter)
                    .frame(height: 50)
                curve
                    .frame(height: curveDrag ? 120 : 70)
                Toggle("Drag the curve to shape the sound", isOn: $curveDrag)
                    .toggleStyle(.checkbox)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("When on, click and drag on the curve above to pull the bands near that point up or down. Turn it off to stop the curve moving by accident; the sliders always work.")
                ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 2) {
                    VStack(spacing: 4) {
                        Text("Preamp").font(.caption2).foregroundStyle(.secondary)
                        VerticalGainSlider(value: $player.preamp, range: -12...12)
                            .disabled(player.autoPreampOn)
                        Text(String(format: "%+.1f", player.preamp)).font(.caption2.monospacedDigit())
                        Text("dB").font(.caption2).foregroundStyle(.secondary)
                    }
                    Divider().frame(height: 190)
                    ForEach(0..<MusicPlayer.bandCount, id: \.self) { i in
                        VStack(spacing: 4) {
                            Text(player.gains[i] == 0 ? "0" : (player.gains[i].truncatingRemainder(dividingBy: 1) == 0
                                                               ? String(format: "%+.0f", player.gains[i]) : String(format: "%+.1f", player.gains[i])))
                                .font(.system(size: 8).monospacedDigit())
                                .lineLimit(1).minimumScaleFactor(0.7)
                            VerticalGainSlider(value: Binding(get: { player.gains[i] },
                                                              set: { player.setGain(i, $0) }),
                                               width: 22, knob: 13)
                            Text(MusicPlayer.bandLabels[i]).font(.system(size: 8, weight: .medium))
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }
                        .frame(width: 22)
                    }
                    Text("Hz").font(.caption2).foregroundStyle(.secondary).padding(.top, 190)
                }
                .padding(.horizontal, 4)
                }
                .opacity(player.eqEnabled ? 1 : 0.45)
                VStack(spacing: 6) {
                    HStack {
                        Text("Bass").frame(width: 50, alignment: .leading)
                        Slider(value: $player.bassBoost, in: -12...12, step: 0.5)
                        Text(String(format: "%+.1f dB", player.bassBoost)).font(.caption.monospacedDigit()).frame(width: 64, alignment: .trailing)
                        Button("Reset") { player.bassBoost = 0 }.disabled(player.bassBoost == 0).help("Put bass back to the centre (0 dB)")
                    }
                    HStack {
                        Text("Treble").frame(width: 50, alignment: .leading)
                        Slider(value: $player.trebleBoost, in: -12...12, step: 0.5)
                        Text(String(format: "%+.1f dB", player.trebleBoost)).font(.caption.monospacedDigit()).frame(width: 64, alignment: .trailing)
                        Button("Reset") { player.trebleBoost = 0 }.disabled(player.trebleBoost == 0).help("Put treble back to the centre (0 dB)")
                    }
                }
                .help("Simple tone controls: bass lifts or cuts everything below about 100 Hz, treble everything above about 8 kHz. They work alongside the 24 bands.")
                clipAndCompare
                dynamicsControls
                Toggle("Remember these settings for each album", isOn: $player.eqPerAlbum)
                    .help("When on, changing the equalizer while a song plays remembers it for that album, and it comes back whenever the album plays.")
                Text("Drag a slider to change a band (\u{00B1}12 dB), or tick \u{201C}Drag the curve\u{201D} and drag on the curve itself. Double-click a slider to reset it. There are 24 bands from 32 Hz to 16 kHz; the lowest and highest are shelves. Settings saved with the earlier ten bands are spread across the new ones.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
        .alert("Save preset", isPresented: $showSave) {
            TextField("Name", text: $presetDraft)
            Button("Save") { player.saveCustomPreset(presetDraft) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves the current sliders and preamp as a preset.")
        }
    }

    /// Clipping-risk light, auto preamp and the flat/EQ compare switch.
    private var clipAndCompare: some View {
        let peak = player.peakBoost
        let risky = peak > 0.5
        let colour: Color = !risky ? .green : (player.limiterOn ? .yellow : (peak > 3 ? .red : .orange))
        return HStack(spacing: 10) {
            Circle().fill(colour).frame(width: 11, height: 11)
            Text(!risky ? "No clipping risk"
                 : (player.limiterOn ? String(format: "Boosted %.1f dB, limiter is catching peaks", peak)
                                     : String(format: "Clipping risk: boosted %.1f dB", peak)))
                .font(.callout)
            Toggle("Auto preamp", isOn: $player.autoPreampOn)
                .toggleStyle(.checkbox)
                .help("While on, the preamp lowers itself as you boost bands, so the loudest boost never goes above zero and loud songs don't distort. Turn it off to set the preamp yourself; it goes back to what you had.")
            Spacer()
            Toggle(isOn: $player.compareFlat) {
                Text(player.compareFlat ? "Hearing: flat" : "Hearing: your EQ")
            }
            .toggleStyle(.button)
            .disabled(!player.eqEnabled && player.bassBoost == 0 && player.trebleBoost == 0)
            .help("Switch between your equalizer and flat sound. The volume is matched so you hear the tone difference, not just louder or quieter.")
        }
    }

    /// Compressor, limiter and loudness compensation.
    private var dynamicsControls: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text("Dynamics & loudness").font(.caption).foregroundStyle(.secondary)
                Button { showDynamicsHelp = true } label: { Image(systemName: "questionmark.circle") }
                    .buttonStyle(.plain)
                    .help("What do these do?")
                    .popover(isPresented: $showDynamicsHelp, arrowEdge: .trailing) { dynamicsHelp }
                Spacer()
            }
            HStack {
                Toggle("Compressor", isOn: $player.compressorOn).frame(width: 110, alignment: .leading)
                Slider(value: $player.compressorAmount, in: 0...1).disabled(!player.compressorOn)
                Text("\(Int(player.compressorAmount * 100))%").font(.caption.monospacedDigit()).frame(width: 44, alignment: .trailing)
            }
            .help("Evens out quiet and loud parts, which suits late-night listening. A higher amount squeezes the sound more.")
            HStack {
                Toggle("Limiter", isOn: $player.limiterOn)
                Spacer()
            }
            .help("Stops loud peaks clipping after boosts.")
            HStack {
                Text("Loudness").frame(width: 110, alignment: .leading)
                Slider(value: $player.loudComp, in: 0...1)
                Text(player.loudComp == 0 ? "Off" : "\(Int(player.loudComp * 100))%").font(.caption.monospacedDigit()).frame(width: 44, alignment: .trailing)
            }
            .help("Adds bass and treble when the volume is low, because ears are less sensitive to them then. The quieter you play, the more it adds.")
        }
    }

    /// The pop-up help shown by the "?" next to the dynamics controls.
    private var dynamicsHelp: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Compressor, limiter & loudness").font(.headline)
            dynamicsHelpRow("Compressor",
                "Evens out the volume: it turns the loudest moments down and lifts the quietest ones, so the gap between a quiet verse and a loud chorus shrinks. A higher amount squeezes the sound more. Good for late-night or background listening and on small speakers.")
            dynamicsHelpRow("Limiter",
                "A safety ceiling. It sets a hard maximum the sound can never cross, catching sudden sharp peaks \u{2014} a cymbal crash, a drum hit \u{2014} before they distort or \u{201C}clip\u{201D}. Everything below the ceiling passes through untouched.")
            dynamicsHelpRow("Loudness",
                "Makes quiet playback sound full instead of thin. Your ears are naturally less sensitive to bass and treble at low volume, so this adds some of them back \u{2014} but only while the volume is low. The quieter you play, the more it adds.")
            Text("Tip: toggle each one on and off while a song plays to hear exactly what it does.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 360)
    }

    private func dynamicsHelpRow(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.bold())
            Text(body).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// An approximate picture of the combined boost and cut across the frequency range.
    private var curve: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12))
                Rectangle().fill(Color.secondary.opacity(0.4)).frame(height: 1)
                Path { path in
                    let steps = 120
                    for s in 0...steps {
                        let t = Double(s) / Double(steps)
                        let freq = 20 * pow(1000, t)
                        var db = player.preamp
                        let sigma = 0.3
                        for i in 0..<MusicPlayer.bandCount {
                            let centre = Double(MusicPlayer.bandFrequencies[i])
                            let octaves = log2(freq / centre)
                            let weight = exp(-(octaves * octaves) / (2 * sigma * sigma))
                            db += player.gains[i] * weight
                        }
                        let x = w * CGFloat(t)
                        let y = h / 2 - CGFloat(db / 18) * (h / 2)
                        if s == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                    }
                }
                .stroke(Color.accentColor, lineWidth: 2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                guard curveDrag, player.eqEnabled, w > 0, h > 0 else { return }
                let t = Double(min(max(g.location.x / w, 0), 1))
                let freq = 20 * pow(1000, t)
                let target = Double((h / 2 - g.location.y) / (h / 2)) * 18 - player.preamp
                let sigma = 0.35
                func weight(_ i: Int) -> Double {
                    let octaves = log2(freq / Double(MusicPlayer.bandFrequencies[i]))
                    return exp(-(octaves * octaves) / (2 * sigma * sigma))
                }
                var current = 0.0
                for i in 0..<MusicPlayer.bandCount { current += player.gains[i] * exp(-pow(log2(freq / Double(MusicPlayer.bandFrequencies[i])), 2) / (2 * 0.3 * 0.3)) }
                let change = min(max(target, -12), 12) - current
                for i in 0..<MusicPlayer.bandCount {
                    let wgt = weight(i)
                    guard wgt > 0.05 else { continue }
                    let raw = player.gains[i] + change * wgt * 0.5
                    player.setGain(i, (min(max(raw, -12), 12) * 2).rounded() / 2)
                }
            })
        }
        .opacity(player.eqEnabled ? 1 : 0.4)
    }
}

struct MusicOptionsView: View {
    @ObservedObject var player: MusicPlayer
    @AppStorage("musicVisualStyle") private var visualStyle = MusicVisualStyle.bars.rawValue
    @AppStorage("musicPalette") private var visualPalette = MusicPalette.auto.rawValue
    @AppStorage("musicTintFromArt") private var tintFromArt = true
    @AppStorage("showMenuBarIcon") private var menuBarIcon = true
    @AppStorage("musicShowLyricsTab") private var showLyricsTab = false
    @AppStorage(MusicHistory.enabledKey) private var historyOn = false
    @State private var confirmClearHistory = false

    var body: some View {
        Form {
            Section("Sound") {
                HStack {
                    Text("Output")
                    Picker("Output", selection: Binding(get: { player.outputUID }, set: { player.setOutput($0) })) {
                        Text("Mac's own choice").tag("")
                        ForEach(player.outputDevices) { Text($0.name).tag($0.id) }
                        if !player.outputUID.isEmpty && !player.outputDevices.contains(where: { $0.id == player.outputUID }) {
                            Text("Chosen device (not connected)").tag(player.outputUID)
                        }
                    }
                    .labelsHidden()
                    Button { player.refreshOutputs() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Look for speakers and headphones again")
                }
                .onAppear { player.refreshOutputs() }
                Text("Choose where Mizzle Audio plays, for example your headphones or AirPlay speakers. The video player and other apps keep using the Mac's own output.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Text("Crossfade")
                    Slider(value: $player.crossfade, in: 0...12, step: 1)
                    Text(player.crossfade == 0 ? "Gapless" : "\(Int(player.crossfade)) s")
                        .font(.caption.monospacedDigit()).frame(width: 56, alignment: .trailing)
                }
                HStack {
                    Text("Speed")
                    Slider(value: $player.rate, in: 0.5...2, step: 0.05)
                    Text(String(format: "%.2f\u{00D7}", player.rate))
                        .font(.caption.monospacedDigit()).frame(width: 56, alignment: .trailing)
                    Button("1\u{00D7}") { player.rate = 1 }
                }
                HStack {
                    Text("Balance")
                    Slider(value: $player.balance, in: -1...1)
                    Text(player.balance == 0 ? "Centre" : (player.balance < 0 ? "L \(Int(-player.balance * 100))" : "R \(Int(player.balance * 100))"))
                        .font(.caption.monospacedDigit()).frame(width: 56, alignment: .trailing)
                    Button("Centre") { player.balance = 0 }
                }
                Text("Bass and treble are on the Equalizer tab.").font(.footnote).foregroundStyle(.secondary)
                Toggle("Mono (both ears hear the same)", isOn: $player.mono)
                Toggle("Even out loud and quiet songs", isOn: $player.levelling)
                    .help("Uses the song's ReplayGain tag when it has one (MP3 and M4A), otherwise measures the loudness as the song starts, and turns it up or down a little.")
                Toggle("Shuffle avoids the same artist twice in a row", isOn: $player.shuffleSpread)
            }
            Section("Look") {
                Toggle("Show the visualisation", isOn: $player.visualsOn)
                Toggle("Show a Lyrics tab", isOn: $showLyricsTab)
                    .help("Shows lyrics from the song's tags, or from a .lrc file with the same name beside the song. Off by default.")
                Picker("Visualisation", selection: $visualStyle) {
                    ForEach(MusicVisualStyle.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                Picker("Colours", selection: $visualPalette) {
                    ForEach(MusicPalette.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                Toggle("Colour the visualisation and lyrics from the album art", isOn: $tintFromArt)
            }
            Section("Privacy") {
                Toggle("Keep a listening history", isOn: $historyOn)
                    .help("Off by default. Records each song you play (the newest 1,000) and adds a History tab.")
                if !player.history.isEmpty {
                    Button("Clear listening history (\(player.history.count))\u{2026}") { confirmClearHistory = true }
                        .confirmationDialog("Clear the listening history?", isPresented: $confirmClearHistory) {
                            Button("Clear history", role: .destructive) { player.clearHistory() }
                        } message: {
                            Text("Removes every song from the history. Play counts and ratings are kept.")
                        }
                }
            }
            Section("Show what is playing") {
                Toggle("Song name in the menu bar", isOn: $player.titleInMenuBar)
                    .disabled(!menuBarIcon)
                Toggle("Notification when the song changes", isOn: $player.notifyOnChange)
            }
            Section("Watched folders") {
                if player.watched.isEmpty {
                    Text("New songs that appear in a watched folder are added to the playlist automatically (checked every 2 minutes).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(player.watched, id: \.path) { w in
                    HStack {
                        Image(systemName: "folder")
                        Text(w.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Stop") { player.stopWatching(w.path) }
                    }
                }
                Button("Watch a folder\u{2026}") { player.addWatchedFolder() }
                    .disabled(player.libraryHidden)
            }
            Section("About") {
                // The version comes from the app itself (set in build.sh), so it is always right.
                LabeledContent("Mizzle Audio", value: "Version " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"))
                HStack {
                    Button("About Mizzle Audio\u{2026}") { MusicAboutWindow.shared.show(tab: 0) }
                    Button("Keyboard shortcuts\u{2026}") { MusicAboutWindow.shared.show(tab: 1) }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct MiniPlayerView: View {
    @ObservedObject var player: MusicPlayer
    @AppStorage("miniOnTop") private var onTop = true
    @AppStorage("miniShowPlaylist") private var showPlaylist = true
    @State private var hovering = false      // the pointer is over the picture: show the close button
    static let side: CGFloat = 300

    private struct UpcomingRow: Identifiable {
        let id: Int
        let track: MusicTrack
        let kind: Int          // 0 playing now, 1 queued, 2 next in the playlist
    }

    /// What is playing, then anything you queued, then the rest of the playlist.
    private var upcoming: [UpcomingRow] {
        var rows: [UpcomingRow] = []
        func add(_ t: MusicTrack, _ kind: Int) { rows.append(UpcomingRow(id: rows.count, track: t, kind: kind)) }
        let all = player.tracks.filter { !$0.missing }
        if let now = player.nowPlaying { add(now, 0) }
        for t in player.queue where !t.missing { add(t, 1) }
        if let now = player.nowPlaying, let i = all.firstIndex(where: { $0.id == now.id }) {
            for t in all[(i + 1)...] { add(t, 2) }
            if player.repeatAll { for t in all[..<i] { add(t, 2) } }
        } else {
            for t in all { add(t, 2) }
        }
        return rows
    }

    private func row(_ r: UpcomingRow) -> some View {
        let now = r.kind == 0
        return HStack(spacing: 8) {
            Image(systemName: now ? "play.fill" : (r.kind == 1 ? "text.line.first.and.arrowtriangle.forward" : ""))
                .font(.system(size: 10))
                .foregroundStyle(now ? tint : Color.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 0) {
                Text(player.privacyMasked && now ? "Playing" : r.track.title).font(.callout).lineLimit(1).truncationMode(.tail)
                if !r.track.artist.isEmpty && !player.privacyMasked {
                    Text(r.track.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if r.track.duration > 0 { Text(musicTime(r.track.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(now ? Color.white.opacity(0.08) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { if !now { player.play(r.track.id) } }
        .contextMenu {
            if !now { Button("Play") { player.play(r.track.id) } }
            if !now { Button("Play next") { player.playNext([r.track.id]) } }
            Button("Add to queue") { player.enqueue([r.track.id]) }
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([r.track.url]) }
                .disabled(player.privacyMasked)
        }
    }

    private var playlistPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("UP NEXT").font(.caption.weight(.bold)).tracking(1.2).foregroundStyle(.secondary)
                if player.shuffle { Text("· shuffle is on").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if !player.queue.isEmpty {
                    Button("Clear queue") { player.clearQueue() }.buttonStyle(.borderless).font(.caption)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            Divider()
            if upcoming.isEmpty {
                Text("Nothing in the playlist yet. Open the full player to add songs.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(upcoming) { r in
                                row(r).id(r.id)
                                Divider().opacity(0.4)
                            }
                        }
                    }
                    // Jump back to the top when the song changes, so what is playing is always the first row.
                    .onChange(of: player.nowPlaying?.id) { _ in proxy.scrollTo(0, anchor: .top) }
                }
            }
            Divider()
            HStack(spacing: 16) {
                Button { player.repeatAll.toggle() } label: { Image(systemName: "repeat").foregroundStyle(player.repeatAll ? tint : Color.secondary) }
                    .help("Repeat the playlist")
                Button { player.shuffle.toggle() } label: { Image(systemName: "shuffle").foregroundStyle(player.shuffle ? tint : Color.secondary) }
                    .help("Shuffle")
                Spacer()
                Text("\(max(0, upcoming.count - 1)) to come").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.10))
    }

    private var tint: Color { player.nowTint.map { Color(nsColor: $0) } ?? Color.gray }

    @ViewBuilder
    private var artwork: some View {
        if let image = player.nowArtwork {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: Self.side, height: Self.side)
                .clipped()
        } else {
            ZStack {
                LinearGradient(colors: [tint.opacity(0.9), Color.black], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note")
                    .font(.system(size: 80, weight: .light))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .frame(width: Self.side, height: Self.side)
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(player.currentName)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            if let artist = player.nowPlaying?.artist, !artist.isEmpty, !player.privacyMasked {
                Text(artist).font(.caption).lineLimit(1).opacity(0.8)
            }
        }
        .foregroundStyle(.white)
        .shadow(radius: 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, hovering ? 36 : 12)     // moves over to make room for the close button
        .padding(.trailing, 12)
        .padding(.top, 10)
        .padding(.bottom, 26)
        .background(LinearGradient(colors: [Color.black.opacity(0.65), Color.clear], startPoint: .top, endPoint: .bottom))
        .background(MiniWindowDragArea())          // drag here to move the window, now there is no title bar
    }

    /// The close button that appears at the top left while the pointer is over the mini player.
    private var closeButton: some View {
        Button { MiniPlayerController.shared.hide() } label: {
            ZStack {
                Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.black.opacity(0.6))
            }
            .frame(width: 16, height: 16)
            .shadow(color: .black.opacity(0.4), radius: 2)
        }
        .buttonStyle(.plain)
        .help("Close the mini player")
        .padding(.leading, 11)
        .padding(.top, 11)
    }

    private var controls: some View {
        VStack(spacing: 6) {
            MusicSeekBar(player: player, clock: player.clock)
            HStack(spacing: 12) {
                Button { player.previous() } label: { Image(systemName: "backward.fill") }
                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.title)
                }
                Button { player.next() } label: { Image(systemName: "forward.fill") }
                Button { player.muted.toggle() } label: {
                    Image(systemName: player.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(player.muted ? Color.red : Color.white)
                }
                Button {
                    showPlaylist.toggle()
                    MiniPlayerController.shared.applyPlaylistVisibility()
                } label: { Image(systemName: "list.bullet").foregroundStyle(showPlaylist ? tint : Color.white) }
                    .help(showPlaylist ? "Hide the playlist" : "Show the playlist")
                Button { MusicWindowController.shared.show() } label: { Image(systemName: "rectangle.expand.vertical") }
                    .help("Open the full player")
                Button {
                    onTop.toggle()
                    MiniPlayerController.shared.applyOnTop()
                } label: { Image(systemName: onTop ? "pin.fill" : "pin.slash") }
                    .help(onTop ? "Always on top: on. Click to let other windows cover it." : "Always on top: off. Click to keep it above other windows.")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .padding(.top, 26)
        .background(LinearGradient(colors: [Color.clear, Color.black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                artwork
                VStack(spacing: 0) {
                    titleBlock
                    Spacer(minLength: 0)
                    controls
                }
                if hovering {
                    closeButton.transition(.opacity)
                }
            }
            .frame(width: Self.side, height: Self.side)
            .clipped()
            .onHover { inside in withAnimation(.easeInOut(duration: 0.15)) { hovering = inside } }
            if showPlaylist {
                playlistPanel
            }
        }
        .frame(width: Self.side)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
    }
}


/// The About and Help window: what Mizzle Audio does (from the README), and every shortcut.
/// Opened from Mizzle Audio > About, Help > Mizzle Audio Help (⌘?), or the Options tab.
final class MusicAboutWindow {
    static let shared = MusicAboutWindow()
    private var window: NSWindow?

    func show(tab: Int) {
        UserDefaults.standard.set(tab, forKey: "musicAboutTab")
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable],
                             backing: .buffered, defer: false)
            w.title = "About Mizzle Audio"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: MusicAboutView())
            w.center()
            w.setFrameAutosaveName("MizzleAudioAbout")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct MusicAboutView: View {
    @AppStorage("musicAboutTab") private var tab = 0
    private var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown" }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Page", selection: $tab) {
                Text("About").tag(0)
                Text("Shortcuts").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)
            .padding(.top, 12)
            Divider().padding(.top, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab == 0 { about } else { shortcuts }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 480, minHeight: 480)
    }

    // MARK: About

    private var about: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mizzle Audio").font(.title.weight(.semibold))
                    Text("Version \(version)").foregroundStyle(.secondary)
                    Text("A music player for your own files on your Mac. No streaming, no accounts.")
                        .font(.callout)
                }
            }
            section("Playing", [
                "Playlists, a play queue, shuffle and repeat. Plays MP3, AAC/M4A, ALAC, FLAC, WAV and AIFF.",
                "Star ratings, play counts, album art, lyrics, and watched folders that keep the library up to date.",
                "A mini player with no title bar: drag it by the top strip, and a close button appears when you point at it. It can stay on top and shows the songs coming up.",
                "Media keys, a sleep timer, music alarms, and a choice of speakers or headphones.",
            ])
            section("Big libraries", [
                "Built for large collections, tested with 45,000+ songs and 3,000+ albums.",
                "Every song's title, artist and length is read, so totals are complete. It takes a while the first time; after that it's remembered.",
                "The bottom bar shows progress as a percentage while music is found or read, then a green light once nothing is loading.",
                "List view shows no album art, so it stays quick. The album wall scrolls smoothly; Get all covers saves every album's cover on this Mac.",
            ])
            section("Sound", [
                "A 24-band graphic equalizer with presets, bass and treble, and an auto-preamp that stops clipping.",
                "A compressor, a limiter, loudness compensation and levelling, with an A/B compare switch.",
                "A live visualiser with spectrum bars and waveform.",
            ])
            section("Menu bar", [
                "Click the note icon to show or hide the player; right-click it for play, pause, next, previous, mute, the mini player and Quit.",
                "Music keeps playing after the window is closed.",
            ])
            section("Your files", [
                "Your music files are never moved or changed. Playlists and song details are kept in Library/Application Support/Mizzle Music; album covers in Library/Caches/Mizzle Album Covers.",
            ])
            VStack(alignment: .leading, spacing: 6) {
                Link("Mizzle Audio on GitHub", destination: URL(string: "https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/MizzleAudio")!)
                Text("Released under the GNU General Public License v3.0. This software comes with no warranty.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func section(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\u{2022}").foregroundStyle(.secondary)
                    Text(line).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Shortcuts

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 18) {
            keys("From any app", [
                ("\(QuickMiniHotKey.label)", "Show or hide the mini player"),
                ("Play/Pause key", "Play or pause"),
                ("Next and back keys", "Next or previous song"),
            ])
            keys("While the player window is in front", [
                ("Space", "Play or pause (on the Player page)"),
                ("\u{2325}\u{2318}P", "Play or pause"),
                ("\u{2325}\u{2318}\u{2192}", "Next song"),
                ("\u{2325}\u{2318}\u{2190}", "Previous song"),
                ("\u{2325}\u{2318}\u{2191}", "Volume up"),
                ("\u{2325}\u{2318}\u{2193}", "Volume down"),
                ("\u{2325}\u{2318}K", "Mute or unmute"),
                ("\u{2325}\u{2318}G", "Go to a song"),
            ])
            keys("In Mizzle Audio", [
                ("\u{2325}\u{2318}U", "Show or hide the player"),
                ("\u{2303}\u{2325}\u{2318}I", "Show or hide the mini player"),
                ("\u{2318}?", "This help"),
                ("\u{2318}M", "Minimise the window"),
                ("\u{2318}H", "Hide Mizzle Audio"),
                ("\u{2325}\u{2318}H", "Hide other apps"),
                ("\u{2318}Q", "Quit"),
            ])
            keys("With the mouse", [
                ("Double-click", "Play a song, or a whole album in the album wall"),
                ("Click an album", "Open it to see its songs"),
                ("Right-click", "More choices for songs and albums"),
                ("Drag in", "Drop music files or folders onto the list to add them"),
                ("Menu bar icon", "Click to show or hide; right-click for controls"),
                ("Mini player", "Drag the top strip to move it"),
            ])
            Text("The mini player shortcut works from any app unless it is turned off, or another app already uses it.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func keys(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.0)
                        .font(.system(.callout, design: .rounded).weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.15)))
                        .frame(width: 150, alignment: .leading)
                    Text(row.1).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A see-through strip that moves the mini player's window when dragged, since it has no title bar.
struct MiniWindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// A pinned clipboard item as kept inside the encrypted vault, so pins survive locking and quitting.
struct PinnedClip: Codable, Equatable {
    var text: String
    var source: String
    var date: Date
}


final class QuickMiniHotKey {
    static let shared = QuickMiniHotKey()
    static let label = "⌃⌥⌘I"

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        guard enabled else {
            if let ref = hotKeyRef { UnregisterEventHotKey(ref) }
            hotKeyRef = nil
            return true
        }
        guard hotKeyRef == nil else { return true }
        if handlerRef == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
                var hk = EventHotKeyID()
                let got = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                            nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                guard got == noErr, hk.signature == OSType(0x4D5A4D50) else { return OSStatus(eventNotHandledErr) }
                DispatchQueue.main.async { MiniPlayerController.shared.toggle() }
                return noErr
            }, 1, &spec, nil, &handlerRef)
            guard status == noErr else { return false }
        }
        let id = EventHotKeyID(signature: OSType(0x4D5A4D50), id: 3)      // 'MZMP'
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_I), modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            hotKeyRef = nil
            return false
        }
        return true
    }
}

struct PhotoViewerKeys: NSViewRepresentable {
    let onLeft: () -> Void
    let onRight: () -> Void
    let onEscape: () -> Void
    let onChar: (String) -> Bool

    final class KeyView: NSView {
        var onLeft: () -> Void = {}
        var onRight: () -> Void = {}
        var onEscape: () -> Void = {}
        var onChar: (String) -> Bool = { _ in false }
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let w = self.window, event.window === w else { return event }
                switch event.keyCode {
                case 123, 126: self.onLeft(); return nil          // left, up
                case 124, 125, 49: self.onRight(); return nil     // right, down, space
                case 53: self.onEscape(); return nil
                default:
                    if let ch = event.charactersIgnoringModifiers?.lowercased(), self.onChar(ch) { return nil }
                    return event
                }
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    func makeNSView(context: Context) -> KeyView {
        let v = KeyView()
        v.onLeft = onLeft; v.onRight = onRight; v.onEscape = onEscape; v.onChar = onChar
        return v
    }

    func updateNSView(_ v: KeyView, context: Context) {
        v.onLeft = onLeft; v.onRight = onRight; v.onEscape = onEscape; v.onChar = onChar
    }
}
