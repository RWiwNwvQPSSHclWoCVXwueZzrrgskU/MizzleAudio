import Foundation

/// How long a song is, from a few small pieces of the file. The usual way reads an MP3 from end to end when it doesn't
/// say its own length, which takes seconds for a set that runs for hours.
enum SongLength {
    struct Found: Equatable, Sendable { let seconds: Double; let format: String }

    /// nil when the file has to be read the usual way.
    static func quick(_ url: URL) -> Found? {
        switch url.pathExtension.lowercased() {
        case "mp3": return Reader(url).flatMap(mp3)
        case "flac": return Reader(url).flatMap(flac)
        case "m4a", "m4b", "mp4": return Reader(url).flatMap(m4a)
        default: return nil
        }
    }

    private final class Reader {
        private let handle: FileHandle
        let size: Int
        init?(_ url: URL) {
            guard let handle = try? FileHandle(forReadingFrom: url), let end = try? handle.seekToEnd(), end > 0 else { return nil }
            self.handle = handle
            size = Int(end)
        }
        deinit { try? handle.close() }
        func bytes(_ at: Int, _ count: Int) -> [UInt8] {
            guard at >= 0, at < size, (try? handle.seek(toOffset: UInt64(at))) != nil,
                  let data = try? handle.read(upToCount: count) else { return [] }
            return [UInt8](data)
        }
        /// Where the music starts, after any tags and cover at the front.
        func start() -> Int {
            var at = 0
            for _ in 0..<4 {
                let h = bytes(at, 10)
                guard h.count == 10, h[0] == 0x49, h[1] == 0x44, h[2] == 0x33, h[6...9].allSatisfy({ $0 < 128 }) else { break }
                let length = h[6...9].reduce(0) { $0 << 7 | Int($1) }
                at += 10 + length + (h[5] & 0x10 != 0 ? 10 : 0)
            }
            return at
        }
    }

