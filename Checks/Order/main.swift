import Foundation

struct Song { let id = UUID(); let name: String; var missing = false }
var count = 0
func expect(_ ok: Bool, _ what: String) { precondition(ok, what); count += 1; print("PASS  " + what) }
func after(_ last: UUID?, _ songs: [Song], _ round: Bool, _ limit: Int = .max) -> [Song] {
    PlayOrder.after(last, in: songs, round: round, limit: limit, id: { $0.id }, playable: { !$0.missing })
}
/// Plays on the way the player does, to see what really comes.
func play(_ now: Song?, _ queue: [Song], _ songs: [Song], _ round: Bool, _ most: Int) -> [UUID] {
    var now = now, queue = queue, heard: [UUID] = []
    while heard.count < most {
        var next = queue.first
        if next != nil { queue.removeFirst() } else {
            let n = (songs.firstIndex { $0.id == now?.id } ?? -1) + 1
            next = songs[n...].first { !$0.missing } ?? (round ? songs.first { !$0.missing } : nil)
        }
        guard let song = next else { break }
        heard.append(song.id); now = song
    }
    return heard
}
var all = "ABCDEFGHIJ".map { Song(name: String($0)) }
func names(_ s: [Song]) -> String { s.map(\.name).joined() }
func need(_ order: [Song], _ now: Song?, _ least: Int = 0, _ round: Bool = false) -> Int {
    PlayOrder.queued(order, now: now?.id, in: all, round: round, atLeast: least, id: { $0.id }, playable: { !$0.missing })
}
expect(names(after(all[2].id, all, false)) == "DEFGHIJ", "The rest of the playlist")
expect(names(after(all[2].id, all, true)) == "DEFGHIJABC", "On repeat it goes round once")
expect(names(after(nil, all, false, 3)) == "ABC" && after(all[9].id, all, false).isEmpty, "The start and the end")
expect(need(Array(all[3...]), all[2]) == 0, "Left alone, nothing is queued")
let moved = [all[5]] + all[3...4] + all[6...]
expect(need(Array(moved), all[2]) == 4, "One song moved up queues only as far as it has to")
expect(play(all[2], Array(moved.prefix(4)), all, false, 99) == moved.map(\.id), "And it plays once, in its new place")
all[6].missing = true
expect(names(after(all[2].id, all, false)) == "DEFHIJ" && need(after(all[2].id, all, false), all[2]) == 0, "Songs that can't be found are passed over")

var rng = SystemRandomNumberGenerator()
for _ in 0..<20_000 {
    all = (0..<Int.random(in: 1...9, using: &rng)).map { Song(name: "\($0)", missing: Int.random(in: 0..<6, using: &rng) == 0) }
    let can = all.filter { !$0.missing }
    guard let now = can.randomElement() else { continue }
    let round = Bool.random(), queue = (0..<Int.random(in: 0...4)).map { _ in can.randomElement()! }
    let rest = after(queue.last?.id ?? now.id, all, round)
    let line = queue + rest
    precondition(play(now, queue, all, round, line.count) == line.map(\.id), "The list shown is what plays")
    guard !line.isEmpty else { continue }
    var order = line
    let from = Int.random(in: 0..<order.count), song = order.remove(at: from)
    var least = queue.count
    if Bool.random() { let to = Int.random(in: 0...order.count); order.insert(song, at: to); if from < queue.count { least = max(queue.count, to + 1) } }
    else if from < queue.count { least -= 1 }
    let n = PlayOrder.queued(order, now: now.id, in: all, round: round, atLeast: min(least, order.count), id: { $0.id }, playable: { !$0.missing })
    precondition(n >= min(least, order.count) && play(now, Array(order.prefix(n)), all, round, order.count) == order.map(\.id), "What is shown after a change is what plays")
}
expect(true, "20,000 random lists: what is shown is what plays, before and after a change")
let big = (0..<48_827).map { Song(name: "\($0)") }, began = Date()
let next = after(big[40_000].id, big, false, 500)
let n = PlayOrder.queued([next[9]] + next[..<9] + next[10...], now: big[40_000].id, in: big, round: false, atLeast: 0, id: { $0.id }, playable: { !$0.missing })
expect(n == 11 && next.count == 500, "48,827 songs in \(Int(Date().timeIntervalSince(began) * 1000)) ms")
print("\(count) play order checks passed.")
