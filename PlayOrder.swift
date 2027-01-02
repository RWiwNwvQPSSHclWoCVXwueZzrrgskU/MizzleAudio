import Foundation

/// The order songs will play in, worked out the same way the player does it: first the queue, then the playlist
/// from the song after the last one queued.
enum PlayOrder {
    private static func following<T>(_ i: Int?, in songs: [T], round: Bool, playable: (T) -> Bool) -> Int? {
        let from = (i ?? -1) + 1
        return songs[min(from, songs.count)...].firstIndex(where: playable) ?? (round ? songs.firstIndex(where: playable) : nil)
    }

    /// The songs that come after this one. With `round`, the list starts again at the end, once.
    static func after<T>(_ last: UUID?, in songs: [T], round: Bool, limit: Int, id: (T) -> UUID, playable: (T) -> Bool) -> [T] {
        var found: [T] = [], first: Int?
        var i = following(last.flatMap { last in songs.firstIndex { id($0) == last } }, in: songs, round: round, playable: playable)
        while let n = i, n != first, found.count < limit {
            first = first ?? n
            found.append(songs[n])
            i = following(n, in: songs, round: round, playable: playable)
        }
        return found
    }

    /// How many songs of `order` have to be queued for them to play in that order. The playlist gives the rest by itself.
    static func queued<T>(_ order: [T], now: UUID?, in songs: [T], round: Bool, atLeast: Int, id: (T) -> UUID, playable: (T) -> Bool) -> Int {
        var places: [UUID: Int] = [:]
        let wanted = Set(order.map(id) + [now].compactMap { $0 })
        for (i, song) in songs.enumerated() where wanted.contains(id(song)) { places[id(song)] = i }
        var count = order.count
        while count > atLeast {
            let before = count == 1 ? now : id(order[count - 2])
            guard let next = following(before.flatMap { places[$0] }, in: songs, round: round, playable: playable),
                  id(songs[next]) == id(order[count - 1]) else { break }
            count -= 1
        }
        return count
    }
}
