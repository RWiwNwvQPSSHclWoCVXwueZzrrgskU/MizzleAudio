import Foundation

private var passed = 0
func verify(_ condition: Bool, _ description: String) {
    precondition(condition, description)
    passed += 1
    print("PASS  " + description)
}
func item(_ id: Int, _ length: Double, _ format: String = "AAC", plays: Int = 0) -> ListeningItem {
    ListeningItem(id: String(id), title: "T\(id)", artist: "A\(id / 4)", albumID: "B\(id / 2)",
                  album: "B\(id / 2)", plays: plays, date: Date(timeIntervalSince1970: 1736000000),
                  seconds: length, bytes: 1000, format: format)
}

let sample = [item(0, 100, "ALAC", plays: 5), item(1, 200, "AAC", plays: 1), item(2, 300, "M4A"), item(3, 0, "MP3")]
let s = ListeningReport(sample)
verify(s.tracks == 4 && s.albums == 2 && s.artists == 1, "Album, artist and track totals")
verify(s.seconds == 600 && s.missingLength == 1, "Missing lengths excluded")
verify(s.percentage == 50 && s.heard == 2 && s.topArtists == ["A0 · 6 plays"], "Count unique tracks heard and total plays separately")
verify(s.topAlbums == ["B0 · 6 plays"] && s.years[2025] == 2, "Album rankings and earliest year per album")
verify(s.first?.title == "T0" && s.last?.title == "T2", "Recording lengths")
verify(s.quality["Lossless"]?.tracks == 1 && s.quality["Lossy"]?.tracks == 2 && s.quality["Unknown"]?.tracks == 1, "An M4A container alone does not imply AAC")
verify(s.formats["ALAC"]?.bytes == 1000 && s.quality["Lossy"]?.bytes == 2000, "Storage totals")
verify(ListeningReport([]).percentage == 0, "Empty library")
verify(ListeningItem.time(1113858) == "309:24:18", "Long recordings keep all their hours")
let big = (0..<48827).map { item($0, Double(90 + $0 % 320) + 0.25) }
verify(ListeningReport(big).tracks == 48827, "Large library")
for limit in [1, 30, 60, 73, 120, 180, 1440] {
    let mix = TimedMix.make(big, minutes: limit)
    let total = mix.reduce(0.0) { $0 + $1.seconds }
    verify(total <= Double(limit * 60) && (limit == 1 || total > Double(limit * 60 - 100)), "Whole tracks within \(limit) minutes")
    verify(Set(mix.map(\.id)).count == mix.count, "No duplicates at \(limit) minutes")
}
verify(TimedMix.make([item(0,60.01), item(1,.nan), item(2,0), item(3,-1), item(4,.infinity)], minutes: 1).isEmpty, "Skip invalid or overlong tracks")
verify(TimedMix.make([item(0,60),item(1,61)], minutes: 1).first?.id == "0", "Exact fit")
verify(TimedMix.make([item(1,44),item(1,44),item(3,30)], minutes: 5).count == 2, "Short library and repeated track")
verify(TimedMix.make(sample, minutes: 0).isEmpty && TimedMix.make(sample, minutes: 1441).isEmpty, "Duration bounds")
let point = TransferPoint(token: UUID(), path: "/Volumes/SSD/Music/Artist/Live/song.m4a", bytes: 1234, seconds: 12456.3125, duration: 25000)
let restored = try JSONDecoder().decode(TransferPoint.self, from: JSONEncoder().encode(point))
verify(restored == point, "Fractional playback position survives transfer")
verify(point.fits(25000) && !point.fits(25010) && !point.fits(.nan), "Check duration before switching")
verify(point.match([("Artist/Live/song.m4a",1234)]) == 0, "Match across music roots")
verify(point.match([("Artist/Live/song.m4a",1233)]) == nil, "Reject changed file sizes")
verify(point.match([("A/Live/song.m4a",1234),("B/Live/song.m4a",1234)]) == nil, "Ambiguous files rejected")
verify(point.match([("A/Live/song.m4a",1234),("Artist/Live/song.m4a",1234)]) == 1, "Prefer longer matching path")
verify(point.match([("Artist/Live/song.m4a",1234),(point.path,1234)]) == 1, "Prefer exact source")
verify(point.match([("Different/song.m4a",1234)]) == nil, "Filename alone is insufficient")
verify(ListeningItem.months(Locale(identifier: "en_AU")).map { String($0.prefix(1)) }.joined() == "JFMAMJJASOND", "The months have their names")
verify(ListeningItem.count(1, "play") == "1 play" && ListeningItem.count(2, "play") == "2 plays" && ListeningItem.count(0, "day") == "0 days", "One play, two plays")
print("\(passed) checks passed.")
