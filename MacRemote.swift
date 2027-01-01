// Mizzle Remote, the Mac's side: lets a paired iPhone on the same network see what is playing and press the buttons.
// Off until it is turned on in Options. It can only do what is in `carryOut` and `choose`: it can play songs that are already
// in the library here, but it can't open other files or change the library.

import Cocoa
import AVFoundation
import Combine
import Network

final class MacRemote: ObservableObject {
    static let shared = MacRemote()

    enum Pairing: Equatable { case off, waiting, asking(name: String, number: String), done(name: String) }

    @Published var isOn = UserDefaults.standard.bool(forKey: "remoteOn") {
        didSet {
            guard isOn != oldValue else { return }
            UserDefaults.standard.set(isOn, forKey: "remoteOn")
            isOn ? open() : shut()
        }
    }
    @Published private(set) var phones: [RemotePair] = []
    @Published private(set) var connected: Set<String> = []
    @Published private(set) var pairing = Pairing.off
    @Published private(set) var trouble: String?

    /// An iPhone that has rung up. It gets nothing until it has shown it is paired.
    private final class Caller {
        enum Stage {
            case new, pairing(MacPairing), asking(RemotePair, yes: Data), opening(MacOpening), open(String)
        }
        let line: RemoteLine
        let since = Date()
        var stage = Stage.new
        var ack = 0
        var sent: (state: RemoteState, at: Date)?
        var coverSent = 0
        var fetching = 0
        init(_ line: RemoteLine) { self.line = line }
        var isOpen: Bool { if case .open = stage { return true }; return false }
        var isPairing: Bool {
            switch stage { case .pairing, .asking: return true; default: return false }
        }
    }
    private var callers: [Caller] = []
    private var listener: NWListener?
    private var ticker: Timer?
    private var pairingEnds = Date.distantPast
    private var watching: AnyCancellable?
    private var pushing = false
    private var reopen = Date.distantFuture

    private var song = 0
    private var songID: UUID?
    private var picture: NSImage?
    private var jpeg: (song: Int, data: Data)?

    private static var file: URL { MusicLibraryFile.folder.appendingPathComponent("Paired iPhones.json") }

    private init() {
        phones = (try? JSONDecoder().decode([RemotePair].self, from: Data(contentsOf: Self.file))) ?? []
    }
    func start() { if isOn { open() } }

    // MARK: Listening

    /// How a paired iPhone tells this Mac from another one. It says nothing about the Mac.
    private var place: String {
        if let known = UserDefaults.standard.string(forKey: "remotePlace") { return known }
        let new = UUID().uuidString
        UserDefaults.standard.set(new, forKey: "remotePlace")
        return new
    }
    private var name: String { Remote.text(Host.current().localizedName, or: "Mac") }

