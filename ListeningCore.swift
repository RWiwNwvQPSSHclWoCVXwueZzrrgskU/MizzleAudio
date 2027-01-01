import Foundation

enum LibraryTool: String, Identifiable {
    case statistics = "Music Library Statistics"
    case timed = "Time-based playback"
    var id: String { rawValue }
}

struct ListeningItem: Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let albumID: String
    let album: String
    let plays: Int
    var date: Date?              // when the file was last changed
    var seconds: Double
    var bytes: Int64
    var format: String
    var measured: Bool { seconds.isFinite && seconds > 0 && seconds <= 31536000 }
    var quality: String {
        switch format {
        case "FLAC", "ALAC", "PCM": return "Lossless"
        case "MP3", "AAC": return "Lossy"
        default: return "Unknown"
        }
    }
    /// "1 play", "2 plays"
    static func count(_ n: Int, _ thing: String) -> String { "\(n.formatted()) \(thing)\(n == 1 ? "" : "s")" }
    /// Jan, Feb and so on. A calendar made by hand has no language until it's given one, and then only says M01, M02.
    static func months(_ locale: Locale = .current) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return calendar.shortMonthSymbols
    }
    static func time(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < 1e16 else { return "—" }
        let s = Int(value.rounded())
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

struct ListeningReport: Sendable {
    struct Storage: Sendable {
        var tracks = 0
        var bytes: Int64 = 0
        mutating func add(_ item: ListeningItem) {
            tracks += 1
            bytes += max(0, item.bytes)
        }
    }
    var tracks = 0, albums = 0, artists = 0, heard = 0, missingLength = 0, missingSize = 0
    var seconds = 0.0
    var formats = [String: Storage](), quality = [String: Storage]()
    var years = [Int: Int]()
    var first: ListeningItem?, last: ListeningItem?
    var topArtists = [String](), topAlbums = [String]()
    var percentage: Double { tracks == 0 ? 0 : 100 * Double(heard) / Double(tracks) }

    init(_ items: [ListeningItem]) {
        var artistCounts = [String: Int](), albumCounts = [String: Int]()
        var dates = [String: Date](), names = [String: String]()
        tracks = items.count
        for item in items {
            let id = item.albumID
            names[id] = item.album
            let plays = max(0, item.plays)
            if !item.artist.isEmpty { artistCounts[item.artist, default: 0] += plays }
            albumCounts[id, default: 0] += plays
            if plays > 0 { heard += 1 }
            if let date = item.date, date > Date(timeIntervalSince1970: 0) {
                dates[id] = min(date, dates[id] ?? date)
            }
            formats[item.format, default: Storage()].add(item)
            quality[item.quality, default: Storage()].add(item)
            if item.bytes <= 0 { missingSize += 1 }
            guard item.measured else { missingLength += 1; continue }
            seconds += item.seconds
            if item.seconds < (first?.seconds ?? .infinity) { first = item }
            if item.seconds > (last?.seconds ?? 0) { last = item }
        }
        let calendar = Calendar(identifier: .gregorian)
        for date in dates.values { years[calendar.component(.year, from: date), default: 0] += 1 }
        albums = albumCounts.count
        artists = artistCounts.count
        func best(_ counts: [String:Int], _ labels: [String:String]) -> [String] {
            counts.filter { $0.value > 0 }.sorted {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }.prefix(5).map { "\(labels[$0.key] ?? $0.key) · \(ListeningItem.count($0.value, "play"))" }
        }
        topArtists = best(artistCounts, [:])
        topAlbums = best(albumCounts, names)
    }
}

enum TimedMix {
    /// Random starts, then a two-pointer search for the closest pair of whole songs.
    /// Keep a strict upper bound even for tracks with fractional durations.
    static func make(_ items: [ListeningItem], minutes: Int) -> [ListeningItem] {
        guard (1...1440).contains(minutes) else { return [] }
        let budget = Double(minutes * 60)
        var seen = Set<String>()
        let songs = items.filter { $0.measured && $0.seconds <= budget && seen.insert($0.id).inserted }
        if songs.reduce(0.0, { $0 + $1.seconds }) <= budget { return songs.shuffled() }
        let sorted = songs.indices.shuffled().sorted { songs[$0].seconds < songs[$1].seconds }
        var best = [Int](), bestTime = 0.0
        for pass in 0..<12 {
            if Task.isCancelled { return [] }
            var chosen = [Int](), used = Set<Int>(), sum = 0.0
            let reserve = pass == 0 ? 0 : min(budget, Double.random(in: 240...680))
            for i in songs.indices.shuffled() {
                if sum + reserve >= budget { break }
                if sum + songs[i].seconds <= budget {
                    chosen.append(i); used.insert(i); sum += songs[i].seconds
                }
            }
            let left = sorted.filter { !used.contains($0) }
            var lo = 0, hi = left.count - 1, fill = 0.0, pair = [Int]()
            while lo <= hi {
                let a = left[lo], b = left[hi], single = songs[b].seconds
                if sum + single > budget { hi -= 1; continue }
                if single > fill { fill = single; pair = [b] }
                if lo == hi { break }
                let both = songs[a].seconds + single
                if sum + both <= budget {
                    if both > fill { fill = both; pair = [a,b] }
                    lo += 1
                } else { hi -= 1 }
            }
            for i in pair + left.reversed() where !used.contains(i) && sum + songs[i].seconds <= budget {
                used.insert(i); chosen.append(i); sum += songs[i].seconds
            }
            if sum > bestTime { best = chosen; bestTime = sum }
            if budget - bestTime < 0.05 { break }
        }
        return best.map { songs[$0] }
    }
}

struct TransferPoint: Codable, Equatable, Sendable {
    let token: UUID
    let path: String
    let bytes: Int64
    let seconds: Double
    let duration: Double

    func fits(_ length: Double) -> Bool {
        seconds.isFinite && seconds >= 0 && length.isFinite && duration.isFinite &&
        abs(length - duration) <= 1 && seconds < min(length, duration) - 1
    }

    /// Exact path or a unique longest matching suffix, always with identical byte count.
    func match(_ candidates: [(path: String, bytes: Int64)]) -> Int? {
        let parts = path.split(separator: "/").reversed()
        var best = 0, found: Int?
        for (index, item) in candidates.enumerated() where item.bytes == bytes && bytes > 0 {
            let count = zip(parts, item.path.split(separator: "/").reversed()).prefix { $0 == $1 }.count
            guard count >= 2 else { continue }
            let score = item.path == path ? Int.max : count
            if score > best { best = score; found = index }
            else if score == best { found = nil }
        }
        return found
    }
}
