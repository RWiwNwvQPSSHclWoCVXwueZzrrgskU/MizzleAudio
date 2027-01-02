import Foundation

// Makes small files with a known length and reads them back.
func verify(_ ok: Bool, _ what: String) { precondition(ok, what); print("PASS  " + what) }
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lengths-" + UUID().uuidString)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }
func read(_ name: String, _ bytes: [UInt8]) -> SongLength.Found? {
    let url = folder.appendingPathComponent(name)
    try! Data(bytes).write(to: url)
    return SongLength.quick(url)
}
func word(_ n: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(n >> $0 & 255) } }
func near(_ found: SongLength.Found?, _ seconds: Double, _ room: Double) -> Bool { found.map { abs($0.seconds - seconds) <= room } ?? false }
let frame: [UInt8] = [0xff, 0xfb, 0x90, 0x00] + [UInt8](repeating: 0, count: 413)      // 128 kbps at 44.1 kHz
let fast: [UInt8] = [0xff, 0xfb, 0xe0, 0x00] + [UInt8](repeating: 0, count: 1040)      // 320 kbps
let one = 1152.0 / 44100
let plain = [UInt8]((0..<20000).map { _ in frame }.joined())
verify(near(read("plain.mp3", plain), 20000 * one, 0.5), "An MP3 that doesn't say its length")
let cover: [UInt8] = Array("ID3".utf8) + [3, 0, 0, 0, 6, 0x1a, 0x20] + [UInt8](repeating: 0xff, count: 6 << 14 | 0x1a << 7 | 0x20)
verify(near(read("cover.mp3", cover + plain), 20000 * one, 0.5), "With a cover in front")
var said = frame
said.replaceSubrange(36..<48, with: Array("Xing".utf8) + word(1) + word(20000))
verify(near(read("said.mp3", said + plain), 20000 * one, 0.01), "An MP3 that says its length")
said.replaceSubrange(44..<48, with: word(9))
verify(near(read("wrong.mp3", said + plain), 20001 * one, 0.5), "One that says it wrongly")
let mixed = [UInt8]((0..<30000).map { ($0 / 2500) % 2 == 0 ? frame : fast }.joined())
verify(near(read("mixed.mp3", mixed), 30000 * one, 30000 * one * 0.02), "A long one that changes rate")
verify(read("short.mp3", [UInt8]((0..<2000).map { $0 % 9 < 4 ? frame : fast }.joined())) == nil, "A short one that changes rate is read properly")
var flac: [UInt8] = Array("fLaC".utf8) + [0x80, 0, 0, 34]
flac += [UInt8](repeating: 0, count: 10)
flac += [0x0a, 0xc4, 0x42, 0xf0]
flac += word(441000)
flac += [UInt8](repeating: 0, count: 20)
verify(read("a.flac", flac) == .init(seconds: 10, format: "FLAC"), "FLAC")
func box(_ kind: String, _ inside: [UInt8]) -> [UInt8] { word(inside.count + 8) + Array(kind.utf8) + inside }
func song(_ codec: String) -> [UInt8] {
    let entry = box(codec, [UInt8](repeating: 0, count: 28))
    let stbl = box("stbl", box("stsd", [0, 0, 0, 0, 0, 0, 0, 1] + entry))
    let minf = box("minf", box("smhd", [UInt8](repeating: 0, count: 8)) + stbl)
    var times = [UInt8](repeating: 0, count: 12)
    times += word(44100)
    times += word(44100 * 7200)
    times += [UInt8](repeating: 0, count: 12)
    let trak = box("trak", box("mdia", box("mdhd", times) + minf))
    var all = box("ftyp", word(0))
    all += box("mdat", [UInt8](repeating: 1, count: 5000))
    all += box("moov", trak)
    return all
}
verify(read("a.m4a", song("alac")) == .init(seconds: 7200, format: "ALAC"), "Apple Lossless")
verify(read("b.m4a", song("mp4a")) == .init(seconds: 7200, format: "AAC"), "AAC")
for kind in ["mp3", "flac", "m4a"] {
    verify(read("empty." + kind, []) == nil && read("junk." + kind, [UInt8](repeating: 0xff, count: 9000)) == nil, "A damaged \(kind) is passed over")
}
for cut in stride(from: 1, to: 300, by: 7) { _ = read("cut.m4a", Array(song("mp4a").suffix(cut))); _ = read("cut.flac", Array(flac.prefix(cut))); _ = read("cut.mp3", Array(said.prefix(cut))) }
verify(true, "Files cut short")
