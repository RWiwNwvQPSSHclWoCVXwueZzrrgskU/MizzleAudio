import SwiftUI

extension Color {
    /// The colour chosen in Options, or the Mac's own.
    static var mizzle: Color { MusicPlayer.shared.chosenAccent }
}

/// Every song on its way, numbered in the order it will play. Drag them about to change it.
struct UpNextView: View {
    @ObservedObject var player: MusicPlayer
    let close: () -> Void
    private static let most = 500

    private struct Row: Identifiable {
        let id: String
        let track: MusicTrack
        let queued: Bool
    }
    private var rows: [Row] {
        var seen: [UUID: Int] = [:]
        func row(_ track: MusicTrack, _ queued: Bool) -> Row {
            seen[track.id, default: 0] += 1
            return Row(id: "\(track.id)-\(seen[track.id] ?? 0)", track: track, queued: queued)
        }
        return player.queue.map { row($0, true) } + player.afterQueue(most: max(0, Self.most - player.queue.count)).map { row($0, false) }
    }

    var body: some View {
        let all = rows
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Up Next").font(.headline)
                    if let now = player.nowPlaying, !player.libraryHidden, !player.privacyMasked {
                        Text("Playing now: " + now.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if !player.queue.isEmpty {
                    Button("Clear queued songs") { player.clearQueue() }
                        .help("Takes off the songs you added. The playlist carries on.")
                }
                Button("Done") { close() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()
            if player.libraryHidden || player.privacyMasked {
                MusicHiddenNotice()
            } else if all.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.line.first.and.arrowtriangle.forward").font(.largeTitle).foregroundStyle(.secondary)
                    Text(player.shuffle ? "Shuffle is on" : "Nothing up next").font(.headline)
                    Text(player.shuffle ? "Songs are picked at random as you go. Right-click a song or album and choose Play next to add your own."
                                        : "Right-click a song or album and choose Play next or Add to queue.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(30)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(Array(all.enumerated()), id: \.element.id) { n, row in line(n, row, all) }
                        .onMove { from, to in
                            var order = all
                            order.move(fromOffsets: from, toOffset: to)
                            keep(order)
                        }
                }
                Divider()
                Text(note(all.count)).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
        .frame(width: 620, height: 600)
    }

    private func note(_ count: Int) -> String {
        if player.shuffle { return "Drag to rearrange. Shuffle is on, so after these the songs are picked at random." }
        if count >= Self.most { return "Drag to rearrange. These are the next \(Self.most). The music carries on after them." }
        return "Drag to rearrange. Your playlist stays in its own order."
    }
    private func keep(_ order: [Row]) {
        player.setUpNext(order.map(\.track), queued: (order.lastIndex { $0.queued } ?? -1) + 1)
    }

    private func line(_ n: Int, _ row: Row, _ all: [Row]) -> some View {
        HStack(spacing: 12) {
            Text((n + 1).formatted()).font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
            MusicAlbumCover(urls: [row.track.url]).frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.track.title).lineLimit(1)
                Text([row.track.artist, row.track.album].filter { !$0.isEmpty }.joined(separator: " \u{00B7} "))
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if row.track.duration > 0 {
                Text(musicTime(row.track.duration)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button { if row.queued { player.playQueued(row.track.id) } else { player.play(row.track.id) } } label: { Image(systemName: "play.fill") }
                .buttonStyle(.borderless)
                .help("Play now")
            Button {
                var order = all
                order.remove(at: n)
                keep(order)
            } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Don't play this one. It stays in your library.")
        }
        .padding(.vertical, 2)
    }
}

/// One stop on the A to Z strip, and what it jumps to.
struct LetterStop: Identifiable, Equatable {
    let label: String
    let target: String
    var id: String { label }

    static func of(_ name: String) -> String {
        guard let first = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).first else { return "#" }
        let upper = String(first).uppercased()
        return upper.count == 1 && upper >= "A" && upper <= "Z" ? upper : "#"
    }
    /// Names arrive sorted. Numbers and symbols share the first stop. A short list needs no strip.
    static func all(_ names: [(name: String, id: String)]) -> [LetterStop] {
        guard names.count > 30 else { return [] }
        var seen = Set<String>(), found: [LetterStop] = []
        for item in names {
            let label = of(item.name)
            if seen.insert(label).inserted { found.append(LetterStop(label: label, target: item.id)) }
        }
        return found.count < 2 ? [] : found.sorted { a, b in a.label == "#" ? b.label != "#" : (b.label != "#" && a.label < b.label) }
    }
}

/// The letters down the side of the covers. Click one, or press and slide up and down.
struct LetterStrip: View {
    let stops: [LetterStop]
    let jump: (String) -> Void
    @ViewState private var held: String?
    @ViewState private var over = false

    var body: some View {
        GeometryReader { area in
            // Close together in the middle, with room above and below, as on the iPhone.
            let step = min(16, area.size.height * 0.84 / CGFloat(max(1, stops.count)))
            VStack(spacing: 0) {
                ForEach(stops) { stop in
                    Text(stop.label)
                        .font(.system(size: max(7, min(11, step * 0.74)), weight: held == stop.label ? .heavy : .semibold))
                        .foregroundStyle(Color.mizzle)
                        .opacity(over || held != nil ? 1 : 0.75)
                        .frame(width: 26, height: step)
                        .background(held == stop.label ? Color.mizzle.opacity(0.22) : Color.clear, in: Capsule())
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { touch in
                    let n = Int((touch.location.y / max(1, step)).rounded(.down))
                    let stop = stops[max(0, min(stops.count - 1, n))]
                    guard held != stop.label else { return }
                    held = stop.label
                    jump(stop.target)
                }
                .onEnded { _ in held = nil })
            .onHover { over = $0 }
            .frame(width: area.size.width, height: area.size.height)
        }
        .frame(width: 28)
        .padding(.vertical, 4)
        .help("Click a letter, or press and slide up and down")
        .accessibilityHidden(true)
    }
}
