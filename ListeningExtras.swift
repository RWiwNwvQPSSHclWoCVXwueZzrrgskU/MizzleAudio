import Foundation

struct RecordingMark: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let seconds: Double
    var name: String

    init?(_ position: Double, duration: Double, name: String = "") {
        guard position.isFinite, duration.isFinite, duration > 0, position >= 0,
              position < duration, position < 1e12 else { return nil }
        id = UUID()
        seconds = position
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var time: String {
        let n = Int(min(1e12, max(0, seconds)))
        return String(format: "%02lld:%02lld:%02lld", Int64(n/3600), Int64(n/60%60), Int64(n%60))
    }
    var label: String { name.isEmpty ? "Bookmark at " + time : name }
    func fits(_ duration: Double) -> Bool { seconds >= 0 && seconds < duration && duration.isFinite }
}

struct ListeningExtras: Codable, Equatable, Sendable {
    var marks = [String:[RecordingMark]]()
    var lists = [SmartMix]()

    /// Where a song's bookmarks are kept. A renamed or moved music folder keeps them, as long as the song is still in
    /// the same Artist/Album/Song. Two copies are never guessed between.
    func place(_ path: String) -> String {
        guard marks[path] == nil, let tail = Self.tail(path) else { return path }
        let same = marks.keys.filter { $0.hasSuffix(tail) }
        return same.count == 1 ? same[0] : path
    }
    func marks(for path: String) -> [RecordingMark] { marks[place(path)] ?? [] }
    fileprivate static func tail(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        return parts.count > 3 ? "/" + parts.suffix(3).joined(separator: "/") : nil
    }
    /// What another library had, when its folder joins this one.
    mutating func bring(_ other: ListeningExtras, _ path: (String) -> String) {
        for (old, entries) in other.marks { for mark in entries { save(mark, for: path(old)) } }
        for mix in other.lists where !lists.contains(where: { $0.id == mix.id }) { save(mix) }
    }

    mutating func save(_ mark: RecordingMark, for song: String) {
        let path = place(song)
        var entries = marks[path] ?? []
        entries.removeAll { $0.id == mark.id }
        entries.append(mark)
        marks[path] = entries.sorted { $0.seconds < $1.seconds }
    }
    mutating func remove(_ mark: RecordingMark, for song: String) {
        let path = place(song)
        marks[path]?.removeAll { $0.id == mark.id }
        if marks[path]?.isEmpty == true { marks.removeValue(forKey: path) }
    }
    mutating func save(_ mix: SmartMix) {
        guard mix.valid else { return }
        if let i = lists.firstIndex(where: { $0.id == mix.id }) { lists[i] = mix }
        else { lists.append(mix) }
    }
}

extension ListeningExtras {
    private struct Maybe<Value: Codable>: Codable { let value: Value?; init(from decoder: Decoder) throws { value = try? Value(from: decoder) } }
    /// One list that can't be read must not take the bookmarks with it.
    init(from decoder: Decoder) throws {
        let all = try decoder.container(keyedBy: CodingKeys.self)
        marks = try all.decodeIfPresent([String:[RecordingMark]].self, forKey: .marks) ?? [:]
        lists = (try all.decodeIfPresent([Maybe<SmartMix>].self, forKey: .lists) ?? []).compactMap(\.value)
    }
}

/// Quick to ask about every song in a big library.
struct MarkedSongs: Sendable {
    private var paths = Set<String>(), tails = [String:Int]()
    init(_ extras: ListeningExtras) {
        paths = Set(extras.marks.keys)
        for path in paths { if let tail = ListeningExtras.tail(path) { tails[tail, default: 0] += 1 } }
    }
    func has(_ path: String) -> Bool {
        if paths.isEmpty { return false }
        return paths.contains(path) || ListeningExtras.tail(path).map { tails[$0] == 1 } == true
    }
}

struct SmartTrack: Sendable, Identifiable {
    let id: String     // library path
    var title: String
    var artist: String
    var album: String
    var albumID: String
    var genre: String = ""
    var plays = 0
    var last: Date?
    var added: Date?
    var rating = 0
    var favourite = false
    var bookmarked = false
    var seconds = 0.0
    var codec = ""
    var year: Int?
    var lossless: Bool? {
        switch codec.uppercased() {
        case "ALAC", "FLAC", "PCM": return true
        case "AAC", "MP3": return false
        default: return nil
        }
    }
    static func tagYear(_ value: String) -> Int? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let year = Int(text.prefix(4)), (1000...9999).contains(year),
              text.count == 4 || "-/ T.".contains(text.dropFirst(4).first ?? "?") else { return nil }
        return year
    }
}

