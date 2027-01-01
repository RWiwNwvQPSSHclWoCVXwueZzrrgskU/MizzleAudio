import SwiftUI

// Keep the property wrapper accessible to command-line builds without SwiftUI macros.
private typealias RewindState<Value> = SwiftUI.State<Value>

struct RewindView: View {
    #if os(macOS)
    @ObservedObject var player: MusicPlayer
    let selected: Set<UUID>
    @AppStorage(MusicHistory.enabledKey) private var historyOn = false
    private var key: String { "mac" }
    private var accent: Color { .accentColor }
    #else
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var stage: Stage
    @EnvironmentObject private var look: Look
    private var key: String { library.root?.key ?? "" }
    private var accent: Color { look.accent }
    #endif
    @AppStorage(RewindRecorder.enabledKey) private var enabled = false
    @RewindState private var summary: RewindSummary?
    @RewindState private var year = Calendar(identifier: .gregorian).component(.year, from: Date())
    @RewindState private var refresh = 0
    @RewindState private var working = false
    @RewindState private var confirm = false
    @RewindState private var warning = ""

    private var years: [Int] {
        var list = Set(summary?.years.keys.map { $0 } ?? [])
        list.insert(Calendar(identifier: .gregorian).component(.year, from: Date()))
        return list.sorted(by: >)
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Mizzle Audio Rewind").font(.headline)
                Spacer()
                Picker("Year", selection: $year) {
                    ForEach(years, id: \.self) { y in Text(String(y)).tag(y) }
                }.pickerStyle(.menu).labelsHidden().fixedSize()
                Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(working).accessibilityLabel("Refresh Rewind")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if working { ProgressView("Reading play history…") }
                    if !warning.isEmpty { Text(warning).font(.callout).foregroundStyle(.orange) }
                    if let r = summary?.years[year] {
                        highlights(r)
                        bars(r)
                        favourites(r)
                        returns(r)
                    } else if !working {
                        HStack(spacing: 14) {
                            Image(systemName: "headphones").font(.largeTitle).foregroundStyle(accent)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("No listening recorded for " + String(year)).font(.headline)
                                Text("Choose another year or play some music with recording enabled.").font(.callout)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                            .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                    }
                    options
                }.padding(.trailing, 6)
            }
        }
        .task(id: "\(key)|\(refresh)") { await load() }
    }

    private func highlights(_ r: RewindYear) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("LISTENING TIME").font(.caption.bold()).foregroundStyle(.secondary)
            Text(r.seconds > 0 ? ListeningItem.time(r.seconds) : "Not measured")
                .font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
            Text([ListeningItem.count(r.plays, "play"), ListeningItem.count(r.tracks.count, "track"), ListeningItem.count(r.days.count, "day")].joined(separator: " · "))
                .font(.subheadline)
            if let day = r.busiest {
                Divider()
                Text("Most plays in a day").font(.caption).foregroundStyle(.secondary)
                Text(day.formatted(date: .abbreviated, time: .omitted) + " · " + ListeningItem.count(r.days[day] ?? 0, "play"))
                    .font(.headline)
            }
            if let start = r.longestStart {
                Text("Longest session").font(.caption).foregroundStyle(.secondary)
                Text(ListeningItem.time(r.longest) + " · " + start.formatted(date: .abbreviated, time: .shortened))
                    .font(.headline).monospacedDigit()
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding()
            .background(LinearGradient(colors: [accent.opacity(0.20), accent.opacity(0.05)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 14))
    }

    private func bars(_ r: RewindYear) -> some View {
        let peak = max(1, r.months.max() ?? 0)
        let names = ListeningItem.months()
        return VStack(alignment: .leading, spacing: 8) {
            Text("Monthly plays").font(.headline)
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(0..<12, id: \.self) { i in
                    let n = r.months[i]
                    VStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(n == 0 ? Color.secondary.opacity(0.25) : accent)
                            .frame(height: max(3, 76 * CGFloat(n) / CGFloat(peak)))
                        Text(String(names[i].prefix(1))).font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(names[i] + ", " + ListeningItem.count(n, "play"))
                }
            }
            DisclosureGroup("Monthly totals") {
                ForEach(0..<12, id: \.self) { i in
                    HStack { Text(names[i]); Spacer(); Text(r.months[i].formatted()).monospacedDigit() }
                }
            }.font(.caption)
        }
    }

    private func ranking(_ heading: String, _ items: [RewindYear.Rank]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !items.isEmpty {
                Divider()
                Text(heading).font(.headline)
                ForEach(items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.label).lineLimit(2)
                        Spacer()
                        Text(item.count.formatted()).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func favourites(_ r: RewindYear) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ranking("Top artists", RewindYear.top(r.artists))
            ranking("Top albums", RewindYear.top(r.albums))
            ranking("Top tracks", RewindYear.top(r.tracks))
        }
    }

    private func returns(_ r: RewindYear) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            DisclosureGroup("Artists first heard · " + r.discoveries.count.formatted()) {
                LazyVStack(alignment: .leading) {
                    ForEach(r.discoveries.indices, id: \.self) { i in Text(r.discoveries[i]) }
                }
            }
            DisclosureGroup("Albums rediscovered · " + r.rediscoveries.count.formatted()) {
                LazyVStack(alignment: .leading) {
                    ForEach(r.rediscoveries.indices, id: \.self) { i in Text(r.rediscoveries[i]) }
                }
            }
            Text("First heard means the first play in available history. Rediscovered means a return after at least 180 days without a recorded play.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("Listening history").font(.headline)
            #if os(macOS)
            Toggle("Keep a listening history", isOn: $historyOn)
            Toggle("Record Rewind on this Mac", isOn: $enabled).disabled(!historyOn)
            Text("Both switches must be on to record Rewind. Rankings also include available Mac history, up to 1,000 recent plays. Clear listening history in Options to remove both.")
                .font(.caption).foregroundStyle(.secondary)
            #else
            Toggle("Record Rewind on this iPhone", isOn: $enabled)
            Text("Annual records start when you turn this on. Earlier play counts have no complete dates. Listening on this iPhone is counted separately for each library.")
                .font(.caption).foregroundStyle(.secondary)
            #endif
            Text("Rewind stores dated plays, file paths and listening time in a local text file until cleared. Sessions include breaks up to five minutes, with paused time excluded. Only tracks still in this library count. Hours use measured playback only.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Clear Rewind history…", role: .destructive) { confirm = true }
                .disabled(working || key.isEmpty)
                .confirmationDialog("Clear all Rewind years for this library?", isPresented: $confirm) {
                    Button("Clear all years", role: .destructive) { clear() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This removes Rewind records. Regular history, play counts, music and playlists are kept.")
                }
        }
    }

    private func clear() {
        let target = key
        working = true
        Task { @MainActor in
            do {
                try await PlayLog.rewindLog.clear(target)
                summary = nil
                refresh += 1
            } catch {
                working = false
                warning = "Couldn’t clear Rewind. Please try again."
            }
        }
    }

    @MainActor private func load() async {
        guard !key.isEmpty else { return }
        working = true
        warning = ""
        defer { if !Task.isCancelled { working = false } }
        do {
            let saved = try await PlayLog.rewindLog.read(key)
            guard !Task.isCancelled else { return }
            #if os(macOS)
            guard !player.libraryHidden && !player.privacyMasked else { summary = nil; return }
            let earlier = player.history.map { RewindEntry(path: $0.path, start: $0.date, play: $0.id) }
            let probes = player.listeningSnapshot([], all: true)
            let picks = selected
            #else
            let earlier = [RewindEntry]()
            let albums = library.shelf.albums, tags = library.titles?.byPath
            let names = library.root?.names ?? [:]
            let picks = Set(stage.picks.songs.map(\.path))
            #endif
            let result = await Task.detached(priority: .userInitiated) { () -> RewindSummary in
                var catalogue = [String:RewindTrack]()
                var paths = Set<String>()
                #if os(macOS)
                for probe in probes {
                    guard let path = probe.url?.path else { continue }
                    let t = probe.row
                    catalogue[path] = RewindTrack(title: t.title, artist: t.artist, albumID: t.albumID, album: t.album)
                    if !picks.isEmpty, let id = UUID(uuidString: t.id), picks.contains(id) { paths.insert(path) }
                }
                #else
                paths = picks
                for album in albums {
                    for track in album.songs {
                        catalogue[track.path] = RewindTrack(title: names[track.path]?.title ?? track.title,
                            artist: tags?[track.path]?.artist ?? track.artist, albumID: album.id, album: album.title)
                    }
                }
                #endif
                return RewindSummary(events: saved.records, previous: earlier, catalogue: catalogue,
                                     selected: picks.isEmpty ? nil : paths)
            }.value
            guard !Task.isCancelled else { return }
            let initial = summary == nil
            summary = result
            if !years.contains(year) || (initial && result.years[year] == nil) { year = result.years.keys.max() ?? years.first ?? year }
            if saved.writeFailed { warning = "Some recent playback could not be saved." }
            if saved.damaged + result.damaged > 0 { warning += " Some damaged records were skipped." }
        } catch { warning = "Couldn’t read the local Rewind records. Try refreshing."; summary = nil }
    }
}
