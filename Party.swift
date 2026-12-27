// Party mode: the album wall in full screen, locked. Guests can pick albums and songs and use the play controls,
// and nothing else. A password chosen when it starts (or this Mac's own password) ends it.

import SwiftUI
import AppKit
import Combine
import CryptoKit
import LocalAuthentication
import IOKit.pwr_mgt

struct PartyAlbum: Identifiable {
    let id: String            // the album name ("" for songs with no album)
    let artist: String
    let tracks: [MusicTrack]
    let letter: String        // where it sits in the A to Z strip
    let search: String        // its title, artists and songs, for the search box
    var title: String { id.isEmpty ? "Unknown album" : id }
    var coverURLs: [URL] { tracks.prefix(3).map(\.url) }
}

/// A window with no edges that covers a whole screen, and can still take clicks and typing.
final class PartyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class PartyMode: NSObject, ObservableObject {
    static let shared = PartyMode()
    static let shortestPassword = 4
    /// The covers take over after this long with no mouse or keys.
    static let idleAfter: TimeInterval = 90

    @Published private(set) var isOn = false
    @Published private(set) var albums: [PartyAlbum] = []
    @Published private(set) var shown: [PartyAlbum] = []       // albums, or those that match the search
    @Published private(set) var playingAlbum: String?
    @Published private(set) var idle = false
    /// The album on the player page; nil is the wall. Changing page takes the keyboard out of the search box,
    /// so Space plays and pauses again.
    @Published var openAlbum: String? { didSet { windows.first?.makeFirstResponder(nil) } }
    @Published var askPassword = false
    @Published var problem: String?
    @Published var query = "" { didSet { if query != oldValue { search() } } }

    private var passwordHash = Data()                          // only ever kept in memory
    private var wrongTries = 0
    private var waitUntil = Date.distantPast
    private var albumOfTrack: [UUID: String] = [:]
    private var windows: [PartyWindow] = []
    private var hiddenWindows: [NSWindow] = []
    private var oldOptions: NSApplication.PresentationOptions = []
    private var monitor: Any?
    private var idleTimer: Timer?
    private var lastTouch = Date()
    private var askingMac = false
    private var macCheck: LAContext?                           // kept while the Mac is asking
    private var awake: IOPMAssertionID = 0
    private var holdingAwake = false

