// Mizzle Remote: what the iPhone and the Mac say to each other, and how it is kept private.
// The same file is in Mizzle Audio for iPhone and Mizzle Audio for Mac. There is no networking in it, so all of it can be checked.

import Foundation
import CryptoKit

enum Remote {
    static let service = "_mizzle-audio._tcp"
    static let version = 4
    /// The longest message taken from something that hasn't shown it is paired yet, and from something that has.
    static let strangerLimit = 4_096
    static let limit = 3_000_000
    /// The most songs sent at once. More than a day of music, and the Mac carries on with its own list after them.
    static let mostSongs = 500

    /// Lists and covers are cut into pieces this long, so the buttons don't have to wait behind them.
    static let piece = 262_144

    static func random() -> Data { Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }) }
    /// One fingerprint for several pieces, each with its length in front so they can't run together.
    static func digest(_ label: String, _ parts: [Data]) -> Data {
        var all = SHA256()
        for part in [Data(label.utf8)] + parts {
            all.update(data: size(part.count))
            all.update(data: part)
        }
        return Data(all.finalize())
    }
    static func size(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) } }
    static func text(_ value: String?, or other: String) -> String {
        let plain = (value ?? "").components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces)
        return plain.isEmpty ? other : String(plain.prefix(60))
    }
}

enum RemoteIssue: Error, Equatable {
    /// `stranger`: the Mac doesn't know this iPhone. `closed`: the Mac isn't pairing at the moment.
    case garbled, tooLong, version, stranger, closed, refused
}

/// Cuts what arrives into whole messages. Each has its length in front.
struct RemoteFrames {
    var limit = Remote.strangerLimit
    private var waiting = Data()

    static func wrap(_ message: Data) -> Data { Remote.size(message.count) + message }
    mutating func add(_ bytes: Data) { waiting.append(bytes) }
    mutating func next() throws -> Data? {
        guard waiting.count >= 4 else { return nil }
        let length = waiting.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard length <= limit else { throw RemoteIssue.tooLong }
        guard waiting.count >= 4 + length else { return nil }
        let message = Data(waiting.dropFirst(4).prefix(length))
        waiting = Data(waiting.dropFirst(4 + length))
        return message
    }
}

/// Seals messages going one way. They are numbered, so none can be repeated, dropped or moved.
struct RemoteSeal {
    private let key: SymmetricKey
    private var count: UInt64 = 0
    init(_ key: SymmetricKey) { self.key = key }

    private mutating func nonce() throws -> ChaChaPoly.Nonce {
        defer { count += 1 }
        return try ChaChaPoly.Nonce(data: Data(repeating: 0, count: 4) + withUnsafeBytes(of: count.bigEndian) { Data($0) })
    }
    mutating func close(_ message: Data) throws -> Data {
        let box = try ChaChaPoly.seal(message, using: key, nonce: try nonce())
        return Data(box.ciphertext) + box.tag
    }
    mutating func open(_ sealed: Data) throws -> Data {
        guard sealed.count >= 16 else { throw RemoteIssue.garbled }
        do {
            return try ChaChaPoly.open(ChaChaPoly.SealedBox(nonce: try nonce(), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)), using: key)
        } catch { throw RemoteIssue.garbled }
    }
}

/// The first messages, before anything is sealed.
struct RemoteHello: Codable {
    var v = Remote.version
    var kind: String
    var name: String?
    var id: String?
    var key: Data?
    var nonce: Data?
    var proof: Data?

    var data: Data {
        let coder = JSONEncoder()
        coder.outputFormatting = .sortedKeys
        return (try? coder.encode(self)) ?? Data()
    }
    static func read(_ data: Data) throws -> RemoteHello {
        guard let hello = try? JSONDecoder().decode(RemoteHello.self, from: data) else { throw RemoteIssue.garbled }
        guard hello.v == Remote.version else { throw RemoteIssue.version }
        switch hello.kind {
        case "stranger": throw RemoteIssue.stranger
        case "closed": throw RemoteIssue.closed
        case "refused": throw RemoteIssue.refused
        case "version": throw RemoteIssue.version
        default: return hello
        }
    }
    static func no(_ issue: RemoteIssue) -> Data {
        RemoteHello(kind: issue == .stranger ? "stranger" : issue == .closed ? "closed" : issue == .version ? "version" : "refused").data
    }
    fileprivate func parts(_ wanted: String) throws -> (key: Data, nonce: Data) {
        guard kind == wanted, let key, let nonce, key.count == 32, nonce.count == 32 else { throw RemoteIssue.garbled }
        return (key, nonce)
    }
}

