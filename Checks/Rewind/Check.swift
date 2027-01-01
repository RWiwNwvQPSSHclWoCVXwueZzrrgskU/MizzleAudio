import Foundation

@main
struct CheckRewind {
    static func main() async throws {
        var passed = 0
        func check(_ value: Bool, _ label: String) {
            precondition(value, label)
            passed += 1
            print("PASS  " + label)
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Australia/Melbourne")!
        let jan = cal.date(from: DateComponents(year: 2027, month: 1, day: 1))!
        let catalogue = [
            "a": RewindTrack(title: "Sunrise", artist: "Artist A", albumID: "A", album: "Playa"),
            "b": RewindTrack(title: "Sunset", artist: "Artist B", albumID: "B", album: "Night drive"),
            "c": RewindTrack(title: "Beach", artist: "Artist B", albumID: "B", album: "Night drive")
        ]
        func play(_ path: String, _ time: Double) -> RewindEntry {
            RewindEntry(path: path, start: jan.addingTimeInterval(time), play: UUID())
        }
        func interval(_ offset: Double, _ seconds: Double) -> RewindEntry {
            RewindEntry(path:"a", start:jan.addingTimeInterval(offset), seconds:seconds)
        }
        let old = play("a", -200 * 86400)
        let first = play("a", 30)
        let history = [old, first]
        let events = [first, play("c", 180), play("b", 120), play("b", 86400), first, play("gone", 90)]
        let s = RewindSummary(events:events, previous:history, catalogue:catalogue, calendar:cal)
        let y = s.years[2027]!
        check(s.historyOnly == 1 && y.plays == 4 && s.years[2026]?.plays == 1, "Mac backfill deduplicated against play IDs")
        check(y.seconds == 0 && y.longestStart == nil, "No invented time for historical plays")
        check(s.skipped == 1 && y.tracks.count == 3, "Ignore missing songs")
        check(y.busiest == jan && y.days[jan] == 3, "Busiest local day")
        check(y.months[0] == 4 && y.months.reduce(0,+) == 4, "Monthly totals")
        check(RewindYear.top(y.artists)[0].label == "Artist B", "Favourite artist")
        check(RewindYear.top(y.albums)[0].count == 3 && RewindYear.top(y.tracks)[0].count == 2, "Top albums and tracks")
        check(y.discoveries == ["Artist B"], "First recorded artist uses previous years")
        check(y.rediscoveries == ["Playa"], "Return after 180 days")
        let chosen = RewindSummary(events:events, previous:history, catalogue:catalogue, selected:["c"], calendar:cal)
        check(chosen.years[2027]?.plays == 1 && chosen.years[2027]?.discoveries.isEmpty == true, "Selection preserves earlier artist context")
        let timed = RewindSummary(events:[interval(-10,20),interval(10,20),interval(15,25),interval(340,10),interval(660,30)],
                                  previous:[], catalogue:catalogue, calendar:cal)
        check(timed.years[2026]?.seconds == 10 && timed.years[2027]?.seconds == 80, "Split at local midnight and ignore overlapping time")
        check(timed.years[2027]?.longest == 50 && timed.years[2027]?.longestStart == jan, "Exclude quiet time and split after a long break")
        check(RewindSummary(events:[],previous:[],catalogue:catalogue).years.isEmpty, "Empty history")
        let track = RewindTrack(title: "Open Up", artist: "Ratboys", albumID: "R", album: "Chair")
        let now = "/V/Music 3600/Ratboys/Chair/01.m4a", before = "/V/Music 3583/Ratboys/Chair/01.m4a"
        let renamed = RewindSummary(events:[play(before,1),play(now,2)], previous:[], catalogue:[now:track], selected:[now], calendar:cal)
        check(renamed.skipped == 0 && renamed.years[2027]?.tracks[now]?.count == 2, "A renamed music folder keeps its plays")
        let twice = RewindSummary(events:[play(before,1)], previous:[], catalogue:[now:track,"/W/Copy/Ratboys/Chair/01.m4a":track], calendar:cal)
        check(twice.skipped == 1 && twice.years.isEmpty, "Two copies are never guessed between")
        var clock = RewindClock()
        func tick(_ pos: Double, _ t: Double) -> Double {
            clock.sample("a", position:pos, uptime:t, date:jan.addingTimeInterval(t))?.seconds ?? 0
        }
        check(tick(0,0) == 0 && tick(1,1) == 0 && tick(10000,2) == 1, "Seeking through a long set cannot inflate minutes")
        check(tick(10001,3) == 0 && tick(10001,4) == 1 && tick(10002,500) == 0, "Skip stalls and interruptions")
        check(tick(10004,501) == 0 && clock.finish()?.seconds == 1, "Count elapsed time at double speed")
        var total = 0.0
        for i in 0...125 { total += tick(Double(i), Double(i)) }
        check(total == 120 && clock.finish()?.seconds == 5, "Flush long recordings once per minute")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let recorder = RewindRecorder(folder:folder,queue:DispatchQueue(label:"test.history"))
        recorder.count("a",key:"one")
        recorder.count("b",key:"two")
        let file = recorder.url("one")
        let initial = try await recorder.read("one")
        check(initial.records.map(\.path) == ["a"], "Serial read waits for pending writes")
        var bytes = try Data(contentsOf:file)
        bytes.append(Data("{broken".utf8))
        try bytes.write(to:file)
        recorder.count("b",key:"one")
        let recovered = try await recorder.read("one")
        check(recovered.damaged == 1 && recovered.records.map(\.path) == ["a","b"], "Recover around a torn final record")
        try await recorder.clear("one")
        let after = try await recorder.read("one"), other = try await recorder.read("two")
        check(after.records.isEmpty && other.records.count == 1, "Clear just the chosen library")
        let large = (0..<50000).map { play("a",Double($0)) }
        let largeReport = RewindSummary(events:large,previous:[],catalogue:catalogue,calendar:cal)
        check(largeReport.years[2027]?.plays == 50000, "50,000 plays beyond the history tab limit")
        print("\(passed) Rewind checks passed.")
    }
}