struct SmartRule: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case never = "Never played"
        case overlooked = "Not played in the last (days)"
        case recent = "Played in the last (days)"
        case added = "Added in the last (days)"
        case modified = "File changed in the last (days)"
        case long = "Longer than (minutes)"
        case short = "Shorter than (minutes)"
        case lossless = "Lossless"
        case lossy = "Lossy"
        case year = "Release year range"
        case rating = "Minimum stars"
        case favourite = "Favourites"
        case bookmarked = "Has bookmarks"
        case plays = "Track plays below"
        case popular = "Track plays at least"
        case albumPlays = "Album plays below"
        case artist = "Artist contains"
        case album = "Album contains"
        case title = "Title contains"
        case genre = "Genre contains"
        static var available: [Kind] {
            #if os(iOS)
            return allCases.filter { $0 != .rating && $0 != .added }
            #else
            return allCases.filter { $0 != .favourite && $0 != .modified }
            #endif
        }
        var text: Bool { [.artist,.album,.title,.genre].contains(self) }
        var numeric: Bool {
            [.overlooked,.recent,.added,.modified,.long,.short,.rating,.plays,.popular,.albumPlays,.year].contains(self)
        }
    }
    var id = UUID()
    var kind: Kind
    var value: String
    var end = "1999"
    init(_ kind: Kind, _ custom: String? = nil) {
        self.kind = kind
        switch kind {
        case .year: value = "1990"
        case .rating,.plays,.popular,.albumPlays: value = "5"
        case .overlooked: value = "365"
        case .recent,.added,.modified: value = "30"
        case .long,.short: value = "60"
        default: value = ""
        }
        if let custom { value = custom }
    }
    var valid: Bool {
        if kind.text { return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard kind.numeric else { return true }
        guard let n = Int(value), (1...100000).contains(n) else { return false }
        if kind == .rating { return n <= 5 }
        if kind == .year { return n >= 1000 && n <= (Int(end) ?? 0) && (Int(end) ?? 10000) <= 9999 }
        return true
    }
    var description: String {
        if kind == .year { return "Released " + value + "–" + end }
        if kind == .rating { return "At least " + value + (value == "1" ? " star" : " stars") }
        // "Longer than (minutes)" and 60 read as "Longer than 60 minutes".
        for unit in ["minute", "day"] where kind.rawValue.hasSuffix(" (" + unit + "s)") {
            return kind.rawValue.dropLast(unit.count + 3) + value + " " + unit + (value == "1" ? "" : "s")
        }
        return kind.rawValue + (kind.text || kind.numeric ? " " + value : "")
    }
}

struct SmartMix: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var all = true
    var rules: [SmartRule]
    var valid: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !rules.isEmpty && rules.allSatisfy(\.valid) }
    var summary: String {
        rules.enumerated().map { n, rule in
            let text = rule.description
            return n == 0 ? text : text.prefix(1).lowercased() + text.dropFirst()
        }.joined(separator: all ? " and " : " or ")
    }
    var kinds: Set<SmartRule.Kind> { Set(rules.map(\.kind)) }
    static var examples: [SmartMix] {
        var items = [
            SmartMix(name:"Long recordings", rules:[SmartRule(.long)]),
            SmartMix(name:"Bookmarked sets", rules:[SmartRule(.bookmarked),SmartRule(.long)]),
            SmartMix(name:"Unplayed lossless", rules:[SmartRule(.lossless),SmartRule(.never)]),
            SmartMix(name:"Rarely played albums", rules:[SmartRule(.albumPlays)]),
            SmartMix(name:"The 1990s", rules:[SmartRule(.year)])
        ]
        #if os(iOS)
        items.append(SmartMix(name:"Forgotten favourites", rules:[SmartRule(.favourite),SmartRule(.overlooked)]))
        items.append(SmartMix(name:"Recently modified", rules:[SmartRule(.modified)]))
        #else
        items.append(SmartMix(name:"Forgotten five stars", rules:[SmartRule(.rating),SmartRule(.overlooked)]))
        items.append(SmartMix(name:"Recently added", rules:[SmartRule(.added)]))
        #endif
        return items
    }
}

struct SmartResults: Sendable {
    var tracks: [SmartTrack] = []
    var unresolved = Set<String>()
    var unavailable: Int { unresolved.count }

    init(_ input: [SmartTrack], mix: SmartMix, now: Date = Date(), calendar: Calendar = .current) {
        guard mix.valid else { return }
        var seen = Set<String>()
        let songs = input.filter { seen.insert($0.id).inserted }
        var totals = [String:Int]()
        if mix.kinds.contains(.albumPlays) {
            for t in songs where !t.albumID.isEmpty { totals[t.albumID,default:0] += t.plays }
        }
        let tests: [(SmartTrack) -> Bool?] = mix.rules.map { r in
            let n = Int(r.value) ?? 0
            let since = calendar.date(byAdding: .day, value: -n, to: now) ?? .distantPast
            let query = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return { t -> Bool? in
                switch r.kind {
                case .never: return t.plays == 0
                case .recent: return t.plays == 0 ? false : t.last.map { $0 >= since && $0 <= now }
                case .overlooked: return t.plays == 0 ? true : t.last.map { $0 < since }
                case .added,.modified: return t.added.map { $0 >= since && $0 <= now }
                case .long,.short:
                    guard t.seconds.isFinite && t.seconds > 0 else { return nil }
                    return r.kind == .long ? t.seconds > Double(n*60) : t.seconds < Double(n*60)
                case .lossless: return t.lossless
                case .lossy: return t.lossless.map { !$0 }
                case .year: return t.year.map { $0 >= n && $0 <= (Int(r.end) ?? 0) }
                case .rating: return t.rating >= n
                case .favourite: return t.favourite
                case .bookmarked: return t.bookmarked
                case .plays: return t.plays < n
                case .popular: return t.plays >= n
                case .albumPlays: return totals[t.albumID].map { $0 < n }
                case .artist: return t.artist.localizedCaseInsensitiveContains(query)
                case .title: return t.title.localizedCaseInsensitiveContains(query)
                case .album: return t.album.localizedCaseInsensitiveContains(query)
                case .genre: return t.genre.isEmpty ? nil : t.genre.localizedCaseInsensitiveContains(query)
                }
            }
        }
        for t in songs {
            var unknown = false, match = mix.all
            for test in tests {
                guard let result = test(t) else { unknown = true; continue }
                if result != mix.all { match = result; unknown = false; break }
            }
            if unknown { unresolved.insert(t.id) }
            else if match { tracks.append(t) }
        }
    }
}