/// What both sides keep once they are paired.
struct RemotePair: Codable, Equatable, Identifiable {
    let id: String
    var name: String
    let secret: Data
}

// MARK: Pairing
//
// The iPhone first sends only a fingerprint of its half, then the Mac sends its half, then the iPhone shows its half.
// Both show a number made from everything that was said. Anything sitting in between has to choose its own halves before
// it can see the others, so the two numbers would only match by luck, one time in a million.

private func agree(_ mine: Curve25519.KeyAgreement.PrivateKey, _ theirs: Data) throws -> SharedSecret {
    guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs),
          let shared = try? mine.sharedSecretFromKeyAgreement(with: key),
          shared.withUnsafeBytes({ bytes in bytes.contains { $0 != 0 } }) else { throw RemoteIssue.garbled }
    return shared
}
private func number(_ all: Data) -> String {
    let value = Remote.digest("mizzle code", [all]).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
    let digits = String(repeating: "0", count: 6 - String(value).count) + String(value)
    return digits.prefix(3) + " " + digits.suffix(3)
}
private func pairing(_ shared: SharedSecret, _ all: Data, name: String) -> RemotePair {
    let secret = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: all, sharedInfo: Data("mizzle pair".utf8), outputByteCount: 32)
    let id = Remote.digest("mizzle id", [all]).prefix(12).map { String(format: "%02x", $0) }.joined()
    return RemotePair(id: id, name: name, secret: secret.withUnsafeBytes { Data($0) })
}
private func yesSeal(_ pair: RemotePair) -> RemoteSeal {
    RemoteSeal(HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: pair.secret), info: Data("mizzle yes".utf8), outputByteCount: 32))
}

struct PhonePairing {
    private let mine = Curve25519.KeyAgreement.PrivateKey()
    private let nonce = Remote.random()
    private let name: String
    private(set) var code = ""
    private var pair: RemotePair?

    init(name: String) { self.name = name }
    private var half: Data { RemoteHello(kind: "half", key: mine.publicKey.rawRepresentation, nonce: nonce).data }
    /// Sent first.
    var first: Data { RemoteHello(kind: "pair", name: name, proof: Remote.digest("mizzle half", [half])).data }
    /// The Mac's answer. Gives what to send back. `code` is then ready to show.
    mutating func answered(_ answer: Data) throws -> Data {
        let hello = try RemoteHello.read(answer)
        let theirs = try hello.parts("half")
        let all = Remote.digest("mizzle pairing", [first, answer, half])
        pair = pairing(try agree(mine, theirs.key), all, name: Remote.text(hello.name, or: "Mac"))
        code = number(all)
        return half
    }
    /// The Mac's yes, sealed so that only the Mac that was asked can have sent it.
    func accepted(_ sealed: Data) throws -> RemotePair {
        guard let pair else { throw RemoteIssue.garbled }
        if sealed == RemoteHello.no(.refused) { throw RemoteIssue.refused }
        var seal = yesSeal(pair)
        guard try seal.open(sealed) == Data("yes".utf8) else { throw RemoteIssue.garbled }
        return pair
    }
}

struct MacPairing {
    private let mine = Curve25519.KeyAgreement.PrivateKey()
    private let nonce = Remote.random()
    private let first: Data
    private let answer: Data
    private let promised: Data
    let phone: String

    /// Starts from the iPhone's first message. `answer` goes back.
    init(first: Data, name: String) throws {
        let hello = try RemoteHello.read(first)
        guard hello.kind == "pair", let proof = hello.proof, proof.count == 32 else { throw RemoteIssue.garbled }
        self.first = first
        promised = proof
        phone = Remote.text(hello.name, or: "iPhone")
        answer = RemoteHello(kind: "half", name: name, key: mine.publicKey.rawRepresentation, nonce: nonce).data
    }
    var reply: Data { answer }
    /// The iPhone's half. It has to be the one it promised.
    func shown(_ half: Data) throws -> (code: String, pair: RemotePair, yes: Data) {
        guard Remote.digest("mizzle half", [half]) == promised else { throw RemoteIssue.garbled }
        let theirs = try RemoteHello.read(half).parts("half")
        let all = Remote.digest("mizzle pairing", [first, answer, half])
        let pair = pairing(try agree(mine, theirs.key), all, name: phone)
        var seal = yesSeal(pair)
        return (number(all), pair, try seal.close(Data("yes".utf8)))
    }
}

