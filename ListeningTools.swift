import SwiftUI
import AVFoundation

/// Take a snapshot before doing file I/O. The report never edits a tag or downloads a remote album.
struct SongProbe: Sendable {
    var row: ListeningItem
    let url: URL?
    let revision: String?
}

private actor ListeningScan {
    static let shared = ListeningScan()
    private struct Fact {
        var seconds: Double
        var codec: String
    }
    private var facts = [String:Fact]()

    private func inspect(_ probe: SongProbe, statistics: Bool) -> ListeningItem {
        var item = probe.row
        guard let url = probe.url else { return item }
        var key = probe.revision
        if key == nil {
            guard let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = info.fileSize else { item.seconds = 0; return item }
            item.bytes = Int64(size)
            item.date = info.contentModificationDate
            if let day = info.contentModificationDate { key = "\(size)|\(day.timeIntervalSince1970)|\(url.path)" }
        }
        if let key, let saved = facts[key] {
            item.seconds = saved.seconds
            item.format = saved.codec
            return item
        }
        guard !item.measured || (statistics && item.quality == "Unknown") else { return item }
        if let file = try? AVAudioFile(forReading: url) {
            let seconds = Double(file.length) / file.processingFormat.sampleRate
            if seconds.isFinite && seconds > 0 { item.seconds = seconds }
            switch file.fileFormat.streamDescription.pointee.mFormatID {
            case kAudioFormatAppleLossless: item.format = "ALAC"
            case kAudioFormatFLAC: item.format = "FLAC"
            case kAudioFormatLinearPCM: item.format = "PCM"
            case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: item.format = "AAC"
            case kAudioFormatMPEGLayer3: item.format = "MP3"
            default: break
            }
            if let key, item.measured { facts[key] = Fact(seconds: item.seconds, codec: item.format) }
        }
        return item
    }

    func read(_ probes: [SongProbe], statistics: Bool, minutes: Int,
              progress: @MainActor @Sendable (Int,Int) -> Void) async -> [ListeningItem] {
        var rows = [ListeningItem](), fitting = 0.0
        let target = Double(minutes * 60)
        let order = statistics ? probes : probes.shuffled()
        for (i, probe) in order.enumerated() {
            if Task.isCancelled { break }
            let item = autoreleasepool { inspect(probe, statistics: statistics) }
            rows.append(item)
            if item.measured && item.seconds <= target { fitting += item.seconds }
            // A random pool keeps a short mix quick even on a cold, 50,000-track USB library.
            if !statistics && rows.count >= 600 && fitting >= target * 4 { break }
            if i % 100 == 0 { await progress(i, probes.count) }
        }
        return rows
    }
}

