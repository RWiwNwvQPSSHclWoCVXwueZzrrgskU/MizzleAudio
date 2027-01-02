import SwiftUI

/// Somewhere in the Library to open from the Player.
enum LibraryPlace: Equatable { case artist(String), album(String) }

enum ArtistName {
    /// "Ja Rule feat. Ashanti" is Ja Rule, so guests don't each get an entry of their own. The iPhone does the same.
    static func main(_ name: String) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = "(?i)\\s*[(\\[]?\\b(?:feat\\.?|ft\\.|featuring)\\s.*$"
        guard let range = clean.range(of: pattern, options: .regularExpression),
              range.lowerBound > clean.startIndex else { return clean }
        return String(clean[..<range.lowerBound])
    }

    /// The same for every spelling of one artist. Kept, because a big library asks for the same few thousand names each time.
    static func key(_ name: String) -> String {
        if let known = keys[name] { return known }
        let key = main(name).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        keys[name] = key
        return key
    }
    private static var keys: [String: String] = [:]
}

/// One artist on the artists page.
struct ArtistGroup: Identifiable {
    let id: String               // see ArtistName.key; "" for songs with no artist
    let name: String
    let albums: Int
    let songs: Int
    let covers: [URL]
    var title: String { id.isEmpty ? "Unknown artist" : name }

    static func all(in tracks: [MusicTrack]) -> [ArtistGroup] {
        let sorted = Dictionary(grouping: tracks) { ArtistName.key($0.artist) }.map { key, songs -> ArtistGroup in
            var spellings: [String: Int] = [:]
            var albums = Set<String>()
            for song in songs {
                spellings[song.artist, default: 0] += 1
                albums.insert(song.album.lowercased())
            }
            // The spelling used most often wins. A name with a guest in it gives way to the plain one.
            let name = spellings.max { a, b in a.value == b.value ? a.key > b.key : a.value < b.value }?.key ?? key
            return ArtistGroup(id: key, name: ArtistName.main(name), albums: albums.count, songs: songs.count,
                               covers: songs.prefix(3).map(\.url))
        }
        return sorted.sorted { a, b in
            if a.id.isEmpty != b.id.isEmpty { return b.id.isEmpty }      // Unknown artist goes last
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

/// When each song's file was last changed, for the newest albums. Looked up in the background, and only when asked for.
final class FileDates: ObservableObject {
    static let shared = FileDates()
    @Published private(set) var version = 0
    @Published private(set) var working = false
    private var dates: [String: Date] = [:]

    func date(_ path: String) -> Date { dates[path] ?? .distantPast }

    func look(at paths: [String]) {
        guard !working else { return }
        let new = paths.filter { dates[$0] == nil }
        guard !new.isEmpty else { return }
        working = true
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [String: Date] = [:]
            for path in new {
                let info = try? FileManager.default.attributesOfItem(atPath: path)
                found[path] = info?[.modificationDate] as? Date ?? .distantPast      // a file that's away isn't asked for again
            }
            let all = found
            DispatchQueue.main.async {
                self.dates.merge(all) { _, now in now }
                self.working = false
                self.version += 1
            }
        }
    }
}

/// The albums ticked on the album wall, in the order they were ticked. They stay ticked while other pages are looked at.
struct AlbumPicks {
    private(set) var order: [String] = []
    private var songs: [String: [UUID]] = [:]

    var isEmpty: Bool { order.isEmpty }
    var all: [UUID] { order.flatMap { songs[$0] ?? [] } }
    func has(_ id: String) -> Bool { songs[id] != nil }

    mutating func toggle(_ id: String, _ ids: @autoclosure () -> [UUID]) {
        if has(id) { drop(id) } else { add(id, ids()) }
    }
    mutating func add(_ id: String, _ ids: [UUID]) {
        if !has(id) { order.append(id) }
        songs[id] = ids
    }
    mutating func drop(_ id: String) {
        songs[id] = nil
        order.removeAll { $0 == id }
    }
}

/// How long is left, in words.
enum TimeLeft {
    static func text(_ seconds: Double) -> String {
        let minutes = Int((max(0, seconds.isFinite ? seconds : 0) / 60).rounded())
        if minutes < 1 { return "less than a minute left" }
        if minutes < 60 { return "\(minutes) min left" }
        return minutes % 60 == 0 ? "\(minutes / 60) hr left" : "\(minutes / 60) hr \(minutes % 60) min left"
    }
}

/// The artist or album on the Player. Clicking it opens that page in the Library.
struct PlayerLink: View {
    let text: String
    let font: Font
    let what: String
    let open: () -> Void
    @ViewState private var over = false

    init(_ text: String, font: Font, what: String, open: @escaping () -> Void) {
        self.text = text
        self.font = font
        self.what = what
        self.open = open
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                Text(text).font(font).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption2.weight(.bold)).opacity(over ? 1 : 0.5)
            }
            .foregroundStyle(over ? Color.primary : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over = $0 }
        .help(what)
        .accessibilityHint(what)
    }
}