    private static func number(_ b: [UInt8], _ at: Int) -> Int { b[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }

    private static func flac(_ r: Reader) -> Found? {
        let b = r.bytes(r.start(), 26)
        guard b.count == 26, Array(b[0..<4]) == Array("fLaC".utf8), b[4] & 0x7f == 0 else { return nil }
        let rate = Int(b[18]) << 12 | Int(b[19]) << 4 | Int(b[20]) >> 4
        let samples = Int(b[21] & 0x0f) << 32 | number(b, 22)
        guard rate > 0, samples > 0 else { return nil }
        return Found(seconds: Double(samples) / Double(rate), format: "FLAC")
    }

    /// The box of this kind between two places: where its contents start and end.
    private static func box(_ r: Reader, _ kind: String, _ from: Int, _ to: Int, skip: Int = 0) -> (Int, Int)? {
        box(r, Array(kind.utf8), from, to, skip: skip)
    }
    private static func box(_ r: Reader, _ kind: [UInt8], _ from: Int, _ to: Int, skip: Int = 0) -> (Int, Int)? {
        var at = from, left = skip
        for _ in 0..<4096 {
            let h = r.bytes(at, 16)
            guard at + 8 <= to, h.count >= 8 else { return nil }
            var size = number(h, 0), head = 8
            if size == 1 {
                guard h.count == 16, h[8] < 0x10 else { return nil }
                size = number(h, 8) << 32 | number(h, 12); head = 16
            } else if size == 0 { size = to - at }
            guard size >= head, size <= to - at else { return nil }
            if Array(h[4..<8]) == kind {
                if left == 0 { return (at + head, at + size) }
                left -= 1
            }
            at += size
        }
        return nil
    }
    private static func m4a(_ r: Reader) -> Found? {
        guard let moov = box(r, "moov", 0, r.size) else { return nil }
        for n in 0..<8 {
            guard let trak = box(r, "trak", moov.0, moov.1, skip: n) else { return nil }
            guard let mdia = box(r, "mdia", trak.0, trak.1), let mdhd = box(r, "mdhd", mdia.0, mdia.1),
                  let minf = box(r, "minf", mdia.0, mdia.1), box(r, "smhd", minf.0, minf.1) != nil,
                  let stbl = box(r, "stbl", minf.0, minf.1), let stsd = box(r, "stsd", stbl.0, stbl.1) else { continue }
            let h = r.bytes(mdhd.0, 32), entry = r.bytes(stsd.0, 16)
            guard h.count == 32, entry.count == 16 else { return nil }
            let long = h[0] == 1
            let scale = number(h, long ? 20 : 12)
            let units = long ? (h[24] < 0x10 ? number(h, 24) << 32 | number(h, 28) : 0) : number(h, 16)
            let format: String
            switch String(decoding: entry[12..<16], as: UTF8.self) {
            case "alac": format = "ALAC"
            case "mp4a": format = "AAC"
            default: return nil
            }
            guard scale > 0, units > 0, long || units != 0xffffffff else { return nil }
            return Found(seconds: Double(units) / Double(scale), format: format)
        }
        return nil
    }

    // MARK: The year a song came out

    /// From the song's own tags. nil when they don't say.
    static func year(_ url: URL) -> Int? {
        guard let r = Reader(url) else { return nil }
        switch url.pathExtension.lowercased() {
        case "mp3", "aac": return id3(r) ?? old(r)
        case "flac": return comments(r)
        case "m4a", "m4b", "mp4": return day(r)
        default: return nil
        }
    }

    private static func text(_ b: [UInt8]) -> Int? {
        guard let kind = b.first else { return nil }
        let rest = Array(b.dropFirst())
        let words: String?
        switch kind {
        case 1: words = String(bytes: rest, encoding: .utf16)
        case 2: words = String(bytes: rest, encoding: .utf16BigEndian)
        default: words = String(decoding: rest, as: UTF8.self)
        }
        return words.flatMap { SmartTrack.tagYear($0.split(separator: "\0").first.map(String.init) ?? "") }
    }
    private static func id3(_ r: Reader) -> Int? {
        let h = r.bytes(0, 10)
        guard h.count == 10, h[0] == 0x49, h[1] == 0x44, h[2] == 0x33, (2...4).contains(h[3]), h[6...9].allSatisfy({ $0 < 128 }) else { return nil }
        let version = h[3], end = 10 + h[6...9].reduce(0) { $0 << 7 | Int($1) }, name = version == 2 ? 3 : 4, head = version == 2 ? 6 : 10
        let wanted: Set<String> = version == 2 ? ["TYE"] : ["TDRL", "TDRC", "TYER"]
        func plain(_ b: [UInt8]) -> [UInt8] {
            var out = [UInt8](), after = false
            for x in b { if !(after && x == 0) { out.append(x) }; after = x == 0xff }
            return out
        }
        // Older tags can be padded all through, which moves everything along. Those are read in one piece.
        let whole = version < 4 && h[5] & 0x80 != 0 ? plain(r.bytes(10, min(end - 10, 4_000_000))) : nil
        func part(_ at: Int, _ count: Int) -> [UInt8] {
            guard let whole else { return r.bytes(at, count) }
            let from = at - 10
            return from < whole.count ? Array(whole[from..<min(whole.count, from + count)]) : []
        }
        func named(_ b: [UInt8]) -> Bool { b.count >= name && b.prefix(name).allSatisfy { (65...90).contains($0) || (48...57).contains($0) } }
        var at = 10, found = [String: Int]()
        if version > 2, h[5] & 0x40 != 0 {
            let e = part(10, 4)
            guard e.count == 4 else { return nil }
            at += version == 4 ? e.reduce(0) { $0 << 7 | Int($1 & 127) } : number(e, 0) + 4
        }
        for _ in 0..<512 {
            let f = part(at, head)
            guard at + head <= end, f.count == head, named(f) else { break }
            let size: Int
            if version == 2 { size = Int(f[3]) << 16 | Int(f[4]) << 8 | Int(f[5]) }
            else if version == 3 { size = number(f, 4) }
            else {
                let right = f[4...7].reduce(0) { $0 << 7 | Int($1 & 127) }, wrong = number(f, 4)
                // Some programs write this size the older way.
                let fits = at + head + right >= end || { let n = part(at + head + right, 4); return named(n) || n.allSatisfy { $0 == 0 } }()
                size = f[4...7].allSatisfy({ $0 < 128 }) && fits ? right : wrong
            }
            guard size >= 0, at + head + size <= end else { break }
            let id = String(decoding: f.prefix(name), as: UTF8.self)
            if wanted.contains(id), size > 0 {
                var b = part(at + head, min(size, 200))
                if version == 4, f[9] & 2 != 0 || h[5] & 0x80 != 0 { b = plain(b) }
                if version == 4, f[9] & 1 != 0 { b = Array(b.dropFirst(4)) }
                if let year = text(b) { found[id] = year }
            }
            at += head + size
        }
        return found["TDRL"] ?? found["TDRC"] ?? found["TYER"] ?? found["TYE"]
    }
    /// The short tag some MP3s have at the very end.
    private static func old(_ r: Reader) -> Int? {
        let b = r.bytes(r.size - 128, 128)
        guard b.count == 128, Array(b[0..<3]) == Array("TAG".utf8) else { return nil }
        return SmartTrack.tagYear(String(decoding: b[93..<97], as: UTF8.self))
    }
    private static func comments(_ r: Reader) -> Int? {
        var at = r.start()
        guard r.bytes(at, 4) == Array("fLaC".utf8) else { return nil }
        at += 4
        for _ in 0..<128 {
            let h = r.bytes(at, 4)
            guard h.count == 4 else { return nil }
            let size = Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
            if h[0] & 127 == 4 {
                let b = r.bytes(at + 4, size)
                func length(_ i: Int) -> Int? { i >= 0 && i + 4 <= b.count ? Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 : nil }
                guard let maker = length(0), let count = length(4 + maker) else { return nil }
                var i = 8 + maker, found = [String: Int]()
                for _ in 0..<min(count, 10_000) {
                    guard let n = length(i), i + 4 + n <= b.count else { break }
                    if n < 200 {
                        let pair = String(decoding: b[(i + 4)..<(i + 4 + n)], as: UTF8.self).split(separator: "=", maxSplits: 1)
                        if pair.count == 2, let year = SmartTrack.tagYear(String(pair[1])) { found[pair[0].uppercased()] = year }
                    }
                    i += 4 + n
                }
                return found["RELEASEDATE"] ?? found["DATE"] ?? found["YEAR"]
            }
            if h[0] & 128 != 0 { return nil }
            at += 4 + size
        }
        return nil
    }
    private static func day(_ r: Reader) -> Int? {
        guard let moov = box(r, "moov", 0, r.size), let udta = box(r, "udta", moov.0, moov.1), let meta = box(r, "meta", udta.0, udta.1),
              let ilst = box(r, "ilst", meta.0 + 4, meta.1), let day = box(r, [0xa9, 0x64, 0x61, 0x79], ilst.0, ilst.1),
              let data = box(r, "data", day.0, day.1) else { return nil }
        return SmartTrack.tagYear(String(decoding: r.bytes(data.0 + 8, min(40, data.1 - data.0 - 8)), as: UTF8.self))
    }

    private struct Frame {
        let size: Int, samples: Int, rate: Int, version: Int, mono: Bool
        /// Layer III only.
        init?(_ b: [UInt8], _ i: Int) {
            guard i + 4 <= b.count, b[i] == 0xff, b[i + 1] & 0xe6 == 0xe2 else { return nil }
            version = Int(b[i + 1] >> 3 & 3)          // 3 is MPEG 1, 2 is MPEG 2, 0 is MPEG 2.5
            let kbps = Int(b[i + 2] >> 4), speed = Int(b[i + 2] >> 2 & 3)
            guard version != 1, kbps != 0, kbps != 15, speed != 3 else { return nil }
            let one = version == 3
            let table = one ? [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
                            : [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
            rate = [44100, 48000, 32000][speed] / (one ? 1 : version == 2 ? 2 : 4)
            samples = one ? 1152 : 576
            size = samples / 8 * table[kbps] * 1000 / rate + Int(b[i + 2] >> 1 & 1)
            mono = b[i + 3] >> 6 == 3
        }
        func follows(_ other: Frame) -> Bool { rate == other.rate && version == other.version }
    }
    /// The first real frame in these bytes: one with two more like it straight after.
    private static func first(_ b: [UInt8], like: Frame? = nil) -> Int? {
        var i = 0
        while i + 4 <= b.count {
            if b[i] == 0xff, let a = Frame(b, i), like.map(a.follows) ?? true,
               let c = Frame(b, i + a.size), c.follows(a), let d = Frame(b, i + a.size + c.size), d.follows(a) { return i }
            i += 1
        }
        return nil
    }

    private static func mp3(_ r: Reader) -> Found? {
        let front = r.start()
        let b = r.bytes(front, 65536)
        guard let i = first(b), let frame = Frame(b, i) else { return nil }
        let start = front + i, music = r.size - start
        func found(_ seconds: Double) -> Found? { seconds.isFinite && seconds > 0 ? Found(seconds: seconds, format: "MP3") : nil }

        // Most files say how many frames they have. Believe it only if it fits the size of the file.
        func counted(_ frames: Int) -> Found? {
            let seconds = Double(frames * frame.samples) / Double(frame.rate)
            guard seconds > 0 else { return nil }
            let kbps = Double(music) * 8 / seconds / 1000
            return kbps > 7 && kbps < 330 ? found(seconds) : nil
        }
        let side = frame.version == 3 ? (frame.mono ? 17 : 32) : (frame.mono ? 9 : 17)
        let x = i + 4 + side, v = i + 36
        if x + 12 <= b.count, ["Xing", "Info"].contains(String(decoding: b[x..<x + 4], as: UTF8.self)), b[x + 7] & 1 == 1,
           let answer = counted(number(b, x + 8)) { return answer }
        if v + 18 <= b.count, String(decoding: b[v..<v + 4], as: UTF8.self) == "VBRI",
           let answer = counted(number(b, v + 14)) { return answer }

        // Otherwise look in places spread evenly through it. At one steady rate this is exact.
        var size = 0, samples = 0, rates = Set<Int>(), padded = false
        func look(_ places: Int) {
            size = 0; samples = 0
            let piece = 16384
            for n in 0..<places {
                let chunk = r.bytes(start + Int(Double(max(0, music - piece)) * Double(n) / Double(places - 1)), piece)
                guard var at = first(chunk, like: frame) else { continue }
                // Stop short of the end, or the biggest frames would be left out.
                while at < piece - 1500, let f = Frame(chunk, at), f.follows(frame) {
                    size += f.size; samples += f.samples
                    rates.insert(Int(chunk[at + 2] >> 4))
                    if chunk[at + 2] & 2 != 0 { padded = true }
                    at += f.size
                }
            }
        }
        look(24)
        if rates.count > 1 && music >= 15_000_000 { look(400) }
        guard size > 0 else { return nil }
        // A short one that changes rate is quick to read properly.
        if rates.count > 1 && music < 15_000_000 { return nil }
        // Frames that are topped up now and then keep to the rate exactly. Otherwise they are all one size.
        if rates.count == 1, padded, let only = rates.first {
            let table = frame.version == 3 ? [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
                                           : [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
            return found(Double(music) * 8 / Double(table[only] * 1000))
        }
        return found(Double(music) / Double(size) * Double(samples) / Double(frame.rate))
    }
}