// MARK: Connecting once paired

/// A connection between two sides that have each shown they hold the same secret. Every one has new keys.
struct RemoteSession {
    private(set) var out: RemoteSeal
    private(set) var back: RemoteSeal
    mutating func close(_ message: Data) throws -> Data { try out.close(message) }
    mutating func open(_ sealed: Data) throws -> Data { try back.open(sealed) }

    fileprivate init(_ shared: SharedSecret, _ pair: RemotePair, _ all: Data, onMac: Bool) {
        func key(_ way: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: pair.secret, sharedInfo: Data(way.utf8) + all, outputByteCount: 32)
        }
        out = RemoteSeal(key(onMac ? "mac to phone" : "phone to mac"))
        back = RemoteSeal(key(onMac ? "phone to mac" : "mac to phone"))
    }
    fileprivate static func proof(_ who: String, _ pair: RemotePair, _ all: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(who.utf8) + all, using: SymmetricKey(data: pair.secret)))
    }
    fileprivate static func check(_ proof: Data?, _ who: String, _ pair: RemotePair, _ all: Data) throws {
        guard let proof, HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data(who.utf8) + all, using: SymmetricKey(data: pair.secret))
        else { throw RemoteIssue.stranger }
    }
}

struct PhoneOpening {
    private let mine = Curve25519.KeyAgreement.PrivateKey()
    private let pair: RemotePair
    let first: Data

    init(_ pair: RemotePair) {
        self.pair = pair
        first = RemoteHello(kind: "open", id: pair.id, key: mine.publicKey.rawRepresentation, nonce: Remote.random()).data
    }
    /// The Mac's answer. Gives the iPhone's own proof to send back, and the open connection.
    func answered(_ answer: Data) throws -> (proof: Data, session: RemoteSession) {
        let hello = try RemoteHello.read(answer)
        let theirs = try hello.parts("open")
        let all = Remote.digest("mizzle open", [first, theirs.key, theirs.nonce])
        try RemoteSession.check(hello.proof, "mac", pair, all)
        let mineToo = RemoteHello(kind: "proof", proof: RemoteSession.proof("phone", pair, all)).data
        return (mineToo, RemoteSession(try agree(mine, theirs.key), pair, all, onMac: false))
    }
}

struct MacOpening {
    let pair: RemotePair
    let reply: Data
    private let all: Data
    private let session: RemoteSession

    init(first: Data, pairs: [RemotePair]) throws {
        let hello = try RemoteHello.read(first)
        let theirs = try hello.parts("open")
        guard let pair = pairs.first(where: { $0.id == hello.id }) else { throw RemoteIssue.stranger }
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let nonce = Remote.random()
        let key = mine.publicKey.rawRepresentation
        all = Remote.digest("mizzle open", [first, key, nonce])
        self.pair = pair
        reply = RemoteHello(kind: "open", key: key, nonce: nonce, proof: RemoteSession.proof("mac", pair, all)).data
        session = RemoteSession(try agree(mine, theirs.key), pair, all, onMac: true)
    }
    func proved(_ message: Data) throws -> RemoteSession {
        let hello = try RemoteHello.read(message)
        guard hello.kind == "proof" else { throw RemoteIssue.garbled }
        try RemoteSession.check(hello.proof, "phone", pair, all)
        return session
    }
}

// MARK: What is said

/// Something the iPhone asks the Mac to do. A Mac that doesn't know one leaves it alone.
struct RemoteOrder: Codable, Equatable {
    enum What: String { case play, pause, next, previous, seek, volume, shuffle, repeats }
    var n: Int
    var what: String
    var value: Double?

    init(_ n: Int, _ what: What, _ value: Double? = nil) { self.n = n; self.what = what.rawValue; self.value = value }
    var kind: What? { What(rawValue: what) }
    /// The value, when it is a number that can be used.
    var number: Double? { value.flatMap { $0.isFinite ? $0 : nil } }
}