    private func open() {
        shut()
        trouble = nil
        do {
            let settings = RemoteLine.settings
            settings.acceptLocalOnly = true
            let next = try NWListener(using: settings)
            next.service = NWListener.Service(name: name, type: Remote.service, txtRecord: NWTXTRecord(["id": place]))
            next.newConnectionHandler = { [weak self] wire in self?.answer(wire) }
            next.stateUpdateHandler = { [weak self, weak next] state in
                guard let self, let next, self.listener === next else { return }
                switch state {
                case .ready: self.trouble = nil
                case .waiting, .failed:
                    self.trouble = "Your Mac isn\u{2019}t letting iPhones find Mizzle at the moment. Check that Wi-Fi is on, and that Mizzle Audio is allowed in System Settings > Privacy & Security > Local Network."
                    if case .failed = state { self.listener = nil; self.reopen = Date().addingTimeInterval(5) }
                default: break
                }
            }
            listener = next
            next.start(queue: .main)
        } catch {
            trouble = "Mizzle couldn\u{2019}t start the iPhone remote."
            reopen = Date().addingTimeInterval(5)
        }
        watching = MusicPlayer.shared.objectWillChange.sink { [weak self] _ in self?.soon() }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)      // also while a menu is open
        ticker = timer
    }
    private func shut() {
        reopen = .distantFuture
        listener?.cancel()
        listener = nil
        ticker?.invalidate()
        ticker = nil
        watching = nil
        for caller in callers { caller.line.close() }
        callers = []
        if let old = activity { ProcessInfo.processInfo.endActivity(old.token); activity = nil }
        asked = []
        connected = []
        pairing = .off
    }
    private func tick(_ now: Date = Date()) {
        if now > reopen { let was = pairing; open(); if was == .waiting { pairing = was }; return }
        if pairing != .off, now > pairingEnds { stopPairing() }
        for caller in callers {
            let silent = now.timeIntervalSince(caller.line.lastHeard), age = now.timeIntervalSince(caller.since)
            if caller.isOpen ? silent > 15 : age > (caller.isPairing ? 150 : 10) { drop(caller) }
        }
        stayAwake(now)
        push()
    }
    /// macOS slows down apps that seem idle, and the Mac itself goes to sleep. Neither is any good to an iPhone that's
    /// playing music from here, so both wait while one is connected, and sleep waits for three hours after the last song was asked for, because one set can be that long.
    private var activity: (token: NSObjectProtocol, sleepless: Bool)?
    private var lastSong = Date.distantPast
    private func stayAwake(_ now: Date) {
        let wanted: Bool? = connected.isEmpty ? nil : now.timeIntervalSince(lastSong) < 3 * 3600
        if activity?.sleepless == wanted { return }
        if let old = activity { ProcessInfo.processInfo.endActivity(old.token); activity = nil }
        if let wanted {
            activity = (ProcessInfo.processInfo.beginActivity(options: wanted ? .userInitiated : .userInitiatedAllowingIdleSystemSleep,
                                                              reason: "An iPhone is connected"), wanted)
        }
    }
    private func answer(_ wire: NWConnection) {
        // Nobody needs this many. It stops something on the network from tying the Mac up.
        guard callers.filter({ !$0.isOpen }).count < 6, callers.count < 12 else { wire.cancel(); return }
        let caller = Caller(RemoteLine(wire))
        callers.append(caller)
        caller.line.hello = { [weak self, weak caller] message in
            guard let self, let caller else { return }
            do { try self.greet(caller, message) } catch {
                caller.line.say(RemoteHello.no(error as? RemoteIssue ?? .garbled), last: true)
                self.drop(caller)
            }
        }
        caller.line.note = { [weak self, weak caller] note in
            guard let self, let caller else { return }
            switch note {
            case .order, .choice:
                guard self.asked.count < 200 else { return }
                self.asked.append((caller, note))
                self.nextAsked()
            case .ask(let ask): self.answer(ask, for: caller)
            // Answered at once rather than by the clock, which macOS slows down when Mizzle is in the background.
            case .still: caller.line.tell(.still)
            default: break
            }
        }
        caller.line.ended = { [weak self, weak caller] _ in if let self, let caller { self.drop(caller) } }
        caller.line.start()
    }
    private func drop(_ caller: Caller) {
        // A caller that has been told no is still sending its last words, so it is left to finish.
        if case .open = caller.stage { caller.line.close() }
        callers.removeAll { $0 === caller }
        if caller.isPairing, case .asking = pairing { pairing = .waiting }
        noteConnected()
    }
    private func noteConnected() {
        let open = Set(callers.compactMap { caller -> String? in if case .open(let id) = caller.stage { return id }; return nil })
        if open != connected { connected = open; stayAwake(Date()) }
    }
    private func greet(_ caller: Caller, _ message: Data) throws {
        switch caller.stage {
        case .new:
            if try RemoteHello.read(message).kind == "pair" {
                // Only while the person has asked for it, and one at a time.
                guard pairing == .waiting, !callers.contains(where: { $0 !== caller && $0.isPairing }) else { throw RemoteIssue.closed }
                let next = try MacPairing(first: message, name: name)
                caller.stage = .pairing(next)
                caller.line.say(next.reply)
            } else {
                let next = try MacOpening(first: message, pairs: phones)
                caller.stage = .opening(next)
                caller.line.say(next.reply)
            }
        case .pairing(let mine):
            let (number, pair, yes) = try mine.shown(message)
            caller.stage = .asking(pair, yes: yes)
            pairing = .asking(name: pair.name, number: number)
            pairingEnds = Date().addingTimeInterval(120)
        case .opening(let mine):
            caller.line.session = try mine.proved(message)
            // The same iPhone ringing again replaces its old connection.
            for old in callers { if case .open(let id) = old.stage, id == mine.pair.id { drop(old) } }
            caller.stage = .open(mine.pair.id)
            noteConnected()
            push()
        case .asking, .open: throw RemoteIssue.garbled
        }
    }

    // MARK: Pairing

    func startPairing() {
        guard isOn else { return }
        for caller in callers where caller.isPairing { caller.line.close(); drop(caller) }
        pairingEnds = Date().addingTimeInterval(180)
        pairing = .waiting
    }
    func stopPairing() {
        pairing = .off
        for caller in callers where caller.isPairing { caller.line.say(RemoteHello.no(.refused), last: true); drop(caller) }
    }
    /// The person has seen the same number on both.
    func allow() {
        for caller in callers {
            guard case .asking(let pair, let yes) = caller.stage else { continue }
            guard save(phones + [pair]) else {
                trouble = "The pairing couldn\u{2019}t be saved, so nothing was paired."
                stopPairing()
                return
            }
            caller.stage = .new
            caller.line.say(yes, last: true)
            drop(caller)
            pairing = .done(name: pair.name)
            pairingEnds = Date().addingTimeInterval(20)
            return
        }
        pairing = .off
    }
    /// Every iPhone calls itself "iPhone", so the person can say which is which.
    func setName(_ id: String, _ name: String) {
        var next = phones
        guard let i = next.firstIndex(where: { $0.id == id }) else { return }
        let new = Remote.text(name, or: "iPhone")
        guard new != next[i].name else { return }
        next[i].name = new
        if !save(next) { trouble = "That couldn\u{2019}t be saved. Try again." }
    }
    func remove(_ id: String) {
        guard save(phones.filter { $0.id != id }) else { trouble = "That couldn\u{2019}t be saved. Try again."; return }
        for caller in callers { if case .open(let open) = caller.stage, open == id { drop(caller) } }
    }
    private func save(_ next: [RemotePair]) -> Bool {
        guard let data = try? JSONEncoder().encode(next) else { return false }
        let file = Self.file, new = file.appendingPathExtension("new")
        let fm = FileManager.default
        try? fm.removeItem(at: new)
        // Made private before it is put in place: anyone holding it could press the buttons.
        guard fm.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(new.path, file.path) == 0 else { try? fm.removeItem(at: new); return false }
        phones = next
        return true
    }

    // MARK: What is playing

    /// The player says it is about to change. This waits until it has, and turns a burst of changes into one.
    private func soon() {
        guard !pushing else { return }
        pushing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.pushing = false
            self?.push()
        }
    }
    private func state() -> RemoteState {
        let music = MusicPlayer.shared
        let track = music.nowPlaying
        if track?.id != songID {
            songID = track?.id
            if track != nil { song += 1 }
        }
        var state = RemoteState()
        state.playing = music.isPlaying
        state.volume = music.muted ? 0 : music.volume
        state.shuffle = music.shuffle
        state.repeats = music.repeatAll
        guard let track else { return state }
        state.song = song
        state.position = music.clock.position.isFinite ? music.clock.position : 0
        state.duration = music.duration.isFinite ? music.duration : 0
        state.rate = music.rate
        state.title = music.currentName
        if !music.privacyMasked {
            state.artist = track.artist
            state.album = track.album
            state.format = track.format
        }
        return state
    }
    private func push(_ now: Date = Date()) {
        let open = callers.filter(\.isOpen)
        guard !open.isEmpty else { return }
        var state = self.state()
        makeCover(state.song)
        for caller in open {
            state.ack = caller.ack
            if let sent = caller.sent, !state.isNews(since: sent.state, sent: now.timeIntervalSince(sent.at)) {
                if now.timeIntervalSince(sent.at) > 4 { caller.sent = (state, now); caller.line.tell(.state(state)) }
            } else {
                caller.sent = (state, now)
                caller.line.tell(.state(state))
            }
            if state.hasSong, let jpeg, jpeg.song == state.song, caller.coverSent != state.song {
                caller.coverSent = state.song
                caller.line.tell(.cover(song: jpeg.song, jpeg: jpeg.data))
            }
        }
    }
    /// The cover, small enough to send at once. It arrives a moment after its song, so this is asked again each time.
    private func makeCover(_ song: Int) {
        let music = MusicPlayer.shared
        guard song > 0, !music.privacyMasked, let art = music.nowArtwork else { picture = nil; return }
        guard art !== picture else { return }
        picture = art
        guard let image = art.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let data = Self.small(image) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.picture === art, self.song == song else { return }
                self.jpeg = (song, data)
                for caller in self.callers where caller.coverSent == song { caller.coverSent = 0 }
                self.push()
            }
        }
    }
    static func small(_ image: CGImage, side: CGFloat = 800) -> Data? {
        let scale = min(1, side / CGFloat(max(image.width, image.height, 1)))
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) }
    }

    // MARK: Doing what was asked, in the order it was asked

    private var asked: [(from: Caller, note: RemoteNote)] = []
    private var finding = false
    /// The library's paths, sorted out for finding songs. Kept until the library changes.
    private var finder: (revision: Int, list: UUID?, ids: [UUID], paths: [String], it: RemoteFinder)?
    private let search = DispatchQueue(label: "mizzle.remote.find", qos: .userInitiated)
    private let reading = DispatchQueue(label: "mizzle.remote.read", qos: .userInitiated)

    private func nextAsked() {
        while !finding, !asked.isEmpty {
            let (caller, note) = asked.removeFirst()
            guard caller.isOpen else { continue }
            switch note {
            case .order(let order):
                carryOut(order)
                done(caller, order.n)
            case .choice(let choice):
                finding = true
                choose(choice) { [weak self, weak caller] message in
                    guard let self else { return }
                    self.finding = false
                    if let caller {
                        if let message { caller.line.tell(.message(message)) }
                        self.done(caller, choice.n)
                    }
                    self.nextAsked()
                }
            default: break
            }
        }
    }
    private func done(_ caller: Caller, _ n: Int) {
        caller.ack = max(caller.ack, n)
        soon()
    }

    /// Finds the songs in the open playlist, or in another one that has more of them, then plays them. `then` gets anything
    /// the person should know.
    private func choose(_ choice: RemoteChoice, then: @escaping (String?) -> Void) {
        let music = MusicPlayer.shared
        let songs = Array(choice.songs.prefix(Remote.mostSongs))
        guard let how = choice.kind, !songs.isEmpty else { then(nil); return }
        guard !music.libraryHidden, !music.privacyMasked else { then("The music on the Mac is locked. Unlock it there first."); return }
        find(songs) { [weak self] here in
            guard let self else { return }
            guard here.count < songs.count else { self.play(here, of: songs.count, how, choice.at, choice.timed == true, then); return }
            let lists = music.playlists.filter { $0.id != music.activePlaylistID }.map { ($0.id, $0.paths) }
            self.search.async { [weak self] in
                var best: (id: UUID, count: Int)?
                for (id, paths) in lists {
                    let count = Self.match(songs, RemoteFinder(paths), paths).count
                    if count > (best?.count ?? here.count) { best = (id, count) }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Playing now can open another playlist, as the history does. Adding to what is on doesn't.
                    guard how == .now, let best, music.playlists.contains(where: { $0.id == best.id }) else {
                        self.play(here, of: songs.count, how, choice.at, choice.timed == true, then)
                        return
                    }
                    music.selectPlaylist(best.id)
                    self.find(songs) { [weak self] found in self?.play(found, of: songs.count, how, choice.at, choice.timed == true, then) }
                }
            }
        }
    }
    private func find(_ songs: [RemoteSong], then: @escaping ([UUID]) -> Void) {
        let music = MusicPlayer.shared
        let revision = music.tracksRevision, list = music.activePlaylistID, tracks = music.tracks, kept = finder
        search.async { [weak self] in
            let use: (revision: Int, list: UUID?, ids: [UUID], paths: [String], it: RemoteFinder)
            if let kept, kept.revision == revision, kept.list == list { use = kept } else {
                let usable = tracks.filter { !$0.missing && !$0.temporary }
                let paths = usable.map { $0.url.path }
                use = (revision, list, usable.map(\.id), paths, RemoteFinder(paths))
            }
            let found = Self.match(songs, use.it, use.paths).map { use.ids[$0] }
            DispatchQueue.main.async { [weak self] in
                self?.finder = use
                then(found)
            }
        }
    }
    private static func match(_ songs: [RemoteSong], _ finder: RemoteFinder, _ paths: [String]) -> [Int] {
        songs.compactMap { song in
            finder.find(song) { i in (try? FileManager.default.attributesOfItem(atPath: paths[i])[.size] as? NSNumber)?.int64Value }
        }
    }
    private func play(_ ids: [UUID], of wanted: Int, _ how: RemoteChoice.How, _ place: Double?, _ timed: Bool, _ then: (String?) -> Void) {
        let music = MusicPlayer.shared
        guard !ids.isEmpty else {
            then(wanted == 1 ? "That song isn\u{2019}t in the library on the Mac." : "None of those songs are in the library on the Mac.")
            return
        }
        switch how {
        case .now:
            music.errorText = nil
            if timed { music.playTimed(ids) } else { music.playList(ids) }
            if !timed, let place, place > 0, place < music.duration - 1 { music.seek(to: place) }
            if !music.isPlaying { then(music.errorText ?? "The Mac couldn\u{2019}t play that."); return }
        case .next: music.nowPlaying == nil ? music.playList(ids) : music.playNext(inOrder: ids)
        case .end: music.nowPlaying == nil ? music.playList(ids) : music.enqueue(inOrder: ids)
        }
        let left = wanted - ids.count
        then(left == 0 ? nil : "\(left) of those \(wanted) songs \(left == 1 ? "isn" : "aren")\u{2019}t on the Mac, so \(left == 1 ? "it was" : "they were") left out.")
    }

    // MARK: The library, for looking through on the iPhone

    /// Covers are only given for songs that are in the library, so this can't be used to look at other files.
    private var listed: (revision: Int, paths: Set<String>)?

    private func answer(_ ask: RemoteAsk, for caller: Caller) {
        let music = MusicPlayer.shared
        guard caller.fetching < 40 else { caller.line.tell(.sorry(ask.n, "The Mac is busy. Try again in a moment.")); return }
        guard !music.libraryHidden, !music.privacyMasked else {
            caller.line.tell(.sorry(ask.n, "The music on the Mac is locked. Unlock it there first."))
            return
        }
        switch ask.kind {
        case .currentPoint, .claimPoint: givePoint(ask, caller)
        case .continueHere: receivePoint(ask, caller)
        case .list: sendList(ask, to: caller)
        case .cover: sendCover(ask, to: caller)
        case .song: sendSong(ask, to: caller)
        case nil: caller.line.tell(.sorry(ask.n, "The Mac doesn\u{2019}t know how to do that. Update Mizzle Audio on the Mac."))
        }
    }
    // The phone opens its copy before claiming a position. Refuse a stale claim if
    // the Mac has moved on to another song while that copy was being prepared.
    private func givePoint(_ ask: RemoteAsk, _ caller: Caller) {
        let music = MusicPlayer.shared
        guard let track = music.nowPlaying, !track.temporary, !track.missing,
              isListed(track.url.path), let info = Self.about(track.url.path),
              music.duration.isFinite, music.clock.position.isFinite,
              music.clock.position >= 0, music.clock.position < music.duration - 1 else {
            caller.line.tell(.sorry(ask.n, "Start a library track on the Mac first.")); return
        }
        if ask.kind == .claimPoint {
            guard ask.detail == track.id.uuidString, ask.bytes == info.bytes else {
                caller.line.tell(.sorry(ask.n, "The track on the Mac changed. Try again.")); return
            }
            music.pause()
        }
        let point = TransferPoint(token: track.id, path: track.url.path, bytes: info.bytes,
                                  seconds: music.clock.position, duration: music.duration)
        guard let data = try? JSONEncoder().encode(point) else {
            caller.line.tell(.sorry(ask.n, "Couldn’t read the play position.")); return
        }
        for part in RemotePiece.cut(data, for: ask.n) { caller.line.tell(.piece(part)) }
    }

    private func receivePoint(_ ask: RemoteAsk, _ caller: Caller) {
        guard let wanted = ask.recording, wanted.bytes > 0, let seconds = ask.seconds, let duration = ask.duration else {
            caller.line.tell(.sorry(ask.n, "Missing recording details.")); return
        }
        let music = MusicPlayer.shared
        let point = TransferPoint(token: UUID(), path: wanted.folder == RemoteSong.onMac ? wanted.path : wanted.folder + "/" + wanted.path,
                                  bytes: wanted.bytes, seconds: seconds, duration: duration)
        guard point.fits(duration) else { caller.line.tell(.sorry(ask.n, "Choose a position before the end of the track.")); return }
        let tracks = music.everySong()
        caller.fetching += 1
        search.async { [weak self] in
            let leaf = (wanted.path as NSString).lastPathComponent
            // Read only URLs from the Mac's library, never a path supplied by the phone.
            let possible = tracks.filter { $0.url.lastPathComponent == leaf }
            let paths = possible.map { (path: $0.url.path, bytes: Self.about($0.url.path)?.bytes ?? -1) }
            let fileURL: URL? = {
                guard let i = point.match(paths) else { return nil }
                let url = possible[i].url
                guard let audio = try? AVAudioFile(forReading: url),
                      point.fits(Double(audio.length) / audio.processingFormat.sampleRate) else { return nil }
                return url
            }()
            DispatchQueue.main.async {
                guard let self, caller.isOpen else { return }
                caller.fetching -= 1
                guard let url = fileURL, !music.libraryHidden, !music.privacyMasked, self.isListed(url.path),
                      Self.about(url.path)?.bytes == point.bytes else {
                    caller.line.tell(.sorry(ask.n, "Unlock the Mac and check it has one matching copy of this recording.")); return
                }
                if !music.tracks.contains(where: { $0.url == url }),
                   let list = music.playlists.first(where: { $0.paths.contains(url.path) }) { music.selectPlaylist(list.id) }
                guard let song = music.tracks.first(where: { !$0.temporary && $0.url == url }),
                      music.play(song.id, startAt: point.seconds, finite: true), music.isPlaying else {
                    caller.line.tell(.sorry(ask.n, "The Mac couldn’t play this recording.")); return
                }
                music.clearQueue()
                caller.line.tell(.piece(RemotePiece(n: ask.n, index: 0, count: 1, data: Data([1]))))
            }
        }
    }

    private func finish(_ caller: Caller, _ notes: [RemoteNote]) {
        caller.fetching -= 1
        guard caller.isOpen else { return }
        for note in notes { caller.line.tell(note) }
    }
    private func sendList(_ ask: RemoteAsk, to caller: Caller) {
        caller.fetching += 1
        let all = MusicPlayer.shared.everySong()
        search.async { [weak self] in
            var songs = all.map { RemoteShelf.Song(path: $0.url.path, title: $0.title, artist: $0.artist, album: $0.album, genre: $0.genre, number: $0.number, disc: $0.disc,
                                                   seconds: $0.duration.isFinite ? Int($0.duration.rounded()) : 0) }
            var there: [RemoteShelf.Song] = []
            there.reserveCapacity(songs.count)
            for i in songs.indices {
                // A song on a drive that isn't plugged in can't be played, so it isn't offered.
                guard let file = Self.about(songs[i].path) else { continue }
                songs[i].bytes = file.bytes
                songs[i].modified = file.modified
                there.append(songs[i])
            }
            let stamp = RemoteShelf.stamp(there)
            let notes: [RemoteNote]
            if there.isEmpty {
                notes = [.sorry(ask.n, all.isEmpty ? "There\u{2019}s no music in Mizzle on the Mac yet." : "The Mac can\u{2019}t see its music at the moment. Is the drive plugged in?")]
            } else if stamp == ask.detail {
                notes = [.piece(RemotePiece(n: ask.n, index: 0, count: 0))]
            } else if let data = try? JSONEncoder().encode(RemoteShelf(there, stamp: stamp)) {
                notes = RemotePiece.cut(data, for: ask.n).map { .piece($0) }
            } else { notes = [.sorry(ask.n, "The Mac couldn\u{2019}t make its list.")] }
            DispatchQueue.main.async { self?.finish(caller, notes) }
        }
    }
    /// A file's size and date. Asked afresh each time, because a file can change while Mizzle is open.
    private static func about(_ path: String) -> (bytes: Int64, modified: Int)? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        #if os(macOS)
        return (Int64(info.st_size), Int(info.st_mtimespec.tv_sec))
        #else
        return (Int64(info.st_size), Int(info.st_mtim.tv_sec))
        #endif
    }
    private func isListed(_ path: String) -> Bool {
        let music = MusicPlayer.shared
        if listed?.revision != music.tracksRevision { listed = (music.tracksRevision, Set(music.everySong().map { $0.url.path })) }
        return listed?.paths.contains(path) == true
    }
    /// Part of a song, for playing on the iPhone. Only ever read, and only songs that are in the library.
    private func sendSong(_ ask: RemoteAsk, to caller: Caller) {
        guard let path = ask.detail, let from = ask.from, let count = ask.count, let bytes = ask.bytes,
              from >= 0, count > 0, count <= 4 * 1_048_576, isListed(path) else {
            caller.line.tell(.sorry(ask.n, "That song isn\u{2019}t in the library on the Mac now."))
            return
        }
        lastSong = Date()
        caller.fetching += 1
        reading.async { [weak self] in
            var notes: [RemoteNote]
            if Self.about(path)?.bytes != bytes {
                notes = [.sorry(ask.n, "That song has changed or moved on the Mac. The list is being updated, so try it again in a moment.")]
            } else if let file = FileHandle(forReadingAtPath: path), (try? file.seek(toOffset: UInt64(from))) != nil,
                      let data = (try? file.read(upToCount: count)) ?? nil {
                notes = RemotePiece.cut(data, for: ask.n).map { .piece($0) }
                try? file.close()
            } else { notes = [.sorry(ask.n, "The Mac couldn\u{2019}t read that song.")] }
            DispatchQueue.main.async { self?.finish(caller, notes) }
        }
    }
    private func sendCover(_ ask: RemoteAsk, to caller: Caller) {
        let music = MusicPlayer.shared
        guard let path = ask.detail, isListed(path) else { caller.line.tell(.piece(RemotePiece(n: ask.n, index: 0, count: 0))); return }
        caller.fetching += 1
        let edited = music.edit(forPath: path)?.artwork
        Task.detached(priority: .userInitiated) {
            var data: Data?
            if ask.large == true {
                var art = edited
                if art == nil { art = await MusicPlayer.readTags(url: URL(fileURLWithPath: path), basic: false, artwork: true).artwork }
                data = art.flatMap { NSImage(data: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }.flatMap { MacRemote.small($0, side: 900) }
            } else { data = await MusicArtworkCache.coverData(URL(fileURLWithPath: path)) }
            if ask.large != true, let edited, let small = MusicArtworkCache.thumbnail(edited, side: 320), let image = small.cgImage(forProposedRect: nil, context: nil, hints: nil) { data = MacRemote.small(image) }
            let notes = RemotePiece.cut(data ?? Data(), for: ask.n).map { RemoteNote.piece($0) }
            await MainActor.run { [weak self] in self?.finish(caller, notes) }
        }
    }

    // MARK: The buttons

    private func carryOut(_ order: RemoteOrder) {
        let music = MusicPlayer.shared
        switch order.kind {
        case .play: if !music.isPlaying { music.resume() }
        case .pause: music.pause()
        case .next: music.next()
        case .previous: music.previous()
        case .seek: if let place = order.number { music.seek(to: min(max(0, place), max(0, music.duration))) }
        case .volume:
            guard let level = order.number else { return }
            music.volume = min(1, max(0, level))
            if music.muted && level > 0 { music.muted = false }
        case .shuffle: if let on = order.number { music.shuffle = on == 1 }
        case .repeats: if let on = order.number { music.repeatAll = on == 1 }
        case nil: break
        }
    }
}
