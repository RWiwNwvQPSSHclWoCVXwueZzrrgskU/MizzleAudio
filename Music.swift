
import SwiftUI
import Darwin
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
import AudioToolbox
import CoreAudio
import MediaPlayer
import UserNotifications
import IOKit.pwr_mgt

/// SwiftUI's @State under another name. From the macOS 27 SDK on, "@State" is a macro whose plug-in comes only with
/// Xcode, not with the command line tools. The property wrapper itself is still there, and this name reaches it directly.
typealias ViewState<Value> = SwiftUI.State<Value>

// MARK: - Music player

/// One song in a music playlist.
struct MusicTrack: Identifiable, Equatable {
    let id = UUID()
    var url: URL
    var title: String
    var artist = ""
    var album = ""
    var genre = ""
    var number = 0               // the track number from the song's tags; 0 when it has none
    var disc = 0                 // the disc number from the song's tags; 0 when it has none
    var duration: Double = 0
    var missing = false
    var rating = 0
    var plays = 0
    /// A song played from an attachment. Its decrypted copy lives in a private temporary folder, and it is not saved in any playlist.
    var temporary = false
    var attachmentID: UUID?

    var format: String { url.pathExtension.uppercased() }
}

/// Track order for the songs of one album, wherever they sit in the playlist.
enum AlbumOrder {
    /// By disc, then track number, then file name. Songs with no track number come last in their disc.
    /// The disc comes from the folder when each one has its own, such as "CD 2", and otherwise from the song's tags.
    /// A song that doesn't say counts as disc 1. Other folders make no difference: an album gathered from several of them
    /// still runs 1, 2, 3.
    static func sorted(_ tracks: [MusicTrack]) -> [MusicTrack] {
        guard tracks.count > 1 else { return tracks }
        var discs: [String: Int] = [:]
        let keyed = tracks.map { (t: MusicTrack) -> (track: MusicTrack, disc: Int, number: Int, file: String) in
            let folder = t.url.deletingLastPathComponent().lastPathComponent
            let named = disc(inFolder: folder, known: &discs)
            return (t, named > 0 ? named : max(1, t.disc), t.number > 0 ? t.number : Int.max, t.url.lastPathComponent)
        }
        return keyed.sorted { a, b in
            if a.disc != b.disc { return a.disc < b.disc }
            if a.number != b.number { return a.number < b.number }
            return a.file.localizedStandardCompare(b.file) == .orderedAscending
        }.map { $0.track }
    }

    /// 2 for "CD 2", "Disc2" or "Greatest Hits (Disc 2)", and 0 when the name doesn't end by saying.
    static func disc(inFolder name: String, known: inout [String: Int]) -> Int {
        if let found = known[name] { return found }
        var number = 0
        let pattern = "(?i)(?<![a-z])(?:cd|disc|disk)[ _.#-]*([0-9]{1,2})[)\\] ]*$"
        if let range = name.range(of: pattern, options: .regularExpression) {
            number = Int(name[range].filter { $0.isASCII && $0.isNumber }) ?? 0
        }
        known[name] = number
        return number
    }
}

/// The part of a song's tags that is kept between runs.
struct CachedTag: Codable {
    var t: String?
    var a: String?
    var b: String?
    var d: Double = 0
    var g: Double?
    var n: Int?                  // track number
    var k: Int?                  // disc number
    var e: String?               // genre
    var s: String?               // the file's size and date when it was read, to notice when the file changes
}

/// What is read from a song's tags.
struct MusicTags {
    var title: String?
    var artist: String?
    var album: String?
    var number: Int?
    var disc: Int?
    var genre: String?
    var duration: Double = 0
    var artwork: Data?
    var lyrics: String?
    var replayGain: Double?      // dB, from a REPLAYGAIN_TRACK_GAIN tag when the song has one
    var stamp: String?           // the file's size and date when this was read (see MusicPlayer.fileStamp)
    var readFailed = false       // the reader hung on the file, or AVFoundation couldn't open it
}

/// One file that Mizzle Audio couldn't read tags from. Shown in Tidy > Show songs with tag problems.
struct TagReadFailure: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let when: Date
}

/// One file or folder the folder scanner couldn't read. Shown in Tidy > Show scan problems.
struct ScanProblem: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let reason: String
    let when: Date
}

/// A group of songs that look like duplicates of each other (same title + artist, close duration).
/// Shown in Tidy > Find duplicates.
struct DuplicateGroup: Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    var tracks: [MusicTrack]
}

/// Title, artist, album and cover that were changed inside Mizzle only, for files whose own tags it can't write.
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
    var timed: Bool? = nil
    var lastUsed: Date?      // when it was last opened, so the ones you go back to come first
}

/// One song play, for the listening history. Kept in a file of its own (see PlayLog).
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
    static var allURLs: [URL] { [plainURL, encryptedURL, tagsPlainURL, tagsEncryptedURL, PlayLog.url, PlayLog.rewindLog.url("mac")] }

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

    /// What was found where the library should be. A file that is there but can't be read is not the same as no file:
    /// starting empty and saving would replace it.
    enum Found {
        case nothing
        case library(MusicLibraryData)
        case unreadable
    }

    static func read(_ url: URL) -> Found {
        var info = stat()
        // Only "there is no such file" counts as nothing there. Any other trouble means there may be a library to protect.
        if lstat(url.path, &info) != 0 && errno == ENOENT { return .nothing }
        guard let json = try? Data(contentsOf: url),
              let lib = try? JSONDecoder().decode(MusicLibraryData.self, from: json) else { return .unreadable }
        return .library(lib)
    }

    /// True after an existing library file couldn't be read. Nothing is saved while it is, not even on quitting.
    static var unreadable = false

    /// Renames the unreadable library so a new one can be started. It is kept, never deleted.
    static func setAside(_ url: URL) throws {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = url.deletingPathExtension().lastPathComponent + " (damaged \(day.string(from: Date()))).json"
        try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent(name))
    }

    /// Why the last save failed; nil once one works. Only used on `queue`.
    static var saveProblem: String?

    /// Called on `queue` after each save. The first failure in a row is reported; the next good save clears it.
    static func saved(problem: String?) {
        let isNew = problem != nil && saveProblem == nil
        saveProblem = problem
        guard isNew, let problem else { return }
        DispatchQueue.main.async { MusicPlayer.shared.errorText = saveMessage(problem) }
    }

    static func saveMessage(_ problem: String) -> String {
        "Your playlists and ratings couldn't be saved: \(problem)"
    }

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
    var listeningExtras: ListeningExtras? = nil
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
    var history: [PlayEvent]? = nil      // only from before 1.12, or if the history's own file can't be written
    var scanRoots: [String]? = nil   // folders the person added, so Rescan source folders can re-walk them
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
    case headphones = "Headphones"
    case smallSpeakers = "Small speakers"
    case lateNight = "Late night"
    case podcast = "Podcast"
    case punk = "Punk"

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
        case .headphones:    return [4, 3, 1, 0, -1, 0, 1, 0, 1, 2]
        case .smallSpeakers: return [-6, -3, 3, 3, 1, 0, 1, 2, 3, 2]
        case .lateNight:     return [-4, -3, -1, 1, 2, 3, 3, 1, -1, -2]
        case .podcast:       return [-8, -5, -2, 0, 1, 3, 4, 3, 0, -2]
        case .punk:          return [3, 4, 3, 0, -1, 1, 3, 4, 3, 1]
        }
    }
}

enum MusicSortKey: String, CaseIterable, Identifiable {
    case title = "Title"
    case artist = "Artist"
    case album = "Album"
    case trackNumber = "Track number"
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
    static func coverData(_ url: URL) async -> Data? {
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
        guard fetchAllTask == nil, !albums.isEmpty, !LibraryLock.isOn else { return }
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
        guard !LibraryLock.isOn else { return }
        try? FileManager.default.removeItem(at: MusicArtworkCache.coverFolder)
        coverCache.removeAllObjects()
        coverJPEG.removeAll()
        coverWithout.removeAll()
        cache.removeAllObjects()
        withoutArt.removeAll()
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

    /// The same for many songs at once, with a single redraw.
    func forget(paths: [String]) {
        guard !paths.isEmpty else { return }
        for path in paths {
            cache.removeObject(forKey: path as NSString)
            withoutArt.remove(path)
            coverCache.removeObject(forKey: path as NSString)
            coverJPEG[path] = nil
            coverWithout.remove(path)
        }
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

    static func thumbnail(_ data: Data, side: CGFloat = 48) -> NSImage? {
        guard let source = NSImage(data: data) else { return nil }
        let size = NSSize(width: side, height: side)
        let out = NSImage(size: size)
        out.lockFocus()
        source.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        out.unlockFocus()
        return out
    }
}

/// The library lock's saved settings, and the parts of it that don't depend on the player.
enum LibraryLock {
    static let key = "musicLibraryLocked"
    static let message = "The library is locked. Click Locked on the Library tab to unlock it."
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }

    /// Puts items back in their saved order. Anything saved but not here any more is made again.
    static func restored<T>(_ items: [T], path: (T) -> String, saved: [String], make: (String) -> T) -> [T] {
        var pool: [String: [T]] = [:]
        for item in items.reversed() { pool[path(item), default: []].append(item) }
        return saved.map { p in pool[p]?.popLast() ?? make(p) }
    }
}

/// The bass booster's settings: a lift for the deep bass, and a small cut above it so the sound doesn't turn muddy.
enum BassLevel: Int, CaseIterable, Identifiable {
    case off = 0, low, medium, high
    var id: Int { rawValue }
    var name: String {
        switch self {
        case .off: return "Off"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }
    /// dB added below about 80 Hz.
    var lift: Double { Double(rawValue) * 3 }
    /// dB taken away around 250 Hz.
    var mudCut: Double { Double(rawValue) * -1 }
}

/// The equalizer settings remembered for one speaker or headphone set.
struct SoundProfile: Codable, Equatable {
    var gains: [Double]
    var preamp: Double           // the one set by hand
    var presetName: String
    var eqEnabled: Bool
    var autoPreamp: Bool
    var bass: Double
    var treble: Double
    var bassLevel: Int
    var headphoneMode: Bool
    var headphoneAmount: Double
    var compressorOn: Bool
    var compressorAmount: Double
    var limiterOn: Bool
    var loudness: Double
}

/// The sums behind headphone mode. Below about 700 Hz, part of the difference between the two sides is taken away,
/// which is what hearing each speaker with both ears does. Sounds in the middle, such as most singing, are not
/// changed at all. `target` is set on the main thread; everything else belongs to the audio thread.
final class CrossfeedKernel {
    static let shared = CrossfeedKernel()
    /// How much of the low sound crosses over: 0 (off) to 0.4.
    var target: Float = 0
    private var current: Float = 0
    private var low: Float = 0
    private var smoothing: Float = 0.095

    private init() {}

    func prepare(sampleRate: Double) {
        smoothing = Float(1 - exp(-2 * Double.pi * 700 / sampleRate))
        low = 0
    }

    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int) {
        let goal = target
        if goal == 0 && current < 0.0001 {
            current = 0
            low = 0
            return
        }
        let k = smoothing
        var amount = current
        var difference = low
        for n in 0..<frames {
            amount += (goal - amount) * 0.001      // a short glide, so switching it on and off doesn't click
            let l = left[n]
            let r = right[n]
            difference += ((l - r) - difference) * k
            let cross = amount * difference
            left[n] = l - cross
            right[n] = r + cross
        }
        current = amount
        low = difference
    }
}

/// Headphone mode as a sound effect the player's engine can use. It runs inside Mizzle; nothing is installed.
final class CrossfeedUnit: AUAudioUnit {
    static let component = AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: 0x63726664,          // 'crfd'
        componentManufacturer: 0x4D7A6C41, componentFlags: 0, componentFlagsMask: 0) // 'MzlA'

    /// Makes the effect, registering it with the system the first time.
    static func makeNode() -> AVAudioUnitEffect {
        AUAudioUnit.registerSubclass(CrossfeedUnit.self, as: component, name: "Mizzle: Headphone mode", version: 1)
        return AVAudioUnitEffect(audioComponentDescription: component)
    }

    /// Where the incoming sound is put. The list is asked for once and kept: asking the buffer for it again sets
    /// its sizes back, and the system then refuses to fill it.
    private final class Scratch {
        var buffer: AVAudioPCMBuffer?
        var list: UnsafeMutablePointer<AudioBufferList>?
        var channels: UnsafePointer<UnsafeMutablePointer<Float>>?
        var capacity: UInt32 = 0
    }

    /// Whether the effect lets sound through on this Mac, found out once with a short tone that isn't heard.
    static let works: Bool = {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2),
              let tone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024),
              let wave = tone.floatChannelData, let heard = out.floatChannelData else { return false }
        tone.frameLength = 8192
        for i in 0..<8192 {
            let v = Float(sin(Double(i) * 0.06)) * 0.25
            wave[0][i] = v
            wave[1][i] = v
        }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let effect = makeNode()
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            engine.attach(player)
            engine.attach(effect)
            engine.connect(player, to: effect, format: format)
            engine.connect(effect, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.scheduleBuffer(tone, at: nil, options: [], completionHandler: nil)
            player.play()
            var peak: Float = 0
            for _ in 0..<5 {
                guard try engine.renderOffline(1024, to: out) == .success else { break }
                for i in 0..<Int(out.frameLength) { peak = max(peak, min(abs(heard[0][i]), abs(heard[1][i]))) }
            }
            engine.stop()
            return peak > 0.1
        } catch {
            return false
        }
    }()

    private let scratch = Scratch()
    private var inputList: AUAudioUnitBusArray!
    private var outputList: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        let input = try AUAudioUnitBus(format: format)
        let output = try AUAudioUnitBus(format: format)
        inputList = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [input])
        outputList = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [output])
        maximumFramesToRender = 4096
    }

    override var inputBusses: AUAudioUnitBusArray { inputList }
    override var outputBusses: AUAudioUnitBusArray { outputList }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let format = outputList[0].format
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maximumFramesToRender)
        buffer?.frameLength = maximumFramesToRender
        scratch.buffer = buffer
        scratch.list = buffer?.mutableAudioBufferList
        scratch.channels = buffer?.floatChannelData
        scratch.capacity = maximumFramesToRender
        CrossfeedKernel.shared.prepare(sampleRate: format.sampleRate)
    }

    override func deallocateRenderResources() {
        super.deallocateRenderResources()
        scratch.list = nil
        scratch.channels = nil
        scratch.buffer = nil
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let scratch = self.scratch
        let kernel = CrossfeedKernel.shared
        return { _, timestamp, frameCount, _, outputData, _, pullInput in
            guard let pullInput = pullInput else { return kAudioUnitErr_NoConnection }
            guard let list = scratch.list, let channels = scratch.channels else { return kAudioUnitErr_Uninitialized }
            guard frameCount <= scratch.capacity else { return kAudioUnitErr_TooManyFramesToProcess }
            let bytes = frameCount * UInt32(MemoryLayout<Float>.size)
            let input = UnsafeMutableAudioBufferListPointer(list)
            for i in 0..<input.count {
                input[i].mData = UnsafeMutableRawPointer(channels[i])
                input[i].mDataByteSize = bytes
            }
            var flags = AudioUnitRenderActionFlags()
            let status = pullInput(&flags, timestamp, frameCount, 0, list)
            guard status == noErr else { return status }
            let output = UnsafeMutableAudioBufferListPointer(outputData)
            for i in 0..<min(input.count, output.count) {
                guard let from = input[i].mData else { continue }
                if let to = output[i].mData {
                    if to != from { memcpy(to, from, Int(bytes)) }
                } else {
                    output[i].mData = from
                }
                output[i].mDataByteSize = bytes
            }
            if output.count >= 2, let l = output[0].mData, let r = output[1].mData {
                kernel.process(l.assumingMemoryBound(to: Float.self), r.assumingMemoryBound(to: Float.self),
                               frames: Int(frameCount))
            }
            return noErr
        }
    }
}

/// One of the two "decks" the player uses, so the next song can start while the last one fades out.
private final class MusicDeck {
    let node = AVAudioPlayerNode()
    var file: AVAudioFile?
    var startFrame: AVAudioFramePosition = 0 { didSet { lastFrame = startFrame } }
    /// The newest known position, for when the sound output has stopped and can't be asked.
    var lastFrame: AVAudioFramePosition = 0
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
    @Published fileprivate(set) var scanningPath: String?  // folder the scanner is in right now, for the bar at the bottom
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
    fileprivate var lastRowPlay: (id: UUID?, at: Double) = (nil, 0)     // for the play buttons beside the songs
    @Published private(set) var playlists: [PlaylistData] = []
    @Published private(set) var activePlaylistID: UUID?
    @Published private(set) var queue: [MusicTrack] = []
    private var finiteQueue = false
    @Published private(set) var libraryHidden = false
    /// While true the library is play only: see "Locking the library".
    @Published private(set) var libraryLocked = UserDefaults.standard.bool(forKey: LibraryLock.key)
    @Published private(set) var vaultLocked = false { didSet { updateNowPlayingInfo() } }