/// Music picked on the iPhone, for the Mac to play from its own copy of the files.
struct RemoteChoice: Codable, Equatable {
    enum How: String { case now, next, end }
    var n: Int
    var how: String
    var songs: [RemoteSong]
    /// Where to start in the first one, for a long recording that was left partway.
    var at: Double?
    var timed: Bool?

    init(_ n: Int, _ how: How, _ songs: [RemoteSong], at: Double? = nil) { self.n = n; self.how = how.rawValue; self.songs = songs; self.at = at }
    var kind: How? { How(rawValue: how) }
}

struct RemoteSong: Codable, Equatable {
    /// Its folders and name, starting inside the music folder.
    var path: String
    /// The name of that music folder, or `onMac` when the path is the Mac's own.
    var folder: String
    var bytes: Int64
    static let onMac = "/"
}

/// Something the iPhone would like to have. Answered in pieces, or with a sentence about why not.
struct RemoteAsk: Codable, Equatable {
    enum What: String { case list, cover, song, currentPoint, claimPoint, continueHere }
    var n: Int
    var what: String
    /// For the list: the stamp of the one the iPhone already has. For a cover: the song's place on the Mac.
    var detail: String?
    /// For a cover that will fill the screen.
    var large: Bool?
    /// For part of a song: where from, how much, and how big the whole file should be.
    var from: Int64?
    var count: Int?
    var bytes: Int64?
    // Optional so earlier versions still understand normal remote requests.
    var recording: RemoteSong?
    var seconds: Double?
    var duration: Double?

    init(_ n: Int, _ what: What, _ detail: String? = nil) { self.n = n; self.what = what.rawValue; self.detail = detail }
    var kind: What? { What(rawValue: what) }
}

struct RemotePiece: Equatable {
    var n: Int
    var index: Int
    /// 0 when there is nothing to send: no cover, or a list that hasn't changed.
    var count: Int
    var data = Data()

    static func cut(_ all: Data, for n: Int) -> [RemotePiece] {
        let count = (all.count + Remote.piece - 1) / Remote.piece
        if count == 0 { return [RemotePiece(n: n, index: 0, count: 0)] }
        return (0..<count).map { i in RemotePiece(n: n, index: i, count: count, data: Data(all.dropFirst(i * Remote.piece).prefix(Remote.piece))) }
    }
}

/// The Mac's library as a list. Names that come up again and again are sent once, which keeps it small.
struct RemoteShelf: Codable, Equatable {
    struct Song: Equatable {
        /// The whole path on the Mac.
        var path: String
        var title = ""
        var artist = ""
        var album = ""
        var genre = ""
        var number = 0
        var disc = 0
        var seconds = 0
        var modified = 0
        var bytes: Int64 = 0
    }
    var stamp: String
    /// The folder on the Mac that all of it is in.
    var base: String
    var folders: [String] = []
    var artists: [String] = []
    var albums: [String] = []
    var file: [String] = []
    var title: [String] = []
    var folder: [Int] = []
    var artist: [Int] = []
    var album: [Int] = []
    var number: [Int] = []
    var seconds: [Int] = []
    var modified: [Int] = []
    var bytes: [Int64] = []
    /// Not sent by a Mac before 1.11.
    var genres: [String]?
    var genre: [Int]?
    /// 0 for a song that doesn't say. Not sent by a Mac before 1.12.6.
    var disc: [Int]?