    private func digest(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

    // MARK: Starting and ending

    func start(password: String) {
        guard !isOn, password.count >= Self.shortestPassword else { return }
        passwordHash = digest(password)
        wrongTries = 0
        waitUntil = .distantPast
        openAlbum = nil
        askPassword = false
        problem = nil
        query = ""
        idle = false
        reload()
        isOn = true

        hiddenWindows = NSApp.windows.filter { w in
            w.isVisible && w.styleMask.contains(.titled) && !w.styleMask.contains(.fullScreen)
        }
        let home = hiddenWindows.first(where: { $0.isKeyWindow })?.screen ?? NSScreen.main
        for w in hiddenWindows { w.orderOut(nil) }

        NSApp.activate(ignoringOtherApps: true)
        oldOptions = NSApp.presentationOptions
        NSApp.presentationOptions = [.hideDock, .hideMenuBar, .disableProcessSwitching, .disableForceQuit,
                                     .disableSessionTermination, .disableHideApplication]
        openWindows(on: home)
        watchInput()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(screensChanged),
                           name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(lostFocus),
                           name: NSApplication.didResignActiveNotification, object: nil)

        var id: IOPMAssertionID = 0
        if IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Mizzle Audio party mode" as CFString, &id) == kIOReturnSuccess {
            awake = id
            holdingAwake = true
        }
    }

    private func end() {
        guard isOn else { return }
        isOn = false
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        idleTimer?.invalidate()
        idleTimer = nil
        if holdingAwake { IOPMAssertionRelease(awake) }
        holdingAwake = false
        NSApp.presentationOptions = oldOptions
        for w in windows { w.orderOut(nil) }
        windows = []
        passwordHash = Data()
        albums = []
        shown = []
        albumOfTrack = [:]
        for w in hiddenWindows { w.orderFront(nil) }
        hiddenWindows = []
        MusicWindowController.shared.show()
    }

    /// Ends party mode if the password is right.
    func unlock(_ password: String) {
        let wait = Int(waitUntil.timeIntervalSinceNow.rounded(.up))
        guard wait <= 0 else { problem = "Too many tries. Wait \(wait) seconds."; return }
        if digest(password) == passwordHash { end(); return }
        wrongTries += 1
        if wrongTries % 5 == 0 {
            waitUntil = Date().addingTimeInterval(30)
            problem = "Too many tries. Wait 30 seconds."
        } else {
            problem = "That's not the password."
        }
    }

    /// For a forgotten password: whoever can unlock this Mac can end party mode.
    func unlockWithMac() {
        guard !askingMac else { return }
        askingMac = true
        for w in windows { w.level = .normal }        // so the Mac's own question isn't hidden behind the party
        let context = LAContext()
        macCheck = context
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "end party mode") { ok, _ in
            DispatchQueue.main.async {
                let party = PartyMode.shared
                party.askingMac = false
                party.macCheck = nil
                party.lastTouch = Date()
                if ok { party.end(); return }
                for w in party.windows { w.level = .screenSaver }
                party.problem = "The Mac didn't confirm it was you."
                party.takeFocus()
            }
        }
    }

    // MARK: Windows

    private func openWindows(on home: NSScreen?) {
        for w in windows { w.orderOut(nil) }
        windows = []
        guard let main = home ?? NSScreen.screens.first else { return }
        for screen in NSScreen.screens {
            let w = PartyWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.backgroundColor = .black
            w.appearance = NSAppearance(named: .darkAqua)
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.acceptsMouseMovedEvents = true
            w.animationBehavior = .none
            if screen == main {
                let view = NSHostingView(rootView: PartyView(party: self, player: MusicPlayer.shared,
                                                             topGap: screen.safeAreaInsets.top))
                view.sizingOptions = []
                w.contentView = view
                windows.insert(w, at: 0)              // the one with the controls comes first
            } else {
                windows.append(w)                     // other screens go black
            }
            w.setFrame(screen.frame, display: true)
            w.orderFrontRegardless()
        }
        takeFocus()
        // Not in the search box to begin with.
        DispatchQueue.main.async { [weak self] in self?.windows.first?.makeFirstResponder(nil) }
    }

    private func takeFocus() {
        NSApp.activate(ignoringOtherApps: true)
        windows.first?.makeKeyAndOrderFront(nil)
    }

    @objc private func screensChanged() {
        guard isOn else { return }
        let home = windows.first?.screen
        openWindows(on: home.flatMap { h in NSScreen.screens.first(where: { $0 == h }) })
    }

    @objc private func lostFocus() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.isOn, !self.askingMac, !NSApp.isActive else { return }
            self.takeFocus()
        }
    }

    // MARK: Mouse and keys

    private func watchInput() {
        lastTouch = Date()
        let kinds: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                            .mouseMoved, .leftMouseDragged, .scrollWheel]
        monitor = NSEvent.addLocalMonitorForEvents(matching: kinds) { [weak self] event in
            guard let self, self.isOn else { return event }
            self.lastTouch = Date()
            if self.idle {                                   // the first touch only brings the wall back
                self.idle = false
                return nil
            }
            switch event.type {
            case .rightMouseDown, .otherMouseDown: return nil                                   // no menus
            case .leftMouseDown: return event.modifierFlags.contains(.control) ? nil : event
            case .keyDown: return self.key(event)
            default: return event
            }
        }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.checkIdle() }
        RunLoop.main.add(t, forMode: .common)
        idleTimer = t
    }

    /// Command shortcuts do nothing. Space plays or pauses, unless something is being typed. Esc goes back.
    private func key(_ event: NSEvent) -> NSEvent? {
        if event.modifierFlags.contains(.command) { return nil }
        if event.keyCode == 53 {
            if askPassword { askPassword = false } else if openAlbum != nil { openAlbum = nil } else { query = "" }
            return nil
        }
        if event.keyCode == 49, !(windows.first?.firstResponder is NSText) {
            MusicPlayer.shared.togglePlay()
            return nil
        }
        return event
    }

    private func checkIdle() {
        guard isOn, !idle, !askingMac, !albums.isEmpty,
              Date().timeIntervalSince(lastTouch) > Self.idleAfter else { return }
        askPassword = false
        problem = nil
        query = ""
        openAlbum = nil
        idle = true
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    // MARK: Albums

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// Groups the songs into albums the same way the Library does, in order of artist.
    func reload() {
        let groups = Dictionary(grouping: MusicPlayer.shared.tracks.filter { !$0.temporary }) { (t: MusicTrack) -> String in t.album }
        var list: [(order: String, album: PartyAlbum)] = []
        var owner: [UUID: String] = [:]
        for (name, songs) in groups {
            let artists = Set(songs.map { $0.artist }.filter { !$0.isEmpty })
            let artist = artists.count == 1 ? (artists.first ?? "") : (artists.isEmpty ? "" : "Various artists")
            let order = artist.isEmpty ? name : artist
            let first = String(Self.fold(order).prefix(1)).uppercased()
            let isLetter = first.count == 1 && first >= "A" && first <= "Z"
            var words: [String] = [name]
            words.append(contentsOf: artists)
            words.append(contentsOf: songs.map { $0.title })
            list.append((order: order, album: PartyAlbum(id: name, artist: artist, tracks: songs,
                                                         letter: isLetter ? first : "#",
                                                         search: Self.fold(words.joined(separator: "\n")))))
            for t in songs { owner[t.id] = name }
        }
        list.sort { a, b in
            let byArtist = a.order.localizedStandardCompare(b.order)
            if byArtist != .orderedSame { return byArtist == .orderedAscending }
            return a.album.title.localizedStandardCompare(b.album.title) == .orderedAscending
        }
        albums = list.map { $0.album }
        grouping += 1
        albumOfTrack = owner
        if let open = openAlbum, groups[open] == nil { openAlbum = nil }
        search()
        songChanged()
    }

    private func search() {
        let words = Self.fold(query).split(separator: " ").map(String.init)
        shown = words.isEmpty ? albums : albums.filter { a in words.allSatisfy { a.search.contains($0) } }
    }

    func album(_ id: String) -> PartyAlbum? { albums.first(where: { $0.id == id }) }

    /// Keeps the player page on the album that is playing, unless someone is looking at another one.
    func songChanged() {
        let now = MusicPlayer.shared.nowPlaying.flatMap { albumOfTrack[$0.id] }
        if openAlbum != nil, openAlbum == playingAlbum, let now { openAlbum = now }
        if playingAlbum != now { playingAlbum = now }
    }

    private let memo = MusicViewMemo()
    private var grouping = 0         // goes up each time the albums are put together again

    /// The album's songs in track order, kept until the albums are put together again.
    func songs(of album: PartyAlbum) -> [MusicTrack] {
        memo.get("songs", key: "\(grouping)|\(album.id)") { AlbumOrder.sorted(album.tracks) }
    }

    func play(_ album: PartyAlbum) {
        MusicPlayer.shared.playList(songs(of: album).filter { !$0.missing }.map { $0.id })
        openAlbum = album.id
    }

    func shuffleAll() {
        let player = MusicPlayer.shared
        player.shuffle = true
        if let t = player.tracks.filter({ !$0.missing }).randomElement() { player.play(t.id) }
    }
}

