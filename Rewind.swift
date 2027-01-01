import Foundation

/// A counted play has a stable ID. A measured interval carries seconds instead.
/// They are separate because a skip, a seek and a completed play mean different things.
struct RewindEntry: Codable, Sendable {
    let path: String
    let start: Date
    var seconds: Double = 0
    var play: UUID?
}

struct RewindTrack: Sendable {
    let title: String
    let artist: String
    let albumID: String
    let album: String
}

struct RewindYear: Sendable {
    struct Rank: Identifiable, Sendable {
        let id: String
        let label: String
        var count: Int
    }
    let year: Int
    var months = Array(repeating: 0, count: 12)
    var plays = 0
    var seconds = 0.0
    var longest = 0.0
    var longestStart: Date?
    var days = [Date:Int]()
    var artists = [String:Rank]()
    var albums = [String:Rank]()
    var tracks = [String:Rank]()
    var discoveries = [String]()
    var rediscoveries = [String]()
    var busiest: Date? {
        days.keys.sorted().max { days[$0, default: 0] < days[$1, default: 0] }
    }
    static func top(_ ranks: [String:Rank], limit: Int = 5) -> [Rank] {
        Array(ranks.values.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            if $0.label != $1.label { return $0.label < $1.label }
            return $0.id < $1.id
        }.prefix(limit))
    }
}

struct RewindSummary: Sendable {
    var years = [Int:RewindYear]()
    var skipped = 0
    var damaged = 0
    var historyOnly = 0

    /// Use local calendar boundaries, including leap days and daylight saving.
    /// A session allows a five-minute break but only adds measured playback.
    init(events: [RewindEntry], previous: [RewindEntry], catalogue: [String:RewindTrack],
         selected: Set<String>? = nil, calendar: Calendar = Calendar(identifier: .gregorian)) {
        var known = Set(events.compactMap(\.play))
        let older = previous.filter { entry in
            guard let id = entry.play else { return false }
            return known.insert(id).inserted
        }
        historyOnly = older.count
        var seen = Set<UUID>(), artists = Set<String>(), lastAlbum = [String:Date]()
        var returned = [Int:Set<String>]()
        var end: Date?, began: Date?, session = 0.0, sessionYear = 0
        let moved = MovedSongs(catalogue.keys)
        for entry in (events + older).sorted(by: { $0.start < $1.start }) {
            guard entry.start.timeIntervalSince1970.isFinite, entry.seconds.isFinite,
                  entry.seconds >= 0, entry.seconds <= 120 else { damaged += 1; continue }
            // A song played before its music folder was renamed or moved counts as the same song.
            let path = catalogue[entry.path] != nil ? entry.path : moved.now(entry.path) ?? entry.path
            guard let item = catalogue[path] else { skipped += 1; continue }
            let included = selected?.contains(path) ?? true
            let year = calendar.component(.year, from: entry.start)
            if let id = entry.play, seen.insert(id).inserted {
                let artist = item.artist.trimmingCharacters(in: .whitespacesAndNewlines)
                let artistID = artist.lowercased()
                let named = !artist.isEmpty && artistID != "unknown artist"
                let first = named && artists.insert(artistID).inserted
                let old = lastAlbum.updateValue(entry.start, forKey: item.albumID)
                guard included else { continue }
                if years[year] == nil { years[year] = RewindYear(year: year) }
                years[year]!.plays += 1
                let month = calendar.component(.month, from: entry.start)
                years[year]!.months[month - 1] += 1
                years[year]!.days[calendar.startOfDay(for: entry.start), default: 0] += 1
                let trackName = named ? item.title + " · " + artist : item.title
                years[year]!.tracks[path, default: .init(id: path, label: trackName, count: 0)].count += 1
                if named {
                    years[year]!.artists[artistID, default: .init(id: artistID, label: artist, count: 0)].count += 1
                    if first { years[year]!.discoveries.append(artist) }
                }
                if !item.albumID.isEmpty && !item.album.isEmpty && item.album != "Unknown album" {
                    years[year]!.albums[item.albumID, default: .init(id: item.albumID, label: item.album, count: 0)].count += 1
                    if let old, let anniversary = calendar.date(byAdding: .day, value: 180, to: old),
                       entry.start >= anniversary, returned[year, default: []].insert(item.albumID).inserted {
                        years[year]!.rediscoveries.append(item.album)
                    }
                }
            }
            guard included, entry.seconds > 0 else { continue }
            var start = entry.start
            let finish = start.addingTimeInterval(entry.seconds)
            // Do not double count overlapping clock samples or crossfades.
            if let end { start = max(start, end) }
            while start < finish {
                guard let period = calendar.dateInterval(of: .year, for: start), period.end > start else { break }
                let y = calendar.component(.year, from: start)
                if years[y] == nil { years[y] = RewindYear(year: y) }
                if y != sessionYear || end == nil || start.timeIntervalSince(end ?? start) > 300 {
                    sessionYear = y; session = 0; began = start
                }
                let stop = min(finish, period.end)
                let added = stop.timeIntervalSince(start)
                session += added
                years[y]!.seconds += added
                if session > years[y]!.longest {
                    years[y]!.longest = session
                    years[y]!.longestStart = began
                }
                end = stop
                start = stop
            }
        }
    }
}