struct ListeningTools: View {
    let tool: LibraryTool
    @ViewState private var showingRewind = false
    #if os(macOS)
    @ObservedObject var player: MusicPlayer
    let selected: Set<UUID>
    #else
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var stage: Stage
    @EnvironmentObject private var link: MacLink
    @EnvironmentObject private var keeper: Keeper
    @ViewState private var source: MusicRoot?
    #endif
    @Environment(\.dismiss) private var dismiss
    @ViewState private var preset = 60
    @ViewState private var custom = "90"
    @ViewState private var name = ""
    @ViewState private var request = 0
    @ViewState private var progress = ""
    @ViewState private var message = ""
    @ViewState private var report: ListeningReport?
    @ViewState private var mix: [ListeningItem] = []
    @ViewState private var built = 0
    @ViewState private var saved = false
    @ViewState private var customName = false
    private var minutes: Int { preset == 0 ? (Int(custom) ?? 0) : preset }
    private var scope: String {
        #if os(macOS)
        return selected.isEmpty ? (tool == .statistics ? "Library · all playlists" : "Open playlist") : "Selected music"
        #else
        return stage.picks.albums.isEmpty ? "Library" : "Selected albums"
        #endif
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text(tool.rawValue).font(.headline)
                    Text(scope).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if tool == .statistics {
                Picker("Report", selection: $showingRewind) {
                    Text("Overview").tag(false)
                    Text("Rewind").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
            }
            Divider()
            if showingRewind {
                #if os(macOS)
                RewindView(player: player, selected: selected)
                #else
                RewindView()
                #endif
            } else if !progress.isEmpty {
                Spacer()
                ProgressView()
                Text(progress).monospacedDigit()
                Button("Cancel") { dismiss() }
                Spacer()
            } else if tool == .timed {
                controls
                if built == minutes && !mix.isEmpty { preview } else { Spacer() }
            } else if let report {
                statistics(report)
            } else { Spacer() }
            if !showingRewind && !message.isEmpty { Text(message).foregroundStyle(.secondary).font(.callout) }
        }
        .padding()
        #if os(macOS)
        .frame(width: 560, height: 590)
        #endif
        .task(id: "\(request)-\(showingRewind)") {
            if !showingRewind && ((tool == .statistics && report == nil) || request > 0) { await build() }
        }
        .onChange(of: minutes) { _ in mix = []; message = ""; saved = false; customName = false }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Minutes", selection: $preset) {
                Text("30m").tag(30)
                Text("1h").tag(60)
                Text("2h").tag(120)
                Text("3h").tag(180)
                Text("Custom").tag(0)
            }.pickerStyle(.segmented).labelsHidden()
            if preset == 0 {
                HStack {
                    Text("Minutes (1–1440)")
                    TextField("90", text: $custom).textFieldStyle(.roundedBorder).frame(width: 90)
                    #if os(iOS)
                        .keyboardType(.numberPad)
                    #endif
                }
            }
            Text("Whole tracks up to the time you choose. Playback stops after the last song. Speed and crossfade can change the elapsed time.")
                .font(.caption).foregroundStyle(.secondary)
            Button(mix.isEmpty ? "Build playlist" : "Shuffle again") { request += 1 }
                .disabled(!(1...1440).contains(minutes))
        }
    }

    private var preview: some View {
        VStack(spacing: 10) {
            HStack {
                Text(ListeningItem.count(mix.count, "track")).font(.headline)
                Spacer()
                Text(ListeningItem.time(mix.reduce(0) { $0 + $1.seconds })).monospacedDigit()
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(mix) { item in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(item.title).lineLimit(1)
                                Text(item.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(ListeningItem.time(item.seconds)).font(.caption.monospacedDigit())
                        }
                    }
                }
            }.frame(maxHeight: .infinity)
            TextField("Playlist name", text: $name).textFieldStyle(.roundedBorder)
                .onChange(of: name) { _ in saved = false; customName = name != "\(built) minute mix" }
            HStack {
                Button(saved ? "Saved" : "Save playlist") { use(play: false) }
                    .disabled(saved || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                #if os(iOS)
                Button(link.onMac ? "Play on Mac" : "Play on iPhone") { use(play: true) }.buttonStyle(.borderedProminent)
                #else
                Button("Play now") { use(play: true) }.buttonStyle(.borderedProminent)
                #endif
            }
            Text("Play replaces the current queue. Saving keeps your music files in place.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func line(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer()
            Text(value).monospacedDigit().multilineTextAlignment(.trailing).foregroundStyle(.secondary)
        }
    }
    private func breakdown(_ title: String, _ values: [String:ListeningReport.Storage]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            Text(title).font(.headline)
            ForEach(values.keys.sorted(), id: \.self) { key in
                if let entry = values[key] {
                    line(key, "\(entry.tracks.formatted()) · " + ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .decimal))
                }
            }
        }
    }
    private func ranking(_ title: String, _ values: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(title).font(.headline)
            if values.isEmpty { Text("No recorded plays").foregroundStyle(.secondary) }
            ForEach(values.indices, id: \.self) { i in Text(values[i]) }
        }
    }
    private func statistics(_ r: ListeningReport) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    line("Albums", r.albums.formatted())
                    line("Artists", r.artists.formatted())
                    line("Tracks", r.tracks.formatted())
                    line("Playing time", ListeningItem.time(r.seconds))
                    line("Played at least once", String(format: "%.1f%%", r.percentage) + " · " + r.heard.formatted())
                    if r.missingLength + r.missingSize > 0 {
                        Text("Unavailable measurements omitted. Missing lengths \(r.missingLength), missing sizes \(r.missingSize).").font(.caption)
                    }
                }
                breakdown("Audio quality", r.quality)
                breakdown("Storage by format", r.formats)
                if let long = r.last { line("Longest", long.title + " · " + ListeningItem.time(long.seconds)) }
                if let short = r.first { line("Shortest", short.title + " · " + ListeningItem.time(short.seconds)) }
                ranking("Most played artists", r.topArtists)
                ranking("Most played albums", r.topAlbums)
                yearSection(r)
            }.padding(.trailing, 8)
        }
    }

    private func yearSection(_ r: ListeningReport) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            Text("Albums by file year").font(.headline)
            Text("Goes by the oldest file in each album. Changing a song’s tags or cover changes its date.").font(.caption)
            ForEach(r.years.keys.sorted(by: >), id: \.self) { year in line(String(year), String(r.years[year] ?? 0)) }
        }
    }

    @MainActor private func build() async {
        let limit = minutes, stats = tool == .statistics
        progress = "Preparing music…"
        message = ""
        saved = false
        mix = []
        #if os(macOS)
        let probes = player.listeningSnapshot(selected, all: stats && selected.isEmpty)
        #else
        guard let root = library.root else { progress = ""; message = "Open a music folder first."; return }
        source = root
        let albums = stage.picks.albums.isEmpty ? library.shelf.albums : stage.picks.albums
        let tags = library.titles?.byPath, counts = library.plays.counts
        let offline = !stats && root.mac && !link.ready && !link.onMac
        let available = keeper.here
        let probes = await Task.detached(priority: .userInitiated) {
            albums.flatMap { album in
                album.songs.compactMap { track -> SongProbe? in
                    if offline && !available.contains(track.path) { return nil }
                    let path = track.path
                    let item = ListeningItem(id: path, title: root.names[path]?.title ?? track.title,
                        artist: tags?[path]?.artist ?? track.artist, albumID: album.id, album: album.title,
                        plays: counts[path] ?? 0, date: Date(timeIntervalSince1970: track.modified),
                        seconds: root.lengths[path] ?? 0, bytes: track.bytes, format: track.format)
                    return SongProbe(row: item, url: root.mac ? nil : root.file(track), revision: root.key + "|" + track.revision)
                }
            }
        }.value
        #endif
        guard !Task.isCancelled else { return }
        let rows = await ListeningScan.shared.read(probes, statistics: stats, minutes: limit) { n, total in
            progress = "Reading tracks · \(n.formatted()) of \(total.formatted())"
        }
        guard !Task.isCancelled else { return }
        if rows.isEmpty { message = "No tracks available in this selection." }
        else if stats {
            report = await Task.detached(priority: .userInitiated) { ListeningReport(rows) }.value
        } else {
            let result = await Task.detached(priority: .userInitiated) { TimedMix.make(rows, minutes: limit) }.value
            guard !Task.isCancelled else { return }
            built = limit
            mix = result
            if !customName { name = "\(limit) minute mix" }
            if mix.isEmpty { message = "No tracks with a known length fit. Try a longer duration." }
        }
        progress = ""
    }

    @MainActor private func use(play: Bool) {
        guard !mix.isEmpty, built == minutes else { return }
        message = "The library changed. Build the playlist again."
        #if os(macOS)
        let ids = mix.compactMap { UUID(uuidString: $0.id) }
        let available = Set(player.tracks.filter { !$0.missing && !$0.temporary }.map(\.id))
        guard !player.libraryHidden, !player.privacyMasked, ids.count == mix.count, Set(ids).isSubset(of: available) else { return }
        if play { player.playTimed(ids); dismiss(); return }
        guard player.newPlaylist(named: name, songs: ids, timed: true) != nil else {
            message = "Unlock the library to save a playlist."; return
        }
        #else
        guard let root = library.root, root === source else { return }
        let songs = mix.compactMap { library.catalogue.byPath[$0.id] }
        guard songs.count == mix.count else { return }
        if play {
            if link.onMac && (!link.ready || songs.count > Remote.mostSongs) {
                message = "Connect the Mac and keep the remote playlist to 500 songs or fewer."
                return
            }
            player.play(songs, root: root, stamp: library.date, timed: true)
            dismiss()
            return
        }
        library.addList(name, songs: songs, timed: true)
        #endif
        saved = true
        message = "Saved “\(name)”."
    }
}