/// Every artist, with a cover.
struct ArtistWall: View {
    let artists: [ArtistGroup]
    let letters: [LetterStop]
    @Binding var coverSize: Double
    let open: (ArtistGroup) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(artists.count == 1 ? "1 artist" : "\(artists.count.formatted()) artists").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "square.grid.3x3").foregroundStyle(.secondary)
                Slider(value: $coverSize, in: 80...280).frame(width: 140).help("Cover size")
                Image(systemName: "square.grid.2x2").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            Divider()
            CoverWall(letters: letters) {
                if artists.isEmpty {
                    Text("No artists to show.").foregroundStyle(.secondary).padding(30)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: CGFloat(coverSize), maximum: CGFloat(coverSize) * 1.3), spacing: 14)],
                              alignment: .leading, spacing: 16) {
                        ForEach(artists) { artist in tile(artist) }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func tile(_ artist: ArtistGroup) -> some View {
        Button { open(artist) } label: {
            VStack(alignment: .leading, spacing: 4) {
                MusicAlbumCover(urls: artist.covers)
                Text(artist.title).font(.callout.weight(.medium)).lineLimit(1)
                Text(artist.albums == 1 ? "1 album" : "\(artist.albums) albums").font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(artist.title) \u{00B7} \(artist.songs) song\(artist.songs == 1 ? "" : "s")")
    }
}

/// Long recordings that were stopped part way, the latest first.
struct UnfinishedList: View {
    @ObservedObject var player: MusicPlayer

    var body: some View {
        let items = player.unfinished()
        if items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "play.circle").font(.largeTitle).foregroundStyle(.secondary)
                Text("Nothing left unfinished").font(.headline)
                Text("Mixes and other recordings over 20 minutes appear here when you stop part way through.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(items) { item in row(item) }
        }
    }

    private func row(_ item: UnfinishedSong) -> some View {
        let now = player.nowPlaying?.id == item.track.id
        return HStack(spacing: 12) {
            MusicAlbumCover(urls: [item.track.url]).frame(width: 54, height: 54)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.track.title).lineLimit(1)
                if !item.track.artist.isEmpty {
                    Text(item.track.artist).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                ProgressView(value: min(item.position, item.track.duration), total: item.track.duration)
            }
            Text(now ? "Open in the Player" : TimeLeft.text(item.track.duration - item.position))
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary).frame(width: 130, alignment: .trailing)
            Button { player.playFromRow(item.track.id) } label: {
                Image(systemName: now && player.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            .help(now && player.isPlaying ? "Pause" : "Carry on from here")
            Button { player.forgetPlace(item.track) } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .disabled(now)
                .help("Take it off this list. It starts from the beginning next time.")
        }
        .padding(.vertical, 3)
    }
}

/// Above the album wall while albums are being ticked.
struct PickBar: View {
    @ObservedObject var player: MusicPlayer
    let picks: AlbumPicks
    let everyShownIsTicked: Bool
    let tickAll: () -> Void
    /// Called when something has been done with them, with what to say about it.
    let done: (String?) -> Void
    @ViewState private var naming = false
    @ViewState private var name = ""

    var body: some View {
        let songs = picks.all
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.mizzle)
            Text(picks.isEmpty ? "Click the albums you want" : Self.count(picks.order.count, songs.count)).font(.footnote).lineLimit(1)
            Button(everyShownIsTicked ? "Select none" : "Select all") { tickAll() }
            Spacer()
            Group {
                Button { player.playList(songs); done(nil) } label: { Label("Play", systemImage: "play.fill") }
                Button("Play next") { player.playNext(inOrder: songs); done("They play next") }
                Button("Add to queue") { player.enqueue(inOrder: songs); done("Added to the queue") }
                Menu("Add to playlist") {
                    Button("New playlist\u{2026}") { name = ""; naming = true }
                    Divider()
                    ForEach(player.playlists.filter { $0.id != player.activePlaylistID }) { list in
                        Button(list.name) {
                            if player.put(songs, inPlaylist: list.id) { done("Added to \(list.name)") }
                        }
                    }
                }
                .fixedSize()
                .disabled(player.libraryLocked)
            }
            .disabled(picks.isEmpty)
            Button("Done") { done(nil) }.keyboardShortcut(.cancelAction)
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.mizzle.opacity(0.08))
        .alert("New playlist", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Create") {
                if let made = player.newPlaylist(named: name, songs: songs) { done("Saved as \(made)") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The playlist you have open stays open.")
        }
    }

    static func count(_ albums: Int, _ songs: Int) -> String {
        "\(albums) album\(albums == 1 ? "" : "s") \u{00B7} \(songs.formatted()) song\(songs == 1 ? "" : "s")"
    }
}