    @Published private(set) var nowPlaying: MusicTrack? { didSet { noteShuffleHistory() } }
    @Published private(set) var nowTint: NSColor?
    @Published private(set) var isPlaying = false {
        didSet { if oldValue && !isPlaying { finishRewindInterval() } }
    }
    private var recordsRewind: Bool {
        UserDefaults.standard.bool(forKey: RewindRecorder.enabledKey) && MusicHistory.isOn &&
        !libraryHidden && !privacyMasked && !MusicLibraryFile.writesPaused && !MusicLibraryFile.unreadable
    }
    private func finishRewindInterval() {
        if MusicLibraryFile.writesPaused || MusicLibraryFile.unreadable { PlayLog.rewindLog.discard() }
        else { PlayLog.rewindLog.flush() }
    }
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
    /// Set by the Player to open an artist or album in the Library.
    @Published var openInLibrary: LibraryPlace?
    /// Goes up when a long recording is started, finished or taken off the list, so Continue listening is drawn again.
    @Published private(set) var placesRevision = 0
    /// Listening history, newest first (only recorded while it is switched on).
    @Published private(set) var history: [PlayEvent] = []
    /// The history has its own file, so the library needn't hold it.
    private var historyMoved = false
    private var historyTicket = 0
    /// The songs last saved by the tag editor, with what their tags were before. Kept until Mizzle quits.
    @Published private(set) var undoableSave: [(track: MusicTrack, undo: SongTags.Changes)] = []
    /// How many tag saves or undos are still being written.
    @Published private(set) var tagWrites = 0
    /// While Tidy > Remove missing files is looking.
    @Published private(set) var checkingMissing = false
    /// Goes up with every tag save and undo, so an editor can tell whether anything else was written since its own.
    private(set) var tagWriteCount = 0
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
    @Published var volume: Double = 0.8 { didSet { applyVolume(); applyLoudness(); setting(volume, "musicVolume") } }
    @Published var muted = false { didSet { if directMode && muted { pause() }; applyVolume() } }
    @Published var crossfade: Double = 0 { didSet { setting(crossfade, "musicCrossfade") } }
    @Published var rate: Double = 1 { didSet { timePitch.rate = Float(rate); setting(rate, "musicRate"); updateNowPlayingInfo() } }
    @Published var balance: Double = 0 { didSet { for d in decks { d.node.pan = Float(balance) }; setting(balance, "musicBalance") } }
    @Published var mono = false { didSet { setting(mono, "musicMono"); if mono != oldValue { rebuildChain() } } }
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
            applyBooster()
        }
    }
    private var manualPreamp: Double = 0
    @Published var compressorOn = false { didSet { applyDynamics(); setting(compressorOn, "musicCompOn") } }
    @Published var compressorAmount: Double = 0.4 { didSet { applyDynamics(); setting(compressorAmount, "musicCompAmount") } }
    @Published var limiterOn = false { didSet { applyDynamics(); setting(limiterOn, "musicLimiterOn") } }
    @Published var loudComp: Double = 0 { didSet { applyLoudness(); setting(loudComp, "musicLoudComp") } }
    /// The bass booster (see BassLevel). While it is on, the limiter works too, whatever its own switch says.
    @Published var bassLevel = BassLevel.off { didSet { applyBooster(); applyDynamics(); setting(bassLevel.rawValue, "musicBassLevel") } }
    var limiterActive: Bool { limiterOn || midnight || bassLevel != .off }
    /// Midnight mode: evens out the volume, holds back the deep bass and brings voices forward a little. It works on
    /// top of the other settings without changing them, so they are all still there when it is switched off.
    @Published var midnight = false { didSet { applyBooster(); applyDynamics(); setting(midnight, "musicMidnight") } }
    /// When on (default), midnight mode BOOSTS the deep bass to compensate for how we hear less low end at low volume
    /// (the Fletcher-Munson effect). When off, midnight mode cuts the deep bass instead, which helps avoid disturbing
    /// neighbours but leaves the sound lean.
    @Published var midnightBoostsBass = UserDefaults.standard.object(forKey: "musicMidnightBoostsBass") as? Bool ?? true {
        didSet { setting(midnightBoostsBass, "musicMidnightBoostsBass"); applyBooster() }
    }
    /// The bass booster rests while midnight mode is on.
    var boosterWorking: Bool { bassLevel != .off && !midnight }
    /// Headphone mode: lets a little of each side reach the other ear, as with speakers.
    @Published var headphoneMode = false {
        didSet {
            // The effect is tried out silently first; if it doesn't let sound through, it is never used.
            if headphoneMode && !CrossfeedUnit.works {
                headphoneMode = false
                headphonesUnavailable = true
            }
            applyHeadphoneMode()
            setting(headphoneMode, "musicHeadphonesOn")
            if headphoneMode != oldValue { rebuildChain() }
        }
    }
    @Published private(set) var headphonesUnavailable = false
    @Published var headphoneAmount: Double = 0.5 { didSet { applyHeadphoneMode(); setting(headphoneAmount, "musicHeadphoneAmount") } }
    /// Keeps separate equalizer settings for each speaker or headphone set, and swaps them when the output changes.
    @Published var perOutput = false {
        didSet {
            setting(perOutput, "musicPerOutput")
            if perOutput && !oldValue && profilesReady { profileKey = activeOutput()?.id }
        }
    }
    @Published private(set) var activeOutputName = ""
    private var profilesReady = false
    /// The output that the settings in use now belong to.
    private var profileKey: String? {
        didSet { UserDefaults.standard.set(profileKey, forKey: "musicProfileKey") }
    }
    /// Not saved: when on, the equalizer and tone controls are bypassed and the level is matched so only the tone changes.
    @Published var compareFlat = false { didSet { applyEQ(); applyTone(); applyBooster() } }
    @Published var levelling = false { didSet { setting(levelling, "musicLevelling") } }
    @Published var fadeEnabled = UserDefaults.standard.object(forKey: "musicFadeEnabled") as? Bool ?? true {
        didSet { setting(fadeEnabled, "musicFadeEnabled") }
    }
    /// A chosen accent colour that overrides the macOS system accent in the Mizzle Audio window.
    /// Nil means follow the system.
    @Published var customAccent: Color? = MusicPlayer.loadAccent() {
        didSet { MusicPlayer.saveAccent(customAccent) }
    }
    /// When on, the chosen accent colour also tints the window background with a gentle wash.
    @Published var tintBackground = UserDefaults.standard.bool(forKey: "musicTintBackground") {
        didSet { setting(tintBackground, "musicTintBackground") }
    }
    /// The accent colour the window actually uses: custom if set, otherwise the system accent.
    var chosenAccent: Color { customAccent ?? Color.accentColor }

    static func saveAccent(_ color: Color?) {
        let key = "musicCustomAccent"
        let d = UserDefaults.standard
        guard let color else { d.removeObject(forKey: key); return }
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.getRed(&r, green: &g, blue: &b, alpha: &a)
        d.set([Double(r), Double(g), Double(b), Double(a)], forKey: key)
    }

    static func loadAccent() -> Color? {
        let d = UserDefaults.standard
        guard let parts = d.array(forKey: "musicCustomAccent") as? [Double], parts.count == 4 else { return nil }
        return Color(.sRGB, red: parts[0], green: parts[1], blue: parts[2], opacity: parts[3])
    }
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
    @Published private(set) var reservedOutput: AudioOutput?
    /// True while the music is going out wirelessly: AirPlay, or Bluetooth headphones and speakers.
    @Published private(set) var wirelessOn = false
    /// Set by "Find AirPlay Speakers" until one is picked in the Mac's Sound settings.
    private var awaitingAirPlay = false
    @Published private(set) var exclusiveStatus = "Select a wired output by name to reserve it."
    private var exclusiveTimer: Timer?
    @Published private(set) var directMode = false
    @Published private(set) var directStatus = ""
    @Published private(set) var allowRateConversion = false
    var directRouteLabel: String { directStream?.routeLabel ?? "Direct PCM" }
    private var directStream: DirectPCM?
    fileprivate var switchingOutput = false
    /// Counts output switches, so only the newest one clears `switchingOutput`.
    private var outputSwitchGeneration = 0
    /// The device the sound was last sent to on purpose. nil: never, so the system follows the Mac's output by itself.
    private var sentTo: AudioObjectID?
    /// Levelling results by song path, so a song is only measured once per run.
    private var trimCache: [String: Float] = [:]
    private let submix = AVAudioMixerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let tone = AVAudioUnitEQ(numberOfBands: 2)
    // One equalizer unit handles at most 16 bands, so the 24 bands are split over two units in a row.
    private let eq = AVAudioUnitEQ(numberOfBands: 12)
    private let eq2 = AVAudioUnitEQ(numberOfBands: 12)
    private let loud = AVAudioUnitEQ(numberOfBands: 2)
    private let booster = AVAudioUnitEQ(numberOfBands: 3)
    private let crossfeed = CrossfeedUnit.makeNode()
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
    @Published private(set) var listeningExtras = ListeningExtras()
    var canEditListeningExtras: Bool {
        !libraryHidden && !privacyMasked && !libraryLocked &&
        !MusicLibraryFile.writesPaused && !MusicLibraryFile.unreadable && (!inVault || libraryKey != nil)
    }
    func storeExtras(_ updated: ListeningExtras) -> Bool {
        guard canEditListeningExtras else { return false }
        listeningExtras = updated
        scheduleSave()
        return true
    }
    func smartLibrary() -> [SmartTrack] {
        guard !libraryHidden, !privacyMasked else { return [] }
        let marked = MarkedSongs(listeningExtras)
        return everySong().map { t in
            let path = t.url.path
            let meta = stats[path]
            let album = lazyMode && t.album.isEmpty && !hasTags(t) ? t.url.deletingLastPathComponent().lastPathComponent : t.album
            return SmartTrack(id: path, title: t.title, artist: t.artist, album: album, albumID: album,
                genre: t.genre, plays: meta?.plays ?? t.plays, last: meta?.lastPlayed, added: meta?.added,
                rating: meta?.rating ?? t.rating, bookmarked: marked.has(path),
                seconds: t.duration, codec: t.format)
        }
    }
    func playSmart(_ paths: [String]) -> Bool {
        guard !libraryHidden, !privacyMasked else { return false }
        let all = Dictionary(everySong().map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        let chosen = paths.compactMap { all[$0] }
        guard let first = chosen.first, chosen.count == paths.count else { return false }
        let previous = queue, wasFinite = finiteQueue
        queue = chosen
        invalidatePreload()
        guard play(first.id, startAt: 0, finite: true) else {
            queue = previous
            finiteQueue = wasFinite
            return false
        }
        consume(first)
        return true
    }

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
    /// Files the tag reader couldn't open. Shown in Tidy > Show songs with tag problems.
    @Published var tagReadFailures: [TagReadFailure] = []
    /// Folders and files the scanner couldn't read. Shown in Tidy > Show scan problems.
    @Published var scanProblems: [ScanProblem] = []
    /// Folders the user has added, so Rescan source folders can re-scan them. Saved with the library.
    @Published var scanRoots: [String] = [] { didSet { scheduleSave() } }
    /// Remaining song ids while a Reload tags walk is in progress. Processed a chunk at a time.
    fileprivate var reloadRemainingIDs: [UUID] = []
    fileprivate var reloadInProgress = false
    fileprivate var reloadTotal = 0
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
        watchOutputs()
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
    let transport: String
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
            // macOS makes this one for the app itself, to follow the Mac's own choice
            if name.hasPrefix("CADefaultDeviceAggregate") { continue }
            out.append(AudioOutput(id: uid, name: name, deviceID: id, transport: ExclusiveDevice.transport(id)))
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

    fileprivate static func text(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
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
        engine.attach(booster)
        engine.attach(crossfeed)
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
        let rumble = booster.bands[0]
        rumble.filterType = .highPass            // nothing useful lives below this, and boosting it wastes power
        rumble.frequency = 25
        rumble.bypass = false
        let deep = booster.bands[1]
        deep.filterType = .lowShelf
        deep.frequency = 80
        deep.gain = 0
        deep.bypass = false
        let mud = booster.bands[2]
        mud.filterType = .parametric
        mud.frequency = 250
        mud.bandwidth = 1
        mud.gain = 0
        mud.bypass = false
        booster.bypass = true
        connectChain()
        graphBuilt = true
        applyBooster()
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
        engine.connect(tone, to: booster, format: format)
        engine.connect(booster, to: eq, format: format)
        engine.connect(eq, to: eq2, format: format)
        engine.connect(eq2, to: loud, format: format)
        // The headphone effect is only in the way of the sound while it is switched on (and never in mono,
        // where both sides are the same).
        if mono || !headphoneMode {
            engine.connect(loud, to: comp, format: format)
        } else {
            engine.connect(loud, to: crossfeed, format: format)
            engine.connect(crossfeed, to: comp, format: format)
        }
        engine.connect(comp, to: limiter, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, format: format)
        if let stereo = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) {
            for (i, d) in decks.enumerated() where d.file == nil {
                engine.connect(d.node, to: submix, fromBus: 0, toBus: i, format: stereo)
            }
        }
    }

    /// Connects the effects again after one is added or taken out. The sound engine has to be stopped for that,
    /// so the song is then carried on from the same spot.
    fileprivate func rebuildChain() {
        if directMode { return }
        guard graphBuilt else { return }
        abortCrossfade()
        invalidatePreload()
        let deck = decks[active]
        let wasPlaying = isPlaying
        let frame = wasPlaying ? frameOf(deck) : 0
        switchingOutput = true
        outputSwitchGeneration += 1
        let generation = outputSwitchGeneration
        engine.stop()
        connectChain()
        if wasPlaying {
            do {
                try ensureEngine()
                scheduleAndPlay(deck, from: frame)
            } catch {
                isPlaying = false
                errorText = "The sound could not be restarted. Press play to try again."
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.outputSwitchGeneration == generation else { return }
            self.switchingOutput = false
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
        fadeEnabled = d.object(forKey: "musicFadeEnabled") as? Bool ?? true
        manualPreamp = d.double(forKey: "musicManualPreamp")
        compressorOn = d.bool(forKey: "musicCompOn")
        compressorAmount = d.object(forKey: "musicCompAmount") as? Double ?? 0.4
        limiterOn = d.bool(forKey: "musicLimiterOn")
        loudComp = d.double(forKey: "musicLoudComp")
        bassLevel = BassLevel(rawValue: d.integer(forKey: "musicBassLevel")) ?? .off
        midnight = d.bool(forKey: "musicMidnight")
        midnightBoostsBass = d.object(forKey: "musicMidnightBoostsBass") as? Bool ?? true
        headphoneAmount = d.object(forKey: "musicHeadphoneAmount") as? Double ?? 0.5
        headphoneMode = d.bool(forKey: "musicHeadphonesOn")
        perOutput = d.bool(forKey: "musicPerOutput")
        eqPerAlbum = d.bool(forKey: "musicEQPerAlbum")
        titleInMenuBar = d.bool(forKey: "musicTitleInMenuBar")
        hideWhenLocked = d.bool(forKey: "musicHideWhenLocked")
        pauseOnLock = d.bool(forKey: "musicPauseOnLock")
        inVault = false
        eqEnabled = d.object(forKey: "musicEQEnabled") as? Bool ?? true
        preamp = d.double(forKey: "musicPreamp")
        if let saved = (d.array(forKey: "musicEQGains") as? [Double]).flatMap(Self.resample) { gains = saved }
        presetName = d.string(forKey: "musicEQPreset") ?? "Flat"
        // Put the preamp set by hand back first: switching auto on remembers whatever the preamp is at that moment.
        if d.bool(forKey: "musicAutoPreamp") { preamp = manualPreamp }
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
        let boosted = boosterWorking ? boosterTrim + bassLevel.lift * 0.25 : 0
        return max(-18, min(18, pre + bandAverage + (bassBoost + trebleBoost) * 0.25 + boosted))
    }

    /// The booster turns everything down by half of what it adds (all of it with Auto preamp on), to leave room for the bass.
    fileprivate var boosterTrim: Double { autoPreampOn ? -bassLevel.lift : -bassLevel.lift / 2 }

    fileprivate func applyBooster() {
        guard graphBuilt else { return }
        if midnight {
            // Midnight: boost the deep bass (to make low-volume listening still feel full) or cut it (to avoid
            // disturbing neighbours), depending on the Options toggle. Voices get a small lift either way.
            booster.bands[1].gain = midnightBoostsBass ? 6 : -6
            booster.bands[2].frequency = 2500        // where voices are clearest
            booster.bands[2].gain = 2
            // When boosting bass the trim comes down a little so headroom stays sane.
            booster.globalGain = midnightBoostsBass ? -3 : 0
        } else {
            booster.bands[1].gain = Float(bassLevel.lift)
            booster.bands[2].frequency = 250
            booster.bands[2].gain = Float(bassLevel.mudCut)
            booster.globalGain = bassLevel == .off ? 0 : Float(boosterTrim)
        }
        booster.bypass = (bassLevel == .off && !midnight) || compareFlat
        applyLoudness()
    }

    fileprivate func applyHeadphoneMode() {
        let amount = max(0, min(1, headphoneAmount))
        CrossfeedKernel.shared.target = headphoneMode ? Float(0.12 + 0.28 * amount) : 0
    }

    /// Loudness compensation lifts bass and treble more the lower the volume is. In compare mode the two shelves are
    /// off and the unit's overall gain stands in for the level the equalizer adds, so both versions sound equally loud.
    fileprivate func applyLoudness() {
        guard graphBuilt else { return }
        let quiet = max(0, 1 - volume)
        loud.bands[0].gain = compareFlat || midnight ? 0 : Float(loudComp * quiet * 9)
        loud.bands[1].gain = compareFlat ? 0 : Float(loudComp * quiet * 5)
        loud.globalGain = compareFlat ? Float(eqLevelChange) : 0
    }

    /// Compressor (evens out quiet and loud parts) and peak limiter (stops peaks clipping).
    fileprivate func applyDynamics() {
        guard graphBuilt else { return }
        comp.bypass = !compressorOn && !midnight
        limiter.bypass = !limiterActive
        func set(_ unit: AVAudioUnitEffect, _ id: AudioUnitParameterID, _ v: Double) {
            AudioUnitSetParameter(unit.audioUnit, id, kAudioUnitScope_Global, 0, AudioUnitParameterValue(v), 0)
        }
        var a = max(0, min(1, compressorAmount))
        if midnight { a = compressorOn ? max(0.8, a) : 0.8 }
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
        let boosted = boosterWorking ? bassLevel.lift + boosterTrim : 0
        guard eqEnabled else { return max(0, bassBoost, trebleBoost) + boosted }
        let band = max(0, gains.max() ?? 0)
        let tone = max(0, bassBoost, trebleBoost)
        return preamp + band + tone + boosted
    }

    fileprivate func autoPreampFollow() {
        guard autoPreampOn else { return }
        let needed = max(-12, min(0, -(max(0, gains.max() ?? 0) + max(0, bassBoost, trebleBoost))))
        if abs(preamp - needed) > 0.01 { preamp = needed }
    }

    // Session-only. A pause leaves the user's chosen device reserved until Off or Quit.
    private func matchesExclusiveRoute(_ target: AudioOutput) -> Bool {
        guard outputUID == target.id, engine.outputNode.auAudioUnit.deviceID == target.deviceID,
              AudioOutputs.text(target.deviceID, kAudioDevicePropertyDeviceUID) == target.id else { return false }
        return (try? ExclusiveDevice.owner(target.deviceID)) == getpid()
    }

    /// Changing gain paths always pauses. The user explicitly starts playback at unity.
    func setDirectMode(_ enabled: Bool) {
        guard enabled != directMode else { return }
        if enabled {
            guard let device = reservedOutput, exclusiveTimer != nil,
                  device.transport == "USB", matchesExclusiveRoute(device) else {
                directStatus = "Choose a USB device and enable exclusive access first."
                return
            }
        }
        stopForExclusiveChange()
        directMode = enabled
        allowRateConversion = false
        updateNowPlayingInfo()
        errorText = nil
        directStatus = enabled ? "Ready • set hardware volume low, then press Play." : ""
        if !enabled, let track = nowPlaying, let f = decks[active].file {
            let position = decks[active].startFrame
            load(f, track: track, on: decks[active])
            decks[active].startFrame = position
            applyEQMemory(for: track)
        }
    }

    func setRateConversion(_ allowed: Bool) {
        guard directMode, allowed != allowRateConversion else { return }
        // Returning to strict mode must never leave converted audio playing.
        if !allowed && directStream?.resampled == true { pause() }
        allowRateConversion = allowed
        if directStream == nil {
            errorText = nil
            directStatus = allowed ? "Ready • conversion allowed when needed. Press Play." :
                "Strict mode • track and DAC rates must match. Press Play."
        }
    }

    private func endDirectStream() {
        directStream?.stop()
        directStream = nil
    }

    private func playDirect(_ d: MusicDeck, from frame: AVAudioFramePosition) {
        guard let f = d.file else { return }
        d.generation += 1
        let generation = d.generation
        endDirectStream()
        d.startFrame = max(0, min(frame, max(0, f.length - 1)))
        let remaining = f.length - d.startFrame
        do {
            guard !muted else { throw ExclusiveDevice.Failure("Unmute, then press Play.") }
            guard let target = reservedOutput, exclusiveTimer != nil, matchesExclusiveRoute(target) else {
                throw ExclusiveDevice.Failure("Exclusive access unavailable.")
            }
            guard remaining > 0, remaining <= Int64(UInt32.max) else {
                throw ExclusiveDevice.Failure("This track length is outside the direct playback range.")
            }
            let path = try DirectPCM(file: f, device: target.deviceID, allowConversion: allowRateConversion)
            directStream = path
            path.source.scheduleSegment(f, startingFrame: d.startFrame,
                frameCount: AVAudioFrameCount(remaining), at: nil,
                completionCallbackType: .dataPlayedBack) { [weak self, weak d, weak path] _ in
                DispatchQueue.main.async {
                    guard let self, let d, let path, self.directStream === path,
                          self.directMode, self.isPlaying, d.generation == generation else { return }
                    guard path.graph.isRunning, (try? path.verify()) != nil else {
                        self.pause()
                        self.directStatus = "Output changed. Playback paused."
                        return
                    }
                    self.trackEnded()
                }
            }
            path.source.play()
            isPlaying = true
            errorText = nil
            directStatus = "\(path.routeLabel) • \(path.bits)-bit source • stereo • unity gain"
            startTimer()
        } catch {
            endDirectStream()
            isPlaying = false
            timer?.invalidate()
            timer = nil
            directStatus = "Paused • " + error.localizedDescription
            errorText = directStatus
        }
        updateNowPlayingInfo()
    }

    private func stopForExclusiveChange() {
        abortCrossfade()
        invalidatePreload()
        cancelRamp()
        let d = decks[active]
        if isPlaying {
            d.startFrame = frameOf(d)
            clock.position = Double(d.startFrame) / d.sampleRate
        }
        endDirectStream()
        for deck in decks {
            deck.generation += 1
            deck.node.stop()
            deck.fade = 1
            deck.applyVolume()
        }
        isPlaying = false
        timer?.invalidate()
        timer = nil
        meter.reset()
        engine.stop()
        updateNowPlayingInfo()
    }

    @discardableResult
    private func releaseExclusive(_ message: String) -> Bool {
        if directMode { setDirectMode(false) }
        exclusiveTimer?.invalidate()
        exclusiveTimer = nil
        if let target = reservedOutput {
            do {
                // An unplugged device may no longer exist, or its numeric ID may be recycled.
                if let uid = AudioOutputs.text(target.deviceID, kAudioDevicePropertyDeviceUID) {
                    if uid == target.id { try ExclusiveDevice.set(target.deviceID, enabled: false) }
                } else if (try? ExclusiveDevice.owner(target.deviceID)) == getpid() {
                    throw ExclusiveDevice.Failure("Could not identify the reserved output.")
                }
            } catch {
                exclusiveStatus = "Release unconfirmed. Switch off again or quit Mizzle Audio. " + error.localizedDescription
                return false
            }
        }
        reservedOutput = nil
        exclusiveStatus = message
        return true
    }

    func changeExclusive(_ enable: Bool) {
        guard enable != (reservedOutput != nil) else { return }
        let continuing = isPlaying && !directMode
        if !enable {
            stopForExclusiveChange()
            guard releaseExclusive("Exclusive access off.") else { return }
            if continuing { resume() }
            return
        }
        guard !outputUID.isEmpty, let device = AudioOutputs.list().first(where: { $0.id == outputUID }) else {
            exclusiveStatus = "Select a connected output by name first."
            return
        }
        let transport = ExclusiveDevice.transport(device.deviceID)
        guard transport != "Bluetooth", transport != "AirPlay" else {
            exclusiveStatus = "Wireless output selected. Choose the wired device."
            return
        }
        do {
            let owner = try ExclusiveDevice.owner(device.deviceID)
            guard owner == -1 || owner == getpid() else {
                exclusiveStatus = "Another process owns this device (PID \(owner))."
                return
            }
        } catch {
            exclusiveStatus = error.localizedDescription
            return
        }
        stopForExclusiveChange()
        reservedOutput = device
        do {
            try ExclusiveDevice.set(device.deviceID, enabled: true)
            try engine.outputNode.auAudioUnit.setDeviceID(device.deviceID)
            sentTo = device.deviceID
            guard matchesExclusiveRoute(device) else {
                throw ExclusiveDevice.Failure("The audio engine did not select the requested output.")
            }
            exclusiveStatus = "Exclusive • \(device.name) • \(transport) • verified PID \(getpid())"
            let monitor = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
                self?.checkExclusive()
            }
            exclusiveTimer = monitor
            RunLoop.main.add(monitor, forMode: .common)
            if continuing { resume() }
        } catch {
            _ = releaseExclusive("Exclusive access unavailable. " + error.localizedDescription)
        }
    }

    private func checkExclusive() {
        guard let device = reservedOutput, exclusiveTimer != nil else { return }
        guard matchesExclusiveRoute(device) else {
            stopForExclusiveChange()
            releaseExclusive("Output disconnected or ownership lost. Check Output before pressing Play.")
            refreshOutputs()
            return
        }
        if directMode {
            if isPlaying, let path = directStream {
                do {
                    guard path.graph.isRunning else { throw ExclusiveDevice.Failure("Output stopped.") }
                    try path.verify()
                } catch {
                    pause()
                    directStatus = error.localizedDescription
                    errorText = directStatus
                }
            }
            return
        }
        if isPlaying && !engine.isRunning && !switchingOutput { engineConfigChanged() }
    }

    fileprivate func ensureEngine() throws {
        guard !directMode else { throw ExclusiveDevice.Failure("Effects engine disabled.") }
        if let device = reservedOutput {
            do {
                guard exclusiveTimer != nil, matchesExclusiveRoute(device) else {
                    throw ExclusiveDevice.Failure("Exclusive route lost.")
                }
                if !engine.isRunning {
                    engine.prepare()
                    try engine.start()
                }
                guard matchesExclusiveRoute(device) else {
                    throw ExclusiveDevice.Failure("The engine changed output during startup.")
                }
                return
            } catch {
                stopForExclusiveChange()
                releaseExclusive("Exclusive playback stopped. " + error.localizedDescription)
                throw error
            }
        }
        if !engine.isRunning {
            if !outputUID.isEmpty || sentTo != nil { applyOutput() }
            engine.prepare()
            try engine.start()
        }
    }

    func refreshOutputs() { outputDevices = AudioOutputs.list() }

    /// Sends the music to another speaker or headphone set ("" = the Mac's own choice). Playback carries on from the same spot.
    func setOutput(_ uid: String) {
        guard reservedOutput == nil else { return }
        awaitingAirPlay = false
        guard uid != outputUID else { return }
        exclusiveStatus = "Exclusive access off."
        outputUID = uid
        UserDefaults.standard.set(uid, forKey: "musicOutputUID")
        outputMayHaveChanged()
        restartOutput()
    }

    /// macOS only lists an AirPlay speaker for apps once it has been picked in Sound settings, so that is where this
    /// goes. The music stays where it is until then, rather than jumping to the Mac's own speakers.
    func findAirPlay() {
        guard reservedOutput == nil else { return }
        if macUsesAirPlay {
            setOutput("")
        } else {
            awaitingAirPlay = true
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private var macUsesAirPlay: Bool {
        AudioOutputs.defaultDevice().map { ExclusiveDevice.transport($0) == "AirPlay" } ?? false
    }

    /// Once the sound has been sent to a chosen device, the system no longer follows the Mac's output, so it is done here.
    /// Also goes back to a chosen device when it is plugged in again.
    fileprivate func followOutput() {
        refreshOutputs()
        if reservedOutput != nil { checkExclusive(); return }
        if awaitingAirPlay, macUsesAirPlay {
            awaitingAirPlay = false
            if !outputUID.isEmpty { setOutput(""); return }
        }
        guard let used = sentTo, let wanted = activeOutput()?.deviceID, wanted != used else { return }
        restartOutput()
    }

    private func restartOutput() {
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

    // MARK: Settings for each output

    /// The speakers or headphones in use: the ones chosen in Options if they are connected, otherwise the Mac's own choice.
    fileprivate func activeOutput() -> AudioOutput? {
        let all = AudioOutputs.list()
        if !outputUID.isEmpty, let chosen = all.first(where: { $0.id == outputUID }) { return chosen }
        guard let device = AudioOutputs.defaultDevice() else { return nil }
        return all.first(where: { $0.deviceID == device })
    }

    /// Called once at launch: notices when headphones are plugged in, or the Mac's output is changed.
    fileprivate func watchOutputs() {
        profileKey = UserDefaults.standard.string(forKey: "musicProfileKey")
        profilesReady = true
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(mSelector: selector,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main) { [weak self] _, _ in
                self?.followOutput()
                self?.outputMayHaveChanged()
            }
        }
        outputMayHaveChanged()
    }

    /// Puts away the settings of the old output and brings out the new one's. An output used for the first time
    /// starts with the settings in use now.
    fileprivate func outputMayHaveChanged() {
        guard profilesReady, let now = activeOutput() else { return }
        if activeOutputName != now.name { activeOutputName = now.name }
        let wireless = now.transport == "AirPlay" || now.transport == "Bluetooth"
        if wirelessOn != wireless { wirelessOn = wireless }
        guard perOutput, now.id != profileKey else { return }
        var saved = savedProfiles()
        if let old = profileKey { saved[old] = currentProfile() }
        profileKey = now.id
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "musicOutputProfiles") }
        if let profile = saved[now.id] { use(profile) }
    }

    private func savedProfiles() -> [String: SoundProfile] {
        guard let data = UserDefaults.standard.data(forKey: "musicOutputProfiles") else { return [:] }
        return (try? JSONDecoder().decode([String: SoundProfile].self, from: data)) ?? [:]
    }

    private func currentProfile() -> SoundProfile {
        SoundProfile(gains: gains, preamp: autoPreampOn ? manualPreamp : preamp, presetName: presetName,
                     eqEnabled: eqEnabled, autoPreamp: autoPreampOn, bass: bassBoost, treble: trebleBoost,
                     bassLevel: bassLevel.rawValue, headphoneMode: headphoneMode, headphoneAmount: headphoneAmount,
                     compressorOn: compressorOn, compressorAmount: compressorAmount, limiterOn: limiterOn,
                     loudness: loudComp)
    }

    private func use(_ p: SoundProfile) {
        autoPreampOn = false             // so the preamp set by hand can be put back first
        if let g = Self.resample(p.gains) { gains = g }
        presetName = p.presetName
        eqEnabled = p.eqEnabled
        bassBoost = p.bass
        trebleBoost = p.treble
        preamp = p.preamp
        autoPreampOn = p.autoPreamp
        bassLevel = BassLevel(rawValue: p.bassLevel) ?? .off
        headphoneAmount = p.headphoneAmount
        headphoneMode = p.headphoneMode
        compressorAmount = p.compressorAmount
        compressorOn = p.compressorOn
        limiterOn = p.limiterOn
        loudComp = p.loudness
        if let t = nowPlaying { applyEQMemory(for: t) }      // settings remembered for an album still come first
    }

    /// Points the engine at the chosen device; if it is not there (unplugged), the Mac's own output is used.
    fileprivate func applyOutput() {
        let target = outputUID.isEmpty ? nil : AudioOutputs.list().first { $0.id == outputUID }?.deviceID
        guard let device = target ?? AudioOutputs.defaultDevice() else { return }
        do {
            try engine.outputNode.auAudioUnit.setDeviceID(device)
            sentTo = device
        } catch {
            // The chosen output refused: use the Mac's own output instead of staying silent.
            if let fallback = AudioOutputs.defaultDevice(), fallback != device {
                try? engine.outputNode.auAudioUnit.setDeviceID(fallback)
                sentTo = device        // noted as tried, so it isn't tried again each time the list of outputs changes
                errorText = "That output couldn't be used, so the Mac's own output is playing."
            }
        }
    }

    /// After the output device changes (headphones, a display, ...) the engine stops; start it again and carry on.
    fileprivate func engineConfigChanged() {
        if directMode { return }
        if let device = reservedOutput {
            if !matchesExclusiveRoute(device) { checkExclusive(); return }
            if engine.isRunning { return }
        }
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
        let playingNode = directStream?.source ?? d.node
        if playingNode.isPlaying, let nodeTime = playingNode.lastRenderTime, let playerTime = playingNode.playerTime(forNodeTime: nodeTime) {
            d.lastFrame = min(f.length, max(0, d.startFrame + playerTime.sampleTime))
        }
        return d.lastFrame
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

    /// Returns false when the song's file can't be opened.
    @discardableResult
    func play(_ id: UUID, startAt: Double? = nil, autostart: Bool = true, finite: Bool = false) -> Bool {
        finiteQueue = finite
        guard let track = lookup(id) else { return false }
        do {
            let f = try AVAudioFile(forReading: track.url)
            endDirectStream()
            abortCrossfade()
            invalidatePreload()
            cancelRamp()
            for d in decks {
                d.generation += 1
                d.node.stop()
            }
            let deck = decks[active]
            if directMode { deck.file = f } else { load(f, track: track, on: deck) }
            beginTrack(track, file: f, deck: deck, startAt: startAt, autostart: autostart)
            if let i = tracks.firstIndex(where: { $0.id == id }), tracks[i].missing { tracks[i].missing = false }
            return true
        } catch {
            // Stop the song before it too, or it would go on playing under this one's name.
            stopPlayback()
            decks[active].file = nil
            duration = 0
            nowPlaying = track
            errorText = "Could not play \(track.url.lastPathComponent)."
            if let i = tracks.firstIndex(where: { $0.id == id }) {
                tracks[i].missing = !FileManager.default.fileExists(atPath: track.url.path)
            }
            return false
        }
    }

    fileprivate func beginTrack(_ track: MusicTrack, file f: AVAudioFile, deck: MusicDeck, startAt: Double?, autostart: Bool) {
        finishRewindInterval()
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
        if directMode {
            if autostart {
                playDirect(deck, from: deck.startFrame)
                if isPlaying { notifyChange(track) }
            } else {
                isPlaying = false
                timer?.invalidate()
                timer = nil
                updateNowPlayingInfo()
            }
            scheduleSave()
            return
        }
        applyEQMemory(for: track)
        if autostart {
            do {
                try ensureEngine()
                if fadeEnabled {
                    // A short fade-in so the song doesn't start with a click or a sudden level.
                    deck.fade = 0
                    deck.applyVolume()
                    scheduleAndPlay(deck, from: deck.startFrame)
                    ramp(deck, to: 1, over: 0.15)
                } else {
                    deck.fade = 1
                    deck.applyVolume()
                    scheduleAndPlay(deck, from: deck.startFrame)
                }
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
        if directMode {
            d.generation += 1
            endDirectStream()
            directStatus = "Paused • direct mode armed"
            updateNowPlayingInfo()
            return
        }
        if fadeEnabled {
            ramp(d, to: 0, over: 0.12) { [weak d] in
                d?.generation += 1
                d?.node.stop()
                d?.fade = 1
                d?.applyVolume()
            }
        } else {
            d.generation += 1
            d.node.stop()
            d.fade = 1
            d.applyVolume()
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
        if directMode {
            playDirect(d, from: d.startFrame >= f.length ? 0 : d.startFrame)
            return
        }
        do {
            try ensureEngine()
            if fadeEnabled {
                d.fade = 0
                d.applyVolume()
                scheduleAndPlay(d, from: d.startFrame >= f.length ? 0 : d.startFrame)
                ramp(d, to: 1, over: 0.12)
            } else {
                d.fade = 1
                d.applyVolume()
                scheduleAndPlay(d, from: d.startFrame >= f.length ? 0 : d.startFrame)
            }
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
        if isPlaying && directMode { playDirect(d, from: clamped) }
        else if isPlaying { scheduleAndPlay(d, from: clamped) } else { d.startFrame = clamped }
        clock.position = Double(clamped) / d.sampleRate
        updateNowPlayingInfo()
    }

    func next() { advance() }

    func previous() {
        guard !tracks.isEmpty || nowPlaying != nil else { return }
        if clock.position > 3 { seek(to: 0); return }
        let index = tracks.firstIndex(where: { $0.id == nowPlaying?.id }) ?? 0
        if let t = tracks[safe: max(0, index - 1)] { play(t.id, finite: finiteQueue) }
    }

    /// Stops the sound and goes back to the start of the song, keeping the playlist. Fades out briefly first
    /// so the stop doesn't click or cut off mid-note.
    func stopPlayback() {
        abortCrossfade()
        invalidatePreload()
        let wasPlaying = isPlaying
        isPlaying = false
        timer?.invalidate()
        timer = nil
        meter.reset()
        let d = decks[active]
        let finish = { [weak self, weak d] in
            guard let self, let d else { return }
            for deck in self.decks {
                deck.generation += 1
                deck.node.stop()
                deck.fade = 1
                deck.applyVolume()
            }
            d.startFrame = 0
            self.clock.position = 0
        }
        if directMode {
            endDirectStream()
            directStatus = "Stopped • direct mode armed"
            finish()
        } else if wasPlaying, d.file != nil, fadeEnabled {
            ramp(d, to: 0, over: 0.12) { finish() }
        } else {
            cancelRamp()
            finish()
        }
        updateNowPlayingInfo()
    }

    fileprivate func trackEnded() {
        if let t = nowPlaying {
            if positions.removeValue(forKey: t.url.path) != nil { placesRevision += 1 }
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
        guard !finiteQueue else { return nil }
        guard !tracks.isEmpty else { return nil }
        let index = tracks.firstIndex(where: { $0.id == nowPlaying?.id })
        if shuffle {
            if tracks.count == 1 { return repeatAll ? tracks[0] : nil }
            let currentArtist = nowPlaying?.artist.lowercased() ?? ""
            var pool = tracks.indices.filter { $0 != index && !tracks[$0].missing && !recentShuffle.contains(tracks[$0].id) }
            if shuffleSpread, !currentArtist.isEmpty {
                let apart = pool.filter { tracks[$0].artist.lowercased() != currentArtist }
                if !apart.isEmpty { pool = apart }
            }
            if pool.isEmpty { pool = tracks.indices.filter { $0 != index && !tracks[$0].missing } }
            return pool.randomElement().map { tracks[$0] }
        }
        // Songs whose files can't be found are passed over.
        let n = (index ?? -1) + 1
        if let t = tracks[n...].first(where: { !$0.missing }) { return t }
        return repeatAll ? tracks.first(where: { !$0.missing }) : nil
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
        var target = plannedNext ?? chooseNext()
        plannedNext = nil
        var skipped = 0
        while let t = target {
            let opened = play(t.id, startAt: 0, finite: finiteQueue)
            consume(t)
            if opened {
                if skipped > 0 { errorText = "Skipped \(skipped) song\(skipped == 1 ? "" : "s") that couldn't be played." }
                return
            }
            // One bad file doesn't stop the music, but a missing drive doesn't mean trying thousands of them.
            skipped += 1
            target = skipped < 25 ? chooseNext() : nil
        }
        stopPlayback()
    }

    /// Plays a song from the queue now, and takes it out of the queue so it isn't played a second time.
    func playQueued(_ id: UUID) {
        play(id, finite: finiteQueue)
        if let i = queue.firstIndex(where: { $0.id == id }) { queue.remove(at: i) }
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
        if recordsRewind, let track = nowPlaying, !track.temporary {
            PlayLog.rewindLog.sample(track.url.path, position: pos, key: "mac")
        } else { finishRewindInterval() }
        if let a = loopA, let b = loopB, pos >= b { seek(to: a); return }
        if !playCounted, let t = nowPlaying, pos >= min(30, duration / 2) {
            playCounted = true
            bumpPlays(t)
        }
        tickCount += 1
        if tickCount % 200 == 0 { savePositionNow() }
        let remaining = duration - pos
        if !directMode, xfOld == nil, loopB == nil, !sleepAtEndOfTrack {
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
                let rawID = (item.identifier?.rawValue ?? "").lowercased()
                if tags.number == nil && isTrackNumber(rawID) {
                    tags.number = await trackNumber(from: item)
                    continue
                }
                if tags.disc == nil && isDiscNumber(rawID) {
                    tags.disc = await trackNumber(from: item)
                    continue
                }
                if tags.genre == nil && isGenre(rawID) {
                    tags.genre = await genre(from: item)
                    continue
                }
                // Skip items that cannot be a ReplayGain tag before paying for an async load on each one.
                if item.commonKey != nil || tags.replayGain != nil { continue }
                if rawID.hasPrefix("id3/") && !rawID.contains("txxx") { continue }
                let attributes = (try? await item.load(.extraAttributes)) ?? nil
                let info = (attributes?[.info] as? String) ?? ""
                let name = ((item.key as? String) ?? "") + " " + info + " " + (item.identifier?.rawValue ?? "")
                guard name.lowercased().contains("replaygain_track_gain") else { continue }
                if let text = (try? await item.load(.stringValue)) ?? nil {
                    let digits = text.filter { "-+.0123456789".contains($0) }
                    if let value = Double(digits) { tags.replayGain = value }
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

    /// Whether a tag holds the genre: TCON or TCO in MP3, ©gen or gnre in M4A, GENRE in FLAC.
    private static func isGenre(_ rawID: String) -> Bool {
        ["tcon", "tco", "gnre", "genre", "\u{A9}gen", "%a9gen"].contains { rawID.hasSuffix($0) }
    }

    private static func genre(from item: AVMetadataItem) async -> String? {
        if let text = (try? await item.load(.stringValue)) ?? nil {
            let clean = SongTags.genreName(text.trimmingCharacters(in: .whitespacesAndNewlines))
            if !clean.isEmpty { return clean }
        }
        // Older M4A files keep a number instead, counted from 1.
        if let data = (try? await item.load(.dataValue)) ?? nil, data.count == 2 {
            let bytes = [UInt8](data)
            let n = Int(bytes[0]) * 256 + Int(bytes[1]) - 1
            if SongTags.genres.indices.contains(n) { return SongTags.genres[n] }
        }
        return nil
    }

    /// Whether a tag holds the track number: TRCK or TRK in MP3, trkn in M4A, TRACKNUMBER in FLAC.
    private static func isTrackNumber(_ rawID: String) -> Bool {
        let name = rawID.replacingOccurrences(of: "%20", with: "").replacingOccurrences(of: " ", with: "")
        return ["trck", "trk", "trkn", "tracknumber"].contains { name.hasSuffix($0) }
    }

    /// Whether a tag holds the disc number: TPOS or TPA in MP3, disk in M4A, DISCNUMBER in FLAC.
    private static func isDiscNumber(_ rawID: String) -> Bool {
        let name = rawID.replacingOccurrences(of: "%20", with: "").replacingOccurrences(of: " ", with: "")
        return ["tpos", "tpa", "disk", "discnumber"].contains { name.hasSuffix($0) }
    }

    /// Reads "7", "07" or "7/14" as 7, for tracks and discs. M4A files keep the number as bytes: two empty, then the number, then the total.
    private static func trackNumber(from item: AVMetadataItem) async -> Int? {
        if let text = (try? await item.load(.stringValue)) ?? nil {
            let digits = text.trimmingCharacters(in: .whitespaces).prefix { "0123456789".contains($0) }
            if let n = Int(digits), n > 0 { return n }
        }
        if let data = (try? await item.load(.dataValue)) ?? nil, data.count >= 4 {
            let bytes = [UInt8](data)
            let n = Int(bytes[2]) * 256 + Int(bytes[3])
            if bytes[0] == 0 && bytes[1] == 0 && n > 0 { return n }
        }
        return nil
    }

    /// The file's size and modification date as text. It changes when the file is edited or replaced.
    /// nil when the file can't be found. The "v4" goes up when Mizzle starts reading more from each song
    /// (v2: track numbers, v3: genres, v4: disc numbers), so every song is then read again once.
    static func fileStamp(_ path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let date = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "v4|\(size)|\(date)"
    }

    /// Whether the file is the same as when it was last read, and only the "v" in front has gone up.
    static func sameFile(_ now: String, _ then: String?) -> Bool {
        guard let then, let a = now.firstIndex(of: "|"), let b = then.firstIndex(of: "|") else { return false }
        return now[a...] == then[b...]
    }

    /// Reads a song's tags and notes which version of the file they came from. If the file changed while it was
    /// being read, the stamp is left out, so the song is read again next time.
    fileprivate static func readStampedTags(url: URL) async -> MusicTags {
        let before = fileStamp(url.path)
        var tags = await readTagsBounded(url: url, seconds: 20)
        if !tags.readFailed {
            tags.stamp = before == fileStamp(url.path) ? before : nil
        }
        return tags
    }

    /// Reads a file's tags with a hard time limit. AVFoundation can hang on some corrupted MP3s;
    /// this gives up on those so one bad file never stalls the reader.
    fileprivate static func readTagsBounded(url: URL, seconds: Double) async -> MusicTags {
        await withTaskGroup(of: MusicTags?.self) { group in
            group.addTask { await readTags(url: url) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            if let result = await group.next(), let tags = result { return tags }
            var failed = MusicTags()
            failed.readFailed = true
            return failed
        }
    }

    /// Reads songs again if their files have changed since their tags were remembered (or all of them, with `force`).
    /// The files are checked in the background. Files that can't be found keep the details they have.
    fileprivate func refreshChangedTags(_ list: [MusicTrack], force: Bool = false) {
        var known: [(track: MusicTrack, stamp: String?)] = []
        for t in list where !t.temporary {
            // When forcing (Reload tags from files), songs that have never been read are included too,
            // so a reload really reads every file, not only the ones already in the cache.
            if force {
                known.append((track: t, stamp: metaCache[t.url.path]?.stamp))
            } else if let tags = metaCache[t.url.path] {
                known.append((track: t, stamp: tags.stamp))
            }
        }
        guard !known.isEmpty else { return }
        let songs = known
        DispatchQueue.global(qos: .utility).async {
            var changed: [MusicTrack] = []
            var same: [MusicTrack] = []
            for song in songs {
                if force {
                    changed.append(song.track)
                } else if let now = MusicPlayer.fileStamp(song.track.url.path), now != song.stamp {
                    if MusicPlayer.sameFile(now, song.stamp) { same.append(song.track) } else { changed.append(song.track) }
                }
            }
            let stale = changed, more = same
            guard !stale.isEmpty || !more.isEmpty else { return }
            DispatchQueue.main.async {
                // These files haven't changed. Their covers and details stay as they are while the rest is read.
                if !more.isEmpty { MusicPlayer.shared.requestTags(more.reversed(), trim: false, known: true) }
                if !stale.isEmpty { MusicPlayer.shared.readAgain(stale) }
            }
        }
    }

    private func readAgain(_ stale: [MusicTrack]) {
        let paths = stale.map { $0.url.path }
        for path in paths {
            metaCache[path] = nil
            trimCache[path] = nil
        }
        MusicArtworkCache.shared.forget(paths: paths)
        requestTags(stale.reversed(), trim: lazyMode)
        if let t = nowPlaying, paths.contains(t.url.path) { loadExtras(for: t) }
    }

    /// Tidy > Reload tags from files. Walks the library in small chunks so the window stays smooth
    /// even on a very large archive, and skips files that the tag reader hangs on.
    func reloadTags() {
        guard !stopped(libraryLocked) else { return }
        guard !libraryHidden else { return }
        tagReadFailures.removeAll()
        reloadRemainingIDs = tracks.map(\.id)
        reloadTotal = reloadRemainingIDs.count
        reloadInProgress = true
        reloadNextChunk()
        recheckMissing()
    }

    /// Songs marked as missing may be back, such as after a drive is plugged in again. Only the mark changes,
    /// so this is fine while the library is locked too.
    func recheckMissing() {
        let gone = tracks.filter { $0.missing }
        guard !gone.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            let back = Set(gone.filter { FileManager.default.fileExists(atPath: $0.url.path) }.map { $0.id })
            guard !back.isEmpty else { return }
            DispatchQueue.main.async {
                let player = MusicPlayer.shared
                var copy = player.tracks
                for i in copy.indices where back.contains(copy[i].id) { copy[i].missing = false }
                player.tracks = copy
            }
        }
    }

    /// Cancels an ongoing Reload tags walk. Anything already read stays read.
    func cancelReload() {
        reloadRemainingIDs = []
        reloadInProgress = false
    }

    fileprivate func reloadNextChunk() {
        guard reloadInProgress else { return }
        // Nothing left to queue? Hold until the last batch of reads finishes, then stop.
        if reloadRemainingIDs.isEmpty {
            if metaOrder.isEmpty && metaRunning == 0 {
                reloadInProgress = false
                reloadTotal = 0
                updateLoadStatus()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reloadNextChunk() }
            return
        }
        // Wait until the current chunk has mostly been read before adding the next, so the queue never piles up.
        if metaOrder.count > 200 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reloadNextChunk() }
            return
        }
        let chunkSize = 800
        let takeCount = min(chunkSize, reloadRemainingIDs.count)
        let batchIDs = Set(reloadRemainingIDs.prefix(takeCount))
        reloadRemainingIDs.removeFirst(takeCount)
        let batch = tracks.filter { batchIDs.contains($0.id) }
        refreshChangedTags(batch, force: true)
        updateLoadStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reloadNextChunk() }
    }

    /// Asks for the tags of songs to be read, a few at a time, newest request first. Songs already read are left out,
    /// unless `known` is on.
    fileprivate func requestTags(_ list: [MusicTrack], trim: Bool = true, known: Bool = false) {
        for t in list where !t.missing && !t.temporary && (known || metaCache[t.url.path] == nil) && metaPending[t.id] == nil {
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
                let tags = await MusicPlayer.readStampedTags(url: url)
                await MainActor.run {
                    let player = MusicPlayer.shared
                    player.metaPending[id] = nil
                    player.metaRunning -= 1
                    player.loadDone += 1
                    if tags.readFailed {
                        if player.tagReadFailures.count < 1000 {
                            player.tagReadFailures.append(TagReadFailure(path: url.path, when: Date()))
                        }
                    } else {
                        player.applyMetadata(id: id, path: url.path, tags: tags)
                    }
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
        // During a chunked reload the queue drains between chunks. Show reload progress (not the local
        // chunk's progress) so the bar doesn't blink off and look like the whole reload has finished.
        if reloadInProgress && reloadTotal > 0 {
            let waiting = reloadRemainingIDs.count + metaOrder.count + metaRunning
            let done = max(0, reloadTotal - waiting)
            let p = min(99, done * 100 / reloadTotal)
            if status.percent != p { status.percent = p }
            return
        }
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
        // Remember the folders a person added, so Rescan source folders can re-walk them later.
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        for url in folders where !scanRoots.contains(url.path) { scanRoots.append(url.path) }
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [URL] = []
            for url in urls {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    let before = found.count
                    found += MusicPlayer.audioFiles(in: url,
                        progress: { count in
                            let total = before + count
                            DispatchQueue.main.async { if status.finding && total > status.found { status.found = total } }
                        },
                        enteredFolder: { folder in
                            DispatchQueue.main.async { if status.finding { status.scanningPath = folder.path } }
                        },
                        onError: { folder, reason in
                            let problem = ScanProblem(path: folder.path, reason: reason, when: Date())
                            DispatchQueue.main.async {
                                let player = MusicPlayer.shared
                                if player.scanProblems.count < 500 { player.scanProblems.append(problem) }
                            }
                        }
                    )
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
                    status.scanningPath = nil
                }
                done(found)
            }
        }
    }

    /// Walks every folder the person has added again, so files that were missed the first time (or added since) come in.
    /// Any files already in the library are skipped by addPaths, so this is safe to run as often as you like.
    func rescanSourceFolders() {
        guard !stopped(libraryLocked) else { return }
        guard !libraryHidden else { return }
        scanProblems.removeAll()
        let urls = scanRoots.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        findSongs(in: urls) { [weak self] found in
            guard let self else { return }
            let known = Set(self.tracks.map { $0.url.path })
            let fresh = found.filter { !known.contains($0.path) }
            if !fresh.isEmpty { self.addPaths(fresh.map { $0.path }, toPlaylist: nil) }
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
        if libraryHidden || MusicLibraryFile.writesPaused || MusicLibraryFile.unreadable { return }
        let encrypted = inVault
        let key = libraryKey
        if encrypted && key == nil { return }
        let snapshot = metaCache
        MusicLibraryFile.queue.async {
            var out: [String: CachedTag] = [:]
            out.reserveCapacity(snapshot.count)
            for (path, tags) in snapshot {
                out[path] = CachedTag(t: tags.title, a: tags.artist, b: tags.album, d: tags.duration, g: tags.replayGain,
                                      n: tags.number, k: tags.disc, e: tags.genre, s: tags.stamp)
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
            tags.number = c.n
            tags.disc = c.k
            tags.genre = c.e
            tags.stamp = c.s
            metaCache[path] = tags
        }
    }

    fileprivate func loadMetadata(for id: UUID, url: URL) {
        Task.detached {
            let tags = await MusicPlayer.readStampedTags(url: url)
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
        // A tag the file no longer has is cleared, so nothing old stays behind.
        if let title = tags.title, !title.isEmpty {
            track.title = title
        } else {
            track.title = track.url.deletingPathExtension().lastPathComponent
        }
        track.artist = tags.artist ?? ""
        track.album = tags.album ?? ""
        track.number = tags.number ?? 0
        track.disc = tags.disc ?? 0
        track.genre = tags.genre ?? ""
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
        guard !stopped(libraryLocked) else { return }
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

    func tagSaveStarted() {
        tagWrites += 1
        tagWriteCount += 1
    }

    /// Called after the tag editor has saved songs: anything kept only inside Mizzle for them is dropped, because
    /// the files now have it, and the songs are read again. `retry` is a second go at a save that partly failed:
    /// Undo then covers both goes, back to what each song had before the first.
    func tagsSaved(_ saved: [(track: MusicTrack, undo: SongTags.Changes)], retry: Bool = false) {
        tagWrites = max(0, tagWrites - 1)
        guard !saved.isEmpty else { return }
        let new = saved.filter { !$0.undo.isEmpty }
        if retry {
            let had = Set(undoableSave.map { $0.track.url.path })
            undoableSave += new.filter { !had.contains($0.track.url.path) }
        } else {
            undoableSave = new
        }
        for item in saved { edits[item.track.url.path] = nil }
        let list = saved.map { $0.track }
        refreshChangedTags(list, force: true)
        requestTags(list, trim: lazyMode)
        scheduleSave()
    }

    /// Tidy > Undo last tag save.
    func undoTagSave() {
        guard !stopped(libraryLocked) else { return }
        let list = undoableSave
        guard !list.isEmpty, tagWrites == 0 else { return }
        undoableSave = []
        tagSaveStarted()
        SongTags.queue.async {
            var failed = 0
            for item in list {
                do { try SongTags.write(item.track.url, item.undo, keepOld: false) } catch { failed += 1 }
            }
            let problems = failed
            DispatchQueue.main.async {
                let player = MusicPlayer.shared
                player.tagWrites = max(0, player.tagWrites - 1)
                player.refreshChangedTags(list.map { $0.track }, force: true)
                if problems > 0 { player.errorText = "\(problems) of \(list.count) songs couldn't be put back." }
            }
        }
    }

    /// Goes back to what the song file says.
    func revertTags(for id: UUID) {
        guard !stopped(libraryLocked) else { return }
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

    /// The items with these ids, in the order of the ids, repeats included. Ids that aren't there any more are left out.
    /// Goes through the items once, however many ids there are.
    static func pick<T>(_ ids: [UUID], from items: [T], id: (T) -> UUID) -> [T] {
        var wanted = Set(ids)
        var found: [UUID: T] = [:]
        found.reserveCapacity(wanted.count)
        for item in items {
            if wanted.isEmpty { break }
            let key = id(item)
            if wanted.remove(key) != nil { found[key] = item }
        }
        return ids.compactMap { found[$0] }
    }

    /// The play button beside a song: starts it, or pauses and carries on if it is the one playing. The second click
    /// of a double-click is ignored, or it would pause the song that the first one had just started.
    func playFromRow(_ id: UUID) {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastRowPlay = (id, now) }
        if lastRowPlay.id == id && now - lastRowPlay.at < 0.5 { return }
        if nowPlaying?.id == id { togglePlay() } else { play(id) }
    }

    /// Group as on the album wall, counting each file once.
    func listeningSnapshot(_ selected: Set<UUID>, all: Bool) -> [SongProbe] {
        var seen = Set<String>()
        let input = all ? everySong() : tracks
        return input.compactMap { t in
            guard !t.temporary, !t.missing, selected.isEmpty || selected.contains(t.id),
                  seen.insert(t.url.path).inserted else { return nil }
            let album = lazyMode && t.album.isEmpty && !hasTags(t) ? t.url.deletingLastPathComponent().lastPathComponent : t.album
            let row = ListeningItem(id: t.id.uuidString, title: t.title, artist: t.artist,
                albumID: album, album: album.isEmpty ? "Unknown album" : album,
                plays: t.plays, date: nil,
                seconds: t.duration, bytes: 0, format: t.format)
            return SongProbe(row: row, url: t.url, revision: nil)
        }
    }

    /// Plays these songs now, in this order, and stops after the last one.
    func playTimed(_ ids: [UUID]) {
        let chosen = Self.pick(ids, from: tracks) { $0.id }
        guard let first = chosen.first else { return }
        queue = Array(chosen.dropFirst())
        invalidatePreload()
        play(first.id, startAt: 0, finite: true)
    }

    /// Plays these songs now, in this order: the first starts, the rest go into the queue.
    func playList(_ ids: [UUID]) {
        let chosen = Self.pick(ids, from: tracks) { $0.id }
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

    /// Walks a folder for sound files. Reports progress as it goes, which folder it is in now, and any folder
    /// or file it can't read. Reads folders one at a time with contentsOfDirectory so a single unreachable
    /// folder is skipped instead of stalling the whole scan.
    static func audioFiles(in folder: URL,
                           progress: ((Int) -> Void)? = nil,
                           enteredFolder: ((URL) -> Void)? = nil,
                           onError: ((URL, String) -> Void)? = nil) -> [URL] {
        var found: [URL] = []
        var stack: [URL] = [folder]
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let fm = FileManager.default
        while let current = stack.popLast() {
            enteredFolder?(current)
            let contents: [URL]
            do {
                contents = try fm.contentsOfDirectory(at: current, includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants])
            } catch {
                onError?(current, (error as NSError).localizedDescription)
                continue
            }
            // Natural order on this folder, so the scan stays predictable and the list below is stable.
            let sorted = contents.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            for url in sorted {
                let isDir = (try? url.resourceValues(forKeys: Set(keys)).isDirectory) ?? false
                if isDir {
                    stack.append(url)
                } else if knownExtensions.contains(url.pathExtension.lowercased()) {
                    found.append(url)
                    if found.count % 200 == 0 { progress?(found.count) }
                }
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
        guard !stopped(libraryLocked) else { return }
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
        guard !stopped(libraryLocked) else { return }
        guard !libraryHidden else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "Choose a folder; its audio files (and those in folders inside it) are added"
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    func add(_ urls: [URL], autoplay requested: Bool = true) {
        let autoplay = requested && !directMode
        guard !stopped(libraryLocked) else { return }
        guard !libraryHidden else { return }
        // Folders are looked through in the background, with a count in the bottom bar.
        if urls.contains(where: { $0.hasDirectoryPath || (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) {
            findSongs(in: urls) { [weak self] found in self?.finishAdding(found, autoplay: autoplay) }
            return
        }
        let found = urls.filter { Self.knownExtensions.contains($0.pathExtension.lowercased()) }
        finishAdding(found, autoplay: autoplay)
    }

    fileprivate func finishAdding(_ found: [URL], autoplay requested: Bool) {
        let autoplay = requested && !directMode
        guard !libraryLocked else { return }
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
        refreshChangedTags(added)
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

    /// Every song in the library: the open playlist's first, then any that are only in another one. For the iPhone remote.
    func everySong() -> [MusicTrack] {
        var seen = Set<String>()
        var all = tracks.filter { !$0.temporary && !$0.missing && seen.insert($0.url.path).inserted }
        for list in playlists where list.id != activePlaylistID {
            for path in list.paths where seen.insert(path).inserted { all.append(makeTrack(path: path, checkExists: false)) }
        }
        return all
    }

    // MARK: Locking the library

    /// Locking has to wait while songs are being looked for, so a half-finished load isn't locked in.
    /// Returns false if it has to wait.
    func lockLibrary() -> Bool {
        guard scansRunning == 0, !libraryHidden else { return false }
        guard !libraryLocked else { return true }
        syncActivePaths()
        UserDefaults.standard.set(true, forKey: LibraryLock.key)
        libraryLocked = true
        scheduleSave()
        return true
    }

    func unlockLibrary() {
        guard libraryLocked, !libraryHidden else { return }
        if let list = playlists.first(where: { $0.id == activePlaylistID }) {
            // It may have been sorted while it was locked. That was only for looking at, so go back to the saved order.
            let extra = tracks.filter { $0.temporary }
            let songs = tracks.filter { !$0.temporary }
            tracks = LibraryLock.restored(songs, path: { $0.url.path }, saved: list.paths,
                                          make: { makeTrack(path: $0, checkExists: false) }) + extra
            invalidatePreload()
        }
        UserDefaults.standard.set(false, forKey: LibraryLock.key)
        libraryLocked = false
    }

    /// True, with a message on the Player tab, when the lock should stop a change.
    fileprivate func stopped(_ locked: Bool) -> Bool {
        if locked { errorText = LibraryLock.message }
        return locked
    }

    // MARK: Editing the playlist

    func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty, !stopped(libraryLocked) else { return }
        if let c = nowPlaying?.id, ids.contains(c), !queue.contains(where: { $0.id == c }) {
            stopPlayback()
            decks[active].file = nil
            nowPlaying = nil
            duration = 0
        }
        tracks.removeAll { ids.contains($0.id) }
        if let next = preloadedTrack, ids.contains(next.id) { invalidatePreload() }
        cleanupTemp()
    }

    func move(from source: IndexSet, to destination: Int) {
        guard !stopped(libraryLocked) else { return }
        var copy = tracks
        copy.move(fromOffsets: source, toOffset: destination)
        tracks = copy
        invalidatePreload()
    }

    func moveToTop(_ ids: Set<UUID>) {
        guard !stopped(libraryLocked) else { return }
        tracks = tracks.filter { ids.contains($0.id) } + tracks.filter { !ids.contains($0.id) }
        invalidatePreload()
    }

    func moveToBottom(_ ids: Set<UUID>) {
        guard !stopped(libraryLocked) else { return }
        tracks = tracks.filter { !ids.contains($0.id) } + tracks.filter { ids.contains($0.id) }
        invalidatePreload()
    }

    /// The same two for a whole album: the songs go in the order given, not the playlist's.
    func playNext(inOrder ids: [UUID]) {
        queue.insert(contentsOf: Self.pick(ids, from: tracks) { $0.id }, at: 0)
        invalidatePreload()
    }

    func enqueue(inOrder ids: [UUID]) {
        queue += Self.pick(ids, from: tracks) { $0.id }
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

    /// What the playlist will play once the queue is empty. Nothing when shuffle picks, or when the music stops after the queue.
    func afterQueue(most: Int, shuffled: Bool = false) -> [MusicTrack] {
        guard !finiteQueue, shuffled || !shuffle else { return [] }
        return PlayOrder.after(queue.last?.id ?? nowPlaying?.id, in: tracks, round: repeatAll, limit: most, id: { $0.id }, playable: { !$0.missing })
    }

    /// Plays these in this order. At least the first `queued` of them stay in the queue; the playlist's own order isn't touched.
    func setUpNext(_ order: [MusicTrack], queued: Int) {
        let count = finiteQueue || shuffle ? order.count
            : PlayOrder.queued(order, now: nowPlaying?.id, in: tracks, round: repeatAll, atLeast: queued, id: { $0.id }, playable: { !$0.missing })
        queue = Array(order.prefix(count))
        invalidatePreload()
    }

    func clearQueue() {
        queue = []
        invalidatePreload()
    }

    /// Keeps each album together, with its songs by disc and then track number. `ascending` turns the order of the albums around,
    /// never the songs inside them. Songs with no track number come last in their album, by file name.
    fileprivate func sortByTrackNumber(ascending: Bool) {
        struct Entry {
            let track: MusicTrack
            let folder: String       // keeps apart two albums that share a name, such as "Greatest Hits"
            let file: String
        }
        let entries = tracks.map { (t: MusicTrack) -> Entry in
            Entry(track: t, folder: t.url.deletingLastPathComponent().path, file: t.url.lastPathComponent)
        }
        let sorted = entries.sorted { (a: Entry, b: Entry) -> Bool in
            var order = a.track.album.localizedStandardCompare(b.track.album)
            if order == .orderedSame { order = a.folder.localizedStandardCompare(b.folder) }
            if order != .orderedSame { return (order == .orderedAscending) == ascending }
            let p = max(1, a.track.disc), q = max(1, b.track.disc)
            if p != q { return p < q }
            let x = a.track.number > 0 ? a.track.number : Int.max
            let y = b.track.number > 0 ? b.track.number : Int.max
            if x != y { return x < y }
            return a.file.localizedStandardCompare(b.file) == .orderedAscending
        }
        tracks = sorted.map { $0.track }
        invalidatePreload()
    }

    func sort(by key: MusicSortKey, ascending: Bool) {
        if key == .trackNumber { sortByTrackNumber(ascending: ascending); return }
        func text(_ t: MusicTrack) -> String {
            switch key {
            case .title: return t.title
            case .artist: return t.artist
            case .album: return t.album
            case .fileName: return t.url.lastPathComponent
            case .format: return t.format
            case .trackNumber, .duration, .rating, .plays: return ""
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
        // The sort text or number of each song is worked out once, not again at every comparison.
        let keyed = tracks.map { (track: $0, text: numeric ? "" : text($0), number: numeric ? number($0) : 0) }
        let ordered = keyed.sorted { a, b in
            if numeric { return ascending ? a.number < b.number : b.number < a.number }
            let result = a.text.localizedStandardCompare(b.text)
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
        tracks = ordered.map { $0.track }
        invalidatePreload()
    }

    func shuffleOrder() {
        guard !stopped(libraryLocked) else { return }
        tracks = tracks.shuffled()
        invalidatePreload()
    }

    func removeDuplicates() {
        guard !stopped(libraryLocked) else { return }
        var seen = Set<String>()
        tracks = tracks.filter { track in
            if track.id == nowPlaying?.id { seen.insert(track.url.path); return true }
            return seen.insert(track.url.path).inserted
        }
    }

    /// Finds songs that look like copies of each other, matching on title + artist (case ignored) and
    /// a duration within 2 seconds. Skips songs with blank title or artist so near-empty tags don't flood
    /// the list. Returns groups sorted by title. Each group has two or more tracks.
    func findDuplicates() -> [DuplicateGroup] {
        var buckets: [String: [MusicTrack]] = [:]
        for t in tracks where !t.temporary {
            let title = t.title.trimmingCharacters(in: .whitespaces).lowercased()
            let artist = t.artist.trimmingCharacters(in: .whitespaces).lowercased()
            guard !title.isEmpty, !artist.isEmpty else { continue }
            let roundedDuration = Int((t.duration / 2).rounded()) * 2   // nearest 2 seconds
            let key = "\(title)|\(artist)|\(roundedDuration)"
            buckets[key, default: []].append(t)
        }
        var groups: [DuplicateGroup] = []
        for (_, bucketTracks) in buckets where bucketTracks.count > 1 {
            // Group by distinct file path so the same file added twice isn't treated as "many" dupes.
            var byPath: [String: MusicTrack] = [:]
            for t in bucketTracks { byPath[t.url.path] = t }
            let distinct = Array(byPath.values)
            guard distinct.count > 1 else { continue }
            let first = distinct[0]
            groups.append(DuplicateGroup(title: first.title, artist: first.artist, tracks: distinct))
        }
        return groups.sorted {
            if $0.title.localizedStandardCompare($1.title) != .orderedSame {
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            return $0.artist.localizedStandardCompare($1.artist) == .orderedAscending
        }
    }

    /// Tidy > Remove missing files. Looks in the background, shows what it found by drive, and asks. Songs on a drive
    /// that isn't connected aren't missing, only out of reach, so they are never taken out along with the rest.
    func removeMissing() {
        guard !stopped(libraryLocked), !checkingMissing, let list = activePlaylistID else { return }
        let songs = tracks.filter { !$0.temporary }.map { MissingFiles.Song(id: $0.id, path: $0.url.path) }
        guard !songs.isEmpty else { return }
        checkingMissing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let places = MissingFiles.look(for: songs)
            DispatchQueue.main.async {
                let player = MusicPlayer.shared
                player.checkingMissing = false
                guard player.activePlaylistID == list, !player.libraryLocked else { return }
                player.askAboutMissing(places, in: list)
            }
        }
    }

    private func askAboutMissing(_ places: [MissingFiles.Place], in list: UUID) {
        let gone = places.filter { $0.connected }
        let away = places.filter { !$0.connected }
        let alert = NSAlert()
        if places.isEmpty {
            alert.messageText = "No files are missing"
            alert.informativeText = "Every song in this playlist was found."
            alert.runModal()
            return
        }
        alert.alertStyle = .warning
        if gone.isEmpty {
            // Only out of reach. Keeping them is the button that Return presses.
            alert.messageText = away.count == 1 ? "\(away[0].drive) isn't connected" : "\(away.count) drives aren't connected"
            alert.informativeText = MissingFiles.list(away)
                + "\n\nThese songs aren't missing. Connect the drive and they'll play again. Only take them out if you no longer use the drive."
            alert.addButton(withTitle: "Keep Them")
            alert.addButton(withTitle: "Take Them Out")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            takeOutMissing(away, in: list)
        } else {
            let n = gone.reduce(0) { $0 + $1.songs.count }
            alert.messageText = "Take \(n) missing song\(n == 1 ? "" : "s") out of this playlist?"
            var text = MissingFiles.list(gone)
                + "\n\nThe files weren't found. If you moved or renamed a music folder, cancel and add the folder again instead."
            if !away.isEmpty {
                text += "\n\nThese stay, because the drive isn't connected:\n" + MissingFiles.list(away)
            }
            alert.informativeText = text
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Take \(n) Out")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            takeOutMissing(gone, in: list)
        }
    }

    /// Looks once more, as a drive may have come or gone while the question was open, then takes out what is still missing.
    private func takeOutMissing(_ places: [MissingFiles.Place], in list: UUID) {
        checkingMissing = true
        let songs = places.flatMap { $0.songs }
        let agreed = Dictionary(places.map { ($0.drive, $0.connected) }, uniquingKeysWith: { old, _ in old })
        DispatchQueue.global(qos: .userInitiated).async {
            let still = MissingFiles.look(for: songs).filter { agreed[$0.drive] == $0.connected }
            DispatchQueue.main.async {
                let player = MusicPlayer.shared
                player.checkingMissing = false
                guard player.activePlaylistID == list else { return }
                player.remove(Set(still.flatMap { $0.songs.map { $0.id } }))
            }
        }
    }

    func clearAll() {
        guard !stopped(libraryLocked) else { return }
        stopPlayback()
        decks[active].file = nil
        nowPlaying = nil
        duration = 0
        queue = []
        // Forget what was read from these files too, so adding them again reads them afresh.
        let paths = tracks.map { $0.url.path }
        for path in paths {
            metaCache[path] = nil
            trimCache[path] = nil
        }
        MusicArtworkCache.shared.forget(paths: paths)
        tracks = []
        scheduleTagSave()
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
            let event = PlayEvent(path: t.url.path, title: t.title, artist: t.artist, date: Date())
            if recordsRewind { PlayLog.rewindLog.count(event.path, key: "mac", id: event.id, date: event.date) }
            history.insert(event, at: 0)
            if history.count > MusicHistory.limit { history.removeLast(history.count - MusicHistory.limit) }
            if !MusicLibraryFile.writesPaused && !MusicLibraryFile.unreadable {
                MusicLibraryFile.queue.async {
                    do { try PlayLog.add(event) } catch {
                        DispatchQueue.main.async { MusicPlayer.shared.errorText = "Your listening history couldn't be saved: \(error.localizedDescription)" }
                    }
                }
            }
        }
        scheduleSave()
    }

    func clearHistory() {
        history = []
        historyTicket += 1
        historyMoved = true
        PlayLog.rewindLog.discard()
        MusicLibraryFile.queue.async {
            PlayLog.clear()
            do { try PlayLog.rewindLog.clearOnQueue("mac") }
            catch { DispatchQueue.main.async { MusicPlayer.shared.errorText = "Couldn’t clear Rewind. Please try again." } }
        }
        scheduleSave()
    }

    /// Reads the history in the background, because a long one takes a moment. Songs played meanwhile stay at the top.
    private func openHistory(with old: [PlayEvent]) {
        history = old
        historyMoved = false
        historyTicket += 1
        let ticket = historyTicket
        MusicLibraryFile.queue.async { [weak self] in
            let (events, moved) = PlayLog.open(with: old, limit: MusicHistory.limit)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.historyTicket == ticket else { return }
                let known = Set(events.map(\.id))
                let all = self.history.filter { !known.contains($0.id) } + events
                self.history = Array(all.prefix(MusicHistory.limit))
                self.historyMoved = moved
                if moved && !old.isEmpty { self.scheduleSave() }
            }
        }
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
        if duration > 600, positions.updateValue(clock.position, forKey: t.url.path) == nil { placesRevision += 1 }
        scheduleSave()
    }

    // MARK: Continue listening

    func unfinished() -> [UnfinishedSong] {
        var places = positions
        // Where it is now, not where it was at the last save.
        if let t = nowPlaying, places[t.url.path] != nil { places[t.url.path] = clock.position }
        return UnfinishedSong.list(tracks, at: places) { stats[$0.url.path]?.lastPlayed }
    }

    func forgetPlace(_ t: MusicTrack) {
        guard nowPlaying?.id != t.id, positions.removeValue(forKey: t.url.path) != nil else { return }
        placesRevision += 1
        scheduleSave()
    }

    // MARK: Opening the Library from the Player

    /// Says so instead when the song isn't in the open playlist, because the Library shows only that.
    func showInLibrary(_ place: LibraryPlace) {
        let found: Bool
        switch place {
        case .artist(let name): found = tracks.contains { ArtistName.key($0.artist) == ArtistName.key(name) }
        case .album(let name): found = tracks.contains { $0.album == name }
        }
        if found { openInLibrary = place } else { errorText = "That isn't in the playlist you have open." }
    }

    // MARK: Several albums at once

    /// Adds these songs, in this order, to a playlist that isn't open. Ones it already has aren't added again.
    func put(_ ids: [UUID], inPlaylist id: UUID) -> Bool {
        guard !stopped(libraryLocked), !libraryHidden, id != activePlaylistID, playlists.contains(where: { $0.id == id }) else { return false }
        addPaths(Self.pick(ids, from: tracks) { $0.id }.filter { !$0.temporary }.map(\.url.path), toPlaylist: id)
        return true
    }

    /// Makes a playlist of these songs without opening it. Returns its name.
    func newPlaylist(named name: String, songs ids: [UUID], timed: Bool = false) -> String? {
        guard !stopped(libraryLocked), !libraryHidden else { return nil }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        let paths = Self.pick(ids, from: tracks) { $0.id }.filter { !$0.temporary }.map(\.url.path).filter { seen.insert($0).inserted }
        let list = PlaylistData(name: clean.isEmpty ? "Playlist \(playlists.count + 1)" : clean, paths: paths, timed: timed ? true : nil)
        playlists.append(list)
        scheduleSave()
        return list.name
    }

    // MARK: Several playlists

    func newPlaylist(named name: String) {
        guard !stopped(libraryLocked) else { return }
        guard !libraryHidden else { return }
        syncActivePaths()
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = PlaylistData(name: clean.isEmpty ? "Playlist \(playlists.count + 1)" : clean, paths: [])
        playlists.append(list)
        selectPlaylist(list.id)
    }

    /// Keeps a copy of the playlist you are looking at, under a new name.
    func duplicateActivePlaylist(named name: String) {
        guard !stopped(libraryLocked) else { return }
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
        guard !stopped(libraryLocked) else { return }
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
        guard !clean.isEmpty, !stopped(libraryLocked), let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[i].name = clean
        scheduleSave()
    }

    func deletePlaylist(_ id: UUID) {
        guard playlists.count > 1, !stopped(libraryLocked), let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        let wasActive = id == activePlaylistID
        playlists.remove(at: i)
        if wasActive, let first = playlists.first {
            activePlaylistID = nil
            selectPlaylist(first.id)
        }
        scheduleSave()
    }

    /// Every save of a playlist's songs goes through here, so while the library is locked no playlist can be saved differently
    /// whatever happens on screen.
    fileprivate func syncActivePaths() {
        guard !libraryLocked else { return }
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
        if playlists.first(where: { $0.id == id })?.timed == true, tracks.contains(where: { !$0.missing }) {
            playTimed(tracks.filter { !$0.missing }.map(\.id))
        } else if let first = tracks.first(where: { !$0.missing }) {
            play(first.id)
        } else {
            errorText = "None of the songs in this playlist can be found. Is the music folder available?"
        }
    }

    func copyTracks(_ ids: Set<UUID>, toPlaylist id: UUID) {
        guard !stopped(libraryLocked) else { return }
        let paths = tracks.filter { ids.contains($0.id) && !$0.temporary }.map { $0.url.path }
        addPaths(paths, toPlaylist: id)
    }

    fileprivate func addPaths(_ paths: [String], toPlaylist id: UUID?) {
        guard !paths.isEmpty else { return }
        if id == nil || id == activePlaylistID || !playlists.contains(where: { $0.id == id }) {
            add(paths.map { URL(fileURLWithPath: $0) }, autoplay: false)
        } else if let i = playlists.firstIndex(where: { $0.id == id }) {
            guard !stopped(libraryLocked) else { return }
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
        refreshChangedTags(list)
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

    enum PlaylistFormat {
        case m3u, pls
        var ext: String { self == .pls ? "pls" : "m3u" }
    }

    func savePlaylistFile(format: PlaylistFormat = .m3u) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.ext) ?? .plainText]
        let name = playlists.first(where: { $0.id == activePlaylistID })?.name ?? "Mizzle playlist"
        panel.nameFieldStringValue = "\(name).\(format.ext)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let songs = tracks.filter { !$0.temporary }
        let text = format == .pls ? plsText(for: songs) : m3uText(for: songs)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorText = "Could not save the playlist."
        }
    }

    /// Builds an Extended M3U playlist: the common format, with title and length comment lines.
    fileprivate func m3uText(for songs: [MusicTrack]) -> String {
        var lines = ["#EXTM3U"]
        for t in songs {
            let label = t.artist.isEmpty ? t.title : "\(t.artist) - \(t.title)"
            lines.append("#EXTINF:\(t.duration.isFinite ? Int(max(0, t.duration)) : 0),\(label)")
            lines.append(t.url.path)
        }
        return lines.joined(separator: "\n")
    }

    /// Builds a PLS playlist (Winamp-style). Older but still accepted by most players.
    fileprivate func plsText(for songs: [MusicTrack]) -> String {
        var lines = ["[playlist]"]
        for (i, t) in songs.enumerated() {
            let n = i + 1
            let label = t.artist.isEmpty ? t.title : "\(t.artist) - \(t.title)"
            lines.append("File\(n)=\(t.url.path)")
            lines.append("Title\(n)=\(label)")
            lines.append("Length\(n)=\(t.duration.isFinite ? Int(max(0, t.duration)) : -1)")
        }
        lines.append("NumberOfEntries=\(songs.count)")
        lines.append("Version=2")
        return lines.joined(separator: "\n")
    }

    func openPlaylistFile() {
        guard !stopped(libraryLocked) else { return }
        guard !libraryHidden else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u") ?? .plainText,
                                     UTType(filenameExtension: "m3u8") ?? .plainText,
                                     UTType(filenameExtension: "pls") ?? .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let base = url.deletingLastPathComponent()
        let urls = url.pathExtension.lowercased() == "pls"
            ? parsePLS(text, relativeTo: base)
            : parseM3U(text, relativeTo: base)
        add(urls)
    }

    fileprivate func parseM3U(_ text: String, relativeTo base: URL) -> [URL] {
        var urls: [URL] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            urls.append(line.hasPrefix("/") ? URL(fileURLWithPath: line) : base.appendingPathComponent(line))
        }
        return urls
    }

    fileprivate func parsePLS(_ text: String, relativeTo base: URL) -> [URL] {
        var urls: [URL] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix("file"), let equals = line.firstIndex(of: "=") else { continue }
            let value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { continue }
            urls.append(value.hasPrefix("/") ? URL(fileURLWithPath: value) : base.appendingPathComponent(value))
        }
        return urls
    }

    // MARK: Watched folders

    func addWatchedFolder() {
        guard !stopped(libraryLocked) else { return }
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
            guard let self, !self.libraryLocked, !self.watched.contains(where: { $0.path == folder.path }) else { return }
            self.watched.append(WatchedFolder(path: folder.path, playlistID: playlistID, seen: files.map(\.path)))
            self.addPaths(files.map(\.path), toPlaylist: playlistID)
            self.startWatching()
        }
    }

    func stopWatching(_ path: String) {
        guard !stopped(libraryLocked) else { return }
        watched.removeAll { $0.path == path }
    }

    fileprivate func startWatching() {
        watchTimer?.invalidate()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in self?.scanWatched() }
    }

    /// Does nothing while the library is locked or a party is on; new songs are found and added afterwards.
    func scanWatched() {
        guard !libraryHidden, !libraryLocked, !PartyMode.shared.isOn, !watched.isEmpty else { return }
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
                guard !player.libraryLocked, !PartyMode.shared.isOn else { return }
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
        finishRewindInterval()
        if reservedOutput != nil {
            stopForExclusiveChange()
            releaseExclusive("Exclusive access off.")
        }
        saveWork?.cancel()
        writeLibrary()
        tagSaveWork?.cancel()
        writeTagCache()
        MusicLibraryFile.flush()
        // The last save failed and the window is going, so say it here.
        if let problem = MusicLibraryFile.queue.sync(execute: { MusicLibraryFile.saveProblem }) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Your latest changes weren't saved"
            alert.informativeText = MusicLibraryFile.saveMessage(problem)
            alert.runModal()
        }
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
        lib.listeningExtras = listeningExtras
        lib.watched = watched
        lib.scanRoots = scanRoots.isEmpty ? nil : scanRoots
        lib.eqMemory = eqMemory
        lib.customPresets = customPresets
        lib.edits = edits.isEmpty ? nil : edits
        lib.history = historyMoved || history.isEmpty ? nil : Array(history.prefix(1000))
        let encrypted = inVault
        let key = libraryKey
        if encrypted && key == nil { return }
        if MusicLibraryFile.writesPaused || MusicLibraryFile.unreadable { return }
        let snapshot = lib
        // Encoding, sealing and writing happen in the background, so a big library never stalls the player.
        MusicLibraryFile.queue.async {
            let json: Data
            do { json = try JSONEncoder().encode(snapshot) } catch {
                MusicLibraryFile.saved(problem: error.localizedDescription)
                return
            }
            let fm = FileManager.default
            let d = UserDefaults.standard
            if encrypted {
                guard let key, let sealed = try? AES.GCM.seal(json, using: key), let blob = sealed.combined else { return }
                guard (try? blob.write(to: MusicLibraryFile.encryptedURL, options: .atomic)) != nil else { return }
                try? fm.removeItem(at: MusicLibraryFile.plainURL)
            } else {
                do { try json.write(to: MusicLibraryFile.plainURL, options: .atomic) } catch {
                    MusicLibraryFile.saved(problem: error.localizedDescription)
                    return
                }
                MusicLibraryFile.saved(problem: nil)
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
        } else {
            switch MusicLibraryFile.read(MusicLibraryFile.plainURL) {
            case .library(let found):
                lib = found
                MusicLibraryFile.unreadable = false
            case .unreadable:
                // Nothing is saved from here on, until the person has chosen what to do (askAboutUnreadableLibrary).
                MusicLibraryFile.unreadable = true
            case .nothing:
                MusicLibraryFile.unreadable = false
                if let json = d.data(forKey: "musicLibrary"),
                   let decoded = try? JSONDecoder().decode(MusicLibraryData.self, from: json) {
                    lib = decoded
                } else {
                    // The earlier version kept one playlist as a plain list of paths.
                    let paths = d.stringArray(forKey: "musicPlaylist") ?? []
                    if !paths.isEmpty {
                        lib.playlists = [PlaylistData(name: "Main", paths: paths)]
                        lib.currentPath = d.string(forKey: "musicCurrentPath")
                    }
                }
            }
        }
        applyLibrary(lib)
    }

    /// Asks what to do when the library file is there but can't be read. Called once the window is up; it keeps asking
    /// until the library opens, a new one is started, or the app quits.
    func askAboutUnreadableLibrary() {
        while MusicLibraryFile.unreadable {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Mizzle Audio couldn't read your library"
            alert.informativeText = "Your music files are fine, and nothing has been changed.\n\nThe file is \u{201C}Music Library.json\u{201D}. If you have a copy of it, choose Show in Finder, put the copy in its place, then Try Again.\n\nStart Fresh keeps the damaged file under a new name and opens an empty library."
            alert.addButton(withTitle: "Try Again")
            alert.addButton(withTitle: "Show in Finder")
            alert.addButton(withTitle: "Start Fresh")
            alert.addButton(withTitle: "Quit")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                restoreLibrary()
            case .alertSecondButtonReturn:
                NSWorkspace.shared.activateFileViewerSelecting([MusicLibraryFile.plainURL])
            case .alertThirdButtonReturn:
                do {
                    // If the file has gone or been mended in the meantime, simply read again.
                    if case .unreadable = MusicLibraryFile.read(MusicLibraryFile.plainURL) {
                        try MusicLibraryFile.setAside(MusicLibraryFile.plainURL)
                    }
                    restoreLibrary()
                    if !MusicLibraryFile.unreadable, tracks.isEmpty {
                        unlockLibrary()                 // an empty library is no use while it is locked
                        scheduleSave()
                    }
                } catch {
                    let failed = NSAlert()
                    failed.alertStyle = .warning
                    failed.messageText = "The damaged file couldn't be renamed"
                    failed.informativeText = error.localizedDescription + "\n\nNothing has been changed."
                    failed.runModal()
                }
            default:
                NSApp.terminate(nil)
                return
            }
        }
    }

    fileprivate func applyLibrary(_ lib: MusicLibraryData) {
        stats = lib.stats
        positions = lib.positions
        listeningExtras = lib.listeningExtras ?? ListeningExtras()
        eqMemory = lib.eqMemory
        customPresets = lib.customPresets
        edits = lib.edits ?? [:]
        openHistory(with: lib.history ?? [])
        watched = lib.watched
        scanRoots = lib.scanRoots ?? []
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
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? (directMode ? 1 : rate) : 0.0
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
        guard !PartyMode.shared.isOn else { return }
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
        guard !PartyMode.shared.isOn else { return }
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

func musicTime(_ t: Double) -> String {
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
    @ViewState private var query = ""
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
    @ViewState private var tab = 0
    @ViewState private var showGoTo = false
    @ViewState private var showParty = false
    @AppStorage("musicShowLyricsTab") private var showLyricsTab = false
    @AppStorage(MusicHistory.enabledKey) private var historyOn = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $tab) {
                    Text("Player").tag(0)
                    Text("Library").tag(1)
                    if showLyricsTab { Text("Lyrics").tag(2) }
                    Text("Equalizer").tag(3)
                    Text("Visuals").tag(5)
                    if historyOn { Text("History").tag(6) }
                    Text("Alarms").tag(7)
                    Text("Options").tag(4)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button("Mini player") { MiniPlayerController.shared.toggle() }
                    .help("Show or hide the small always-on-top player (\(QuickMiniHotKey.label))")
                Button { showParty = true } label: { Image(systemName: "party.popper") }
                    .help("Party mode: album covers in full screen, locked with a password")
                    .disabled(player.directMode || player.tracks.isEmpty || player.libraryHidden || player.privacyMasked)
                    .sheet(isPresented: $showParty) { PartyStartView { showParty = false } }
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
                case 3: MusicEqualizerView(player: player).disabled(player.directMode)
                case 5: MusicVisualsView(player: player)
                case 7: MusicAlarmsView(player: player)
                default: MusicOptionsView(player: player)
                }
            }
        }
        .frame(minWidth: 600, minHeight: 480)
        .onChange(of: player.openInLibrary) { place in if place != nil { tab = 1 } }
        .tint(player.chosenAccent)
        .background {
            if player.tintBackground, player.customAccent != nil {
                player.chosenAccent.opacity(0.14).ignoresSafeArea()
            }
            shortcuts
        }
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
                .keyboardShortcut(.upArrow, modifiers: [.option, .command]).disabled(player.directMode)
            Button("Volume down") { player.volume = max(0, player.volume - 0.05) }
                .keyboardShortcut(.downArrow, modifiers: [.option, .command]).disabled(player.directMode)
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
    @ViewState private var note: String?
    @ViewState private var confirmClear = false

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
                    Text(player.history.count == 1 ? "1 play, newest first" : "\(player.history.count.formatted()) plays, newest first")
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
                Text("Removes listening history and all Rewind years. Play counts and ratings are kept.")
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
        if MusicPlayer.shared.directMode {
            lastProblem = "Alarm skipped while direct PCM mode is enabled."
            return
        }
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
        if directMode { return "Music alarms are disabled during direct PCM playback." }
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
        // An alarm that can't be heard is no use.
        muted = false
        if volume < 0.1 { volume = 0.3 }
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
    @ViewState private var editing: MusicAlarm?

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
    @ViewState var alarm: MusicAlarm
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
        case .auto: return Color.mizzle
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
        let color = tint ?? Color.mizzle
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
    @ViewState private var scrubbing = false
    @ViewState private var scrubValue = 0.0

    private func bookmarkTools(_ track: MusicTrack) -> some View {
        let path = track.url.path
        return BookmarkTools(title: track.title, marks: player.listeningExtras.marks(for: path),
            duration: player.duration, position: { clock.position }, save: { mark, remove in
                guard player.nowPlaying?.url.path == path else { return false }
                var updated = player.listeningExtras
                if remove { updated.remove(mark, for: path) } else { updated.save(mark, for: path) }
                return player.storeExtras(updated)
            }, jump: { mark in
                guard player.nowPlaying?.url.path == path, !player.libraryHidden, !player.privacyMasked,
                      mark.fits(player.duration) else { return false }
                player.clearLoop()
                player.seek(to: mark.seconds)
                return true
            }).id(path)
    }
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
                                         with: .color(played ? Color.mizzle : Color.secondary.opacity(0.32)))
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
                if let t = player.nowPlaying, !t.temporary, !player.libraryHidden, !player.privacyMasked {
                    bookmarkTools(t)
                    Spacer()
                }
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
    @ViewState private var facts: [(title: String, value: String)] = []
    @ViewState private var loaded = false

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

/// The folder a song is in, written the way you would follow it: "Home \u{203A} Music \u{203A} Tycho", or starting with the drive's name.
enum MusicFolderName {
    static func shown(_ file: URL, home: String = NSHomeDirectory()) -> String {
        let folder = file.deletingLastPathComponent().path
        var parts = folder.split(separator: "/").map(String.init)
        let homeParts = home.split(separator: "/").map(String.init)
        if !homeParts.isEmpty && parts.starts(with: homeParts) {
            parts = ["Home"] + parts.dropFirst(homeParts.count)
        } else if parts.first == "Volumes" && parts.count > 1 {
            parts.removeFirst()
        } else {
            parts.insert("This Mac", at: 0)
        }
        return parts.joined(separator: " \u{203A} ")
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
        return Color.mizzle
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
        return Color.mizzle
    }
    @ViewState private var hintVisible = true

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

/// The AirPlay button on the player: where the music plays, and a way to find AirPlay speakers.
struct MusicOutputMenu: View {
    @ObservedObject var player: MusicPlayer
    var size: Double = 13

    var body: some View {
        Menu {
            if player.reservedOutput != nil {
                Text("Exclusive DAC access is on")
                Button("Turn Off Exclusive DAC Access") { player.changeExclusive(false) }
            } else {
                Picker("Play through", selection: Binding(get: { player.outputUID }, set: { player.setOutput($0) })) {
                    Text("Mac's own choice").tag("")
                    ForEach(player.outputDevices) { output in Text(output.name + " · " + output.transport).tag(output.id) }
                    if !player.outputUID.isEmpty && !player.outputDevices.contains(where: { $0.id == player.outputUID }) {
                        Text("Chosen device (not connected)").tag(player.outputUID)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Find AirPlay Speakers…") { player.findAirPlay() }
            }
        } label: {
            Image(systemName: "airplayaudio").font(.system(size: size))
                .foregroundStyle(player.wirelessOn ? Color.mizzle : Color.secondary)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)             // the borderless style ignores the size and colour above
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("AirPlay and output: " + player.activeOutputName)
        .accessibilityLabel("AirPlay and output")
        .onAppear { player.refreshOutputs() }
    }
}

/// How big the cover on the Player is: its own shape, as large as the window leaves room for beside the text.
enum CoverSize {
    static let tallest: CGFloat = 300, widest: CGFloat = 420, smallest: CGFloat = 200

    static func fitting(shape: CGFloat, pageWidth: CGFloat) -> CGSize {
        let shape = min(1.8, max(0.7, shape))             // anything longer or taller than this is cropped a little
        let room = pageWidth - 72                         // inside the margins
        let width = min(widest, max(smallest, min(room * 0.42, room - 302)))
        let height = min(tallest, width / shape)
        return CGSize(width: (height * shape).rounded(), height: height.rounded())
    }
}

struct MusicNowPlayingView: View {
    @ObservedObject var player: MusicPlayer
    @AppStorage("musicTintFromArt") private var tintFromArt = true
    /// The size of the play and volume buttons, chosen in Options.
    @AppStorage("musicPlayerButtonScale") private var buttonScale = 1.4
    @ViewState private var showQueue = true
    @AppStorage("musicShowAudioDetails") private var showTechnical = false     // off until it is asked for, then remembered

    /// Width over height of the last cover. Kept while the next song's cover loads, so the page doesn't jump about.
    @ViewState private var coverShape: CGFloat = 1

    private var accent: Color {
        tintFromArt ? player.nowTint.map { Color(nsColor: $0) } ?? Color.mizzle : Color.mizzle
    }

    var body: some View {
        GeometryReader { area in page(cover: CoverSize.fitting(shape: coverShape, pageWidth: area.size.width)) }
            .onAppear { noteShape(player.nowArtwork) }
            .onChange(of: player.nowArtwork) { image in noteShape(image) }
    }

    private func noteShape(_ image: NSImage?) {
        guard let size = image?.size, size.width > 0, size.height > 0 else { return }
        coverShape = size.width / size.height
    }

    private func page(cover: CGSize) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                HStack(alignment: .top, spacing: 22) {
                    artwork(cover)
                        .frame(width: cover.width, height: cover.height)
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("NOW PLAYING").font(.caption2.weight(.bold)).tracking(1.8).foregroundStyle(accent)
                            Text(player.currentName).font(.system(size: 25, weight: .bold, design: .rounded))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            if let t = player.nowPlaying, !player.privacyMasked {
                                if t.artist.isEmpty {
                                    Text("Unknown artist").font(.title3).foregroundStyle(.secondary).lineLimit(1)
                                } else {
                                    PlayerLink(t.artist, font: .title3, what: "Show everything by this artist") { player.showInLibrary(.artist(t.artist)) }
                                }
                                if !t.album.isEmpty {
                                    PlayerLink(t.album, font: .subheadline, what: "Show this album") { player.showInLibrary(.album(t.album)) }
                                }
                            }
                        }
                        if let t = player.nowPlaying, !player.privacyMasked {
                            HStack(spacing: 9) {
                                MusicStars(rating: t.rating) { n in player.setRating(n, for: [t.id]) }
                                if t.plays > 0 { Text("\(t.plays) play\(t.plays == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary) }
                            }
                            MusicAudioInfoView(track: t)
                        } else if player.nowPlaying == nil {
                            Text("Choose a song from your library to begin.").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        transport
                        volumeRow
                    }
                    .frame(maxWidth: .infinity, minHeight: cover.height, alignment: .leading)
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
                            MusicMidnightButton(player: player).controlSize(.small).disabled(player.directMode)
                            Text("\(player.directMode ? 1.0 : player.rate, specifier: "%.2g")×").font(.caption.monospaced()).foregroundStyle(.secondary)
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
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top) {
                            Label { Text("Source file") } icon: { Image(systemName: "music.note").frame(width: 16) }.fixedSize()
                            Spacer(minLength: 12)
                            Text(t.url.lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                                .textSelection(.enabled).help(t.url.lastPathComponent)
                        }
                        // A song from an attachment plays from a private temporary copy, so its place means nothing.
                        if !t.temporary {
                            HStack(alignment: .top) {
                                Label { Text("Location") } icon: { Image(systemName: "folder").frame(width: 16) }.fixedSize()
                                Spacer(minLength: 12)
                                Text(MusicFolderName.shown(t.url)).lineLimit(3).truncationMode(.middle)
                                    .multilineTextAlignment(.trailing).foregroundStyle(.secondary)
                                    .textSelection(.enabled).help(t.url.deletingLastPathComponent().path)
                                Button { NSWorkspace.shared.activateFileViewerSelecting([t.url]) } label: {
                                    Image(systemName: "magnifyingglass.circle")
                                }
                                .buttonStyle(.borderless)
                                .help("Show in Finder")
                            }
                        }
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

    private func artwork(_ size: CGSize) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16).fill(LinearGradient(colors: [accent.opacity(0.35), Color.black.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
            TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !player.isPlaying)) { context in
                let phase = context.date.timeIntervalSinceReferenceDate
                Group {
                    if let image = player.nowArtwork, !player.privacyMasked {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: player.isPlaying ? "waveform" : "music.note")
                            .font(.system(size: 72, weight: .light)).foregroundStyle(.white.opacity(0.8))
                    }
                }
                .frame(width: size.width - 10, height: size.height - 10)      // so a wide picture can't spill over the text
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

    /// At the size chosen in Options, or the largest that fits a narrow window.
    private var transport: some View {
        ViewThatFits(in: .horizontal) {
            transportButtons(buttonScale)
            if buttonScale > 1.4 { transportButtons(1.4) }
            transportButtons(1)
        }
    }

    private func transportButtons(_ scale: Double) -> some View {
        let small = Font.system(size: 13 * scale), medium = Font.system(size: 17 * scale)
        return HStack(spacing: 18 * scale) {
            PickButtons(player: player, font: small)
            Button { player.shuffle.toggle() } label: { Image(systemName: "shuffle").font(small).foregroundStyle(player.shuffle ? accent : Color.secondary) }.help("Shuffle")
            Button { player.previous() } label: { Image(systemName: "backward.fill").font(medium) }
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 48 * scale)).symbolRenderingMode(.hierarchical).foregroundStyle(accent)
            }
            .keyboardShortcut(.space, modifiers: [])
            Button { player.next() } label: { Image(systemName: "forward.fill").font(medium) }
            Button { player.repeatAll.toggle() } label: { Image(systemName: "repeat").font(small).foregroundStyle(player.repeatAll ? accent : Color.secondary) }.help("Repeat playlist")
        }
        .buttonStyle(.borderless)
        .disabled(player.tracks.isEmpty && player.nowPlaying == nil)
        .fixedSize()
    }

    private var volumeRow: some View {
        HStack(spacing: 8 * buttonScale) {
            Button { player.muted.toggle() } label: {
                Image(systemName: player.muted ? "speaker.slash.fill" : "speaker.fill")
                    .font(.system(size: 13 * buttonScale)).foregroundStyle(player.muted ? .red : .secondary)
            }.buttonStyle(.borderless)
            if player.directMode {
                VStack(alignment: .leading, spacing: 1) {
                    Text(player.directRouteLabel).font(.caption.weight(.medium))
                    Text("Use hardware volume").font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Slider(value: $player.volume, in: 0...1).disabled(player.muted)
                    .controlSize(buttonScale > 1.4 ? .large : buttonScale > 1 ? .regular : .small)
            }
            Image(systemName: "speaker.wave.3.fill").font(.system(size: 13 * buttonScale)).foregroundStyle(.secondary)
            MusicOutputMenu(player: player, size: 13 * buttonScale).padding(.leading, 6)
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
                        Button { player.playQueued(track.id) } label: {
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
            } label: { Label("Speed", systemImage: "speedometer") }.disabled(player.directMode)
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
    var onPlay: (() -> Void)? = nil
    var onPlayNext: (() -> Void)? = nil

    private var playButton: some View {
        Button { onPlay?() } label: {
            ZStack {
                (isCurrent ? Color.mizzle : Color.secondary).opacity(isCurrent ? 0.25 : 0.15)
                Image(systemName: isCurrent && isPlaying ? "pause.fill" : "play.fill")
                    .font(.caption)
                    .foregroundStyle(isCurrent ? Color.mizzle : Color.secondary)
            }
            .frame(width: 24, height: 24)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isCurrent && isPlaying ? "Pause" : "Play this song")
        .accessibilityLabel(isCurrent && isPlaying ? "Pause" : "Play \(track.title)")
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(track.number > 0 ? "\(track.number)" : "")
                .monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
                .frame(width: 26, alignment: .trailing)
            if onPlay != nil && !track.missing { playButton } else { ZStack {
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
            .clipShape(RoundedRectangle(cornerRadius: 4)) }
            Text(track.title).lineLimit(1).truncationMode(.tail)
                .strikethrough(track.missing)
                .foregroundStyle(isCurrent ? Color.mizzle : Color.primary)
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
    case genre(String)           // "" for songs with no genre
    case mostPlayed, neverPlayed, recentlyAdded, recentlyPlayed, topRated
    case unfinished

    var title: String {
        switch self {
        case .all: return "All songs"
        case .artist(let n): return n.isEmpty ? "Unknown artist" : "Artist \u{201C}\(n)\u{201D}"
        case .album(let n): return "Album \u{201C}\(n)\u{201D}"
        case .genre(let n): return n.isEmpty ? "No genre" : "Genre \u{201C}\(n)\u{201D}"
        case .mostPlayed: return "Most played"
        case .neverPlayed: return "Never played"
        case .recentlyAdded: return "Recently added"
        case .recentlyPlayed: return "Recently played"
        case .topRated: return "Top rated"
        case .unfinished: return "Continue listening"
        }
    }
}

/// The songs the tag editor was opened for.
struct TagEditRequest: Identifiable {
    let id = UUID()
    let tracks: [MusicTrack]
    /// Opened for a whole album, not for songs picked by hand: Save then asks first if they come from several folders.
    var wholeAlbum = false
}

/// Finds songs whose files can't be found, and whether that is because their drive isn't connected.
enum MissingFiles {
    struct Song {
        let id: UUID
        let path: String
    }

    struct Place {
        let drive: String
        let connected: Bool
        var songs: [Song]
    }

    static func look(for songs: [Song]) -> [Place] {
        sort(songs, exists: { FileManager.default.fileExists(atPath: $0) }, connected: isConnected)
    }

    /// A drive counts as connected only if it is really mounted: an unplugged one can leave an empty folder behind.
    static func isConnected(_ root: String) -> Bool {
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        if mounted.contains(where: { $0.path == root }) { return true }
        return URL(fileURLWithPath: root).resolvingSymlinksInPath().path == "/"      // the Mac's own disk
    }

    /// The external drive a file is on, such as "/Volumes/Music SSD"; nil for the Mac's own disk.
    static func driveRoot(_ path: String) -> String? {
        let parts = path.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: true)
        return parts.count > 1 && parts[0] == "Volumes" ? "/Volumes/\(parts[1])" : nil
    }

    static func sort(_ songs: [Song], exists: (String) -> Bool, connected: (String) -> Bool) -> [Place] {
        var byDrive: [String: [Song]] = [:]
        for song in songs where !exists(song.path) { byDrive[driveRoot(song.path) ?? "", default: []].append(song) }
        // The drives are looked at after the files, so one pulled out halfway through is seen to be gone.
        return byDrive.map { root, missing in
            Place(drive: root.isEmpty ? "This Mac" : String(root.dropFirst("/Volumes/".count)),
                  connected: root.isEmpty || connected(root), songs: missing)
        }
        .sorted { $0.songs.count > $1.songs.count }
    }

    static func list(_ places: [Place]) -> String {
        places.prefix(8).map { "\($0.drive): \($0.songs.count) song\($0.songs.count == 1 ? "" : "s")" }.joined(separator: "\n")
            + (places.count > 8 ? "\nand \(places.count - 8) more" : "")
    }
}

/// Which album folders some songs are in. Albums go by name, so two different ones called "Greatest Hits" share a tile;
/// this is how that shows before their tags are changed together.
enum AlbumFolders {
    struct Group: Equatable {
        let name: String         // "Queen / Greatest Hits"
        var songs: Int
    }

    /// The discs of one album count as one folder, whether they are "CD1" and "CD2" inside it or
    /// "Album CD1" and "Album CD2" side by side.
    static func groups(_ files: [URL]) -> [Group] {
        var order: [String] = []
        var found: [String: Group] = [:]
        for file in files {
            var folder = file.deletingLastPathComponent()
            var name = folder.lastPathComponent
            if name.range(of: "^(cd|dis[ck]|dvd)[ ._-]*[0-9]{1,2}([^0-9].*)?$", options: [.regularExpression, .caseInsensitive]) != nil {
                folder = folder.deletingLastPathComponent()
                name = folder.lastPathComponent
            }
            if let end = name.range(of: "[ ._-]*[ ._(\\[-](cd|dis[ck]|dvd)[ ._-]*[0-9]{1,2}[)\\]]?$", options: [.regularExpression, .caseInsensitive]),
               end.lowerBound > name.startIndex {
                name = String(name[..<end.lowerBound])
            }
            let parent = folder.deletingLastPathComponent()
            let key = (parent.path + "/" + name).lowercased()
            if found[key] == nil {
                order.append(key)
                let above = parent.lastPathComponent
                found[key] = Group(name: above.isEmpty || above == "/" ? name : "\(above) / \(name)", songs: 0)
            }
            found[key]?.songs += 1
        }
        return order.compactMap { found[$0] }.sorted { $0.songs > $1.songs }
    }

    /// The first few folders, one to a line.
    static func list(_ groups: [Group]) -> String {
        var lines = groups.prefix(8).map { "\($0.name): \($0.songs) song\($0.songs == 1 ? "" : "s")" }
        if groups.count > 8 { lines.append("and \(groups.count - 8) more folders") }
        return lines.joined(separator: "\n")
    }
}

/// Saves cover pictures as files. Used by both tag editors.
enum CoverExport {
    static func fileExtension(_ data: Data) -> String {
        let p = data.prefix(4)
        if p == Data([0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if p.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        return "jpg"
    }

    static func safeName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?*|\"<>")
        let out = String(s.unicodeScalars.filter { !bad.contains($0) }).trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? "cover" : out
    }

    /// Writes a new file and never replaces one: the Mac itself refuses if the name is taken, whatever its capitals,
    /// and then "Song (2)", "Song (3)" and so on are tried. Returns what went wrong, or nil.
    static func writeNew(_ data: Data, named base: String, ext: String, in folder: URL) -> String? {
        for n in 1...9999 {
            let path = folder.appendingPathComponent(n == 1 ? "\(base).\(ext)" : "\(base) (\(n)).\(ext)").path
            let file = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if file < 0 {
                if errno == EEXIST { continue }
                return String(cString: strerror(errno))
            }
            var problem: String?
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var done = 0
                while done < bytes.count, let start = bytes.baseAddress {
                    let wrote = write(file, start + done, bytes.count - done)
                    if wrote < 0 && errno == EINTR { continue }
                    if wrote <= 0 { problem = String(cString: strerror(errno)); return }
                    done += wrote
                }
            }
            if close(file) != 0 && problem == nil { problem = String(cString: strerror(errno)) }
            if problem != nil { unlink(path) }          // only the part-written file made just above
            return problem
        }
        return "too many files have that name"
    }

    /// Asks where, then saves one picture. The Mac asks before replacing a file.
    static func saveOne(_ data: Data, named name: String) {
        let panel = NSSavePanel()
        panel.title = "Save cover"
        panel.nameFieldStringValue = "\(safeName(name)).\(fileExtension(data))"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url, options: .atomic) } catch {
            tell("The cover wasn't saved", error.localizedDescription)
        }
    }

    /// Asks for a folder, then saves each song's own cover there, named after the song.
    static func saveMany(_ covers: [(song: String, data: Data)]) {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder to save the covers into"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        var failed: [String] = []
        for cover in covers {
            if let problem = writeNew(cover.data, named: safeName(cover.song), ext: fileExtension(cover.data), in: folder) {
                failed.append("\(cover.song): \(problem)")
            }
        }
        guard !failed.isEmpty else { return }
        var text = failed.prefix(8).joined(separator: "\n")
        if failed.count > 8 { text += "\nand \(failed.count - 8) more" }
        tell("\(failed.count) of \(covers.count) covers weren't saved", text)
    }

    private static func tell(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }
}

/// One text a bulk fix would change.
struct TagFixRow: Identifiable {
    let id: String
    let track: UUID
    let field: TagField
    let old: String
    let new: String
}

/// What the tag editor is showing and what has been changed so far.
final class TagEditModel: ObservableObject {
    let player: MusicPlayer
    let tracks: [MusicTrack]
    @Published private(set) var loading = true
    @Published private(set) var versions: [String] = []      // such as "MP3, ID3v2.3", with how many songs have it
    @Published private(set) var unreadable: [String] = []
    @Published private(set) var values: [TagField: String] = [:]
    @Published private(set) var mixed = Set<TagField>()      // fields that differ between the songs
    @Published private(set) var touched = Set<TagField>()    // fields you changed; only these are saved
    @Published var extras: [ExtraTag] = []
    @Published private(set) var cover: NSImage?
    @Published private(set) var coverData: Data?                   // the picture's original bytes, for Save cover
    @Published private(set) var coversDiffer = false
    @Published private(set) var coverByTrack: [UUID: Data] = [:]   // the picture bytes for each song (for batch save)
    @Published var numberSongs = false
    @Published var added: [SongTags.NewTag] = []
    @Published private(set) var saving: Int?                 // how many songs are done
    @Published private(set) var problems: [String] = []
    private var coverChange = SongTags.CoverChange.keep
    private var infos: [UUID: SongTags.Info] = [:]
    private var firstExtras: [ExtraTag] = []
    /// After a save that partly failed: what did get saved, so that trying again only writes the songs that need it.
    private var alreadySaved: [UUID: SongTags.Changes] = [:]
    private var retrying = false
    private var lastWrite = 0

    init(player: MusicPlayer, tracks: [MusicTrack]) {
        self.player = player
        self.tracks = tracks
    }

    var single: Bool { tracks.count == 1 }
    private var writable: [MusicTrack] { tracks.filter { infos[$0.id]?.writable == true } }
    var hasKeptEdits: Bool { tracks.contains { player.hasEdit($0) } }
    var keptInside: Int { tracks.filter { !SongTags.canWrite($0.url) }.count }

    /// Every field, or just the three that can be kept inside Mizzle when no file here can be written.
    var fields: [TagField] {
        let songs = writable
        if songs.isEmpty { return [.title, .artist, .album] }
        if songs.contains(where: { $0.url.pathExtension.lowercased() == "mp3" }) { return TagField.allCases }
        return TagField.allCases.filter { $0.mp4 != nil }
    }

    var canSave: Bool {
        if loading || saving != nil || player.libraryLocked { return false }
        if case .keep = coverChange {} else { return true }
        return !touched.isEmpty || numberSongs || !added.isEmpty || extras != firstExtras || (hasKeptEdits && !writable.isEmpty)
    }

    func load() {
        guard loading, infos.isEmpty else { return }
        let songs = tracks
        let keepCovers = songs.count <= 50
        DispatchQueue.global(qos: .userInitiated).async {
            SongTags.queue.sync {}          // if a save is still being written, wait, so these are the new tags
            var found: [UUID: SongTags.Info] = [:]
            var failed: [String] = []
            for t in songs {
                if SongTags.canWrite(t.url) {
                    do {
                        var info = try SongTags.read(t.url)
                        if !keepCovers { info.cover = nil }
                        found[t.id] = info
                        continue
                    } catch let e as FixError {
                        failed.append("\(t.url.lastPathComponent): \(e.message)")
                    } catch {
                        failed.append("\(t.url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                var info = SongTags.Info()
                info.format = t.format
                info.version = "kept inside Mizzle"
                info.fields = [.title: t.title, .artist: t.artist, .album: t.album]
                found[t.id] = info
            }
            let infos = found
            let notRead = failed
            DispatchQueue.main.async { self.show(infos, notRead) }
        }
    }

    /// After everything was saved: forgets the changes and reads the files again, so Save has nothing left to do.
    func reload() {
        guard saving == nil else { return }
        infos = [:]
        unreadable = []
        problems = []
        values = [:]
        mixed = []
        touched = []
        extras = []
        added = []
        numberSongs = false
        cover = nil
        coverData = nil
        coverChange = .keep
        alreadySaved = [:]
        retrying = false
        loading = true
        load()
    }

    private func show(_ found: [UUID: SongTags.Info], _ failed: [String]) {
        infos = found
        unreadable = failed
        var counts: [String: Int] = [:]
        for info in found.values { counts["\(info.format), \(info.version)", default: 0] += 1 }
        versions = counts.sorted { $0.value > $1.value }.map { single ? $0.key : "\($0.value) \u{00D7} \($0.key)" }
        for field in TagField.allCases {
            let all = Set(tracks.map { current(field, $0) })
            if all.count == 1 { values[field] = all.first ?? "" } else { mixed.insert(field) }
        }
        if single, let first = tracks.first, let info = found[first.id] { extras = info.extras }
        firstExtras = extras
        let covers = Set(tracks.map { t -> Data? in player.edit(for: t)?.artwork ?? found[t.id]?.cover })
        coversDiffer = covers.count > 1
        if covers.count == 1, let data = covers.first ?? nil {
            cover = NSImage(data: data)
            coverData = data
        }
        var byTrack: [UUID: Data] = [:]
        for t in tracks {
            if let data = player.edit(for: t)?.artwork ?? found[t.id]?.cover { byTrack[t.id] = data }
        }
        coverByTrack = byTrack
        loading = false
    }

    /// What a bulk fix would change: the song, the field, the text now and the text after.
    func fixes(_ fix: TextFix, in field: TagField?, find: String, with new: String) -> [TagFixRow] {
        var wanted: [TagField] = [.title, .artist, .album]
        if let field = field { wanted = [field] }
        var rows: [TagFixRow] = []
        for t in tracks {
            for f in wanted {
                let old = current(f, t)
                if old.isEmpty { continue }
                let after = fix.apply(old, find: find, with: new)
                if after != old { rows.append(TagFixRow(id: "\(t.id) \(f.rawValue)", track: t.id, field: f, old: old, new: after)) }
            }
        }
        return rows
    }

    /// Whether a name is already used by a tag of this song.
    func hasTag(named name: String) -> Bool {
        let want = name.uppercased()
        return added.contains { $0.name.uppercased() == want }
            || extras.contains { $0.key.uppercased() == want || $0.key.uppercased() == "TXXX:" + want }
    }

    /// A field as it is now: what Mizzle keeps for the song if anything, otherwise what the file says.
    private func current(_ field: TagField, _ t: MusicTrack) -> String {
        if let kept = player.edit(for: t) {
            switch field {
            case .title: if let v = kept.title, !v.isEmpty { return v }
            case .artist: if let v = kept.artist { return v }
            case .album: if let v = kept.album { return v }
            default: break
            }
        }
        return infos[t.id]?.fields[field] ?? ""
    }

    func binding(_ field: TagField) -> Binding<String> {
        Binding(get: { self.values[field] ?? "" }, set: { new in
            if new != (self.values[field] ?? "") { self.change(field, new) }
        })
    }

    func change(_ field: TagField, _ text: String) {
        values[field] = text
        touched.insert(field)
    }

    func isDifferent(_ field: TagField) -> Bool { mixed.contains(field) && !touched.contains(field) }
    var coverIsUnchanged: Bool { if case .keep = coverChange { return true } else { return false } }

    func setCover(_ data: Data) {
        coverChange = .set(data)
        cover = NSImage(data: data)
        coverData = data
        coversDiffer = false
    }

    func removeCover() {
        coverChange = .remove
        cover = nil
        coverData = nil
        coversDiffer = false
    }

    /// Saves the changed fields, and what the file names say when a pattern is given. `done` runs if every song was saved.
    func save(pattern: NamePattern?, underscores: Bool, fixes: [TagFixRow] = [], done: @escaping () -> Void) {
        guard saving == nil, !loading else { return }
        guard !player.libraryLocked else { problems = [LibraryLock.message]; return }
        var jobs: [(track: MusicTrack, changes: SongTags.Changes)] = []
        problems = []
        if player.tagWriteCount != lastWrite {      // an undo or another editor has been at work since, so start afresh
            alreadySaved = [:]
            retrying = false
        }
        for (i, t) in tracks.enumerated() {
            var changes = SongTags.Changes()
            let canWrite = infos[t.id]?.writable == true
            // Anything kept only inside Mizzle goes into the file along with the new changes.
            if canWrite, let kept = player.edit(for: t) {
                for field in [TagField.title, .artist, .album] {
                    let value = current(field, t)
                    if value != (infos[t.id]?.fields[field] ?? "") { changes.fields[field] = value }
                }
                if let art = kept.artwork { changes.cover = .set(art) }
            }
            for field in touched { changes.fields[field] = (values[field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            if numberSongs && !single { changes.fields[.track] = String(i + 1) }
            if let pattern = pattern {
                for (field, value) in pattern.read(t.url, underscores: underscores) ?? [:] { changes.fields[field] = value }
            }
            for row in fixes where row.track == t.id { changes.fields[row.field] = row.new }
            if case .keep = coverChange {} else { changes.cover = coverChange }
            changes.added = added
            if single {
                for (old, new) in zip(firstExtras, extras) where old.value != new.value { changes.extras[new.key] = new.value }
            }
            if changes.isEmpty { continue }
            if let before = alreadySaved[t.id], before.sameEdit(as: changes) { continue }
            if canWrite { jobs.append((track: t, changes: changes)) } else { keepInside(t, changes) }
        }
        guard !jobs.isEmpty else { done(); return }
        saving = 0
        player.tagSaveStarted()
        lastWrite = player.tagWriteCount
        let work = jobs
        let retry = retrying
        let keepOld = jobs.count <= 500          // undo holds every old tag in memory, covers included
        SongTags.queue.async {
            var saved: [(track: MusicTrack, undo: SongTags.Changes)] = []
            var written: [UUID: SongTags.Changes] = [:]
            var failed: [String] = []
            for (i, job) in work.enumerated() {
                let name = job.track.url.lastPathComponent
                do {
                    let undo = try SongTags.write(job.track.url, job.changes, keepOld: keepOld)
                    saved.append((track: job.track, undo: undo))
                    written[job.track.id] = job.changes
                } catch let e as FixError {
                    failed.append("\(name): \(e.message)")
                } catch {
                    failed.append("\(name): \(error.localizedDescription)")
                }
                let count = i + 1
                DispatchQueue.main.async { self.saving = count }
            }
            let good = saved
            let goodChanges = written
            let bad = failed
            DispatchQueue.main.async {
                self.saving = nil
                self.problems = bad
                self.alreadySaved.merge(goodChanges) { $1 }
                self.retrying = !bad.isEmpty && (retry || !good.isEmpty)
                self.player.tagsSaved(good, retry: retry)
                if bad.isEmpty { done() }
            }
        }
    }

    /// For files whose tags can't be written: the title, artist, album and cover are remembered by Mizzle instead.
    private func keepInside(_ t: MusicTrack, _ changes: SongTags.Changes) {
        let title = changes.fields[.title] ?? current(.title, t)
        var art: Data?
        var clear = false
        switch changes.cover {
        case .keep: break
        case .set(let data): art = data
        case .remove: clear = true
        }
        player.editTags(for: t.id, title: title.isEmpty ? t.title : title,
                        artist: changes.fields[.artist] ?? current(.artist, t),
                        album: changes.fields[.album] ?? current(.album, t), artwork: art, clearArt: clear)
    }

    func useFileTags() {
        for t in tracks { player.revertTags(for: t.id) }
    }
}

/// Shows and changes the tags of one song or many, saving them into the files (MP3 and M4A). It can also fill
/// them in from the file names.
struct MusicInlineTagPanel: View {
    @ObservedObject var player: MusicPlayer
    let tracks: [MusicTrack]
    @StateObject private var model: TagEditModel

    init(player: MusicPlayer, tracks: [MusicTrack]) {
        self.player = player
        self.tracks = tracks
        self._model = StateObject(wrappedValue: TagEditModel(player: player, tracks: tracks))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading
            if tracks.isEmpty {
                Spacer()
                Text("Select a song to edit its tags.")
                    .foregroundStyle(.secondary).font(.callout)
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                Spacer()
            } else if model.loading {
                ProgressView("Reading tags\u{2026}")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                coverBlock.disabled(model.saving != nil)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.fields, id: \.self) { field in
                            compactRow(field)
                        }
                        .disabled(model.saving != nil)
                        if !model.unreadable.isEmpty {
                            Divider()
                            Text("Can't edit: \(model.unreadable.joined(separator: ", "))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                if !model.problems.isEmpty { failures }
                buttons
            }
        }
        .padding(12)
        .onAppear { if model.loading { model.load() } }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(tracks.isEmpty ? "Edit tag" : model.single ? "Edit tag" : "Edit \(tracks.count) songs")
                .font(.headline)
            if let name = tracks.first?.url.lastPathComponent {
                Text(model.single ? name : "Only changed fields are saved.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if !model.versions.isEmpty {
                Text(model.versions.joined(separator: ", "))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
        }
    }

    private var changeText: String {
        let n = model.touched.count
        if n == 0 { return model.coverIsUnchanged ? "No changes" : "Cover changed" }
        return "\(n) field\(n == 1 ? "" : "s") changed" + (model.coverIsUnchanged ? "" : ", and the cover")
    }

    /// Songs that couldn't be saved. The changes are kept, so Save can be pressed again.
    private var failures: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.problems.count == 1 ? "1 song wasn't saved. Your changes are still here, so you can try again."
                 : "\(model.problems.count) songs weren't saved. Your changes are still here, so you can try again.")
                .font(.caption.weight(.medium)).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(model.problems.joined(separator: "\n")).font(.caption2).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .frame(maxHeight: 60)
        }
    }

    private var coverBlock: some View {
        HStack(spacing: 10) {
            ZStack {
                Color.secondary.opacity(0.15)
                if let cover = model.cover {
                    Image(nsImage: cover).resizable().scaledToFill()
                } else if model.coversDiffer {
                    Text("Different").font(.caption2).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "music.note").foregroundStyle(.secondary)
                }
            }
            .frame(width: 70, height: 70)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Button("Choose\u{2026}") { chooseCover() }.controlSize(.small)
                Button("Save\u{2026}") { saveCover() }.controlSize(.small)
                    .disabled(model.coverData == nil && model.coverByTrack.isEmpty)
                Button("Remove") { model.removeCover() }.controlSize(.small)
            }
            Spacer()
        }
    }

    private func compactRow(_ field: TagField) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(field.rawValue)
                .font(.caption)
                .foregroundStyle(model.touched.contains(field) ? Color.mizzle : Color.secondary)
            TextField(model.isDifferent(field) ? "Different in each" : "", text: model.binding(field),
                      axis: field == .lyrics || field == .comment ? .vertical : .horizontal)
                .textFieldStyle(.roundedBorder)
                .lineLimit(field == .lyrics ? 1...4 : 1...2)
                .font(.callout)
        }
    }

    private var buttons: some View {
        HStack {
            if let n = model.saving {
                ProgressView(value: Double(n), total: Double(max(1, tracks.count))).frame(width: 90)
                Text("Saving\u{2026}").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(changeText)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(model.problems.isEmpty ? "Save" : "Try again") {
                model.save(pattern: nil, underscores: false) { [weak editor = model] in editor?.reload() }
            }
            .disabled(model.saving != nil || (model.touched.isEmpty && model.added.isEmpty && model.coverIsUnchanged))
            .keyboardShortcut(.defaultAction)
        }
    }

    private func chooseCover() {
        let panel = NSOpenPanel()
        panel.title = "Choose a cover picture"
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        model.setCover(data)
    }

    private func saveCover() {
        if (model.single || !model.coversDiffer), let data = model.coverData {
            let album = model.values[.album] ?? ""
            CoverExport.saveOne(data, named: album.isEmpty ? (tracks.first?.url.deletingPathExtension().lastPathComponent ?? "cover") : album)
            return
        }
        CoverExport.saveMany(tracks.compactMap { t in
            model.coverByTrack[t.id].map { (song: t.url.deletingPathExtension().lastPathComponent, data: $0) }
        })
    }
}

struct MusicDuplicatesView: View {
    @ObservedObject var player: MusicPlayer
    var close: () -> Void
    @ViewState private var groups: [DuplicateGroup] = []
    @ViewState private var toRemove: Set<UUID> = []
    @ViewState private var loading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Duplicates").font(.headline)
                Spacer()
                if !loading {
                    Text(groups.isEmpty ? "No duplicates found" : "\(groups.count) group\(groups.count == 1 ? "" : "s"), \(groups.reduce(0) { $0 + $1.tracks.count }) song\(groups.reduce(0) { $0 + $1.tracks.count } == 1 ? "" : "s")")
                        .foregroundStyle(.secondary).font(.subheadline)
                }
            }
            .padding(14)
            Divider()
            if loading {
                Spacer()
                ProgressView("Looking for duplicates\u{2026}")
                Spacer()
            } else if groups.isEmpty {
                Spacer()
                Text("No duplicates found.").foregroundStyle(.secondary)
                Spacer()
            } else {
                List {
                    ForEach(groups) { group in
                        Section {
                            ForEach(group.tracks) { track in
                                HStack(spacing: 8) {
                                    Toggle("", isOn: Binding(
                                        get: { toRemove.contains(track.id) },
                                        set: { on in if on { toRemove.insert(track.id) } else { toRemove.remove(track.id) } }
                                    )).labelsHidden()
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track.url.lastPathComponent).lineLimit(1)
                                        HStack(spacing: 10) {
                                            Text(track.format).font(.caption2).foregroundStyle(.secondary)
                                            Text(musicTime(track.duration)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                            Text(track.url.deletingLastPathComponent().path).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                                        }
                                    }
                                    Spacer()
                                    Button {
                                        NSWorkspace.shared.selectFile(track.url.path, inFileViewerRootedAtPath: "")
                                    } label: { Image(systemName: "folder") }.buttonStyle(.borderless).help("Reveal in Finder")
                                }
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text(group.title).font(.callout.weight(.semibold))
                                Text("\u{00B7}").foregroundStyle(.secondary)
                                Text(group.artist).font(.callout).foregroundStyle(.secondary)
                                Spacer()
                                Button("Keep newest") {
                                    // Tick all except the one at the "newest" file path (by its added date if known, otherwise first in list).
                                    let sorted = group.tracks.sorted { a, b in
                                        let ad = player.addedDate(a), bd = player.addedDate(b)
                                        return ad > bd
                                    }
                                    let keep = sorted.first?.id
                                    for t in group.tracks where t.id != keep { toRemove.insert(t.id) }
                                }
                                .font(.caption).buttonStyle(.borderless)
                                Button("Keep largest file") {
                                    let sorted = group.tracks.sorted { a, b in
                                        (fileSize(a.url.path) ?? 0) > (fileSize(b.url.path) ?? 0)
                                    }
                                    let keep = sorted.first?.id
                                    for t in group.tracks where t.id != keep { toRemove.insert(t.id) }
                                }
                                .font(.caption).buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
            Divider()
            HStack {
                Text("Matches songs with the same title and artist whose length is within 2 seconds. Tick the copies you want to remove; files on disk are not deleted, only removed from the library.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Remove \(toRemove.count) from library") {
                    player.remove(toRemove)
                    toRemove.removeAll()
                    reload()
                }
                .disabled(toRemove.isEmpty || player.libraryLocked)
                Button("Done") { close() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 720, minHeight: 500)
        .onAppear { reload() }
    }

    private func reload() {
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let found = player.findDuplicates()
            DispatchQueue.main.async {
                groups = found
                loading = false
            }
        }
    }

    private func fileSize(_ path: String) -> Int64? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return (attrs?[.size] as? NSNumber)?.int64Value
    }
}

struct MusicScanProblemsView: View {
    @ObservedObject var player: MusicPlayer
    var close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Scan problems").font(.headline)
                Spacer()
                Text("\(player.scanProblems.count) item\(player.scanProblems.count == 1 ? "" : "s")")
                    .foregroundStyle(.secondary).font(.subheadline)
            }
            .padding(14)
            Divider()
            if player.scanProblems.isEmpty {
                Spacer()
                Text("No scan problems to show.").foregroundStyle(.secondary)
                Spacer()
            } else {
                List {
                    ForEach(player.scanProblems) { prob in
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: prob.path).lastPathComponent).lineLimit(1)
                                Text(prob.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                Text(prob.reason).font(.caption2).foregroundStyle(.red).lineLimit(2)
                            }
                            Spacer()
                            Button {
                                NSWorkspace.shared.selectFile(prob.path, inFileViewerRootedAtPath: "")
                            } label: { Image(systemName: "folder") }.buttonStyle(.borderless).help("Reveal in Finder")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
            }
            Divider()
            HStack {
                Text("These folders or files couldn't be read during the scan. Permissions, a disconnected drive, or a damaged folder are common reasons. Fix the issue and run Tidy > Rescan source folders.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { player.scanProblems.removeAll() }.disabled(player.scanProblems.isEmpty)
                Button("Done") { close() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 620, minHeight: 440)
    }
}

struct MusicTagFailuresView: View {
    @ObservedObject var player: MusicPlayer
    var close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Songs with tag problems").font(.headline)
                Spacer()
                Text("\(player.tagReadFailures.count) file\(player.tagReadFailures.count == 1 ? "" : "s")")
                    .foregroundStyle(.secondary).font(.subheadline)
            }
            .padding(14)
            Divider()
            if player.tagReadFailures.isEmpty {
                Spacer()
                Text("No problems to show.").foregroundStyle(.secondary)
                Spacer()
            } else {
                List {
                    ForEach(player.tagReadFailures) { fail in
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: fail.path).lastPathComponent).lineLimit(1)
                                Text(fail.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Button {
                                NSWorkspace.shared.selectFile(fail.path, inFileViewerRootedAtPath: "")
                            } label: { Image(systemName: "folder") }.buttonStyle(.borderless).help("Reveal in Finder")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
            }
            Divider()
            HStack {
                Text("These files took too long to read, or Mizzle Audio couldn't open them. The writer in another tag editor (or an earlier edit here) may have left them in a form AVFoundation can't parse. Try re-editing in another editor, then Reload tags.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { player.tagReadFailures.removeAll() }.disabled(player.tagReadFailures.isEmpty)
                Button("Done") { close() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 620, minHeight: 440)
    }
}

struct MusicTagEditor: View {
    @StateObject private var model: TagEditModel
    var wholeAlbum = false
    var onClose: () -> Void
    @ViewState private var askFolders = false
    @ViewState private var folderTitle = ""          // worked out when Save is pressed, not each time the window redraws
    @ViewState private var folderText = ""
    @ViewState private var foldersAgreed = false     // asked once, not again when trying again
    @ViewState private var page = 0                  // 0 = tags, 1 = from file name, 2 = other tags, 3 = bulk fixes
    @ViewState private var fix = TextFix.replace
    @ViewState private var fixField: TagField? = .title
    @ViewState private var findText = ""
    @ViewState private var replaceText = ""
    @ViewState private var newName = ""
    @ViewState private var newValue = ""
    @AppStorage("musicNamePattern") private var pattern = "{track} - {title} - {artist} - {album}"
    @AppStorage("musicNameUnderscores") private var underscores = true

    init(player: MusicPlayer, tracks: [MusicTrack], wholeAlbum: Bool = false, onClose: @escaping () -> Void) {
        self.wholeAlbum = wholeAlbum
        _model = StateObject(wrappedValue: TagEditModel(player: player, tracks: tracks))
        self.onClose = onClose
    }

    private static let examples = [
        "{track} - {title}",
        "{track} - {title} - {artist} - {album}",
        "{track} - {artist} - {title}",
        "{track} - {artist} - {title} - {album}",
        "{artist} - {title}",
        "{artist} - {album} - {track} - {title}",
        "{album}/{track} - {title}",
        "{artist}/{album}/{track} - {title}",
        "{year} - {album}/{track} - {artist} - {title} - {skip}",
    ]

    private var parsed: NamePattern? { try? NamePattern(pattern) }

    private var patternProblem: String? {
        do {
            _ = try NamePattern(pattern)
            return nil
        } catch let e as FixError {
            return e.message
        } catch {
            return "That pattern can't be used."
        }
    }

    private var matchCount: Int {
        guard let p = parsed else { return 0 }
        return model.tracks.filter { p.read($0.url, underscores: underscores) != nil }.count
    }

    private var canSave: Bool {
        if page == 1 { return !model.loading && model.saving == nil && matchCount > 0 }
        if page == 3 { return !model.loading && model.saving == nil && !fixRows.isEmpty }
        return model.canSave
    }

    private var fixRows: [TagFixRow] { model.fixes(fix, in: fixField, find: findText, with: replaceText) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading
            Picker("Page", selection: $page) {
                Text("Tags").tag(0)
                Text("From file name").tag(1)
                Text("Fix text").tag(3)
                Text(model.single ? "Other tags" : "Add a tag").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Group {
                if model.loading {
                    ProgressView("Reading tags\u{2026}").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if page == 1 {
                    namePage
                } else if page == 2 {
                    otherPage
                } else if page == 3 {
                    fixPage
                } else {
                    tagsPage
                }
            }
            .frame(height: 400)
            .disabled(model.saving != nil)
            notes
            buttons
        }
        .padding(18)
        .frame(width: 660)
        .onAppear { model.load() }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(model.single ? "Edit tags" : "Edit tags of \(model.tracks.count) songs").font(.headline)
            Text(model.single ? (model.tracks.first?.url.lastPathComponent ?? "") : "Only the fields you change are saved.")
                .font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if !model.versions.isEmpty {
                Text("Tag version: " + model.versions.joined(separator: "  \u{00B7}  "))
                    .font(.footnote.weight(.medium)).lineLimit(2).textSelection(.enabled)
            }
        }
    }

    // MARK: Tags

    private var tagsPage: some View {
        HStack(alignment: .top, spacing: 14) {
            coverColumn
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(model.fields) { field in fieldRow(field) }
                }
                .padding(.trailing, 10)
            }
        }
    }

    private var coverColumn: some View {
        VStack(spacing: 6) {
            ZStack {
                Color.secondary.opacity(0.15)
                if let cover = model.cover {
                    Image(nsImage: cover).resizable().scaledToFill()
                } else if model.coversDiffer {
                    Text("Different covers").font(.caption).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .frame(width: 130, height: 130)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            if let cover = model.cover, let rep = cover.representations.first, rep.pixelsWide > 0 {
                Text("\(rep.pixelsWide) \u{00D7} \(rep.pixelsHigh)").font(.caption2).foregroundStyle(.secondary)
            }
            Button("Choose cover\u{2026}") { chooseCover() }.controlSize(.small)
            Button("Save cover\u{2026}") { saveCover() }.controlSize(.small)
                .disabled(model.coverData == nil && model.coverByTrack.isEmpty)
            Button("Remove cover") { model.removeCover() }.controlSize(.small)
        }
        .frame(width: 130)
    }

    private func fieldRow(_ field: TagField) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(field.rawValue)
                .font(.callout)
                .foregroundStyle(model.touched.contains(field) ? Color.mizzle : Color.secondary)
                .frame(width: 88, alignment: .trailing)
            if field == .track && !model.single {
                Toggle("Number the songs 1 to \(model.tracks.count), in the order they are listed", isOn: $model.numberSongs)
                    .font(.callout)
                Spacer(minLength: 0)
            } else {
                TextField(model.isDifferent(field) ? "Different in each song" : "", text: model.binding(field),
                          axis: field == .lyrics || field == .comment ? .vertical : .horizontal)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(field == .lyrics ? 1...8 : 1...3)
                if model.isDifferent(field) {
                    Button("Clear") { model.change(field, "") }
                        .controlSize(.small)
                        .help("Remove this tag from every song")
                }
            }
        }
    }

    /// Saves the embedded album cover to disk. One song, one file; many songs, a folder of files named by the song.
    private func saveCover() {
        if model.single || (!model.coversDiffer && model.coverData != nil) {
            guard let data = model.coverData else { return }
            let album = model.values[.album] ?? ""
            CoverExport.saveOne(data, named: album.isEmpty ? (model.tracks.first?.url.deletingPathExtension().lastPathComponent ?? "cover") : album)
            return
        }
        // Multiple or differing covers: pick a folder and save each song's own cover.
        CoverExport.saveMany(model.tracks.compactMap { t in
            model.coverByTrack[t.id].map { (song: t.url.deletingPathExtension().lastPathComponent, data: $0) }
        })
    }

    /// Reads a picture and makes it a sensible size for a tag: at most 1000 pixels on its long side.
    private func chooseCover() {
        let panel = NSOpenPanel()
        panel.title = "Choose a cover picture"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1000,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { return }
        model.setCover(jpeg)
    }

    // MARK: From file name

    private var namePage: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Describe how the file names are written. Each part in { } becomes a tag.").font(.callout)
            HStack {
                TextField("Pattern", text: $pattern).textFieldStyle(.roundedBorder).font(.body.monospaced())
                Menu("Examples") {
                    ForEach(Self.examples, id: \.self) { example in Button(example) { pattern = example } }
                }
                .fixedSize()
            }
            partButtons
            HStack {
                Toggle("Read _ as a space", isOn: $underscores)
                Spacer()
                Button("Clear pattern") { pattern = "" }.controlSize(.small)
            }
            if let problem = patternProblem {
                Text(problem).font(.footnote).foregroundStyle(.orange)
            } else {
                Text("\(matchCount) of \(model.tracks.count) file name\(model.tracks.count == 1 ? "" : "s") fit. The rest are left alone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Divider()
            preview
        }
    }

    private var partButtons: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(["track", "title", "artist", "album", "album artist", "year", "disc", "genre", "composer", "skip"], id: \.self) { word in
                Button { addPart(word) } label: { Text(word).frame(maxWidth: .infinity) }
                    .controlSize(.small)
                    .help(word == "skip" ? "A part of the name to ignore" : "Add {\(word)} to the pattern")
            }
        }
    }

    private func addPart(_ word: String) {
        pattern += (pattern.hasSuffix("}") ? " - " : "") + "{\(word)}"
    }

    private var preview: some View {
        let reader = parsed
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(model.tracks) { t in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t.url.lastPathComponent).font(.callout).lineLimit(1).truncationMode(.middle)
                        previewLine(reader?.read(t.url, underscores: underscores))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func previewLine(_ tags: [TagField: String]?) -> some View {
        var line = "Doesn't fit the pattern"
        if let tags = tags {
            let parts = TagField.allCases.compactMap { field -> String? in tags[field].map { "\(field.rawValue): \($0)" } }
            line = parts.joined(separator: "   ")
        }
        return Text(line).font(.footnote).lineLimit(2)
            .foregroundStyle(tags == nil ? Color.orange : Color.secondary)
    }

    // MARK: Other tags

    private var otherPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 7) {
                addTagRow
                if !model.single {
                    Text("To see a song's other tags, open the editor for that song alone.").font(.footnote).foregroundStyle(.secondary)
                } else if model.extras.isEmpty {
                    Text("This file has no other tags.").foregroundStyle(.secondary)
                } else {
                    Text("Everything else in the file. Empty a field to remove that tag.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach($model.extras) { $item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.name).font(.callout).foregroundStyle(.secondary)
                            .frame(width: 210, alignment: .trailing).lineLimit(2)
                        if item.editable {
                            TextField("", text: $item.value).textFieldStyle(.roundedBorder)
                        } else {
                            Text(item.value).font(.callout).textSelection(.enabled).lineLimit(3)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .padding(.trailing, 10)
        }
    }

    /// Adds a tag with a name of your own, such as MOOD.
    private var addTagRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("New tag's name", text: $newName).textFieldStyle(.roundedBorder).frame(width: 170)
                TextField("What it says", text: $newValue).textFieldStyle(.roundedBorder)
                Button("Add") {
                    model.added.append(SongTags.NewTag(name: newName.trimmingCharacters(in: .whitespaces), value: newValue))
                    newName = ""
                    newValue = ""
                }
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty || newValue.isEmpty
                          || model.hasTag(named: newName.trimmingCharacters(in: .whitespaces)))
            }
            ForEach(model.added, id: \.name) { tag in
                HStack {
                    Text("New: \(tag.name) = \(tag.value)").font(.callout).foregroundStyle(Color.mizzle).lineLimit(1)
                    Spacer()
                    Button("Don't add") { model.added.removeAll { $0.name == tag.name } }.controlSize(.small)
                }
            }
            Divider()
        }
    }

    // MARK: Fix text

    private var fixPage: some View {
        let rows = fixRows
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Change", selection: $fix) {
                    ForEach(TextFix.allCases) { f in Text(f.rawValue).tag(f) }
                }
                Picker("in", selection: $fixField) {
                    ForEach([TagField.title, .artist, .album, .albumArtist, .genre, .composer, .comment]) { f in
                        Text(f.rawValue).tag(Optional(f))
                    }
                    Text("Title, artist and album").tag(TagField?.none)
                }
            }
            if fix == .replace {
                HStack {
                    TextField("Find", text: $findText).textFieldStyle(.roundedBorder)
                    TextField("Replace with (empty removes it)", text: $replaceText).textFieldStyle(.roundedBorder)
                }
            }
            Text(rows.isEmpty ? "Nothing would change." : "\(rows.count) change\(rows.count == 1 ? "" : "s"):")
                .font(.footnote).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.old).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                            Text(row.new.isEmpty ? "(empty)" : row.new).font(.callout).lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Bottom

    @ViewBuilder
    private var notes: some View {
        let bad = model.unreadable + model.problems
        if !bad.isEmpty {
            ScrollView {
                Text(bad.joined(separator: "\n")).font(.footnote).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .frame(maxHeight: 60)
        }
        Text(noteText).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var noteText: String {
        var text = "Saved into the song files themselves; the sound isn't changed. MP3s are saved with one ID3v2.3 tag. Tidy > Undo last tag save puts the old tags back."
        let inside = model.keptInside
        if inside == model.tracks.count {
            text = "Mizzle can't write tags into this type of file, so the title, artist, album and cover are kept inside Mizzle."
        } else if inside > 0 {
            text += " \(inside) of these are another type of file; for those, only the title, artist, album and cover are kept, inside Mizzle."
        }
        return text
    }

    private var buttons: some View {
        HStack {
            if model.hasKeptEdits {
                Button("Use the file's tags") {
                    model.useFileTags()
                    onClose()
                }
                .disabled(model.saving != nil)
                .help("Forget the changes kept inside Mizzle for these songs")
            }
            Spacer()
            if let n = model.saving {
                ProgressView(value: Double(n), total: Double(max(1, model.tracks.count))).frame(width: 110)
                Text("Saving \(n) of \(model.tracks.count)").font(.footnote).monospacedDigit()
            }
            Button("Cancel", action: onClose)
                .keyboardShortcut(.cancelAction)
                .disabled(model.saving != nil)
            Button(saveTitle) {
                if needsFolderQuestion() { askFolders = true } else { save() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canSave)
            .alert(folderTitle, isPresented: $askFolders) {
                Button("Save all") { foldersAgreed = true; save() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(folderText + "\n\nAlbums with the same name are shown as one. If these are different albums, cancel and select just the songs you want.")
            }
        }
    }

    private func save() {
        model.save(pattern: page == 1 ? parsed : nil, underscores: underscores,
                   fixes: page == 3 ? fixRows : [], done: onClose)
    }

    /// The songs this page would change.
    private var affected: [MusicTrack] {
        if page == 1, let p = parsed { return model.tracks.filter { p.read($0.url, underscores: underscores) != nil } }
        if page == 3 {
            let ids = Set(fixRows.map(\.track))
            return model.tracks.filter { ids.contains($0.id) }
        }
        return model.tracks
    }

    /// Whether to ask before saving a whole album, because its songs come from several folders.
    private func needsFolderQuestion() -> Bool {
        guard wholeAlbum, !foldersAgreed else { return false }
        let songs = affected
        let folders = AlbumFolders.groups(songs.map(\.url))
        guard folders.count > 1 else { return false }
        folderTitle = "These \(songs.count) songs are in \(folders.count) folders"
        folderText = AlbumFolders.list(folders)
        return true
    }

    private var saveTitle: String {
        if page == 1 { return "Fill in \(matchCount) song\(matchCount == 1 ? "" : "s")" }
        if page == 3 { return "Make \(fixRows.count) change\(fixRows.count == 1 ? "" : "s")" }
        return model.single ? "Save" : "Save \(model.tracks.count) songs"
    }
}

/// Keeps the filtered, grouped and sorted copies of a big song list until the list actually changes,
/// instead of working them out again every time the window redraws (which made scrolling slow).
final class MusicViewMemo {
    private var keys: [String: String] = [:]
    private var values: [String: Any] = [:]
    /// What was worked out last, whatever has changed since.
    func last<T>(_ name: String) -> T? { values[name] as? T }
    func get<T>(_ name: String, key: String, _ make: () -> T) -> T {
        if keys[name] == key, let value = values[name] as? T { return value }
        let value = make()
        keys[name] = key
        values[name] = value
        return value
    }
}

/// One item at a time, so the three Tidy diagnostic sheets never fight each other
/// for presentation (several `.sheet(isPresented:)` on one view can leave later ones
/// silently refusing to show once an earlier one has been used).
enum TidySheet: Identifiable {
    case tagFailures, scanProblems, duplicates
    var id: Int {
        switch self {
        case .tagFailures: return 0
        case .scanProblems: return 1
        case .duplicates: return 2
        }
    }
}

/// The play controls in the Library, between the view switch and the lock. They use whatever room there is:
/// all of them, only the main ones, or none in a very narrow window.
struct MusicLibraryTransport: View {
    @ObservedObject var player: MusicPlayer
    @AppStorage("musicTintFromArt") private var tintFromArt = true

    private var accent: Color {
        tintFromArt ? player.nowTint.map { Color(nsColor: $0) } ?? Color.mizzle : Color.mizzle
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls(everything: true, picks: true)
            controls(everything: true)
            controls(everything: false)
            Color.clear.frame(width: 0, height: 1)
        }
    }

    private func controls(everything: Bool, picks: Bool = false) -> some View {
        HStack(spacing: 14) {
            Group {
                if picks { PickButtons(player: player) }
                if everything {
                    Button { player.shuffle.toggle() } label: {
                        Image(systemName: "shuffle").foregroundStyle(player.shuffle ? accent : Color.secondary)
                    }
                    .help("Shuffle").accessibilityLabel("Shuffle")
                }
                Button { player.previous() } label: { Image(systemName: "backward.fill") }
                    .help("Previous").accessibilityLabel("Previous")
                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 24)).symbolRenderingMode(.hierarchical).foregroundStyle(accent)
                }
                .help(player.isPlaying ? "Pause" : "Play").accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Button { player.next() } label: { Image(systemName: "forward.fill") }
                    .help("Next").accessibilityLabel("Next")
                if everything {
                    Button { player.repeatAll.toggle() } label: {
                        Image(systemName: "repeat").foregroundStyle(player.repeatAll ? accent : Color.secondary)
                    }
                    .help("Repeat playlist").accessibilityLabel("Repeat playlist")
                }
            }
            .buttonStyle(.borderless)
            .disabled(player.tracks.isEmpty && player.nowPlaying == nil)
            if everything { MusicOutputMenu(player: player) }
        }
        .fixedSize()
        .padding(.horizontal, 6)
    }
}

struct MusicPlaylistView: View {
    @ObservedObject var player: MusicPlayer
    // Not observed here: only the cover pictures and the cover buttons redraw when a cover arrives.
    private let art = MusicArtworkCache.shared
    @ViewState private var memo = MusicViewMemo()
    @ViewState private var selection = Set<UUID>()
    @ViewState private var showClearAll = false
    @ViewState private var showUnlock = false
    @ViewState private var showLockWait = false
    @ViewState private var filter = ""
    @ViewState private var ascending = true
    @ViewState private var groupBy = 0
    @ViewState private var showNew = false
    @ViewState private var showRename = false
    @ViewState private var showDelete = false
    @ViewState private var showCopy = false
    @ViewState private var nameDraft = ""
    @ViewState private var browse: MusicBrowse = .all
    @ViewState private var editing: TagEditRequest?
    @ViewState private var showInlineEditor = false
    @ViewState private var tidySheet: TidySheet?
    @AppStorage("musicLibraryView") private var viewMode = 0          // 0 = list, 1 = albums, 2 = artists
    @AppStorage("musicAlbumSort") private var albumSort = 0           // 0 = by album, 1 = by artist, 2 = newest first
    @ObservedObject private var fileDates = FileDates.shared
    @ViewState private var fromArtists = false                        // the artist showing was opened from the artists page
    @ViewState private var picking = false
    @ViewState private var picks = AlbumPicks()
    @ViewState private var listeningTool: LibraryTool?
    @ViewState private var smartOpen = false
    @ViewState private var upNextOpen = false
    @ViewState private var pickNote: String?
    @ViewState private var openAlbum: String?
    @AppStorage("musicCoverSize") private var coverSize = 150.0       // how big the covers are in the album wall

    /// The songs after the Browse choice (artist, album or a smart list).
    private var browsed: [MusicTrack] {
        let all = player.tracks
        switch browse {
        case .all: return all
        case .artist(let name):
            let key = ArtistName.key(name)
            return all.filter { ArtistName.key($0.artist) == key }
        case .unfinished: return player.unfinished().map(\.track)
        case .album(let name): return all.filter { $0.album == name }
        case .genre(let name): return all.filter { $0.genre.caseInsensitiveCompare(name) == .orderedSame }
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

    private struct GenreCount: Identifiable {
        let name: String
        let songs: Int
        var id: String { name }
    }

    /// Every genre used in this playlist, A to Z. "Punk" and "punk" count as one. Songs with none come last, under "".
    private var genres: [GenreCount] {
        memo.get("genres", key: "\(player.tracksRevision)") { computeGenres }
    }

    private var computeGenres: [GenreCount] {
        var names: [String: String] = [:]
        var counts: [String: Int] = [:]
        for t in player.tracks {
            let key = t.genre.lowercased()
            if names[key] == nil { names[key] = t.genre }
            counts[key, default: 0] += 1
        }
        let list = counts.map { GenreCount(name: names[$0.key] ?? $0.key, songs: $0.value) }
        return list.sorted { a, b in
            if a.name.isEmpty != b.name.isEmpty { return b.name.isEmpty }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Shows only the albums of one genre, in the album view. nil shows everything again.
    private func showGenre(_ name: String?) {
        browse = name.map { MusicBrowse.genre($0) } ?? .all
        openAlbum = nil
        selection = []
        viewMode = 1
    }

    private var genreMenu: some View {
        var chosen: String?
        if case .genre(let name) = browse { chosen = name }
        let label = chosen.map { $0.isEmpty ? "No genre" : $0 } ?? "Genre"
        return Menu {
            Button("All genres") { showGenre(nil) }
            Divider()
            ForEach(genres) { genre in
                Button { showGenre(genre.name) } label: {
                    let text = "\(genre.name.isEmpty ? "No genre" : genre.name) (\(genre.songs))"
                    if chosen?.lowercased() == genre.name.lowercased() {
                        Label(text, systemImage: "checkmark")
                    } else {
                        Text(text)
                    }
                }
            }
        } label: {
            Label(label.count > 18 ? String(label.prefix(17)) + "\u{2026}" : label, systemImage: "guitars")
        }
        .fixedSize()
        .disabled(player.tracks.isEmpty)
        .help("Show only the albums of one genre")
    }

    private var artistNames: [String] {
        memo.get("artists", key: "\(player.tracksRevision)") { computeArtistNames }
    }

    private var computeArtistNames: [String] {
        ArtistGroup.all(in: player.tracks).filter { !$0.id.isEmpty }.map(\.name)
    }

    private var albumNames: [String] {
        memo.get("albumNames", key: "\(player.tracksRevision)") { computeAlbumNames }
    }

    private var computeAlbumNames: [String] {
        Array(Set(player.tracks.map { $0.album }.filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var shown: [MusicTrack] {
        memo.get("shown", key: "\(player.tracksRevision)|\(filter)|\(browse)|\(browse == .unfinished ? player.placesRevision : 0)") { computeShown }
    }

    /// While one artist is open the wall waits behind it as it was, so going back finds the same place.
    private var artists: [ArtistGroup] {
        if fromArtists, case .artist = browse, let last: [ArtistGroup] = memo.last("artistWall") { return last }
        return memo.get("artistWall", key: "\(player.tracksRevision)|\(filter)|\(browse)") { ArtistGroup.all(in: shown) }
    }

    private var artistLetters: [LetterStop] {
        let all = artists
        return memo.get("artistLetters", key: "\(player.tracksRevision)|\(filter)|\(all.count)|\(all.first?.id ?? "")|\(all.last?.id ?? "")") {
            LetterStop.all(all.map { ($0.id.isEmpty ? "" : $0.name, $0.id) })
        }
    }

    private var artistOpen: Bool {
        if case .artist = browse { return fromArtists && viewMode == 1 }
        return false
    }

    private func showArtist(_ name: String, fromPage: Bool) {
        browse = .artist(name)
        fromArtists = fromPage
        openAlbum = nil
        selection = []
        viewMode = 1
    }

    /// Goes where the Player asked for.
    private func openFromPlayer() {
        guard let place = player.openInLibrary else { return }
        player.openInLibrary = nil
        filter = ""
        switch place {
        case .artist(let name): showArtist(ArtistName.main(name), fromPage: false)
        case .album(let name):
            browse = .all
            selection = []
            viewMode = 1
            openAlbum = name
        }
    }

    private func viewChanged(_ mode: Int) {
        if browse == .unfinished { browse = .all }
        guard mode == 2 else { return }
        // The artists page shows them all, not only the one that was open.
        if case .artist = browse { browse = .all }
        openAlbum = nil
    }

    private func stopPicking(_ note: String?) {
        picking = false
        picks = AlbumPicks()
        pickNote = note
        guard note != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if pickNote == note { pickNote = nil } }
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

    /// Opens the tag editor for these songs, in the order they are listed.
    private func editTags(_ ids: Set<UUID>, wholeAlbum: Bool = false) {
        guard !player.libraryLocked else { return }
        var songs = shown.filter { ids.contains($0.id) && !$0.missing && !$0.temporary }
        // In the order they are listed, because the editor can number them from 1.
        if viewMode == 1 { songs = AlbumOrder.sorted(songs) }
        if !songs.isEmpty { editing = TagEditRequest(tracks: songs, wholeAlbum: wholeAlbum) }
    }

    private func targets(_ t: MusicTrack) -> Set<UUID> { selection.contains(t.id) ? selection : [t.id] }

    /// A string that changes when the selection changes, used as a .id so the inline tag panel re-reads its tags.
    private var selectionFingerprint: String {
        selection.map { $0.uuidString }.sorted().joined(separator: ",")
    }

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
                GeometryReader { area in
                    let editing = showInlineEditor && !player.libraryLocked
                    VStack(spacing: 0) {
                        if browse == .unfinished {
                            UnfinishedList(player: player)
                        } else if viewMode != 0 {
                            coverArea
                        } else {
                            header
                            Divider()
                            list
                        }
                    }
                    // Beside the songs where there is room. In a narrower window it lies over the right-hand columns,
                    // so that it can never end up outside the window.
                    .padding(.trailing, editing && area.size.width >= 860 ? 321 : 0)
                    .frame(width: area.size.width, height: area.size.height)
                    .overlay(alignment: .trailing) {
                        // In the album view too: the Edit button is there in both.
                        if editing {
                            HStack(spacing: 0) {
                                Divider()
                                MusicInlineTagPanel(player: player, tracks: shown.filter { selection.contains($0.id) })
                                    .id(selectionFingerprint)
                                    .frame(width: 320)
                            }
                            .background(Color(nsColor: .windowBackgroundColor))
                        }
                    }
                }
                // Songs chosen in one album don't stay chosen, out of sight, in the next.
                .onChange(of: openAlbum) { _ in selection = [] }
                .modifier(LibraryFollows(view: viewMode, playlist: player.activePlaylistID, place: player.openInLibrary,
                                         viewChanged: viewChanged, playlistChanged: { stopPicking(nil) }, open: openFromPlayer))
                Divider()
                queueSection
                Divider()
                footer
            }
            .sheet(item: $editing) { request in
                MusicTagEditor(player: player, tracks: request.tracks, wholeAlbum: request.wholeAlbum) { editing = nil }
            }
            .sheet(isPresented: $smartOpen) { SmartPlaylistPage(player: player) }
            .sheet(item: $listeningTool) { tool in
                ListeningTools(tool: tool, player: player, selected: picking ? Set(picks.all) : (viewMode == 0 ? selection : []))
            }
            .sheet(item: $tidySheet) { sheet in
                switch sheet {
                case .tagFailures:
                    MusicTagFailuresView(player: player) { tidySheet = nil }
                case .scanProblems:
                    MusicScanProblemsView(player: player) { tidySheet = nil }
                case .duplicates:
                    MusicDuplicatesView(player: player) { tidySheet = nil }
                }
            }
            .onDrop(of: player.libraryLocked ? [] : [UTType.fileURL], isTargeted: nil) { providers in
                guard !player.libraryLocked else { return false }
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
                    .disabled(player.libraryLocked)
                Button("New playlist from a folder\u{2026}") { player.newPlaylistFromFolder(); selection = [] }
                    .disabled(player.libraryLocked)
                Button("Save a copy of this playlist\u{2026}") { nameDraft = activeName + " copy"; showCopy = true }
                    .disabled(player.libraryLocked)
                Button("Rename this playlist\u{2026}") { nameDraft = activeName; showRename = true }
                    .disabled(player.libraryLocked)
                Button("Delete this playlist\u{2026}", role: .destructive) { showDelete = true }
                    .disabled(player.playlists.count < 2 || player.libraryLocked)
            } label: {
                Label(activeName, systemImage: "music.note.list")
            }
            .fixedSize()
            Menu {
                Button("Music Library Statistics…") { listeningTool = .statistics }
                Button("Time-based playback…") { listeningTool = .timed }
                Button("Smart Playlists…") { smartOpen = true }
                Divider()
                Button("All songs") { browse = .all }
                Button("Continue listening") { browse = .unfinished; openAlbum = nil; selection = [] }
                Menu("Smart lists") {
                    Button("Most played") { browse = .mostPlayed }
                    Button("Never played") { browse = .neverPlayed }
                    Button("Recently added") { browse = .recentlyAdded }
                    Button("Recently played") { browse = .recentlyPlayed }
                    Button("Top rated (4\u{2605} and up)") { browse = .topRated }
                }
                Menu("Artists") {
                    ForEach(artistNames, id: \.self) { name in Button(name) { browse = .artist(name); fromArtists = false } }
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
            genreMenu
            Button { upNextOpen = true } label: { Label("Up Next", systemImage: "text.line.first.and.arrowtriangle.forward").lineLimit(1) }
                .help("See what plays next, and change the order")
                .sheet(isPresented: $upNextOpen) { UpNextView(player: player) { upNextOpen = false } }
            Picker("View", selection: $viewMode) {
                Image(systemName: "list.bullet").tag(0)
                Image(systemName: "square.grid.2x2.fill").tag(1)
                Image(systemName: "person.2.fill").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 114)
            .help("List, album covers or artists")
            MusicLibraryTransport(player: player)
                .frame(maxWidth: .infinity)
            lockButton
            if viewMode == 1 {
                Picker("Sort albums", selection: $albumSort) {
                    Text("Albums A\u{2013}Z").tag(0)
                    Text("By artist").tag(1)
                    Text("Newest first").tag(2)
                }
                .labelsHidden()
                .frame(width: 130)
                .help("Newest first goes by the date of each album's files")
            } else if viewMode == 0 {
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

    private var lockButton: some View {
        Button {
            if player.libraryLocked { showUnlock = true } else if player.lockLibrary() { selection = [] } else { showLockWait = true }
        } label: {
            if player.libraryLocked {
                Label("Locked", systemImage: "lock.fill")
            } else {
                Image(systemName: "lock.open")
            }
        }
        .fixedSize()
        .tint(nil as Color?)          // plain, not the accent colour: it is a state more than an action
        .disabled(!player.libraryLocked && player.tracks.isEmpty)
        .help(player.libraryLocked
              ? "The library is locked: play only. Click to unlock."
              : "Lock the library, so nothing can be added, removed or edited by accident. Playing, playlists and ratings still work.")
        .alert("Unlock the library?", isPresented: $showUnlock) {
            Button("Unlock", role: .destructive) { player.unlockLibrary(); selection = [] }
            Button("Keep it locked", role: .cancel) {}
        } message: {
            Text("Songs and playlists can then be added, removed and edited again.")
        }
        .background(Color.clear.alert("Songs are still being added", isPresented: $showLockWait) {
            Button("OK") {}
        } message: {
            Text("Lock the library when that has finished.")
        })
    }

    private var browseBanner: some View {
        HStack(spacing: 8) {
            if case .artist = browse, fromArtists, viewMode == 1 {
                Button { viewMode = 2 } label: { Label("Artists", systemImage: "chevron.left") }
                    .controlSize(.small)
                    .help("Back to all the artists")
            }
            Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(Color.mizzle)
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
        .background(Color.mizzle.opacity(0.08))
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if !player.libraryLocked {
                Menu {
                    Button("Add files\u{2026}") { player.chooseFiles() }
                    Button("Add folder\u{2026}") { player.chooseFolder() }
                    Divider()
                    Button("Open playlist file\u{2026}") { player.openPlaylistFile() }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .fixedSize()
            }
            TextField("Filter", text: $filter)
                .textFieldStyle(.roundedBorder)
            if !player.libraryLocked {
                Toggle(isOn: $showInlineEditor) {
                    Label("Edit", systemImage: "pencil.and.list.clipboard")
                }
                .toggleStyle(.button)
                .fixedSize()
                .help("Show the tag editor beside the songs")
            }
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
                    .disabled(player.libraryLocked)
                Button("Remove duplicates") { player.removeDuplicates() }
                    .disabled(player.libraryLocked)
                Button("Find duplicates\u{2026}") { tidySheet = .duplicates }
                Button("Remove missing files\u{2026}") { player.removeMissing() }
                    .disabled(player.libraryLocked || player.checkingMissing)
                Button("Reload tags from files") { player.reloadTags() }
                    .disabled(player.libraryLocked)
                Button("Show songs with tag problems\u{2026}") { tidySheet = .tagFailures }
                    .disabled(player.tagReadFailures.isEmpty)
                Button("Rescan source folders") { player.rescanSourceFolders() }
                    .disabled(player.scanRoots.isEmpty || player.libraryLocked)
                Button("Show scan problems\u{2026}") { tidySheet = .scanProblems }
                    .disabled(player.scanProblems.isEmpty)
                Button("Undo last tag save") { player.undoTagSave() }
                    .disabled(player.undoableSave.isEmpty || player.tagWrites > 0 || player.libraryLocked)
                Divider()
                Button("Save playlist as M3U\u{2026}") { player.savePlaylistFile(format: .m3u) }
                Button("Save playlist as PLS\u{2026}") { player.savePlaylistFile(format: .pls) }
                Divider()
                Button("Clear playlist", role: .destructive) { player.clearAll(); selection = [] }
                    .disabled(player.libraryLocked)
            } label: {
                Label("Tidy", systemImage: "wand.and.stars")
            }
            .fixedSize()
        }
        .padding(8)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("#").frame(width: 26, alignment: .trailing)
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
                      onPlay: { player.playFromRow(t.id) },
                      onPlayNext: { player.playNext(targets(t)) })
            .tag(t.id)
            .contentShape(Rectangle())
            .onAppear { if !list.isEmpty { player.prefetchTags(around: t.id, in: list) } }
            .onTapGesture(count: 2) { player.play(t.id) }
            .contextMenu {
                Button("Play") { player.play(t.id) }
                Button("Play next") { player.playNext(targets(t)) }
                Button("Add to queue") { player.enqueue(targets(t)) }
                Button(targets(t).count > 1 ? "Edit tags of \(targets(t).count) songs\u{2026}" : "Edit tags\u{2026}") { editTags(targets(t)) }
                    .disabled(player.libraryLocked)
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
                .disabled(player.playlists.count < 2 || player.libraryLocked)
                Divider()
                Button("Move to top") { player.moveToTop(targets(t)) }
                    .disabled(player.libraryLocked)
                Button("Move to bottom") { player.moveToBottom(targets(t)) }
                    .disabled(player.libraryLocked)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([t.url]) }
                Divider()
                Button("Remove from playlist", role: .destructive) {
                    player.remove(targets(t))
                    selection = []
                }
                .disabled(player.libraryLocked)
            }
    }

    private var list: some View {
        let rows = shown
        return List(selection: $selection) {
            if groupBy == 0 || browse != .all {
                ForEach(rows) { t in rowView(t, near: rows).moveDisabled(player.libraryLocked) }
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
            guard !player.libraryLocked else { NSSound.beep(); return }
            player.remove(selection)
            selection = []
        }
    }

    // MARK: Album view

    private struct AlbumGroup: Identifiable {
        let id: String            // the album name ("" for songs with no album)
        let artist: String
        let tracks: [MusicTrack]  // as they sit in the playlist
        var title: String { id.isEmpty ? "Unknown album" : id }
        /// The songs in track order. Worked out when it is needed, not for every cover on the wall.
        var inOrder: [UUID] { AlbumOrder.sorted(tracks).map(\.id) }
    }

    private var albums: [AlbumGroup] {
        memo.get("albums", key: "\(player.tracksRevision)|\(filter)|\(browse)|\(albumSort)|\(player.lazyMode)|\(albumSort == 2 ? fileDates.version : 0)") { computeAlbums }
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
        if albumSort == 2 {
            let dated = list.map { album in (album: album, date: album.tracks.map { fileDates.date($0.url.path) }.max() ?? .distantPast) }
            return dated.sorted { a, b in
                a.date == b.date ? a.album.title.localizedStandardCompare(b.album.title) == .orderedAscending : a.date > b.date
            }.map(\.album)
        }
        list.sort { a, b in
            if albumSort == 1, a.artist != b.artist {
                return a.artist.localizedStandardCompare(b.artist) == .orderedAscending
            }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
        return list
    }

    /// The artists, or the albums. An artist opened from the artists page lies over it.
    private var coverArea: some View {
        ZStack {
            if viewMode == 2 || artistOpen {
                ArtistWall(artists: artists, letters: artistLetters, coverSize: $coverSize) { showArtist($0.name, fromPage: true) }
                    .modifier(Behind(hidden: viewMode != 2))
            }
            if viewMode == 1 { albumArea }
        }
    }

    /// None when the newest are first, because then the letters come in no order.
    private var albumLetters: [LetterStop] {
        memo.get("albumLetters", key: "\(player.tracksRevision)|\(filter)|\(browse)|\(albumSort)|\(player.lazyMode)") {
            albumSort == 2 ? [] : LetterStop.all(albums.map { (albumSort == 1 ? $0.artist : $0.id, $0.id) })
        }
    }

    @ViewBuilder
    private var albumArea: some View {
        let open = openAlbum.flatMap { id in albums.first { $0.id == id } }
        // The wall stays where it is behind an open album, so going back finds the same place.
        ZStack {
            albumGrid.modifier(Behind(hidden: open != nil))
            if let open { albumDetail(open) }
        }
    }

    private var albumGrid: some View {
        VStack(spacing: 0) {
            if picking {
                PickBar(player: player, picks: picks,
                        everyShownIsTicked: !albums.isEmpty && albums.allSatisfy { picks.has($0.id) }, tickAll: tickAll, done: stopPicking)
                Divider()
            }
            HStack(spacing: 8) {
                Text("\(albums.count) album\(albums.count == 1 ? "" : "s")").font(.footnote).foregroundStyle(.secondary)
                selectButton
                Spacer()
                Image(systemName: "square.grid.3x3").foregroundStyle(.secondary)
                Slider(value: $coverSize, in: 80...280)
                    .frame(width: 140)
                    .help("Cover size")
                Image(systemName: "square.grid.2x2").foregroundStyle(.secondary)
                MusicCoverButtons(albums: { albums.map { $0.tracks.map(\.url) } }, empty: albums.isEmpty, locked: player.libraryLocked)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            Divider()
            CoverWall(letters: albumLetters) {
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
        .onAppear { lookAtDates() }
        .onChange(of: albumSort) { _ in lookAtDates() }
        .onChange(of: player.tracks.count) { _ in lookAtDates() }
    }

    @ViewBuilder
    private var selectButton: some View {
        if !picking {
            Button { startPicking(with: nil) } label: { Label("Select", systemImage: "checkmark.circle") }
                .controlSize(.small)
                .disabled(albums.isEmpty)
                .help("Tick several albums, to play them or add them to a playlist. Command-clicking an album does the same.")
        }
        if let pickNote { Text(pickNote).font(.footnote).foregroundStyle(Color.mizzle).lineLimit(1) }
        if albumSort == 2 && fileDates.working { Text("Looking at the dates\u{2026}").font(.footnote).foregroundStyle(.secondary) }
    }

    private func lookAtDates() {
        if albumSort == 2 { fileDates.look(at: player.tracks.map(\.url.path)) }
    }

    /// Ticks every album showing, or takes the ticks off when they all have one.
    private func tickAll() {
        let shown = albums
        if shown.allSatisfy({ picks.has($0.id) }) {
            for album in shown { picks.drop(album.id) }
        } else {
            for album in shown where !picks.has(album.id) { picks.add(album.id, album.inOrder) }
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
    let locked: Bool
    @ObservedObject private var art = MusicArtworkCache.shared

    var body: some View {
        if art.fetchingAll {
            Button("Stop getting covers") { art.stopFetchingCovers() }
                .controlSize(.small)
                .help("Stops after the albums it is reading now. Covers already got are kept.")
        } else if !locked {
            Button("Get all covers") { art.fetchAllCovers(albums()) }
                .controlSize(.small)
                .disabled(empty)
                .help("Reads the cover of every album in this list and saves it on this Mac, so the whole wall shows its pictures straight away. Progress shows at the bottom.")
        }
        if !locked {
            Button("Clear saved covers") { art.clearSavedCovers() }
                .controlSize(.small)
                .disabled(art.fetchingAll)
                .help("Covers are saved on this Mac, unencrypted, so the wall opens quickly. This deletes them; they are made again when needed.")
        }
    }
}

extension MusicPlaylistView {
    private func albumTile(_ album: AlbumGroup, in all: [AlbumGroup]) -> some View {
        let playing = !album.id.isEmpty && player.nowPlaying?.album == album.id
        let ids = Set(album.tracks.map(\.id))
        return VStack(alignment: .leading, spacing: 4) {
            albumCover(album)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.mizzle, lineWidth: playing ? 3 : 0))
                .overlay(alignment: .topTrailing) { if picking { AlbumTick(on: picks.has(album.id)) } }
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
        .onTapGesture(count: 2) { clicked(album, twice: true) }
        .onTapGesture { clicked(album, twice: false) }
        .help("\(album.title) \u{00B7} \(album.tracks.count) song\(album.tracks.count == 1 ? "" : "s"). Click to open, double-click to play.")
        .contextMenu {
            Button("Play album") { player.playList(album.inOrder) }
            Button("Play next") { player.playNext(inOrder: album.inOrder) }
            Button("Add to queue") { player.enqueue(inOrder: album.inOrder) }
            Button("Show songs") { openAlbum = album.id }
            Button("Select albums") { startPicking(with: album) }
            Button("Edit the album's tags\u{2026}") { editTags(ids, wholeAlbum: true) }
                .disabled(player.libraryLocked)
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(album.tracks.map(\.url)) }
        }
    }

    private func clicked(_ album: AlbumGroup, twice: Bool) {
        if picking {
            picks.toggle(album.id, album.inOrder)
        } else if NSEvent.modifierFlags.contains(.command) {
            startPicking(with: album)
        } else if twice {
            player.playList(album.inOrder)
        } else {
            openAlbum = album.id
        }
    }

    private func startPicking(with album: AlbumGroup?) {
        pickNote = nil
        picking = true
        if let album { picks.add(album.id, album.inOrder) }
    }

    private func albumDetail(_ album: AlbumGroup) -> some View {
        let total = album.tracks.reduce(0) { $0 + $1.duration }
        let songs = memo.get("openAlbum", key: "\(player.tracksRevision)|\(filter)|\(browse)|\(player.lazyMode)|\(album.id)") {
            AlbumOrder.sorted(album.tracks)
        }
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
                        Button { player.playList(songs.map(\.id)) } label: { Label("Play", systemImage: "play.fill") }
                        Button { player.playList(album.tracks.map(\.id).shuffled()) } label: { Label("Shuffle", systemImage: "shuffle") }
                        Button("Add to queue") { player.enqueue(inOrder: songs.map(\.id)) }
                        Button("Edit album tags\u{2026}") { editTags(Set(album.tracks.map(\.id)), wholeAlbum: true) }
                            .disabled(player.libraryLocked)
                    }
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                Spacer()
            }
            .padding(12)
            Divider()
            List(selection: $selection) {
                ForEach(songs) { t in rowView(t) }
            }
            .listStyle(.inset)
            .onDeleteCommand {
                guard !player.libraryLocked else { NSSound.beep(); return }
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
                if !player.libraryLocked {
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
                let lastBit = status.scanningPath.flatMap { URL(fileURLWithPath: $0).lastPathComponent }
                let label = status.found > 0 ? "Finding songs\u{2026} \(status.found) found" : "Finding songs\u{2026}"
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).monospacedDigit()
                    if let folder = lastBit, !folder.isEmpty {
                        Text("In: \(folder)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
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
        tintFromArt ? (player.nowTint.map { Color(nsColor: $0) } ?? Color.mizzle) : Color.mizzle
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
                Capsule().fill(Color.mizzle.opacity(0.7))
                    .frame(width: 4, height: abs(h / 2 - y))
                    .position(x: w / 2, y: (h / 2 + y) / 2)
                Circle().fill(Color.mizzle)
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

/// Switches midnight mode on and off. It is on the Player and Equalizer tabs.
struct MusicMidnightButton: View {
    @ObservedObject var player: MusicPlayer

    var body: some View {
        Toggle(isOn: $player.midnight) { Label("Midnight", systemImage: player.midnight ? "moon.stars.fill" : "moon.stars") }
            .toggleStyle(.button)
            .help("Midnight mode: evens out loud and quiet parts and holds back the deep bass, for listening late at night. Your own settings come back when you switch it off.")
    }
}

/// The explanations of the sound controls, used by the pop-up help and the Help window.
enum MusicSoundHelp {
    static let effects: [(title: String, text: String)] = [
        ("Midnight",
         "For listening late. Loud moments are turned down and quiet ones up, so you can keep the volume low and still hear everything. Deep bass, the part that carries through walls, is held back, and voices come forward a little. The bass booster rests while it's on. It doesn't change your settings; they come back when you switch it off."),
        ("Bass booster",
         "Adds weight to the deepest notes: bass drum and bass guitar. Low, Medium and High add 3, 6 and 9 dB. It also trims the muddy area just above, and turns the rest down a little so the bass has room without distorting. Keep the volume sensible on headphones, as strong bass can be louder than it seems."),
        ("Headphones",
         "Speakers let both ears hear both sides. Headphones don't, so an instrument recorded hard to the left can feel stuck in one ear. This lets some of each side's lower sound reach the other ear. The slider sets how much: around 25% suits modern music, 50% is a good start, and higher suits old recordings with a wide split. Sounds in the middle, such as most singing, don't change. Leave it off for speakers."),
    ]
    static let more: [(title: String, text: String)] = [
        ("Separate settings for each output",
         "Remembers the Equalizer page for each speaker or headphone set, and swaps when the output changes. An output used for the first time starts with the settings you have then. Midnight mode stays as it is for all of them."),
        ("Compressor",
         "Evens out loud and quiet parts by an amount you choose. Midnight mode uses a strong setting of this."),
        ("Limiter",
         "Catches sudden peaks before they distort. It works by itself while the bass booster or midnight mode is on."),
        ("Loudness",
         "Adds some bass and treble back when the volume is low, because ears hear them less well then."),
        ("Auto preamp",
         "Turns the level down as you raise the sliders, so boosting doesn't cause distortion."),
        ("Hearing: your EQ / flat",
         "Switches the equalizer, tone controls and bass booster off and on so you can compare. The volume is matched, so you hear the change in tone."),
    ]
}

struct MusicEqualizerView: View {
    @ObservedObject var player: MusicPlayer
    @ViewState private var showSave = false
    @ViewState private var presetDraft = ""
    @ViewState private var showDynamicsHelp = false
    @ViewState private var showEffectsHelp = false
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
                Group {
                    bassAndHeadphones
                    clipAndCompare
                    dynamicsControls
                    outputSettings
                }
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

    /// The pop-up help for midnight mode, the bass booster and headphone mode.
    private var effectsHelp: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Midnight, bass booster & headphones").font(.headline)
            ForEach(MusicSoundHelp.effects, id: \.title) { item in
                dynamicsHelpRow(item.title, item.text)
            }
            Text("There is more in Help > Mizzle Audio Help, on the Sound page.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 400)
    }

    /// The bass booster and headphone mode.
    private var bassAndHeadphones: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                MusicMidnightButton(player: player)
                Text(player.midnight ? "Quiet parts up, loud parts and deep bass down" : "For listening late without waking anyone")
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button { showEffectsHelp = true } label: { Image(systemName: "questionmark.circle") }
                    .buttonStyle(.plain)
                    .help("What do these do?")
                    .popover(isPresented: $showEffectsHelp, arrowEdge: .trailing) { effectsHelp }
            }
            HStack {
                Text("Bass booster").frame(width: 110, alignment: .leading)
                Picker("Bass booster", selection: $player.bassLevel) {
                    ForEach(BassLevel.allCases) { level in Text(level.name).tag(level) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(player.midnight)
            }
            .help("Lifts the deep bass and trims the muddy part above it. The overall level comes down a little to make room, and the limiter works while this is on.")
            HStack {
                Toggle("Headphones", isOn: $player.headphoneMode).frame(width: 110, alignment: .leading)
                Slider(value: $player.headphoneAmount, in: 0...1).disabled(!player.headphoneMode)
                Text("\(Int(player.headphoneAmount * 100))%").font(.caption.monospacedDigit()).frame(width: 44, alignment: .trailing)
            }
            .disabled(player.mono)
            .help("Headphone mode: lets a little of each side reach the other ear, as it does with speakers. It makes old recordings with instruments hard to one side easier to listen to. Leave it off for speakers.")
            if player.headphonesUnavailable {
                Text("Headphone mode can't be used on this Mac: the test tone didn't come through. Your music isn't affected.")
                    .font(.footnote).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if player.mono {
                Text("Headphone mode does nothing while Mono is on (Options tab).")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Separate settings for each speaker or headphone set.
    private var outputSettings: some View {
        HStack {
            Toggle("Separate settings for each output", isOn: $player.perOutput)
                .help("Remembers everything on this page for each speaker or headphone set, and swaps when the output changes.")
            Spacer()
            if !player.activeOutputName.isEmpty {
                Text("Now: " + player.activeOutputName).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    /// Clipping-risk light, auto preamp and the flat/EQ compare switch.
    private var clipAndCompare: some View {
        let peak = player.peakBoost
        let risky = peak > 0.5
        let colour: Color = !risky ? .green : (player.limiterActive ? .yellow : (peak > 3 ? .red : .orange))
        return HStack(spacing: 10) {
            Circle().fill(colour).frame(width: 11, height: 11)
            Text(!risky ? "No clipping risk"
                 : (player.limiterActive ? String(format: "Boosted %.1f dB, limiter is catching peaks", peak)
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
            .disabled(!player.eqEnabled && player.bassBoost == 0 && player.trebleBoost == 0 && player.bassLevel == .off)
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
                if player.limiterActive && !player.limiterOn {
                    Text(player.midnight ? "Working now, for midnight mode" : "Working now, for the bass booster").font(.footnote).foregroundStyle(.secondary)
                }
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
                .stroke(Color.mizzle, lineWidth: 2)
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

private struct ExclusiveOutputControl: View {
    @ViewState private var confirmDirect = false
    @ViewState private var escapeMonitor: Any?
    @ObservedObject var player: MusicPlayer
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Exclusive DAC access", isOn: Binding(
                get: { player.reservedOutput != nil },
                set: { player.changeExclusive($0) }
            ))
            Text(player.exclusiveStatus)
                .font(.footnote)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Bit-perfect mode (experimental)", isOn: Binding(
                get: { player.directMode },
                set: { enable in
                    if enable { confirmDirect = true } else { player.setDirectMode(false) }
                }
            ))
            .disabled(!player.directMode && player.reservedOutput?.transport != "USB")
            .alert("Lower the hardware volume first", isPresented: $confirmDirect) {
                Button("Cancel", role: .cancel) {}
                    .keyboardShortcut(.defaultAction)
                Button("Enable and pause") { player.setDirectMode(true) }
            } message: {
                Text("Full digital level bypasses Mizzle’s volume and limiter. Only continue with an independent volume control turned down. Playback pauses until you press Play. Music alarms are disabled in this mode.")
            }
            // Return is given to Cancel above, so the alert no longer answers Escape by itself.
            .onChange(of: confirmDirect) { showing in
                stopWatchingEscape()
                guard showing else { return }
                escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard event.keyCode == 53 else { return event }
                    confirmDirect = false
                    return nil
                }
            }
            .onDisappear { stopWatchingEscape() }
            Toggle("Allow sample-rate conversion when required", isOn: Binding(
                get: { player.allowRateConversion },
                set: { player.setRateConversion($0) }
            ))
            .disabled(!player.directMode)
            .padding(.leading, 18)
            Text(player.directMode ? player.directStatus : "Requires exclusive USB. Stereo lossless tracks must match the DAC rate unless conversion is enabled.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if player.directMode {
                Text(player.allowRateConversion
                     ? "EQ and effects stay bypassed. Resampled tracks are not bit-perfect."
                     : "EQ and effects bypassed. Device processing cannot be verified.").font(.caption)
            }
        }
    }

    private func stopWatchingEscape() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }
}

struct MusicOptionsView: View {
    @ObservedObject var player: MusicPlayer
    @AppStorage("musicVisualStyle") private var visualStyle = MusicVisualStyle.bars.rawValue
    @AppStorage("musicPalette") private var visualPalette = MusicPalette.auto.rawValue
    @AppStorage("musicTintFromArt") private var tintFromArt = true
    @AppStorage("musicPlayerButtonScale") private var playerButtonScale = 1.4
    @AppStorage("showMenuBarIcon") private var menuBarIcon = true
    @AppStorage("musicShowLyricsTab") private var showLyricsTab = false
    @AppStorage("musicWallStrip") private var wallStrip = false
    @AppStorage(MusicHistory.enabledKey) private var historyOn = false
    @AppStorage(RewindRecorder.enabledKey) private var rewindOn = false
    @ViewState private var confirmClearHistory = false

    var body: some View {
        Form {
            Section("Sound") {
                HStack {
                    Text("Output")
                    Picker("Output", selection: Binding(get: { player.outputUID }, set: { player.setOutput($0) })) {
                        Text("Mac's own choice").tag("")
                        ForEach(player.outputDevices) { output in Text(output.name + " · " + output.transport).tag(output.id) }
                        if !player.outputUID.isEmpty && !player.outputDevices.contains(where: { $0.id == player.outputUID }) {
                            Text("Chosen device (not connected)").tag(player.outputUID)
                        }
                    }
                    .labelsHidden()
                    .disabled(player.reservedOutput != nil)
                    Button { player.refreshOutputs() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Look for speakers and headphones again")
                }
                .onAppear { player.refreshOutputs() }
                ExclusiveOutputControl(player: player)
                Text("Other apps may lose sound on this device, even while paused. Switch off before changing outputs. Quitting releases it.")
                    .font(.footnote).foregroundStyle(.secondary)
                if !player.directMode {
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
                Toggle("Fade in and out when starting, stopping, pausing and resuming", isOn: $player.fadeEnabled)
                    .help("A short ramp so playback doesn't click or cut off mid-note. Turn off if you want instant transitions.")
                Toggle("Midnight mode boosts the deep bass (for low-volume listening)", isOn: $player.midnightBoostsBass)
                    .help("On (default): the deep bass is lifted so low-volume listening still feels full, like the midnight mode on a home theatre. Off: the deep bass is cut instead, which helps avoid disturbing neighbours through walls.")
                }
                Toggle("Shuffle avoids the same artist twice in a row", isOn: $player.shuffleSpread)
            }
            Section("Look") {
                HStack {
                    ColorPicker("Accent colour", selection: Binding(
                        get: { player.customAccent ?? Color.accentColor },
                        set: { player.customAccent = $0 }
                    ), supportsOpacity: false)
                    Spacer()
                    Button("Follow system") { player.customAccent = nil }
                        .controlSize(.small)
                        .disabled(player.customAccent == nil)
                }
                .help("A colour for Mizzle Audio's own highlights, the progress bar, the play button and the cover gradient. Doesn't change the macOS title bar.")
                Picker("Buttons on the Player", selection: $playerButtonScale) {
                    Text("Standard").tag(1.0)
                    Text("Large").tag(1.4)
                    Text("Extra large").tag(1.8)
                }
                .help("The size of the play, volume and AirPlay buttons on the Player tab.")
                Toggle("Also tint the window background", isOn: $player.tintBackground)
                    .disabled(player.customAccent == nil)
                    .help("Adds a gentle wash of the accent colour to the main window. Needs a custom accent colour above; otherwise the window follows macOS.")
                Toggle("Letters and scroll bar beside the covers", isOn: $wallStrip)
                    .help("Off by default. Shows A to Z and a scroll bar on the right of Albums and Artists in the Library.")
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
                if historyOn {
                    Toggle("Keep annual Rewind records on this Mac", isOn: $rewindOn)
                }
                if !player.history.isEmpty || rewindOn {
                    Button("Clear listening history (\(player.history.count.formatted()))\u{2026}") { confirmClearHistory = true }
                        .confirmationDialog("Clear the listening history?", isPresented: $confirmClearHistory) {
                            Button("Clear history", role: .destructive) { player.clearHistory() }
                        } message: {
                            Text("Removes listening history and all Rewind years. Play counts and ratings are kept.")
                        }
                }
            }
            Section("Show what is playing") {
                Toggle("Song name in the menu bar", isOn: $player.titleInMenuBar)
                    .disabled(!menuBarIcon)
                Toggle("Notification when the song changes", isOn: $player.notifyOnChange)
            }
            RemoteOptions(remote: MacRemote.shared)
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
                        Button("Stop") { player.stopWatching(w.path) }.disabled(player.libraryLocked)
                    }
                }
                if player.libraryLocked && !player.watched.isEmpty {
                    Text("The library is locked, so new songs wait until you unlock it.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Watch a folder\u{2026}") { player.addWatchedFolder() }
                    .disabled(player.libraryHidden || player.libraryLocked)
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
    @ViewState private var hovering = false      // the pointer is over the picture: show the close button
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
        if let now = player.nowPlaying { add(now, 0) }
        for t in player.queue where !t.missing { add(t, 1) }
        // Once the queue is empty the playlist carries on from the last queued song, not from this one.
        for t in player.afterQueue(most: .max, shuffled: true) { add(t, 2) }
        return rows
    }

    private func row(_ r: UpcomingRow) -> some View {
        let now = r.kind == 0
        return HStack(spacing: 8) {
            Image(systemName: now ? "play.fill" : (r.kind == 1 ? "text.line.first.and.arrowtriangle.forward" : ""))
                .font(.system(size: 10))
                .foregroundStyle(now ? tint : Color.secondary)
                .frame(width: 14)
            Text(r.track.number > 0 && !player.privacyMasked ? "\(r.track.number)" : "")
                .font(.caption.monospacedDigit()).lineLimit(1)
                .foregroundStyle(now ? tint : Color.secondary)
                .frame(width: 22, alignment: .trailing)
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
        .onTapGesture { if r.kind == 1 { player.playQueued(r.track.id) } else if !now { player.play(r.track.id) } }
        .contextMenu {
            if !now { Button("Play") { if r.kind == 1 { player.playQueued(r.track.id) } else { player.play(r.track.id) } } }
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
        guard !PartyMode.shared.isOn else { return }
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
                Text("Sound").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 340)
            .padding(.top, 12)
            Divider().padding(.top, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab == 0 { about } else if tab == 2 { soundHelp } else { shortcuts }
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
                "Track numbers in the list and the mini player, sorting by track number, and a Genre button that shows one genre's albums.",
                "A mini player with no title bar: drag it by the top strip, and a close button appears when you point at it. It can stay on top and shows the songs coming up.",
                "Media keys, a sleep timer, music alarms, and a choice of speakers or headphones.",
            ])
            section("Locking the library", [
                "Click the padlock on the Library tab when your music is loaded. The library and every playlist become play only: nothing can be added, removed, moved or renamed, no playlists can be made, tags and covers can't be changed, and it stays locked after you quit.",
                "Playing any playlist, Up next and star ratings still work. You can sort a locked list to look at it; the saved order comes back.",
                "The lock only works inside Mizzle Audio. Finder and other apps can still change your files, so keep a backup.",
            ])
            section("Party mode", [
                "Click the party popper at the top and choose a password. Your album covers fill the screen, and people can only pick music, pause, skip and change the volume.",
                "Click an album to play it and see its songs. When nobody touches the mouse for a while, the covers turn into a screensaver.",
                "To end it, click the padlock at the bottom right and type the password. If you forget it, this Mac's password or Touch ID works too.",
            ])
            section("Tags", [
                "Edit tags shows and changes the tags in MP3 and M4A files, for one song, a selection or a whole album, and shows the tag version.",
                "Fill in tags from file names with a pattern you choose, fix text in bulk, and undo the last save.",
                "Songs changed by another tag editor are read again by themselves; Tidy > Reload tags from files does it at once.",
            ])
            section("Big libraries", [
                "Built for large collections, tested with 45,000+ songs and 3,000+ albums.",
                "Every song's title, artist and length is read, so totals are complete. It takes a while the first time; after that it's remembered.",
                "The bottom bar shows progress as a percentage while music is found or read, then a green light once nothing is loading.",
                "List view shows no album art, so it stays quick. The album wall scrolls smoothly; Get all covers saves every album's cover on this Mac.",
            ])
            section("Sound", [
                "Options → Sound includes Exclusive DAC access and experimental Bit-perfect mode. See the Sound tab for setup and volume precautions.",
                "A 24-band graphic equalizer with presets, bass and treble, and an auto-preamp that stops clipping.",
                "A bass booster, a headphone mode for old recordings with a wide split, and Midnight mode for late listening. The Sound page explains them.",
                "A compressor, a limiter, loudness compensation and levelling, with an A/B compare switch.",
                "Separate sound settings for each speaker or headphone set, if you want them.",
                "A live visualiser with spectrum bars and waveform.",
            ])
            section("iPhone remote", [
                "Play, pause, skip, move through a song and change the volume from Mizzle Audio for iPhone, on the same Wi-Fi. Turn it on in Options.",
                "Tap an album, song or playlist on the iPhone and it plays here, from the files in this library.",
                "Each iPhone is paired once, by checking that both show the same number. Everything they say to each other is encrypted.",
            ])
            section("Menu bar", [
                "Click the note icon to show or hide the player; right-click it for play, pause, next, previous, mute, the mini player and Quit.",
                "Music keeps playing after the window is closed.",
            ])
            section("Your files", [
                "Your music files are never moved, and only Edit tags changes them: it saves tags into MP3 and M4A files. The sound is never changed.",
            ])
            savedFiles
            VStack(alignment: .leading, spacing: 6) {
                Link("Mizzle Audio on GitHub", destination: URL(string: "https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/MizzleAudio")!)
                Text("Released under the GNU General Public License v3.0. This software comes with no warranty.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var savedFiles: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Where your library is saved").font(.headline)
            savedFile("Music Library.json", "Where your songs are, playlists, ratings, play counts, watched folders, and edits kept inside Mizzle Audio.",
                      path: "~/Library/Application Support/Mizzle Music")
            savedFile("Music Tags.json", "Song details already read from your files, so they needn't be read again.",
                      path: "~/Library/Application Support/Mizzle Music")
            savedFile("Paired iPhones.json", "Only if you use the iPhone remote. Keep it private: it is what lets a paired iPhone in.",
                      path: "~/Library/Application Support/Mizzle Music")
            savedFile("Album covers", "Small copies of your covers. They can be made again with Get all covers.",
                      path: "~/Library/Caches/Mizzle Album Covers")
            Text("To back up your library, copy the Mizzle Music folder. Quit Mizzle Audio before you move, replace or delete anything in it: the app saves its own copy when it quits.")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func savedFile(_ name: String, _ about: String, path: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).fontWeight(.medium)
                Text(about).fixedSize(horizontal: false, vertical: true)
                Text(path).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Show in Finder") { showFolder(path, selecting: name) }
                .controlSize(.small)
        }
    }

    /// Shows the file in its folder, or just the folder. Before anything is saved there, Finder has nothing to show.
    private func showFolder(_ path: String, selecting name: String) {
        let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let file = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else if FileManager.default.fileExists(atPath: folder.path) {
            NSWorkspace.shared.open(folder)
        } else {
            NSSound.beep()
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

    // MARK: Sound

    private var soundHelp: some View {
        VStack(alignment: .leading, spacing: 16) {
            section("Exclusive DAC access", [
                "In Options → Sound, select a wired output by name and enable Exclusive DAC access. Other apps can still use other outputs. Your effects remain available.",
                "Pausing or closing the window keeps the device reserved. Switch off exclusive access or quit to release it. Both modes start off each time you launch Mizzle."
            ])
            section("Bit-perfect mode (experimental)", [
                "Lower your hardware volume first. This mode bypasses Mizzle’s volume control, limiter, EQ and other effects. Use an independent volume control. Switching modes pauses playback.",
                "With exclusive USB access on, enable Bit-perfect mode and press Play. Choose stereo lossless PCM, FLAC or ALAC. By default the track and DAC rates must match.",
                "Allow sample-rate conversion when required lets a 44.1 kHz track play on a 48 kHz DAC. The player shows Resampled and both rates. These tracks are not bit-perfect. Matching tracks stay direct. Leaving Bit-perfect mode resets the option.",
                "Playback uses a direct path at normal speed. Crossfade, Party Mode and music alarms are unavailable. Mute pauses playback. Turn this mode off to use your saved sound settings.",
                "The status shows the source format and checks the output route. Processing inside the device cannot be verified."
            ])
            Divider()
            Text("These are on the Equalizer tab. Midnight is on the Player tab too.")
                .font(.callout).foregroundStyle(.secondary)
            soundRows(MusicSoundHelp.effects)
            Divider()
            soundRows(MusicSoundHelp.more)
        }
    }

    private func soundRows(_ items: [(title: String, text: String)]) -> some View {
        ForEach(items, id: \.title) { item in
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.headline)
                Text(item.text).fixedSize(horizontal: false, vertical: true)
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

// MARK: - Reading and writing song tags

/// The tag fields the editor shows by name.
enum TagField: String, CaseIterable, Identifiable {
    case title = "Title"
    case artist = "Artist"
    case album = "Album"
    case albumArtist = "Album artist"
    case track = "Track"
    case disc = "Disc"
    case year = "Year"
    case genre = "Genre"
    case composer = "Composer"
    case comment = "Comment"
    case grouping = "Grouping"
    case bpm = "BPM"
    case publisher = "Publisher"
    case copyright = "Copyright"
    case conductor = "Conductor"
    case isrc = "ISRC"
    case lyrics = "Lyrics"
    var id: String { rawValue }

    /// The frame that holds it in an MP3.
    var id3: String {
        switch self {
        case .title: return "TIT2"
        case .artist: return "TPE1"
        case .album: return "TALB"
        case .albumArtist: return "TPE2"
        case .track: return "TRCK"
        case .disc: return "TPOS"
        case .year: return "TYER"
        case .genre: return "TCON"
        case .composer: return "TCOM"
        case .comment: return "COMM"
        case .grouping: return "TIT1"
        case .bpm: return "TBPM"
        case .publisher: return "TPUB"
        case .copyright: return "TCOP"
        case .conductor: return "TPE3"
        case .isrc: return "TSRC"
        case .lyrics: return "USLT"
        }
    }

    /// The item that holds it in an M4A; nil when M4A has no place for it.
    var mp4: String? {
        switch self {
        case .title: return "\u{A9}nam"
        case .artist: return "\u{A9}ART"
        case .album: return "\u{A9}alb"
        case .albumArtist: return "aART"
        case .track: return "trkn"
        case .disc: return "disk"
        case .year: return "\u{A9}day"
        case .genre: return "\u{A9}gen"
        case .composer: return "\u{A9}wrt"
        case .comment: return "\u{A9}cmt"
        case .grouping: return "\u{A9}grp"
        case .bpm: return "tmpo"
        case .copyright: return "cprt"
        case .lyrics: return "\u{A9}lyr"
        case .publisher, .conductor, .isrc: return nil
        }
    }
}

/// Any other tag found in a file, for the "Other tags" page.
struct ExtraTag: Identifiable, Equatable {
    var key: String
    var name: String
    var value: String
    var editable: Bool
    var id: String { key }
}

/// Reads and writes the tags inside MP3 and M4A files. The sound itself is never changed.
enum SongTags {
    struct Info {
        var format = ""
        var version = ""
        var fields: [TagField: String] = [:]
        var extras: [ExtraTag] = []
        var cover: Data?
        var writable = false
    }

    /// A tag with a name of your own.
    struct NewTag: Equatable {
        var name: String
        var value: String
    }

    /// Every tag a file had.
    enum Snapshot {
        case id3([ID3.Frame])
        case mp4([MP4.Item])
    }

    enum CoverChange: Equatable {
        case keep
        case set(Data)
        case remove
    }

    /// What to change in one file. An empty text removes that tag.
    struct Changes {
        var fields: [TagField: String] = [:]
        var extras: [String: String] = [:]
        var added: [NewTag] = []
        var cover = CoverChange.keep
        var restore: Snapshot?       // for undo: puts back exactly these tags, and nothing else
        var isEmpty: Bool {
            if restore != nil { return false }
            if case .keep = cover { return fields.isEmpty && extras.isEmpty && added.isEmpty }
            return false
        }
        /// Whether both ask for the same edit (not for undo).
        func sameEdit(as other: Changes) -> Bool {
            restore == nil && other.restore == nil && fields == other.fields && extras == other.extras
                && added == other.added && cover == other.cover
        }
    }

    /// Every save and undo runs here, one after another, so two can never work on the same song at once.
    static let queue = DispatchQueue(label: "mizzle.tags.write", qos: .userInitiated)

    static func canWrite(_ url: URL) -> Bool {
        ["mp3", "m4a", "m4b"].contains(url.pathExtension.lowercased())
    }

    static func read(_ url: URL) throws -> Info {
        let bytes = Bytes(try Data(contentsOf: url))
        return try url.pathExtension.lowercased() == "mp3" ? ID3.info(bytes) : MP4.info(bytes)
    }

    /// Writes the changes into the file, and returns the changes that would undo them.
    /// A new copy is written and checked first; only then does it take the old file's place.
    @discardableResult
    static func write(_ url: URL, _ changes: Changes, keepOld: Bool = true) throws -> Changes {
        guard !LibraryLock.isOn else { throw FixError("the library is locked, so nothing was changed") }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: url.path) else { throw FixError("the file is locked or read-only") }
        let old = Bytes(try Data(contentsOf: url))
        let isMP3 = url.pathExtension.lowercased() == "mp3"
        let new = try isMP3 ? ID3.rewrite(old, changes) : MP4.rewrite(old, changes)

        let temp = url.deletingLastPathComponent().appendingPathComponent(".mizzle-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: temp) }
        try Data(new).write(to: temp)
        let check = Bytes(try Data(contentsOf: temp))
        let sound = try isMP3 ? ID3.sameSound(old, check) : MP4.sameSound(old, check)
        guard sound else { throw FixError("the new copy failed its check, so nothing was changed") }
        _ = try fm.replaceItemAt(url, withItemAt: temp)

        var undo = Changes()
        if keepOld && isMP3 {
            let frames = try ID3.openFile(old).frames
            undo.restore = .id3(frames)
        } else if keepOld {
            let items = try MP4.openFile(old).items
            undo.restore = .mp4(items)
        }
        return undo
    }

    /// Gives repeated tags keys of their own: "COMM", "COMM#2" and so on.
    static func uniqueKey(_ key: String, _ seen: inout [String: Int]) -> String {
        let n = (seen[key] ?? 0) + 1
        seen[key] = n
        return n == 1 ? key : "\(key)#\(n)"
    }

    static let genres = ["Blues", "Classic Rock", "Country", "Dance", "Disco", "Funk", "Grunge", "Hip-Hop", "Jazz", "Metal",
        "New Age", "Oldies", "Other", "Pop", "R&B", "Rap", "Reggae", "Rock", "Techno", "Industrial", "Alternative", "Ska",
        "Death Metal", "Pranks", "Soundtrack", "Euro-Techno", "Ambient", "Trip-Hop", "Vocal", "Jazz+Funk", "Fusion", "Trance",
        "Classical", "Instrumental", "Acid", "House", "Game", "Sound Clip", "Gospel", "Noise", "Alternative Rock", "Bass",
        "Soul", "Punk", "Space", "Meditative", "Instrumental Pop", "Instrumental Rock", "Ethnic", "Gothic", "Darkwave",
        "Techno-Industrial", "Electronic", "Pop-Folk", "Eurodance", "Dream", "Southern Rock", "Comedy", "Cult", "Gangsta",
        "Top 40", "Christian Rap", "Pop/Funk", "Jungle", "Native American", "Cabaret", "New Wave", "Psychedelic", "Rave",
        "Showtunes", "Trailer", "Lo-Fi", "Tribal", "Acid Punk", "Acid Jazz", "Polka", "Retro", "Musical", "Rock & Roll",
        "Hard Rock"]

    /// "(17)" or "17" as "Rock". Anything else is left as it is.
    static func genreName(_ text: String) -> String {
        let digits = text.trimmingCharacters(in: CharacterSet(charactersIn: "() "))
        if let n = Int(digits), genres.indices.contains(n) { return genres[n] }
        return text
    }
}

struct FixError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

typealias Bytes = [UInt8]

/// MP3 tags. Reads ID3v2.2, 2.3 and 2.4, ID3v1, APEv2 and Lyrics3, and writes one ID3v2.3 tag, which nearly every player reads.
enum ID3 {
    struct Frame {
        var id: String
        var body: Bytes
    }

    // Numbers and text

    static func be32(_ b: Bytes, _ i: Int) -> Int {
        var n = 0
        for k in 0..<4 { n = n * 256 + Int(b[i + k]) }
        return n
    }

    static func le32(_ b: Bytes, _ i: Int) -> Int {
        var n = 0
        for k in 0..<4 { n = n * 256 + Int(b[i + 3 - k]) }
        return n
    }

    static func syncsafe(_ b: Bytes, _ i: Int) -> Int {
        var n = 0
        for k in 0..<4 { n = n * 128 + Int(b[i + k] & 0x7F) }
        return n
    }

    static func matches(_ b: Bytes, _ offset: Int, _ text: String) -> Bool {
        let t = Bytes(text.utf8)
        if offset < 0 || offset + t.count > b.count { return false }
        for i in 0..<t.count where b[offset + i] != t[i] { return false }
        return true
    }

    static func latin1(_ b: Bytes) -> String {
        var s = ""
        for x in b { s.unicodeScalars.append(Unicode.Scalar(x)) }
        return s
    }

    // ID3 text encodings: 0 Latin-1, 1 UTF-16 with BOM, 2 UTF-16BE, 3 UTF-8.
    static func decodeText(_ b: Bytes, _ encoding: UInt8) -> String {
        if encoding == 0 { return latin1(b) }
        if encoding == 3 { return String(bytes: b, encoding: .utf8) ?? latin1(b) }
        var bigEndian = (encoding == 2)
        var i = 0
        if b.count >= 2 {
            if b[0] == 0xFE && b[1] == 0xFF { bigEndian = true; i = 2 }
            if b[0] == 0xFF && b[1] == 0xFE { bigEndian = false; i = 2 }
        }
        var units: [UInt16] = []
        while i + 1 < b.count {
            let first = UInt16(b[i])
            let second = UInt16(b[i + 1])
            units.append(bigEndian ? (first << 8) | second : (second << 8) | first)
            i += 2
        }
        return String(decoding: units, as: UTF16.self)
    }

    // ID3v2.3 only allows encodings 0 and 1. Use the simplest one that fits.
    static func bestEncoding(_ strings: [String]) -> UInt8 {
        for s in strings {
            for u in s.unicodeScalars where u.value > 0xFF { return 1 }
        }
        return 0
    }

    static func encodeText(_ s: String, _ encoding: UInt8, end: Bool) -> Bytes {
        var out = Bytes()
        if encoding == 0 {
            for u in s.unicodeScalars { out.append(UInt8(truncatingIfNeeded: u.value)) }
            if end { out.append(0) }
        } else {
            out += [0xFF, 0xFE]
            for u in s.utf16 {
                out.append(UInt8(truncatingIfNeeded: u))
                out.append(UInt8(truncatingIfNeeded: u >> 8))
            }
            if end { out += [0, 0] }
        }
        return out
    }

    // Reads a zero-terminated string and moves `pos` past the terminator.
    static func readString(_ b: Bytes, _ pos: inout Int, _ encoding: UInt8) -> String {
        let start = pos
        if encoding == 1 || encoding == 2 {
            while pos + 1 < b.count {
                if b[pos] == 0 && b[pos + 1] == 0 {
                    let s = decodeText(Bytes(b[start..<pos]), encoding)
                    pos += 2
                    return s
                }
                pos += 2
            }
        } else {
            while pos < b.count {
                if b[pos] == 0 {
                    let s = decodeText(Bytes(b[start..<pos]), encoding)
                    pos += 1
                    return s
                }
                pos += 1
            }
        }
        pos = b.count
        return decodeText(Bytes(b[start..<b.count]), encoding)
    }

    static func readAllStrings(_ body: Bytes) -> [String] {
        guard let encoding = body.first, encoding <= 3 else { return [] }
        var pos = 1
        var out: [String] = []
        while pos < body.count { out.append(readString(body, &pos, encoding)) }
        while let last = out.last, last.isEmpty { out.removeLast() }
        return out
    }

    static func textFrame(_ id: String, _ text: String) -> Frame {
        let e = bestEncoding([text])
        return Frame(id: id, body: [e] + encodeText(text, e, end: false))
    }

    static func customFrame(_ name: String, _ text: String) -> Frame {
        let e = bestEncoding([name, text])
        let body: Bytes = [e] + encodeText(name, e, end: true) + encodeText(text, e, end: false)
        return Frame(id: "TXXX", body: body)
    }

    static func languageFrame(_ id: String, _ text: String) -> Frame {
        let e = bestEncoding([text])
        var body: Bytes = [e]
        body += Bytes("eng".utf8)
        body += encodeText("", e, end: true)
        body += encodeText(text, e, end: false)
        return Frame(id: id, body: body)
    }

    // Converting frames to ID3v2.3

    static func convert(_ frame: Frame, version: Int) throws -> Frame {
        let b = frame.body
        let id = frame.id
        guard let enc = b.first else { return frame }

        // Chapters contain frames of their own.
        if version == 4 && (id == "CHAP" || id == "CTOC") {
            var pos = 0
            _ = readString(b, &pos, 0)
            if id == "CHAP" {
                pos += 16
            } else {
                guard pos + 1 < b.count else { throw FixError("damaged chapter data") }
                let count = Int(b[pos + 1])
                pos += 2
                for _ in 0..<count { _ = readString(b, &pos, 0) }
            }
            guard pos <= b.count else { throw FixError("damaged chapter data") }
            let inner = try parseFrames(Bytes(b[pos..<b.count]), version: 4, unsync: false)
            return Frame(id: id, body: Bytes(b[0..<pos]) + serialise(downgrade(inner)))
        }

        let isText = id.hasPrefix("T") && id != "TXXX"
        if isText || id == "IPLS" {
            if enc > 3 { return frame }
            if enc < 2 && version != 4 { return frame }
            let strings = readAllStrings(b)
            if id == "IPLS" || id == "TIPL" || id == "TMCL" {
                let e = bestEncoding(strings)
                var body: Bytes = [e]
                for s in strings { body += encodeText(s, e, end: true) }
                return Frame(id: id, body: body)
            }
            // ID3v2.3 has no multiple values; "/" is its separator.
            return textFrame(id, strings.joined(separator: "/"))
        }

        let withText: Set<String> = ["TXXX", "WXXX", "COMM", "USLT", "APIC", "GEOB", "USER", "SYLT"]
        if enc < 2 || enc > 3 || !withText.contains(id) { return frame }

        var pos = 1
        func take(_ n: Int) throws -> Bytes {
            guard pos + n <= b.count else { throw FixError("damaged \(id) frame") }
            let part = Bytes(b[pos..<(pos + n)])
            pos += n
            return part
        }

        switch id {
        case "TXXX":
            let name = readString(b, &pos, enc)
            var values: [String] = []
            while pos < b.count { values.append(readString(b, &pos, enc)) }
            while let last = values.last, last.isEmpty { values.removeLast() }
            return customFrame(name, values.joined(separator: "/"))

        case "WXXX":
            let name = readString(b, &pos, enc)
            let e = bestEncoding([name])
            return Frame(id: id, body: [e] + encodeText(name, e, end: true) + Bytes(b[pos..<b.count]))

        case "COMM", "USLT":
            let lang = try take(3)
            let name = readString(b, &pos, enc)
            let text = readString(b, &pos, enc)
            let e = bestEncoding([name, text])
            var body: Bytes = [e] + lang
            body += encodeText(name, e, end: true)
            body += encodeText(text, e, end: false)
            return Frame(id: id, body: body)

        case "USER":
            let lang = try take(3)
            let text = readString(b, &pos, enc)
            let e = bestEncoding([text])
            return Frame(id: id, body: [e] + lang + encodeText(text, e, end: false))

        case "APIC":
            let mime = readString(b, &pos, 0)
            let kind = try take(1)
            let name = readString(b, &pos, enc)
            let e = bestEncoding([name])
            var body: Bytes = [e] + encodeText(mime, 0, end: true)
            body += kind
            body += encodeText(name, e, end: true)
            body += b[pos..<b.count]
            return Frame(id: id, body: body)

        case "GEOB":
            let mime = readString(b, &pos, 0)
            let file = readString(b, &pos, enc)
            let name = readString(b, &pos, enc)
            let e = bestEncoding([file, name])
            var body: Bytes = [e] + encodeText(mime, 0, end: true)
            body += encodeText(file, e, end: true)
            body += encodeText(name, e, end: true)
            body += b[pos..<b.count]
            return Frame(id: id, body: body)

        default: // SYLT: text and 4-byte time pairs
            let head = try take(5)
            let name = readString(b, &pos, enc)
            var lines: [(String, Bytes)] = []
            while pos < b.count {
                let line = readString(b, &pos, enc)
                let time = try take(4)
                lines.append((line, time))
            }
            var strings: [String] = [name]
            for line in lines { strings.append(line.0) }
            let e = bestEncoding(strings)
            var body: Bytes = [e] + head + encodeText(name, e, end: true)
            for line in lines { body += encodeText(line.0, e, end: true) + line.1 }
            return Frame(id: id, body: body)
        }
    }

    // Replaces the frames that only exist in ID3v2.4.
    static func downgrade(_ frames: [Frame]) -> [Frame] {
        var out: [Frame] = []
        var people: [String] = []
        let ids = Set(frames.map { $0.id })

        func digits(_ c: [Character], _ from: Int, _ n: Int) -> String? {
            guard from + n <= c.count else { return nil }
            let part = c[from..<(from + n)]
            for ch in part where !("0"..."9").contains(ch) { return nil }
            return String(part)
        }

        for f in frames {
            switch f.id {
            case "TDRC": // 2003-04-05T12:30
                let c = Array(readAllStrings(f.body).first ?? "")
                if let year = digits(c, 0, 4), !ids.contains("TYER") {
                    out.append(textFrame("TYER", year))
                }
                if let month = digits(c, 5, 2), let day = digits(c, 8, 2), !ids.contains("TDAT") {
                    out.append(textFrame("TDAT", day + month))
                }
                if let hour = digits(c, 11, 2), let minute = digits(c, 14, 2), !ids.contains("TIME") {
                    out.append(textFrame("TIME", hour + minute))
                }
            case "TDOR":
                let c = Array(readAllStrings(f.body).first ?? "")
                if let year = digits(c, 0, 4), !ids.contains("TORY") {
                    out.append(textFrame("TORY", year))
                }
            case "TIPL", "TMCL":
                var s = readAllStrings(f.body)
                if s.count % 2 == 1 { s.append("") }
                people += s
            case "ASPI", "SEEK", "SIGN":
                break // describe the old file layout, so they no longer apply
            default:
                out.append(f)
            }
        }
        if !people.isEmpty && !ids.contains("IPLS") {
            let e = bestEncoding(people)
            var body: Bytes = [e]
            for s in people { body += encodeText(s, e, end: true) }
            out.append(Frame(id: "IPLS", body: body))
        }
        return out
    }

    static func serialise(_ frames: [Frame]) -> Bytes {
        var out = Bytes()
        for f in frames where !f.body.isEmpty {
            let n = f.body.count
            out += Bytes(f.id.utf8)
            for shift in [24, 16, 8, 0] { out.append(UInt8((n >> shift) & 0xFF)) }
            out += [0, 0]
            out += f.body
        }
        return out
    }

    // Reading ID3v2

    static let oldNames: [String: String] = [
        "TT1": "TIT1", "TT2": "TIT2", "TT3": "TIT3", "TP1": "TPE1", "TP2": "TPE2", "TP3": "TPE3",
        "TP4": "TPE4", "TCM": "TCOM", "TXT": "TEXT", "TLA": "TLAN", "TCO": "TCON", "TAL": "TALB",
        "TPA": "TPOS", "TRK": "TRCK", "TRC": "TSRC", "TYE": "TYER", "TDA": "TDAT", "TIM": "TIME",
        "TRD": "TRDA", "TMT": "TMED", "TFT": "TFLT", "TBP": "TBPM", "TCR": "TCOP", "TPB": "TPUB",
        "TEN": "TENC", "TSS": "TSSE", "TOF": "TOFN", "TLE": "TLEN", "TSI": "TSIZ", "TDY": "TDLY",
        "TKE": "TKEY", "TOT": "TOAL", "TOA": "TOPE", "TOL": "TOLY", "TOR": "TORY", "TXX": "TXXX",
        "TCP": "TCMP", "TS2": "TSO2", "TSA": "TSOA", "TSC": "TSOC", "TSP": "TSOP", "TST": "TSOT",
        "WAF": "WOAF", "WAR": "WOAR", "WAS": "WOAS", "WCM": "WCOM", "WCP": "WCOP", "WPB": "WPUB",
        "WXX": "WXXX", "IPL": "IPLS", "MCI": "MCDI", "ETC": "ETCO", "ULT": "USLT", "SLT": "SYLT",
        "COM": "COMM", "GEO": "GEOB", "CNT": "PCNT", "POP": "POPM", "UFI": "UFID", "PIC": "APIC",
        "GP1": "GRP1", "MVN": "MVNM", "MVI": "MVIN",
    ]

    static func validID(_ b: Bytes, _ pos: Int, _ length: Int) -> Bool {
        guard pos + length <= b.count else { return false }
        for i in pos..<(pos + length) {
            let c = b[i]
            let ok = (c >= 65 && c <= 90) || (c >= 48 && c <= 57)
            if !ok { return false }
        }
        return true
    }

    static func removeUnsync(_ b: Bytes) -> Bytes {
        var out = Bytes()
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            out.append(b[i])
            if b[i] == 0xFF && i + 1 < b.count && b[i + 1] == 0 { i += 1 }
            i += 1
        }
        return out
    }

    static func parseFrames(_ d: Bytes, version: Int, unsync: Bool) throws -> [Frame] {
        var frames: [Frame] = []
        var pos = 0
        let idLength = version == 2 ? 3 : 4
        let headLength = version == 2 ? 6 : 10

        while pos + headLength <= d.count && d[pos] != 0 {
            guard validID(d, pos, idLength) else { throw FixError("damaged ID3 tag") }
            var id = latin1(Bytes(d[pos..<(pos + idLength)]))
            var size: Int
            if version == 2 {
                size = 0
                for k in 3..<6 { size = size * 256 + Int(d[pos + k]) }
            } else if version == 3 {
                size = be32(d, pos + 4)
            } else {
                // Old iTunes versions wrote these sizes the ID3v2.3 way.
                size = syncsafe(d, pos + 4)
                let plain = be32(d, pos + 4)
                if plain != size {
                    let start = pos + headLength
                    func lands(_ n: Int) -> Bool {
                        let next = start + n
                        if next > d.count { return false }
                        return next + 4 > d.count || d[next] == 0 || validID(d, next, 4)
                    }
                    let highBit = d[(pos + 4)..<(pos + 8)].contains { $0 > 127 }
                    if (highBit || !lands(size)) && lands(plain) { size = plain }
                }
            }
            let bodyStart = pos + headLength
            guard bodyStart + size <= d.count else { throw FixError("damaged ID3 tag") }
            var body = Bytes(d[bodyStart..<(bodyStart + size)])

            if version >= 3 {
                let flags = d[pos + 9]
                let locked: UInt8 = version == 3 ? 0xC0 : 0x0C
                if flags & locked != 0 { throw FixError("uses compressed or encrypted tags") }
                let grouping: UInt8 = version == 3 ? 0x20 : 0x40
                if flags & grouping != 0 && !body.isEmpty { body.removeFirst() }
                if version == 4 {
                    if flags & 0x01 != 0 && body.count >= 4 { body.removeFirst(4) }
                    if unsync || flags & 0x02 != 0 { body = removeUnsync(body) }
                }
            }

            if version == 2 {
                if id == "PIC" && body.count > 5 {
                    let format = latin1(Bytes(body[1..<4])).uppercased()
                    let mime = format == "PNG" ? "image/png" : "image/jpeg"
                    var picture: Bytes = [body[0]]
                    picture += Bytes(mime.utf8)
                    picture.append(0)
                    picture += body[4..<body.count]
                    body = picture
                }
                guard let newName = oldNames[id] else {
                    pos = bodyStart + size
                    continue
                }
                id = newName
            }
            if !body.isEmpty { frames.append(Frame(id: id, body: body)) }
            pos = bodyStart + size
        }
        return frames
    }

    struct ID3Tag {
        var version: Int
        var length: Int
        var plain: Bool // no unsynchronisation to undo
        var frames: [Frame]
    }

    static func readID3(_ b: Bytes, at offset: Int) throws -> ID3Tag? {
        guard matches(b, offset, "ID3"), offset + 10 <= b.count else { return nil }
        let version = Int(b[offset + 3])
        let flags = b[offset + 5]
        let size = syncsafe(b, offset + 6)
        guard version >= 2 && version <= 4 else { throw FixError("unknown ID3 version 2.\(version)") }
        guard offset + 10 + size <= b.count else { throw FixError("damaged ID3 tag") }
        var length = 10 + size
        if version == 4 && flags & 0x10 != 0 { length += 10 }
        var d = Bytes(b[(offset + 10)..<(offset + 10 + size)])
        let unsync = flags & 0x80 != 0
        if version < 4 && unsync { d = removeUnsync(d) }
        if flags & 0x40 != 0 {
            if version == 2 { throw FixError("uses compressed tags") }
            guard d.count >= 4 else { throw FixError("damaged ID3 tag") }
            let skip = version == 3 ? 4 + be32(d, 0) : syncsafe(d, 0)
            guard skip <= d.count else { throw FixError("damaged ID3 tag") }
            d.removeFirst(skip)
        }
        let raw = try parseFrames(d, version: version, unsync: unsync)
        return ID3Tag(version: version, length: length, plain: !unsync, frames: raw)
    }

    // Reading the tags at the end of the file

    struct OldTag {
        var name: String
        var frames: [Frame]
    }

    static let apeNames: [String: String] = [
        "TITLE": "TIT2", "ARTIST": "TPE1", "ALBUM": "TALB", "ALBUM ARTIST": "TPE2",
        "ALBUMARTIST": "TPE2", "YEAR": "TYER", "GENRE": "TCON", "TRACK": "TRCK", "DISC": "TPOS",
        "COMPOSER": "TCOM", "CONDUCTOR": "TPE3", "COPYRIGHT": "TCOP", "PUBLISHER": "TPUB",
        "LABEL": "TPUB", "BPM": "TBPM", "ISRC": "TSRC", "LYRICIST": "TEXT", "SUBTITLE": "TIT3",
        "COMPILATION": "TCMP", "COMMENT": "COMM", "LYRICS": "USLT",
    ]

    static func readAPE(_ b: Bytes, end: Int) throws -> (start: Int, tag: OldTag)? {
        let footer = end - 32
        guard matches(b, footer, "APETAGEX") else { return nil }
        let size = le32(b, footer + 12)
        let count = le32(b, footer + 16)
        var start = end - size
        guard size >= 32 && start >= 0 else { throw FixError("damaged APE tag") }

        var frames: [Frame] = []
        var pos = start
        for _ in 0..<count {
            guard pos + 8 <= footer else { throw FixError("damaged APE tag") }
            let length = le32(b, pos)
            let kind = (le32(b, pos + 4) >> 1) & 3
            pos += 8
            let keyStart = pos
            while pos < footer && b[pos] != 0 { pos += 1 }
            let key = latin1(Bytes(b[keyStart..<pos]))
            pos += 1
            guard pos + length <= footer else { throw FixError("damaged APE tag") }
            let value = Bytes(b[pos..<(pos + length)])
            pos += length
            let upper = key.uppercased()

            if kind == 0 {
                let text = decodeText(value, 3).replacingOccurrences(of: "\0", with: "/")
                if text.isEmpty { continue }
                if let id = apeNames[upper] {
                    if id == "COMM" || id == "USLT" {
                        frames.append(languageFrame(id, text))
                    } else if id == "TYER" {
                        frames.append(textFrame(id, String(text.prefix(4))))
                    } else {
                        frames.append(textFrame(id, text))
                    }
                } else {
                    frames.append(customFrame(key, text))
                }
            } else if upper == "COVER ART (FRONT)", let zero = value.firstIndex(of: 0) {
                let image = Bytes(value[(zero + 1)..<value.count])
                let isPNG = image.count > 4 && image[0] == 0x89 && image[1] == 0x50
                let mime = isPNG ? "image/png" : "image/jpeg"
                var body: Bytes = [0]
                body += Bytes(mime.utf8)
                body += [0, 3, 0]
                body += image
                frames.append(Frame(id: "APIC", body: body))
            }
        }
        if matches(b, start - 32, "APETAGEX") { start -= 32 }
        return (start, OldTag(name: "APE", frames: frames))
    }

    static func readID3v1(_ b: Bytes, end: Int) -> OldTag? {
        let s = end - 128
        guard matches(b, s, "TAG") else { return nil }
        // "APETAGEX" also contains "TAG"; don't be fooled by it.
        if matches(b, s - 3, "APETAGEX") { return nil }
        func field(_ from: Int, _ n: Int) -> String {
            var part = Bytes(b[(s + from)..<(s + from + n)])
            if let zero = part.firstIndex(of: 0) { part = Bytes(part[0..<zero]) }
            return latin1(part).trimmingCharacters(in: .whitespaces)
        }
        var frames: [Frame] = []
        let parts: [(String, Int, Int)] = [("TIT2", 3, 30), ("TPE1", 33, 30), ("TALB", 63, 30), ("TYER", 93, 4)]
        for p in parts {
            let text = field(p.1, p.2)
            if !text.isEmpty { frames.append(textFrame(p.0, text)) }
        }
        let comment = field(97, 30)
        if !comment.isEmpty { frames.append(languageFrame("COMM", comment)) }
        if b[s + 125] == 0 && b[s + 126] != 0 {
            frames.append(textFrame("TRCK", String(b[s + 126])))
        }
        let genre = b[s + 127] // 0 is often just an unset field
        if genre > 0 && genre < 148 { frames.append(textFrame("TCON", "(\(genre))")) }
        return OldTag(name: "ID3v1", frames: frames)
    }

    // Lyrics3 v2: "LYRICSBEGIN" ... 6-digit size, "LYRICS200"
    static func lyrics3Start(_ b: Bytes, end: Int) -> Int? {
        guard matches(b, end - 9, "LYRICS200"), end >= 15 else { return nil }
        guard let size = Int(latin1(Bytes(b[(end - 15)..<(end - 9)]))) else { return nil }
        let start = end - 15 - size
        return matches(b, start, "LYRICSBEGIN") ? start : nil
    }

    static func frameKey(_ f: Frame) -> String {
        if f.id == "TXXX" { return "TXXX:" + (readAllStrings(f.body).first ?? "").uppercased() }
        return f.id
    }

    static func looksLikeMP3(_ b: Bytes, _ start: Int, _ end: Int) -> Bool {
        var i = start
        while i < end && b[i] == 0 { i += 1 }
        let stop = min(end - 3, i + 65536)
        while i < stop {
            let second = b[i + 1]
            let third = b[i + 2]
            let sync = b[i] == 0xFF && (second & 0xE0) == 0xE0
            let layer3 = (second & 0x06) == 0x02
            let rates = (third >> 4) != 15 && ((third >> 2) & 3) != 3
            if sync && layer3 && rates { return true }
            i += 1
        }
        return false
    }

    /// Lyrics3 can hold the full titles that ID3v1 cut off at 30 characters, and the words of the song.
    static func readLyrics3(_ b: Bytes, _ start: Int, _ end: Int) -> [Frame] {
        var frames: [Frame] = []
        var pos = start + 11
        let stop = end - 15
        while pos + 8 <= stop, let size = Int(latin1(Bytes(b[(pos + 3)..<(pos + 8)]))), size >= 0, pos + 8 + size <= stop {
            let name = latin1(Bytes(b[pos..<(pos + 3)]))
            let text = latin1(Bytes(b[(pos + 8)..<(pos + 8 + size)])).trimmingCharacters(in: .whitespacesAndNewlines)
            pos += 8 + size
            if text.isEmpty { continue }
            switch name {
            case "ETT": frames.append(textFrame("TIT2", text))
            case "EAR": frames.append(textFrame("TPE1", text))
            case "EAL": frames.append(textFrame("TALB", text))
            case "LYR": frames.append(languageFrame("USLT", text))
            default: break
            }
        }
        return frames
    }

    struct Opened {
        var frames: [Frame] = []
        var versions: [String] = []
        var start = 0
        var end = 0
    }

    /// Finds every tag in the file, joins them together (the ID3v2 tag comes first), and finds where the sound is.
    static func openFile(_ b: Bytes) throws -> Opened {
        var file = Opened()
        file.end = b.count
        while let tag = try readID3(b, at: file.start) {
            var new: [Frame] = []
            for f in tag.frames { new.append(try convert(f, version: tag.version)) }
            if tag.version == 4 { new = downgrade(new) }
            let have = Set(file.frames.map { frameKey($0) })
            file.frames += new.filter { !have.contains(frameKey($0)) }
            file.versions.append("ID3v2.\(tag.version)")
            file.start += tag.length
        }
        var ape: [Frame] = []
        var v1: [Frame] = []
        var lyrics3: [Frame] = []
        while file.end > file.start {
            let end = file.end
            if end - 128 >= file.start, let tag = readID3v1(b, end: end) {
                v1 += tag.frames
                file.versions.append("ID3v1")
                file.end = end - 128
            } else if let tag = try readAPE(b, end: end), tag.start >= file.start {
                ape += tag.tag.frames
                file.versions.append("APEv2")
                file.end = tag.start
            } else if let start = lyrics3Start(b, end: end), start >= file.start {
                lyrics3 += readLyrics3(b, start, end)
                file.versions.append("Lyrics3")
                file.end = start
            } else {
                break
            }
        }
        for f in ape + lyrics3 + v1 {
            let key = frameKey(f)
            if let i = file.frames.firstIndex(where: { frameKey($0) == key }) {
                guard f.id == "TIT2" || f.id == "TPE1" || f.id == "TALB" else { continue }
                let shown = readAllStrings(file.frames[i].body).joined(separator: "/")
                let longer = readAllStrings(f.body).joined(separator: "/")
                // Only a text cut off at about 30 characters is completed.
                if shown.count >= 28 && shown.count <= 30 && longer.count > shown.count
                    && longer.lowercased().hasPrefix(shown.lowercased()) {
                    file.frames[i] = textFrame(f.id, shown + String(longer.dropFirst(shown.count)))
                }
            } else {
                file.frames.append(f)
            }
        }
        return file
    }

    /// The parts of a comment or lyrics frame.
    static func readLanguage(_ f: Frame) -> (language: Bytes, name: String, text: String)? {
        guard let enc = f.body.first, enc <= 3, f.body.count >= 5 else { return nil }
        var pos = 4
        let name = readString(f.body, &pos, enc)
        let text = readString(f.body, &pos, enc)
        return (Bytes(f.body[1..<4]), name, text)
    }

    /// The frame behind a field. Comments with a name of their own (such as iTunes' volume data) don't count.
    static func index(of field: TagField, in frames: [Frame]) -> Int? {
        if field == .comment {
            return frames.firstIndex { f in f.id == "COMM" && readLanguage(f)?.name.isEmpty == true }
        }
        return frames.firstIndex { $0.id == field.id3 }
    }

    static func picture(_ f: Frame) -> (mime: String, kind: UInt8, data: Data)? {
        guard f.id == "APIC", let enc = f.body.first, enc <= 3 else { return nil }
        var pos = 1
        let mime = readString(f.body, &pos, 0)
        guard pos < f.body.count else { return nil }
        let kind = f.body[pos]
        pos += 1
        _ = readString(f.body, &pos, enc)
        guard pos < f.body.count else { return nil }
        return (mime, kind, Data(f.body[pos..<f.body.count]))
    }

    static func coverIndex(_ frames: [Frame]) -> Int? {
        frames.firstIndex { picture($0)?.kind == 3 } ?? frames.firstIndex { $0.id == "APIC" }
    }

    static let names: [String: String] = [
        "TSOP": "Artist, for sorting", "TSOA": "Album, for sorting", "TSOT": "Title, for sorting",
        "TSO2": "Album artist, for sorting", "TSOC": "Composer, for sorting", "TENC": "Encoded by",
        "TSSE": "Encoder settings", "TCMP": "Part of a compilation", "TLAN": "Language", "TKEY": "Key",
        "TMED": "Media", "TLEN": "Length (ms)", "TEXT": "Lyricist", "TOPE": "Original artist", "TOAL": "Original album",
        "TORY": "Original year", "TDAT": "Date (DDMM)", "TIME": "Time (HHMM)", "TIT3": "Subtitle", "TPE4": "Remixed by",
        "TOFN": "Original file name", "TFLT": "File type", "TOWN": "Owner", "APIC": "Picture", "PRIV": "Private data",
        "POPM": "Rating", "PCNT": "Play counter", "UFID": "File identifier", "MCDI": "CD identifier", "IPLS": "People",
        "GEOB": "Attached file", "CHAP": "Chapter", "CTOC": "Chapter list", "SYLT": "Timed lyrics", "RVA2": "Volume",
    ]

    /// The frames that are not behind a field or the cover, with keys that stay the same each time the file is read.
    static func extraFrames(_ frames: [Frame]) -> [(key: String, index: Int)] {
        var used = Set(TagField.allCases.compactMap { index(of: $0, in: frames) })
        if let i = coverIndex(frames) { used.insert(i) }
        var seen: [String: Int] = [:]
        var out: [(key: String, index: Int)] = []
        for (i, f) in frames.enumerated() where !used.contains(i) {
            out.append((key: SongTags.uniqueKey(frameKey(f), &seen), index: i))
        }
        return out
    }

    static func extra(_ f: Frame, key: String) -> ExtraTag {
        let name = names[f.id].map { "\($0) (\(f.id))" } ?? f.id
        if f.id == "TXXX" {
            let parts = readAllStrings(f.body)
            return ExtraTag(key: key, name: (parts.first ?? "") + " (TXXX)", value: parts.dropFirst().joined(separator: "/"), editable: true)
        }
        if f.id.hasPrefix("T") {
            return ExtraTag(key: key, name: name, value: readAllStrings(f.body).joined(separator: "/"), editable: true)
        }
        if f.id == "COMM" || f.id == "USLT", let part = readLanguage(f) {
            return ExtraTag(key: key, name: (part.name.isEmpty ? name : part.name) + (part.name.isEmpty ? "" : " (\(f.id))"),
                            value: part.text, editable: false)
        }
        if f.id.hasPrefix("W") && f.id != "WXXX" {
            return ExtraTag(key: key, name: "Link (\(f.id))", value: latin1(f.body), editable: false)
        }
        return ExtraTag(key: key, name: name, value: "\(f.body.count) bytes", editable: false)
    }

    static func info(_ b: Bytes) throws -> SongTags.Info {
        let file = try openFile(b)
        var info = SongTags.Info()
        info.format = "MP3"
        info.version = file.versions.isEmpty ? "no tags" : file.versions.joined(separator: " + ")
        info.writable = true
        for field in TagField.allCases {
            guard let i = index(of: field, in: file.frames) else { continue }
            let f = file.frames[i]
            if field == .comment || field == .lyrics {
                info.fields[field] = readLanguage(f)?.text ?? ""
            } else {
                let text = readAllStrings(f.body).joined(separator: "/")
                info.fields[field] = field == .genre ? SongTags.genreName(text) : text
            }
        }
        if let i = coverIndex(file.frames) { info.cover = picture(file.frames[i])?.data }
        info.extras = extraFrames(file.frames).map { extra(file.frames[$0.index], key: $0.key) }
        return info
    }

    static func rewrite(_ b: Bytes, _ changes: SongTags.Changes) throws -> Bytes {
        let file = try openFile(b)
        guard looksLikeMP3(b, file.start, file.end) else { throw FixError("it doesn't look like MP3 sound") }
        var frames = file.frames

        // The other tags first, while their keys still match the file.
        var gone = Set<Int>()
        for item in extraFrames(frames) {
            guard let text = changes.extras[item.key], extra(frames[item.index], key: item.key).editable else { continue }
            if text.isEmpty {
                gone.insert(item.index)
            } else if frames[item.index].id == "TXXX" {
                frames[item.index] = customFrame(readAllStrings(frames[item.index].body).first ?? "", text)
            } else {
                frames[item.index] = textFrame(frames[item.index].id, text)
            }
        }
        frames = frames.enumerated().filter { !gone.contains($0.offset) }.map { $0.element }

        for (field, text) in changes.fields {
            let i = index(of: field, in: frames)
            if text.isEmpty {
                if let i = i { frames.remove(at: i) }
            } else {
                var new = textFrame(field.id3, text)
                if field == .comment || field == .lyrics {
                    new = languageFrame(field.id3, text)
                    if let i = i, let old = readLanguage(frames[i]) { new.body.replaceSubrange(1..<4, with: old.language) }
                }
                if let i = i { frames[i] = new } else { frames.append(new) }
            }
            if field == .year { frames.removeAll { $0.id == "TDAT" || $0.id == "TIME" } }
        }

        for tag in changes.added { frames.append(customFrame(tag.name, tag.value)) }
        if case .some(.id3(let old)) = changes.restore { frames = old }

        switch changes.cover {
        case .keep:
            break
        case .remove:
            frames.removeAll { $0.id == "APIC" }
        case .set(let data):
            let isPNG = data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])
            var body: Bytes = [0]
            body += Bytes((isPNG ? "image/png" : "image/jpeg").utf8)
            body += [0, 3, 0]
            body += Bytes(data)
            let new = Frame(id: "APIC", body: body)
            if let i = coverIndex(frames) { frames[i] = new } else { frames.append(new) }
        }

        let content = serialise(frames)
        let size = content.count + 2048
        guard size < 1 << 28 else { throw FixError("the tag is too large") }
        var out: Bytes = [0x49, 0x44, 0x33, 3, 0, 0] // "ID3", version 2.3
        for shift in [21, 14, 7, 0] { out.append(UInt8((size >> shift) & 0x7F)) }
        out += content
        out += Bytes(repeating: 0, count: 2048)
        out += b[file.start..<file.end]
        return out
    }

    static func sameSound(_ old: Bytes, _ new: Bytes) throws -> Bool {
        let a = try openFile(old)
        let z = try openFile(new)
        return z.versions == ["ID3v2.3"] && old[a.start..<a.end] == new[z.start..<z.end]
    }
}

/// M4A tags: the list of items iTunes and Apple Music use.
enum MP4 {
    struct Atom {
        var type: String
        var start: Int
        var header: Int
        var size: Int
        var body: Int { start + header }
        var end: Int { start + size }
    }

    struct Item {
        var type: String
        var bytes: Bytes // the whole item, its own header included
    }

    /// The boxes between two places in the file. Anything after the last whole box is left out.
    static func atoms(_ b: Bytes, _ from: Int, _ to: Int) -> [Atom] {
        var out: [Atom] = []
        var pos = from
        while pos + 8 <= to {
            var size = ID3.be32(b, pos)
            var header = 8
            if size == 1 {
                guard pos + 16 <= to, ID3.be32(b, pos + 8) < 1 << 20 else { break }
                size = ID3.be32(b, pos + 8) * 4294967296 + ID3.be32(b, pos + 12)
                header = 16
            } else if size == 0 {
                size = to - pos
            }
            guard size >= header && pos + size <= to else { break }
            out.append(Atom(type: ID3.latin1(Bytes(b[(pos + 4)..<(pos + 8)])), start: pos, header: header, size: size))
            pos += size
        }
        return out
    }

    static func number(_ n: Int, _ count: Int) -> Bytes {
        var out = Bytes()
        for i in 0..<count { out.append(UInt8((n >> (8 * (count - 1 - i))) & 0xFF)) }
        return out
    }

    static func box(_ type: String, _ body: Bytes) -> Bytes {
        var out = number(body.count + 8, 4)
        for u in type.unicodeScalars { out.append(UInt8(truncatingIfNeeded: u.value)) }
        out += body
        return out
    }

    struct Opened {
        var moov: Atom
        var udta: Atom?
        var meta: Atom?
        var metaSkip = 4 // version and flags before the first box
        var ilst: Atom?
        var items: [Item] = []
    }

    static func openFile(_ b: Bytes) throws -> Opened {
        let top = atoms(b, 0, b.count)
        guard top.first?.type == "ftyp", let moov = top.first(where: { $0.type == "moov" }) else {
            throw FixError("it isn't a normal M4A file")
        }
        guard !top.contains(where: { $0.type == "moof" }) else { throw FixError("it is a streaming M4A, which can't be edited") }
        var file = Opened(moov: moov)
        file.udta = atoms(b, moov.body, moov.end).first(where: { $0.type == "udta" })
        if let udta = file.udta { file.meta = atoms(b, udta.body, udta.end).first(where: { $0.type == "meta" }) }
        if let meta = file.meta {
            if ID3.matches(b, meta.body + 4, "hdlr") { file.metaSkip = 0 }
            file.ilst = atoms(b, meta.body + file.metaSkip, meta.end).first(where: { $0.type == "ilst" })
        }
        if let ilst = file.ilst {
            file.items = atoms(b, ilst.body, ilst.end).map { Item(type: $0.type, bytes: Bytes(b[$0.start..<$0.end])) }
        }
        return file
    }

    /// The first value in an item: its kind (1 text, 13 JPEG, 14 PNG, 21 number) and its bytes.
    static func value(_ item: Item) -> (kind: Int, bytes: Bytes)? {
        guard let data = atoms(item.bytes, 8, item.bytes.count).first(where: { $0.type == "data" }), data.size >= 16 else { return nil }
        return (ID3.be32(item.bytes, data.body) & 0xFFFFFF, Bytes(item.bytes[(data.body + 8)..<data.end]))
    }

    static func dataBox(_ kind: Int, _ value: Bytes) -> Bytes {
        box("data", number(kind, 4) + number(0, 4) + value)
    }

    static func bigEndian(_ b: Bytes) -> Int {
        var n = 0
        for x in b.prefix(7) { n = n * 256 + Int(x) }
        return n
    }

    static func text(_ item: Item) -> String {
        guard let v = value(item) else { return "" }
        if item.type == "trkn" || item.type == "disk" {
            guard v.bytes.count >= 6 else { return "" }
            let n = Int(v.bytes[2]) * 256 + Int(v.bytes[3])
            let total = Int(v.bytes[4]) * 256 + Int(v.bytes[5])
            return n == 0 ? "" : (total > 0 ? "\(n)/\(total)" : "\(n)")
        }
        if v.kind == 1 { return ID3.decodeText(v.bytes, 3) }
        if item.type == "gnre" {
            let n = bigEndian(v.bytes) - 1
            return SongTags.genres.indices.contains(n) ? SongTags.genres[n] : ""
        }
        if v.kind == 21 || (v.kind == 0 && v.bytes.count <= 4) { return String(bigEndian(v.bytes)) }
        return "\(v.bytes.count) bytes"
    }

    static func makeItem(_ field: TagField, _ text: String) throws -> Item? {
        guard let type = field.mp4 else { return nil }
        var data = dataBox(1, Bytes(text.utf8))
        if field == .track || field == .disc {
            let parts = text.split(separator: "/").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
            let n = parts.first ?? 0
            let total = parts.count > 1 ? parts[1] : 0
            guard n > 0 && n < 65536 && total >= 0 && total < 65536 else {
                throw FixError("\(field.rawValue) must be a number, such as 7 or 7/14")
            }
            var bytes = number(0, 2) + number(n, 2)
            bytes += number(total, 2)
            if field == .track { bytes += [0, 0] }
            data = dataBox(0, bytes)
        } else if field == .bpm {
            guard let n = Double(text), n > 0, n < 65536 else { throw FixError("BPM must be a number") }
            data = dataBox(21, number(Int(n.rounded()), 2))
        }
        return Item(type: type, bytes: box(type, data))
    }

    static let names: [String: String] = [
        "\u{A9}too": "Encoded by", "cpil": "Part of a compilation", "pgap": "Gapless album", "soar": "Artist, for sorting",
        "soal": "Album, for sorting", "sonm": "Title, for sorting", "soaa": "Album artist, for sorting",
        "soco": "Composer, for sorting", "apID": "Apple account", "purd": "Purchase date", "stik": "Media kind",
        "rtng": "Explicit rating", "cnID": "Catalogue number", "desc": "Description", "ldes": "Long description",
        "xid ": "Vendor identifier", "ownr": "Owner", "covr": "Picture", "gnre": "Genre number",
    ]

    /// The name of an item; for "----" items, the name written inside it.
    static func itemName(_ item: Item) -> String {
        if item.type == "----", let name = atoms(item.bytes, 8, item.bytes.count).first(where: { $0.type == "name" }), name.size > 12 {
            return ID3.decodeText(Bytes(item.bytes[(name.body + 4)..<name.end]), 3)
        }
        return item.type
    }

    static func isField(_ type: String) -> Bool {
        type == "covr" || type == "gnre" || TagField.allCases.contains { $0.mp4 == type }
    }

    static func extraItems(_ items: [Item]) -> [(key: String, index: Int)] {
        var seen: [String: Int] = [:]
        var out: [(key: String, index: Int)] = []
        for (i, item) in items.enumerated() where !isField(item.type) {
            out.append((key: SongTags.uniqueKey(itemName(item), &seen), index: i))
        }
        return out
    }

    static func info(_ b: Bytes) throws -> SongTags.Info {
        let file = try openFile(b)
        var info = SongTags.Info()
        info.format = "M4A"
        info.version = file.items.isEmpty ? "no tags" : "iTunes tags"
        info.writable = true
        for field in TagField.allCases {
            if let item = file.items.first(where: { $0.type == field.mp4 }) { info.fields[field] = text(item) }
        }
        if info.fields[.genre] == nil, let item = file.items.first(where: { $0.type == "gnre" }) { info.fields[.genre] = text(item) }
        if let cover = file.items.first(where: { $0.type == "covr" }).flatMap({ value($0) }) { info.cover = Data(cover.bytes) }
        info.extras = extraItems(file.items).map { entry -> ExtraTag in
            let item = file.items[entry.index]
            let shown = names[item.type] ?? itemName(item)
            return ExtraTag(key: entry.key, name: shown, value: text(item), editable: value(item)?.kind == 1 && item.type != "apID")
        }
        return info
    }

    /// The same item with another text in it.
    static func replaceText(_ item: Item, _ text: String) -> Item {
        var body = Bytes()
        var done = false
        for part in atoms(item.bytes, 8, item.bytes.count) {
            if part.type == "data" {
                if !done { body += dataBox(1, Bytes(text.utf8)) }
                done = true
            } else {
                body += item.bytes[part.start..<part.end]
            }
        }
        return Item(type: item.type, bytes: box(item.type, body))
    }

    /// A box's contents with one of the boxes inside it swapped for a new one, or added at the end.
    static func swap(_ b: Bytes, from: Int, to: Int, old: Atom?, new: Bytes) -> Bytes {
        guard let old = old else {
            let last = atoms(b, from, to).last?.end ?? from
            return Bytes(b[from..<last]) + new + Bytes(b[last..<to])
        }
        return Bytes(b[from..<old.start]) + new + Bytes(b[old.end..<to])
    }

    static func rewrite(_ b: Bytes, _ changes: SongTags.Changes) throws -> Bytes {
        let file = try openFile(b)
        var items = file.items
        var gone = Set<Int>()
        for entry in extraItems(items) {
            guard let text = changes.extras[entry.key], value(items[entry.index])?.kind == 1 else { continue }
            if text.isEmpty { gone.insert(entry.index) } else { items[entry.index] = replaceText(items[entry.index], text) }
        }
        items = items.enumerated().filter { !gone.contains($0.offset) }.map { $0.element }

        for (field, text) in changes.fields {
            guard let type = field.mp4 else { continue }
            if field == .genre { items.removeAll { $0.type == "gnre" } }
            let i = items.firstIndex { $0.type == type }
            if text.isEmpty {
                items.removeAll { $0.type == type }
            } else if let new = try makeItem(field, text) {
                if let i = i { items[i] = new } else { items.append(new) }
            }
        }
        switch changes.cover {
        case .keep:
            break
        case .remove:
            items.removeAll { $0.type == "covr" }
        case .set(let data):
            let isPNG = data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])
            let new = Item(type: "covr", bytes: box("covr", dataBox(isPNG ? 14 : 13, Bytes(data))))
            let i = items.firstIndex { $0.type == "covr" }
            if let i = i { items[i] = new } else { items.append(new) }
        }

        for tag in changes.added {
            var body = box("mean", number(0, 4) + Bytes("com.apple.iTunes".utf8))
            body += box("name", number(0, 4) + Bytes(tag.name.utf8))
            body += dataBox(1, Bytes(tag.value.utf8))
            items.append(Item(type: "----", bytes: box("----", body)))
        }
        if case .some(.mp4(let old)) = changes.restore { items = old }

        var list = Bytes()
        for item in items { list += item.bytes }
        let ilst = box("ilst", list)

        var metaBody = Bytes()
        if let meta = file.meta {
            metaBody = Bytes(b[meta.body..<(meta.body + file.metaSkip)])
            metaBody += swap(b, from: meta.body + file.metaSkip, to: meta.end, old: file.ilst, new: ilst)
        } else {
            var handler = number(0, 8)
            handler += Bytes("mdirappl".utf8)
            handler += number(0, 8)
            handler.append(0)
            metaBody = number(0, 4) + box("hdlr", handler)
            metaBody += ilst
        }
        let newMeta = box("meta", metaBody)
        var newUdta = box("udta", newMeta)
        if let udta = file.udta { newUdta = box("udta", swap(b, from: udta.body, to: udta.end, old: file.meta, new: newMeta)) }
        var moov = box("moov", swap(b, from: file.moov.body, to: file.moov.end, old: file.udta, new: newUdta))

        // The file says where each piece of sound is, so when the tags before it grow or shrink, those places move too.
        let shift = moov.count - file.moov.size
        if shift != 0 { try moveOffsets(&moov, 8, moov.count, after: file.moov.end, by: shift) }
        return Bytes(b[0..<file.moov.start]) + moov + Bytes(b[file.moov.end..<b.count])
    }

    /// Finds the tables of sound positions inside a "moov" box.
    static func offsetTables(_ b: Bytes, _ from: Int, _ to: Int) -> [Atom] {
        var out: [Atom] = []
        for atom in atoms(b, from, to) {
            if atom.type == "stco" || atom.type == "co64" {
                out.append(atom)
            } else if ["trak", "mdia", "minf", "stbl"].contains(atom.type) {
                out += offsetTables(b, atom.body, atom.end)
            }
        }
        return out
    }

    static func offsets(_ b: Bytes, _ table: Atom) throws -> [(place: Int, value: Int)] {
        let width = table.type == "stco" ? 4 : 8
        guard table.size >= table.header + 8 else { throw FixError("the file is damaged") }
        let count = ID3.be32(b, table.body + 4)
        guard table.body + 8 + count * width <= table.end else { throw FixError("the file is damaged") }
        var out: [(place: Int, value: Int)] = []
        for i in 0..<count {
            let place = table.body + 8 + i * width
            let value = width == 4 ? ID3.be32(b, place) : ID3.be32(b, place) * 4294967296 + ID3.be32(b, place + 4)
            out.append((place: place, value: value))
        }
        return out
    }

    static func moveOffsets(_ moov: inout Bytes, _ from: Int, _ to: Int, after limit: Int, by shift: Int) throws {
        for table in offsetTables(moov, from, to) {
            let width = table.type == "stco" ? 4 : 8
            for entry in try offsets(moov, table) where entry.value >= limit {
                let moved = entry.value + shift
                guard width == 8 || moved < 4294967296 else { throw FixError("the file is too large to edit") }
                moov.replaceSubrange(entry.place..<(entry.place + width), with: number(moved, width))
            }
        }
    }

    /// Checks that all the sound is the same and that every position still points at the same piece of it.
    static func sameSound(_ old: Bytes, _ new: Bytes) throws -> Bool {
        let a = try openFile(old)
        let z = try openFile(new)
        let before = atoms(old, 0, old.count).filter { $0.type == "mdat" }
        let after = atoms(new, 0, new.count).filter { $0.type == "mdat" }
        guard before.count == after.count, !before.isEmpty else { return false }
        for (x, y) in zip(before, after) where old[x.body..<x.end] != new[y.body..<y.end] { return false }
        let first = offsetTables(old, a.moov.body, a.moov.end)
        let second = offsetTables(new, z.moov.body, z.moov.end)
        guard first.count == second.count else { return false }
        for (x, y) in zip(first, second) {
            let from = try offsets(old, x)
            let to = try offsets(new, y)
            guard from.count == to.count else { return false }
            for (p, q) in zip(from, to) {
                let length = min(16, old.count - p.value, new.count - q.value)
                guard length > 0 else { return false }
                let piece = old[p.value..<(p.value + length)]
                let moved = new[q.value..<(q.value + length)]
                guard piece == moved else { return false }
            }
        }
        return true
    }
}

/// The bulk fixes in the tag editor.
enum TextFix: String, CaseIterable, Identifiable {
    case replace = "Find and replace"
    case capitals = "Capitals On Each Word"
    case sentence = "First letter only"
    case upper = "ALL CAPITALS"
    case lower = "all small letters"
    case tidy = "Remove extra spaces"
    var id: String { rawValue }

    func apply(_ text: String, find: String, with new: String) -> String {
        switch self {
        case .replace:
            return find.isEmpty ? text : text.replacingOccurrences(of: find, with: new, options: [.caseInsensitive])
        case .capitals:
            // A word already in capitals, such as DJ or R.E.M., stays that way unless the whole text is in capitals.
            let shouting = text == text.uppercased()
            let words = text.components(separatedBy: " ").map { word -> String in
                if !shouting && word.count > 1 && word == word.uppercased() && word != word.lowercased() { return word }
                return Self.capitalised(word)
            }
            return words.joined(separator: " ")
        case .sentence: return Self.capitalised(text)
        case .upper: return text.uppercased()
        case .lower: return text.lowercased()
        case .tidy: return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
    }

    /// Small letters, with the first letter a capital even after a bracket or a quote mark.
    private static func capitalised(_ text: String) -> String {
        let small = text.lowercased()
        guard let i = small.firstIndex(where: { $0.isLetter || $0.isNumber }) else { return small }
        return String(small[..<i]) + small[i...i].uppercased() + String(small[small.index(after: i)...])
    }
}

/// Works out tags from a file's name, following a pattern such as "{track} - {title} - {artist} - {album}".
/// A "/" in the pattern reaches into the folder names. Plain words ("track number - title") work too.
struct NamePattern {
    static let words: [(word: String, field: TagField?)] = [
        ("track number", .track), ("album artist", .albumArtist), ("disc number", .disc), ("track", .track),
        ("title", .title), ("artist", .artist), ("album", .album), ("year", .year), ("disc", .disc),
        ("genre", .genre), ("composer", .composer), ("comment", .comment), ("skip", nil),
    ]

    private let regex: NSRegularExpression
    private let fields: [TagField?]
    private let folders: Int

    init(_ pattern: String) throws {
        let text = pattern.trimmingCharacters(in: .whitespaces)
        let braces = text.contains("{")
        var expression = "^"
        var found: [TagField?] = []
        var rest = Substring(text)
        var lastWasField = false
        while let c = rest.first {
            var matched: (word: String, field: TagField?)?
            for entry in Self.words {
                let want = braces ? "{" + entry.word + "}" : entry.word
                if rest.lowercased().hasPrefix(want) {
                    matched = (word: want, field: entry.field)
                    break
                }
            }
            if let hit = matched {
                guard !lastWasField else { throw FixError("Put something between the parts, such as a dash or a space.") }
                switch hit.field {
                case .some(.track): expression += "(\\d{1,3})"
                case .some(.disc): expression += "(\\d{1,2})"
                case .some(.year): expression += "(\\d{4})"
                default: expression += "([^/]+?)"
                }
                found.append(hit.field)
                rest = rest.dropFirst(hit.word.count)
                lastWasField = true
            } else if c == "{" {
                let word = String(rest.prefix { $0 != "}" }) + "}"
                throw FixError("\(word) isn't one of the parts. Use the buttons below.")
            } else if c.isWhitespace {
                expression += "\\s+"
                rest = rest.drop { $0.isWhitespace }
                lastWasField = false
            } else {
                expression += NSRegularExpression.escapedPattern(for: String(c))
                rest = rest.dropFirst()
                lastWasField = false
            }
        }
        guard found.contains(where: { $0 != nil }) else { throw FixError("Add at least one part, such as {title}.") }
        fields = found
        folders = text.filter { $0 == "/" }.count
        regex = try NSRegularExpression(pattern: expression + "$", options: [.caseInsensitive])
    }

    /// The tags in a song's file name, or nil when the name doesn't fit the pattern.
    func read(_ url: URL, underscores: Bool) -> [TagField: String]? {
        var parts = url.deletingPathExtension().pathComponents.suffix(folders + 1).map { $0 }
        if underscores { parts = parts.map { $0.replacingOccurrences(of: "_", with: " ") } }
        let name = parts.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "/")
        guard let hit = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { return nil }
        var out: [TagField: String] = [:]
        for (i, field) in fields.enumerated() {
            guard let field = field, let range = Range(hit.range(at: i + 1), in: name) else { continue }
            var value = String(name[range]).trimmingCharacters(in: .whitespaces)
            if field == .track || field == .disc { value = String(Int(value) ?? 0) }
            out[field] = value
        }
        return out
    }
}