    /// Changes when a song, its tags or its place does.
    static func stamp(_ songs: [Song]) -> String {
        var all = SHA256()
        for song in songs { all.update(data: Data("\(song.path)\u{0}\(song.title)\u{0}\(song.artist)\u{0}\(song.album)\u{0}\(song.genre)\u{0}\(song.number)\(song.disc > 0 ? "/\(song.disc)" : "")\u{0}\(song.bytes)\u{0}\(song.modified)\n".utf8)) }
        return Data(all.finalize()).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    init(_ songs: [Song], stamp: String) {
        self.stamp = stamp
        func split(_ path: String) -> (String, String) {
            let cut = path.lastIndex(of: "/") ?? path.startIndex
            return (String(path[..<cut]), String(path[cut...].dropFirst()))
        }
        var shared: [Substring]?
        var last = ""
        for song in songs {
            let place = split(song.path).0
            if place == last { continue }
            last = place
            let parts = place.split(separator: "/")
            shared = shared.map { old in Array(zip(old, parts).prefix { $0 == $1 }.map(\.0)) } ?? parts
        }
        base = "/" + (shared ?? []).joined(separator: "/")
        let start = base == "/" ? 1 : base.count + 1
        var known: [[String: Int]] = [[:], [:], [:], [:]]
        var kinds: [String] = [], kind: [Int] = []
        func place(_ name: String, _ which: Int, _ list: inout [String]) -> Int {
            if let i = known[which][name] { return i }
            known[which][name] = list.count
            list.append(name)
            return list.count - 1
        }
        for song in songs {
            let (where_, name) = split(song.path)
            folder.append(place(String(where_.dropFirst(start)), 0, &folders))
            file.append(name)
            title.append(song.title)
            artist.append(place(song.artist, 1, &artists))
            album.append(place(song.album, 2, &albums))
            kind.append(place(song.genre, 3, &kinds))
            number.append(song.number)
            seconds.append(song.seconds)
            modified.append(song.modified)
            bytes.append(song.bytes)
        }
        genres = kinds
        genre = kind
        disc = songs.map(\.disc)
    }
    /// Whether every part of it fits together.
    var isSound: Bool {
        let n = file.count
        if let genre { guard let genres, genre.count == n, genre.allSatisfy(genres.indices.contains) else { return false } }
        if let disc, disc.count != n { return false }
        return [folder, artist, album, number, seconds, modified].allSatisfy { $0.count == n } && bytes.count == n && title.count == n && base.hasPrefix("/")
            && folder.allSatisfy(folders.indices.contains) && artist.allSatisfy(artists.indices.contains) && album.allSatisfy(albums.indices.contains)
    }
    /// A song's place, starting inside `base`.
    func inside(_ i: Int) -> String { folders[folder[i]].isEmpty ? file[i] : folders[folder[i]] + "/" + file[i] }
}

/// Finds the Mac's copy of a song. The two libraries may start from different places, so it goes by the end of the path.
struct RemoteFinder {
    private let paths: [[Substring]]
    private var places: [String: [Int]] = [:]
    private var whole: [String: Int] = [:]

    init(_ all: [String]) {
        paths = all.map { $0.split(separator: "/") }
        places.reserveCapacity(all.count)
        whole.reserveCapacity(all.count)
        for (i, path) in all.enumerated() where whole[path] == nil { whole[path] = i }
        for (i, parts) in paths.enumerated() where parts.count > 1 { places[Self.key(parts), default: []].append(i) }
    }
    private static func key(_ parts: [Substring]) -> String { parts.suffix(2).joined(separator: "/") }

    /// Never guesses. Either all of the path matches and it is long enough to be sure, or the file is exactly the same size.
    func find(_ song: RemoteSong, size: (Int) -> Int64?) -> Int? {
        if song.folder == RemoteSong.onMac { return whole[song.path] }
        let inside = song.path.split(separator: "/")
        let wanted = [Substring(song.folder)] + inside
        guard inside.count > 0, let found = places[Self.key(wanted)] else { return nil }
        let scored = found.map { i in (i, zip(paths[i].reversed(), wanted.reversed()).prefix { $0 == $1 }.count) }
        guard let best = scored.map(\.1).max() else { return nil }
        let top = scored.filter { $0.1 == best }.map(\.0)
        if top.count == 1, best >= inside.count, best >= 3 { return top[0] }
        return scored.sorted { $0.1 > $1.1 }.map(\.0).first { size($0) == song.bytes }
    }
}

/// What the Mac is playing.
struct RemoteState: Codable, Equatable {
    /// The last order the Mac had carried out when it said this.
    var ack = 0
    /// Goes up with every song, so a cover can be matched to the song it belongs to.
    var song = 0
    var title = ""
    var artist = ""
    var album = ""
    var format = ""
    var playing = false
    var position = 0.0
    var duration = 0.0
    var rate = 1.0
    var volume = 0.0
    var shuffle = false
    var repeats = false

    var hasSong: Bool { song > 0 }
    func position(after seconds: Double) -> Double {
        let place = playing ? position + max(0, seconds) * rate : position
        return duration > 0 ? min(duration, max(0, place)) : max(0, place)
    }
    /// Whether the iPhone needs telling. It moves its own clock along, so the time passing isn't news.
    func isNews(since old: RemoteState, sent seconds: Double) -> Bool {
        var same = old
        same.position = position
        return same != self || abs(old.position(after: seconds) - position) > 0.7
    }
}

/// One sealed message: a letter for what it is, then the thing itself.
enum RemoteNote: Equatable {
    case order(RemoteOrder), state(RemoteState), cover(song: Int, jpeg: Data), choice(RemoteChoice), message(String), still
    case ask(RemoteAsk), piece(RemotePiece), sorry(Int, String)

