import SwiftUI

private typealias MixState<Value> = SwiftUI.State<Value>

private struct SmartSource: Sendable {
    var song: SmartTrack
    let locate: @Sendable () -> URL?
    var revision: String?
}

/// Opens files only for the songs the library can't decide on by itself, and never fetches one from the Mac.
private enum SmartReader {
    static func evaluate(_ sources: [SmartSource], mix: SmartMix,
                         progress: @escaping @MainActor @Sendable (Int,Int) -> Void) async -> SmartResults? {
        let kinds = mix.kinds, now = Date()
        let lengths = kinds.contains(.long) || kinds.contains(.short)
        let formats = kinds.contains(.lossless) || kinds.contains(.lossy)
        let years = kinds.contains(.year)
        let early = SmartResults(sources.map(\.song), mix: mix, now: now)
        guard lengths || formats || years, !early.unresolved.isEmpty else { return early }
        let open = sources.filter { early.unresolved.contains($0.song.id) }
        func probes(_ list: [SmartSource]) -> [SongProbe] {
            list.compactMap { source in
                guard let url = source.locate() else { return nil }
                let t = source.song
                return SongProbe(row: ListeningItem(id: t.id, title: t.title, artist: t.artist, albumID: t.albumID, album: t.album,
                    plays: t.plays, date: nil, seconds: t.seconds, bytes: 0, format: t.codec), url: url, revision: source.revision)
            }
        }
        // The same quick reader as Statistics, which remembers what it has read.
        var facts = [String:ListeningItem](), dates = [String:Int]()
        let unknown = open.filter { (lengths && !($0.song.seconds.isFinite && $0.song.seconds > 0)) || (formats && $0.song.lossless == nil) }
        if !unknown.isEmpty {
            for row in await ListeningScan.shared.read(probes(unknown), statistics: true, minutes: 0, progress: progress) { facts[row.id] = row }
        }
        guard !Task.isCancelled else { return nil }
        if years { dates = await ListeningScan.shared.years(probes(open), progress: progress) }
        guard !Task.isCancelled else { return nil }
        let songs = sources.map { source -> SmartTrack in
            var t = source.song
            if let row = facts[t.id] {
                if row.measured { t.seconds = row.seconds }
                t.codec = row.format
            }
            t.year = dates[t.id]
            return t
        }
        return SmartResults(songs, mix: mix, now: now)
    }
}