struct UnfinishedSong: Identifiable {
    let track: MusicTrack
    let position: Double
    var id: UUID { track.id }

    /// Those worth going back to: long, properly started and not nearly over. The one heard last comes first.
    static func list(_ tracks: [MusicTrack], at positions: [String: Double], heard: (MusicTrack) -> Date?) -> [UnfinishedSong] {
        var seen = Set<String>()
        let found = tracks.compactMap { t -> (UnfinishedSong, Date)? in
            guard t.duration >= 1200, !t.temporary, !t.missing, let p = positions[t.url.path],
                  p >= 30, p < t.duration - 15, seen.insert(t.url.path).inserted else { return nil }
            return (UnfinishedSong(track: t, position: p), heard(t) ?? .distantPast)
        }
        return found.sorted { $0.1 > $1.1 }.map { $0.0 }
    }
}

/// The tick on a cover while albums are being chosen.
struct AlbumTick: View {
    let on: Bool
    var body: some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
            .font(.title2).foregroundStyle(on ? Color.mizzle : Color.white)
            .background(Color.black.opacity(0.45), in: Circle())
            .padding(6)
    }
}

/// Out of sight and out of reach, but still there, with its place kept.
struct Behind: ViewModifier {
    let hidden: Bool
    func body(content: Content) -> some View {
        content.opacity(hidden ? 0 : 1).allowsHitTesting(!hidden).accessibilityHidden(hidden)
    }
}

/// Keeps the Library in step with the view buttons, the open playlist and what the Player asks for.
struct LibraryFollows: ViewModifier {
    let view: Int
    let playlist: UUID?
    let place: LibraryPlace?
    let viewChanged: (Int) -> Void
    let playlistChanged: () -> Void
    let open: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: view) { mode in viewChanged(mode) }
            .onChange(of: playlist) { _ in playlistChanged() }
            .onChange(of: place) { _ in open() }
            .onAppear { open() }
    }
}