// MARK: - Choosing the password

struct PartyStartView: View {
    let done: () -> Void
    @ViewState private var first = ""
    @ViewState private var second = ""

    private var ready: Bool { first.count >= PartyMode.shortestPassword && first == second }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Party mode").font(.title2.weight(.semibold))
            Text("Your album covers fill the screen. People can pick albums and songs, pause, skip and change the volume, and nothing else. The password brings everything back.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Password for this party", text: $first)
            SecureField("The same password again", text: $second)
            Text(!second.isEmpty && first != second ? "The passwords don't match yet."
                 : "At least \(PartyMode.shortestPassword) characters. It isn't saved: you choose one each time.")
                .font(.footnote).foregroundStyle(.secondary)
            Text("The same password ends it. If you forget it, this Mac's own password or Touch ID works too.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { done() }.keyboardShortcut(.cancelAction)
                Button("Start the party") { begin() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 420)
    }

    private func begin() {
        let password = first
        done()
        // Once this sheet has slid away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { PartyMode.shared.start(password: password) }
    }
}

// MARK: - The party screen

struct PartyView: View {
    @ObservedObject var party: PartyMode
    @ObservedObject var player: MusicPlayer
    let topGap: CGFloat

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 0) {
                ZStack {
                    // The wall stays behind the player page, so it is where you left it when you go back.
                    PartyWall(party: party)
                        .opacity(party.openAlbum == nil ? 1 : 0)
                        .allowsHitTesting(party.openAlbum == nil)
                    if let id = party.openAlbum, let album = party.album(id) {
                        PartyAlbumPage(party: party, player: player, album: album)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                PartyBar(party: party, player: player)
            }
            .padding(.top, topGap)
            if party.askPassword { PartyUnlock(party: party) }
            if party.idle { PartyIdle(party: party, player: player) }
        }
        .ignoresSafeArea()
        .tint(player.chosenAccent)
        .onChange(of: player.nowPlaying?.id) { _ in party.songChanged() }
        .onChange(of: player.activePlaylistID) { _ in
            DispatchQueue.main.async { party.reload() }       // an alarm can switch to another playlist
        }
    }
}