struct SmartPlaylistPage: View {
    #if os(macOS)
    @ObservedObject var player: MusicPlayer
    private var extras: ListeningExtras { player.listeningExtras }
    private var visible: Bool { !player.libraryHidden && !player.privacyMasked }
    private var editable: Bool { player.canEditListeningExtras }
    private var accent: Color { .accentColor }
    #else
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var link: MacLink
    @EnvironmentObject private var look: Look
    private var accent: Color { look.accent }
    @MixState private var libraryKey: String?
    @MixState private var source: MusicRoot?
    private var extras: ListeningExtras { library.listeningExtras }
    private var visible: Bool { library.root != nil && (libraryKey == nil || libraryKey == library.root?.key) }
    private var editable: Bool { visible }
    #endif
    @Environment(\.dismiss) private var dismiss
    private enum Page { case lists, edit, results }
    @MixState private var page: Page = .lists
    @MixState private var draft = SmartMix(name: "", rules: [SmartRule(.never)])
    @MixState private var examples = SmartMix.examples
    @MixState private var result: SmartResults?
    @MixState private var request = 0
    @MixState private var message = ""
    @MixState private var progress = ""
    @MixState private var deletion: SmartMix?
    @MixState private var preview = false
    private var saved: Bool { extras.lists.contains { $0.id == draft.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if page != .lists && visible {
                    Button { back() } label: { Image(systemName: "chevron.left") }.accessibilityLabel("Back")
                }
                Text("Smart Playlists").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if !visible {
                Text("Open the music library again to use Smart Playlists.")
                Spacer()
            } else {
                if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.orange) }
                switch page {
                case .lists: lists
                case .edit: editor
                case .results: matches
                }
            }
        }
        .padding(16)
        #if os(macOS)
        .frame(width: 570, height: 590)
        #else
        .tint(accent)
        .onAppear { libraryKey = library.root?.key }
        #endif
        .task(id: request) { if page == .results && visible { await load() } }
        .alert("Delete Smart Playlist?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), presenting: deletion) { list in
            Button("Delete", role: .destructive) {
                var value = extras
                value.lists.removeAll { $0.id == list.id }
                if store(value) { page = .lists }
            }
            Button("Cancel", role: .cancel) {}
        } message: { list in Text("Remove “" + list.name + "” and its rules? Your music stays in place.") }
    }

    private func back() {
        request += 1
        message = ""
        result = nil
        page = page == .results && preview ? .edit : .lists
    }

    private var lists: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { edit(SmartMix(name: "", rules: [SmartRule(.never)])) } label: {
                Label("New Smart Playlist", systemImage: "plus")
            }.buttonStyle(.borderedProminent).disabled(!editable)
            Text("Matches update each time you open a list. Playing it replaces Up Next with the current matches.")
                .font(.callout).foregroundStyle(.secondary)
            if !editable { Text("Unlock the library to change saved rules.").font(.caption) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !extras.lists.isEmpty {
                        Text("Saved").font(.headline)
                        ForEach(extras.lists) { mix in listRow(mix, saved: true) }
                    }
                    Text("Start with a preset").font(.headline)
                    ForEach(examples) { mix in listRow(mix, saved: false) }
                }
            }
        }
    }

    private func listRow(_ mix: SmartMix, saved: Bool) -> some View {
        HStack {
            Button {
                if saved { show(mix, preview: false) }
                else { edit(SmartMix(name: mix.name, all: mix.all, rules: mix.rules)) }
            } label: {
                HStack {
                    Image(systemName: saved ? "music.note.list" : "wand.and.stars").foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(mix.name).font(.body.weight(.medium)).lineLimit(2)
                        Text(mix.summary).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }.padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.plain).multilineTextAlignment(.leading)
            if saved {
                Menu {
                    Button("Edit rules") { edit(mix) }
                    Button("Delete…", role: .destructive) { deletion = mix }
                } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 28, minHeight: 36) }
                .fixedSize().disabled(!editable).accessibilityLabel("Playlist options")
            }
        }
    }

    private func edit(_ mix: SmartMix) {
        request += 1
        draft = mix
        message = ""
        page = .edit
        result = nil
    }
    private func ruleBinding(_ rule: SmartRule) -> Binding<SmartRule> {
        Binding(get: { draft.rules.first { $0.id == rule.id } ?? rule }, set: { replacement in
            if let index = draft.rules.firstIndex(where: { $0.id == rule.id }) {
                draft.rules[index] = replacement
            }
        })
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Playlist name", text: $draft.name).textFieldStyle(.roundedBorder)
            Picker("Match", selection: $draft.all) {
                Text("All rules").tag(true)
                Text("Any rule").tag(false)
            }.pickerStyle(.segmented)
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    ForEach(draft.rules) { rule in
                        SmartRuleRow(rule: ruleBinding(rule), removable: draft.rules.count > 1) {
                            draft.rules.removeAll { $0.id == rule.id }
                        }
                        Divider()
                    }
                    Button { draft.rules.append(SmartRule(.artist)) } label: { Label("Add rule",systemImage:"plus") }
                    Text("Album plays add up the plays of all tracks on the album. The ‘not played’ rule includes tracks you have never played.").font(.caption).foregroundStyle(.secondary)
                    if draft.kinds.contains(.year) {
                        Text("A release year rule reads your songs’ tags, so it can take a moment.").font(.caption).foregroundStyle(.secondary)
                    }
                    if !draft.rules.allSatisfy(\.valid) {
                        Text("Enter text or a positive whole number. Stars run from 1 to 5. Use four-digit years in ascending order.").font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            HStack {
                Button("Preview") { show(draft, preview: true) }.disabled(!draft.valid)
                Spacer()
                Button(saved ? "Save changes" : "Save playlist") { save() }
                    .buttonStyle(.borderedProminent).disabled(!editable || !draft.valid)
            }
        }
    }
    private func store(_ value: ListeningExtras) -> Bool {
        #if os(macOS)
        let ok = player.storeExtras(value)
        #else
        guard let key = libraryKey else { return false }
        let ok = library.storeExtras(value, key: key)
        #endif
        message = ok ? "" : "Couldn’t save. Check that this library is open and unlocked."
        return ok
    }
    private func save() {
        guard draft.valid else { return }
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if extras.lists.contains(where: { $0.id != draft.id && $0.name.localizedCaseInsensitiveCompare(draft.name) == .orderedSame }) {
            message = "Choose a different playlist name."
            return
        }
        var value = extras
        value.save(draft)
        if store(value) { show(draft, preview: false) }
    }
    private func show(_ mix: SmartMix, preview: Bool) {
        self.preview = preview
        draft = mix
        result = nil
        message = ""
        progress = "Finding matches…"
        page = .results
        request += 1
    }
    private var matches: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(draft.name).font(.title3.bold()).lineLimit(2)
                Spacer()
                Button("Edit") { edit(draft) }.disabled(!editable)
                Button { show(draft, preview: preview) } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh playlist").disabled(result == nil)
            }
            Text(draft.summary).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            if let result {
                Text(ListeningItem.count(result.tracks.count, "matching track")).font(.subheadline)
                if result.unavailable > 0 {
                    Text("Missing details for " + ListeningItem.count(result.unavailable, "track") + ". A length, format or year may need the file to be on this device.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !result.tracks.isEmpty {
                    HStack {
                        Button { play(result.tracks) } label: { Label("Play",systemImage:"play.fill") }.buttonStyle(.borderedProminent)
                        Button { play(result.tracks.shuffled()) } label: { Label("Shuffle",systemImage:"shuffle") }
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(result.tracks) { t in
                                Button { playFrom(t) } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(t.title).lineLimit(1)
                                            Text([t.artist,t.album].filter { !$0.isEmpty }.joined(separator: " · "))
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        if t.seconds > 0 { Text(ListeningItem.time(t.seconds)).font(.caption.monospacedDigit()) }
                                    }.padding(.vertical, 8).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                Divider()
                            }
                        }
                    }
                } else { Text("Try editing the rules.").foregroundStyle(.secondary); Spacer() }
            } else {
                Spacer()
                ProgressView(progress).frame(maxWidth: .infinity)
                Spacer()
            }
        }
    }
    private func playFrom(_ t: SmartTrack) {
        guard let tracks = result?.tracks, let first = tracks.firstIndex(where: { $0.id == t.id }) else { return }
        play(Array(tracks[first...]))
    }
    @MainActor private func play(_ tracks: [SmartTrack]) {
        #if os(macOS)
        guard player.playSmart(tracks.map(\.id)) else {
            message = "The playlist changed or the first song is unavailable. Try refreshing."
            return
        }
        #else
        guard let root = library.root, root === source else {
            message = "The library changed. Please refresh."
            return
        }
        let songs = tracks.compactMap { library.catalogue.byPath[$0.id] }
        guard songs.count == tracks.count else { message = "Please refresh the list."; return }
        if link.onMac && (!link.ready || songs.count > Remote.mostSongs) {
            message = "Connect to your Mac and select up to 500 songs, or switch playback to iPhone."
            return
        }
        player.play(songs, root: root, stamp: library.date, timed: true)
        #endif
        dismiss()
    }
    @MainActor private func load() async {
        let ticket = request
        let mix = draft
        #if os(macOS)
        let songs = player.smartLibrary()
        let inputs = await Task.detached(priority: .userInitiated) {
            songs.map { song -> SmartSource in
                let path = song.id
                return SmartSource(song: song, locate: { URL(fileURLWithPath: path) }, revision: nil)
            }
        }.value
        #else
        guard let root = library.root else { return }
        source = root
        let albums = library.shelf.albums, tags = library.titles?.byPath, marks = MarkedSongs(library.listeningExtras)
        let plays = library.plays, favourites = library.favourites
        let inputs = await Task.detached(priority: .userInitiated) {
            albums.flatMap { album -> [SmartSource] in
                album.songs.map { t in
                    let path = t.path
                    let tag = tags?[path]
                    var row = SmartTrack(id: path, title: root.names[path]?.title ?? t.title,
                        artist: tag?.artist ?? t.artist, album: album.title, albumID: album.id)
                    row.genre = tag?.genre ?? ""
                    row.plays = plays.counts[path] ?? 0
                    row.last = plays.last?[path]
                    row.added = Date(timeIntervalSince1970: t.modified)
                    row.favourite = favourites.contains(path)
                    row.bookmarked = marks.has(path)
                    row.seconds = root.lengths[path] ?? 0
                    row.codec = t.format
                    return SmartSource(song: row, locate: { root.readable(t) }, revision: t.revision)
                }
            }
        }.value
        #endif
        guard !Task.isCancelled, request == ticket else { return }
        let found = await SmartReader.evaluate(inputs, mix: mix) { current, total in
            if request == ticket { progress = "Checking " + current.formatted() + " of " + total.formatted() }
        }
        guard !Task.isCancelled, request == ticket, visible else { return }
        result = found
    }
}

private struct SmartRuleRow: View {
    @Binding var rule: SmartRule
    let removable: Bool
    let remove: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Rule", selection: Binding(get: { rule.kind }, set: { kind in
                    var next = SmartRule(kind)
                    next.id = rule.id
                    rule = next
                })) {
                    ForEach(SmartRule.Kind.available, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                }.labelsHidden().pickerStyle(.menu)
                Spacer()
                if removable {
                    Button(action: remove) { Image(systemName: "minus.circle").foregroundStyle(.red) }
                        .accessibilityLabel("Remove rule")
                }
            }
            if rule.kind.text {
                TextField("Contains", text: $rule.value).textFieldStyle(.roundedBorder)
            } else if rule.kind.numeric {
                HStack {
                    number("Value", $rule.value)
                    if rule.kind == .year { Text("to"); number("End year", $rule.end) }
                }
            }
        }
    }
    private func number(_ label: String, _ value: Binding<String>) -> some View {
        TextField(label, text: value).textFieldStyle(.roundedBorder)
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
    }
}
