import Foundation
private var count = 0
func expect(_ ok: Bool, _ title: String) {
    precondition(ok, title)
    print("PASS  " + title)
    count += 1
}
let path = "Burning Man [02]/Sunrise.m4a"
var book = ListeningExtras()
let late = RecordingMark(61938.25,duration:62000)!
var mark = RecordingMark(2537.5,duration:62000,name:"  Incredible transition  ")!
expect(mark.time == "00:42:17" && mark.name == "Incredible transition", "Named timestamp is captured precisely")
expect(late.time == "17:12:18" && late.label.contains(late.time), "Seventeen-hour recording with an unnamed bookmark")
expect(RecordingMark(0,duration:3) != nil && RecordingMark(3,duration:3) == nil && RecordingMark(-1,duration:2) == nil, "Check recording bounds")
expect(RecordingMark(.nan,duration:1) == nil && RecordingMark(2,duration:.infinity) == nil && !mark.fits(70), "Reject invalid times and shortened files")
book.save(late,for:path)
book.save(mark,for:path)
book.save(mark,for:"second")
expect(book.marks[path] == [mark,late], "Bookmarks sorted chronologically")
mark.name = "Sunrise"
book.save(mark,for:path)
expect(book.marks[path] == [mark,late] && book.marks["second"]?.first?.name != mark.name, "Rename retains identity and isolates recordings")
let now = Date(timeIntervalSince1970:1800000000)
var tracks: [SmartTrack] = [
    SmartTrack(id:"a",title:"Sunrise",artist:"DJ",album:"Sets",albumID:"S",genre:"Trance",added:now,rating:5,favourite:true,bookmarked:true,seconds:61940,codec:"ALAC",year:1990),
    SmartTrack(id:"b",title:"Deep",artist:"Blue",album:"Sets",albumID:"S",plays:4,last:now,added:now,rating:4,seconds:3600,codec:"AAC",year:1999),
    SmartTrack(id:"c",title:"Back",artist:"Green",album:"Hits",albumID:"H",plays:7,last:now.addingTimeInterval(-34560000.0),rating:5,seconds:4,codec:"MP3",year:2000),
    SmartTrack(id:"d",title:"Missing",artist:"DJ",album:"Unsorted",albumID:"U",plays:1,codec:"M4A")
]
func mix(_ rules: [SmartRule], all: Bool = true) -> SmartMix { SmartMix(name:"My mix",all:all,rules:rules) }
func result(_ rules: [SmartRule], all: Bool = true) -> SmartResults {
    SmartResults(tracks + [tracks[1]],mix:mix(rules,all:all),now:now)
}
func ids(_ rules: [SmartRule], all: Bool = true) -> [String] { result(rules,all:all).tracks.map(\.id) }
expect(ids([.init(.long)]) == ["a"] && ids([.init(.short)]) == ["c"], "Strict duration boundaries")
expect(ids([.init(.lossless),.init(.never)]) == ["a"], "Unplayed lossless")
expect(ids([.init(.lossy)]) == ["b","c"] && result([.init(.lossless)]).unavailable == 1, "Never infer losslessness from M4A")
expect(ids([.init(.rating),.init(.overlooked)]) == ["a","c"], "Five stars and no play in the last year")
expect(ids([.init(.year)]) == ["a","b"], "Inclusive release-year range")
expect(ids([.init(.albumPlays)]) == ["a","b","d"], "Count album plays across unique tracks")
expect(ids([.init(.plays)]) == ["a","b","d"] && ids([.init(.popular)]) == ["c"], "Individual play thresholds")
expect(ids([.init(.added)]) == ["a","b"] && ids([.init(.recent)]) == ["b"], "Added and last played are distinct")
expect(ids([.init(.favourite),.init(.bookmarked),.init(.long)]) == ["a"], "Bookmarked long favourites")
expect(ids([.init(.genre,"rAnCe"),.init(.artist,"dj"),.init(.title,"rise"),.init(.album,"SET")]) == ["a"], "Combined case-insensitive metadata rules")
expect(ids([.init(.bookmarked),.init(.popular)],all:false) == ["a","c"], "Match any rule")
expect(result([.init(.never),.init(.year)]).unavailable == 0 && result([.init(.year),.init(.artist,"DJ")],all:false).unavailable == 0, "Unknown values cannot hide a decisive condition")
expect(!mix([]).valid && !mix([.init(.year,"2000")]).valid && !mix([.init(.rating,"6")]).valid && !mix([.init(.artist," ")]).valid && !mix([.init(.long,"-1")]).valid, "Reject invalid rules")
expect(SmartTrack.tagYear("1998-10-14") == 1998 && SmartTrack.tagYear("19991234") == nil, "Parse year tag without a file-date guess")
var saved = mix([.init(.bookmarked),.init(.long)])
book.save(saved)
saved.name = "My sets"
book.save(saved)
let restored = try JSONDecoder().decode(ListeningExtras.self,from:JSONEncoder().encode(book))
expect(restored == book && restored.lists.count == 1 && restored.marks[path]?.first?.seconds == 2537.5, "Rules, edits and exact positions survive a save and reload")
tracks[0].bookmarked = false
expect(SmartResults(tracks,mix:restored.lists[0]).tracks.isEmpty, "Reopening a Smart Playlist reflects changed bookmarks")
book.remove(mark,for:path)
book.remove(late,for:path)
expect(book.marks[path] == nil && book.marks["second"]?.count == 1 && book.lists.count == 1, "Delete only the selected recording’s bookmarks")
let many: [SmartTrack] = (0..<48827).map { (i: Int) -> SmartTrack in SmartTrack(id:String(i),title:"Track",artist:"DJ",album:"Album",albumID:String(i/10),codec:i < 7628 ? "ALAC" : "AAC") }
expect(SmartResults(many,mix:mix([.init(.lossless)])).tracks.count == 7628, "48,827-track library with 7,628 lossless files")
var narrowed = many
narrowed[223].bookmarked = true
let pending = SmartResults(narrowed, mix:mix([.init(.bookmarked),.init(.long)]))
expect(pending.unresolved == ["223"], "Only one of 48,827 files needs a duration check for Bookmarked sets")
var moved = ListeningExtras()
let before = "/Volumes/A/Music 3600/Burning Man/Burning Man [01]/055.mp3", after = "/Volumes/A/Music 3700/Burning Man/Burning Man [01]/055.mp3"
moved.save(late, for: before)
expect(moved.marks(for: after) == [late] && MarkedSongs(moved).has(after) && !MarkedSongs(moved).has("/x/Other/Album/055.mp3"), "A renamed music folder keeps its bookmarks")
moved.save(mark, for: after)
expect(moved.marks.count == 1 && moved.marks(for: before).count == 2, "New ones join the old ones")
moved.marks["/Volumes/B/M/Burning Man/Burning Man [01]/055.mp3"] = [late]
expect(moved.marks(for: after).isEmpty && !MarkedSongs(moved).has(after), "Two copies are never guessed between")
var joined = ListeningExtras()
joined.bring(book) { "Sets/" + $0 }
expect(joined.marks["Sets/second"]?.count == 1 && joined.lists == book.lists, "A folder that joins the library brings its own")
let partly = "{\"marks\":{\"a/b/c\":[]},\"lists\":[{\"name\":\"From later\",\"rules\":[{\"kind\":\"Something new\"}]}]}"
let kept = try JSONDecoder().decode(ListeningExtras.self, from: Data(partly.utf8))
expect(kept.marks.count == 1 && kept.lists.isEmpty, "A list that can't be read leaves the bookmarks alone")
expect(mix([.init(.long)]).summary == "Longer than 60 minutes" && mix([.init(.favourite),.init(.overlooked)]).summary == "Favourites and not played in the last 365 days", "Rules read as plain sentences")
expect(mix([.init(.recent,"1"),.init(.rating),.init(.artist,"DJ"),.init(.year)], all: false).summary == "Played in the last 1 day or at least 5 stars or artist contains DJ or released 1990–1999", "Every kind of rule reads well")
print("\(count) bookmark and Smart Playlist checks passed.")