/// Finds where a song is now by its last two folders and file name, such as Artist/Album/Song.
/// Only when exactly one song in the library has them, so two copies are never mixed up.
struct MovedSongs {
    private var places = [String: String?]()
    init<S: Sequence>(_ paths: S) where S.Element == String {
        for path in paths {
            guard let tail = Self.tail(path) else { continue }
            if places[tail] == nil { places[tail] = .some(path) } else { places[tail] = .some(nil) }
        }
    }
    func now(_ old: String) -> String? { Self.tail(old).flatMap { places[$0] ?? nil } }
    private static func tail(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        return parts.count > 3 ? parts.suffix(3).joined(separator: "/") : nil
    }
}

/// A progress sample is useful only while the playback clock is advancing.
/// Elapsed time comes from uptime, never from the seek position or track length.
struct RewindClock {
    private var last: (path: String, position: Double, uptime: Double, date: Date)?
    private var pending: RewindEntry?

    mutating func finish() -> RewindEntry? {
        defer { last = nil; pending = nil }
        return pending
    }

    mutating func sample(_ path: String, position: Double, uptime: Double, date: Date) -> RewindEntry? {
        guard position.isFinite, uptime.isFinite else { return finish() }
        let previous = last
        last = (path, position, uptime, date)
        guard let previous else { return nil }
        let delta = uptime - previous.uptime
        let progress = position - previous.position
        guard previous.path == path, delta > 0, delta < 3, progress > 0,
              progress <= delta * 4 + 0.5, abs(date.timeIntervalSince(previous.date) - delta) < 1 else {
            defer { pending = nil }
            return pending
        }
        if pending == nil { pending = RewindEntry(path: path, start: previous.date) }
        pending?.seconds += delta
        if (pending?.seconds ?? 0) >= 60 {
            defer { pending = nil }
            return pending
        }
        return nil
    }
}

enum RewindFile {
    static func append(_ entry: RewindEntry, to file: URL) throws {
        var data = try JSONEncoder().encode(entry)
        data.append(10)
        if !FileManager.default.fileExists(atPath: file.path) {
            try data.write(to: file, options: .atomic)
            return
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data([10]) { data.insert(10, at: 0) }
            try handle.seekToEnd()
        }
        try handle.write(contentsOf: data)
    }

    static func read(_ file: URL) throws -> (records: [RewindEntry], damaged: Int) {
        guard FileManager.default.fileExists(atPath: file.path) else { return ([], 0) }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let decoder = JSONDecoder()
        var rows = [RewindEntry](), damaged = 0
        for line in data.split(separator: 10) {
            if let row = try? decoder.decode(RewindEntry.self, from: Data(line)) { rows.append(row) }
            else { damaged += 1 }
        }
        return (rows, damaged)
    }
}

/// Called on the player thread. File operations use the existing serial history queue,
/// so resets and reads cannot overtake queued writes.
final class RewindRecorder {
    static let enabledKey = "mizzle.rewind.record"
    private var clock = RewindClock()
    private let queue: DispatchQueue
    private let folder: URL
    private var currentKey = ""
    private var failed = Set<String>() // accessed on queue only

    init(folder: URL, queue: DispatchQueue) {
        self.folder = folder
        self.queue = queue
    }
    func url(_ key: String) -> URL {
        // Encode the library identifier to keep it inside the history folder.
        let id = Data(key.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return folder.appendingPathComponent("Rewind-" + id + ".jsonl")
    }
    private func write(_ entry: RewindEntry, key: String) {
        let file = url(key)
        queue.async { [self] in
            do { try RewindFile.append(entry, to: file) }
            catch { failed.insert(key) }
        }
    }
    func sample(_ path: String, position: Double, key: String) {
        if currentKey != key { flush(); currentKey = key }
        if let row = clock.sample(path, position: position, uptime: ProcessInfo.processInfo.systemUptime, date: Date()) {
            write(row, key: key)
        }
    }
    func count(_ path: String, key: String, id: UUID = UUID(), date: Date = Date()) {
        write(RewindEntry(path: path, start: date, play: id), key: key)
    }
    func flush() {
        if let row = clock.finish() { write(row, key: currentKey) }
    }
    func discard() { clock = RewindClock() }
    func clearOnQueue(_ key: String) throws {
        let file = url(key)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        failed.remove(key)
    }
    @MainActor func clear(_ key: String) async throws {
        if currentKey == key { discard() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
            queue.async { [self] in
                do {
                    try clearOnQueue(key)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    @MainActor func read(_ key: String) async throws -> (records: [RewindEntry], damaged: Int, writeFailed: Bool) {
        flush()
        let file = url(key)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let result = try RewindFile.read(file)
                    continuation.resume(returning: (result.records, result.damaged, failed.contains(key)))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