    var data: Data {
        switch self {
        case .order(let order): return Data("o".utf8) + ((try? JSONEncoder().encode(order)) ?? Data())
        case .state(let state): return Data("s".utf8) + ((try? JSONEncoder().encode(state)) ?? Data())
        case .cover(let song, let jpeg): return Data("c".utf8) + Remote.size(song) + jpeg
        case .choice(let choice): return Data("p".utf8) + ((try? JSONEncoder().encode(choice)) ?? Data())
        case .message(let text): return Data("m".utf8) + Data(text.utf8)
        case .still: return Data("-".utf8)
        case .ask(let ask): return Data("q".utf8) + ((try? JSONEncoder().encode(ask)) ?? Data())
        case .piece(let piece): return Data("d".utf8) + Remote.size(piece.n) + Remote.size(piece.index) + Remote.size(piece.count) + piece.data
        case .sorry(let n, let text): return Data("x".utf8) + Remote.size(n) + Data(text.utf8)
        }
    }
    /// nil for a kind this version doesn't know, which is passed over.
    static func read(_ data: Data) throws -> RemoteNote? {
        let rest = Data(data.dropFirst())
        func number(_ i: Int) throws -> Int {
            guard rest.count >= i * 4 + 4 else { throw RemoteIssue.garbled }
            return rest.dropFirst(i * 4).prefix(4).reduce(0) { $0 << 8 | Int($1) }
        }
        do {
            switch data.first.map({ Character(UnicodeScalar($0)) }) {
            case "o": return .order(try JSONDecoder().decode(RemoteOrder.self, from: rest))
            case "s": return .state(try JSONDecoder().decode(RemoteState.self, from: rest))
            case "c":
                guard rest.count >= 4 else { throw RemoteIssue.garbled }
                return .cover(song: rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }, jpeg: Data(rest.dropFirst(4)))
            case "p": return .choice(try JSONDecoder().decode(RemoteChoice.self, from: rest))
            case "m": return .message(String(decoding: rest.prefix(600), as: UTF8.self))
            case "-": return .still
            case "q": return .ask(try JSONDecoder().decode(RemoteAsk.self, from: rest))
            case "d": return .piece(RemotePiece(n: try number(0), index: try number(1), count: try number(2), data: Data(rest.dropFirst(12))))
            case "x": return .sorry(try number(0), String(decoding: rest.dropFirst(4).prefix(600), as: UTF8.self))
            case nil: throw RemoteIssue.garbled
            default: return nil
            }
        } catch { throw RemoteIssue.garbled }
    }
}

/// The iPhone's picture of the Mac. Buttons answer at once. What the Mac said before it heard them doesn't undo them.
struct RemoteNow {
    private(set) var state = RemoteState()
    private(set) var heard = false
    private var at = Date.distantPast
    private var sent = 0

    func position(_ now: Date) -> Double { state.position(after: now.timeIntervalSince(at)) }
    /// Says whether it was used.
    @discardableResult mutating func take(_ next: RemoteState, _ now: Date) -> Bool {
        guard next.ack >= sent else { return false }
        state = next
        at = now
        heard = true
        return true
    }
    /// The Mac has to find the songs first, so nothing changes here until it answers.
    mutating func choose(_ how: RemoteChoice.How, _ songs: [RemoteSong], at place: Double?) -> RemoteChoice {
        sent += 1
        return RemoteChoice(sent, how, songs, at: place)
    }
    mutating func order(_ what: RemoteOrder.What, _ value: Double? = nil, _ now: Date) -> RemoteOrder {
        sent += 1
        state.position = position(now)
        at = now
        switch what {
        case .play: state.playing = true
        case .pause: state.playing = false
        case .seek: state.position = value ?? 0
        case .volume: state.volume = value ?? 0
        case .shuffle: state.shuffle = value == 1
        case .repeats: state.repeats = value == 1
        case .next, .previous: break
        }
        return RemoteOrder(sent, what, value)
    }
}