/// Every album's cover, with a search box and an A to Z strip.
struct PartyWall: View {
    @ObservedObject var party: PartyMode

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Text("Pick an album").font(.title.weight(.bold))
                    Spacer()
                    TextField("Search albums, artists and songs", text: $party.query)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.large)
                        .frame(width: 320)
                    if !party.query.isEmpty { Button("Clear") { party.query = "" }.controlSize(.large) }
                }
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .padding(.bottom, 8)
                HStack(spacing: 2) {
                    ForEach(letters, id: \.self) { letter in
                        Button { jump(to: letter, proxy) } label: {
                            Text(letter).font(.title3.weight(.medium)).frame(minWidth: 26, minHeight: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 8)
                if party.shown.isEmpty {
                    Spacer()
                    Text("Nothing found.").font(.title2).foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 250), spacing: 20)], spacing: 24) {
                            ForEach(party.shown) { album in tile(album) }
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 12)
                    }
                }
            }
        }
    }

    private var letters: [String] { Array(Set(party.shown.map { $0.letter })).sorted() }

    private func jump(to letter: String, _ proxy: ScrollViewProxy) {
        guard let first = party.shown.first(where: { $0.letter == letter }) else { return }
        proxy.scrollTo(first.id, anchor: .top)
    }

    private func tile(_ album: PartyAlbum) -> some View {
        Button { party.play(album) } label: {
            VStack(alignment: .leading, spacing: 5) {
                MusicAlbumCover(urls: album.coverURLs)
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white, lineWidth: party.playingAlbum == album.id ? 4 : 0))
                Text(album.title).font(.headline).lineLimit(1)
                Text(album.artist.isEmpty ? " " : album.artist).foregroundStyle(.secondary).lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The player page: what is playing on the left, and the album's songs to choose from on the right.
struct PartyAlbumPage: View {
    @ObservedObject var party: PartyMode
    @ObservedObject var player: MusicPlayer
    let album: PartyAlbum

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Button { party.openAlbum = nil } label: {
                Label("All albums", systemImage: "chevron.left").font(.title3.weight(.medium)).padding(6)
            }
            .controlSize(.large)
            HStack(alignment: .top, spacing: 44) {
                playing
                songs
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(tint)
    }

    private var tint: some View {
        let color: Color = player.nowTint.map { Color(nsColor: $0) } ?? Color.gray
        return LinearGradient(colors: [color.opacity(0.45), Color.black], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var playing: some View {
        VStack(alignment: .leading, spacing: 14) {
            PartyNowCover(party: party, player: player)
                .frame(maxWidth: 520, maxHeight: 520)
            Text(player.nowPlaying?.title ?? "Nothing playing").font(.largeTitle.weight(.bold)).lineLimit(2)
            Text(player.nowPlaying?.artist ?? " ").font(.title2).foregroundStyle(.secondary).lineLimit(1)
            MusicSeekBar(player: player, clock: player.clock).frame(maxWidth: 520)
        }
        .frame(maxWidth: 520, alignment: .leading)
    }

    private var songs: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(album.title).font(.title.weight(.semibold)).lineLimit(2)
            if !album.artist.isEmpty { Text(album.artist).font(.title3).foregroundStyle(.secondary).lineLimit(1) }
            HStack(spacing: 12) {
                Button { party.play(album) } label: { Label("Play album", systemImage: "play.fill") }
                Button { player.enqueue(inOrder: party.songs(of: album).map { $0.id }) } label: { Label("Play it later", systemImage: "text.badge.plus") }
                if !player.queue.isEmpty { Text("\(player.queue.count) up next").foregroundStyle(.secondary) }
            }
            .controlSize(.large)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(party.songs(of: album)) { t in row(t) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ t: MusicTrack) -> some View {
        let now = player.nowPlaying?.id == t.id
        return HStack(spacing: 12) {
            Button { player.play(t.id) } label: {
                HStack(spacing: 12) {
                    Image(systemName: now ? "speaker.wave.2.fill" : "play.fill")
                        .foregroundStyle(now ? Color.white : Color.secondary)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t.title).font(.title3.weight(now ? .bold : .regular)).lineLimit(1)
                        if album.artist == "Various artists" {
                            Text(t.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { player.enqueue([t.id]) } label: { Image(systemName: "text.badge.plus").font(.title3) }
                .buttonStyle(.borderless)
                .help("Play it later")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(now ? 0.16 : 0.05)))
        .disabled(t.missing)
    }
}

/// The cover of the song that is playing, at its best size.
struct PartyNowCover: View {
    @ObservedObject var party: PartyMode
    @ObservedObject var player: MusicPlayer

    var body: some View {
        if let image = player.nowArtwork {
            Image(nsImage: image).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            MusicAlbumCover(urls: party.playingAlbum.flatMap { party.album($0) }?.coverURLs ?? [])
        }
    }
}

/// The controls along the bottom, on every page.
struct PartyBar: View {
    @ObservedObject var party: PartyMode
    @ObservedObject var player: MusicPlayer

    var body: some View {
        HStack(spacing: 22) {
            Button { if let id = party.playingAlbum { party.openAlbum = id } } label: { nowPlaying }
                .buttonStyle(.plain)
            controls
            volume
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.09))
    }

    private var nowPlaying: some View {
        HStack(spacing: 14) {
            PartyNowCover(party: party, player: player).frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 2) {
                Text(player.nowPlaying?.title ?? "Pick an album to start the music").font(.title3.weight(.semibold)).lineLimit(1)
                Text(player.errorText ?? player.nowPlaying?.artist ?? "").foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var controls: some View {
        HStack(spacing: 24) {
            Button { player.shuffle.toggle() } label: {
                Image(systemName: "shuffle").font(.title2).foregroundStyle(player.shuffle ? Color.white : Color.secondary)
            }
            .help(player.shuffle ? "Shuffle is on" : "Shuffle is off")
            Button { player.previous() } label: { Image(systemName: "backward.fill").font(.title) }
            Button { if player.nowPlaying == nil { party.shuffleAll() } else { player.togglePlay() } } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 54))
            }
            Button { player.next() } label: { Image(systemName: "forward.fill").font(.title) }
        }
        .buttonStyle(.plain)
    }

    private var volume: some View {
        HStack(spacing: 10) {
            Button { player.muted.toggle() } label: {
                Image(systemName: player.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.title3).frame(width: 28)
            }
            .buttonStyle(.plain)
            Slider(value: $player.volume, in: 0...1).frame(width: 170).disabled(player.muted)
            Button { party.problem = nil; party.askPassword = true } label: {
                Image(systemName: "lock.fill").font(.title3).foregroundStyle(.secondary).frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("End party mode")
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

struct PartyUnlock: View {
    @ObservedObject var party: PartyMode
    @ViewState private var password = ""
    @FocusState private var typing: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.7).onTapGesture { party.askPassword = false }
            VStack(spacing: 14) {
                Image(systemName: "lock.fill").font(.largeTitle)
                Text("End party mode").font(.title2.weight(.semibold))
                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($typing)
                    .onSubmit { attempt() }
                Text(party.problem ?? " ").foregroundStyle(.orange)
                HStack(spacing: 12) {
                    Button("Cancel") { party.askPassword = false }
                    Button("Unlock") { attempt() }.buttonStyle(.borderedProminent).disabled(password.isEmpty)
                }
                .controlSize(.large)
                Button("Forgot it? Use this Mac's password") { party.unlockWithMac() }
                    .buttonStyle(.link).font(.callout)
            }
            .padding(28)
            .frame(width: 380)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.16)))
        }
        .onAppear { DispatchQueue.main.async { typing = true } }
    }

    private func attempt() {
        party.unlock(password)
        password = ""
        typing = true
    }
}

/// The screensaver: covers that slowly change, with the song that is playing. Any movement ends it.
struct PartyIdle: View {
    @ObservedObject var party: PartyMode
    @ObservedObject var player: MusicPlayer
    @ViewState private var tiles: [PartyAlbum] = []
    private let timer = Timer.publish(every: 2.5, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            let side: CGFloat = max(160, geo.size.width / 8)
            let across = 8
            let down = max(1, Int((geo.size.height / side).rounded(.up)))
            ZStack(alignment: .bottomLeading) {
                Color.black
                VStack(spacing: 0) {
                    ForEach(0..<down, id: \.self) { y in
                        HStack(spacing: 0) {
                            ForEach(0..<across, id: \.self) { x in
                                tile(y * across + x).frame(width: side, height: side)
                            }
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                .clipped()
                LinearGradient(colors: [Color.clear, Color.black.opacity(0.9)], startPoint: .center, endPoint: .bottom)
                nowPlaying.padding(48)
            }
            .onAppear { fill(across * down) }
            .onReceive(timer) { _ in change() }
        }
    }

    private func tile(_ i: Int) -> some View {
        ZStack {
            if tiles.indices.contains(i) {
                MusicAlbumCover(urls: tiles[i].coverURLs).id(tiles[i].id).transition(.opacity)
            }
        }
    }

    private var nowPlaying: some View {
        HStack(alignment: .bottom, spacing: 28) {
            PartyNowCover(party: party, player: player).frame(width: 240, height: 240)
            VStack(alignment: .leading, spacing: 6) {
                Text(player.nowPlaying?.title ?? "Pick an album").font(.system(size: 52, weight: .bold)).lineLimit(2)
                Text(player.nowPlaying?.artist ?? "").font(.system(size: 30)).foregroundStyle(.secondary).lineLimit(1)
                Text("Move the mouse to choose music").font(.title3).foregroundStyle(.secondary).padding(.top, 10)
            }
        }
    }

    private func fill(_ count: Int) {
        guard !party.albums.isEmpty else { return }
        var pool = Array(party.albums.shuffled().prefix(count))
        while pool.count < count, let more = party.albums.randomElement() { pool.append(more) }
        tiles = pool
    }

    private func change() {
        guard !tiles.isEmpty, let album = party.albums.randomElement() else { return }
        withAnimation(.easeInOut(duration: 1.6)) { tiles[Int.random(in: tiles.indices)] = album }
    }
}
