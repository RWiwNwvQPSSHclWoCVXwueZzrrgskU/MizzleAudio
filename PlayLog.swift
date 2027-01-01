import Foundation

/// The listening history, in a file of its own: one play to a line, oldest first. A new play is added to the end,
/// so however long the history gets, keeping it costs next to nothing. Used on MusicLibraryFile.queue.
enum PlayLog {
    static let rewindLog = RewindRecorder(folder: MusicLibraryFile.folder, queue: MusicLibraryFile.queue)
    static var url: URL { MusicLibraryFile.folder.appendingPathComponent("Play History.jsonl") }

    /// Newest first. nil when the file is there but can't be opened, so nothing should be written over it.
    static func read(_ url: URL = url) -> [PlayEvent]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let lines = data.split(separator: 10)
        var whole = Data([UInt8(ascii: "[")])
        whole.reserveCapacity(data.count + 2)
        for (n, line) in lines.enumerated() {
            if n > 0 { whole.append(UInt8(ascii: ",")) }
            whole.append(line)
        }
        whole.append(UInt8(ascii: "]"))
        let decoder = JSONDecoder()
        if let events = try? decoder.decode([PlayEvent].self, from: whole) { return events.reversed() }
        // One damaged line, such as from a power cut, doesn't lose the rest.
        return lines.compactMap { try? decoder.decode(PlayEvent.self, from: Data($0)) }.reversed()
    }

    static func add(_ event: PlayEvent, to url: URL = url) throws {
        var line = try JSONEncoder().encode(event)
        line.append(10)
        guard FileManager.default.fileExists(atPath: url.path) else { try line.write(to: url, options: .atomic); return }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        if end > 0 {
            try file.seek(toOffset: end - 1)
            if try file.read(upToCount: 1) != Data([10]) { line.insert(10, at: 0) }
            try file.seekToEnd()
        }
        try file.write(contentsOf: line)
    }

    /// Puts these in place of everything there. They come newest first.
    static func write(_ events: [PlayEvent], to url: URL = url) throws {
        let encoder = JSONEncoder()
        var data = Data()
        for event in events.reversed() {
            data.append(try encoder.encode(event))
            data.append(10)
        }
        try data.write(to: url, options: .atomic)
    }

    static func clear(_ url: URL = url) { try? FileManager.default.removeItem(at: url) }

    /// Reads the history at the start. `old` is what earlier versions kept inside the library, which moves in here.
    /// `moved` is false if it couldn't be, and then the library goes on keeping it.
    static func open(with old: [PlayEvent], limit: Int, at url: URL = url) -> (events: [PlayEvent], moved: Bool) {
        guard var events = read(url) else { return (old, false) }
        let there = Set(events.map(\.id))
        let extra = old.filter { !there.contains($0.id) }
        if !extra.isEmpty { events = (events + extra).sorted { $0.date > $1.date } }
        let long = events.count > limit
        if long { events.removeLast(events.count - limit) }
        if !extra.isEmpty || long {
            do { try write(events, to: url) } catch { return (events, extra.isEmpty) }
        }
        return (events, true)
    }
}

/// Which albums to dig out.
enum AlbumPick {
    struct Heard { var plays: Int; var last: Date? }

    /// The albums with nothing in them ever played. Once there are none, the tenth that have been left alone the longest.
    static func forgotten(_ albums: [[Heard]]) -> [Int] {
        let never = albums.indices.filter { !albums[$0].contains { $0.plays > 0 } }
        if !never.isEmpty { return never }
        let dated = albums.indices.map { (place: $0, last: albums[$0].compactMap(\.last).max() ?? .distantPast) }
        return dated.sorted { $0.last < $1.last }.prefix(max(1, albums.count / 10)).map(\.place)
    }
}
