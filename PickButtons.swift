import SwiftUI

/// Forgotten music and Surprise me, beside Shuffle. Both play a whole album in track order.
struct PickButtons: View {
    let player: MusicPlayer
    let font: Font?
    @ViewState private var pressed = 0
    @ViewState private var fading: Task<Void, Never>?

    init(player: MusicPlayer, font: Font? = nil) {
        self.player = player
        self.font = font
    }

    var body: some View {
        button(1, "archivebox", "Forgotten music", "plays an album you've never played, or one you haven't heard for a long time") {
            player.playForgotten()
        }
        button(2, "dice", "Surprise me", "plays an album picked at random") { player.surpriseMe() }
    }

    private func button(_ n: Int, _ symbol: String, _ name: String, _ what: String, _ act: @escaping () -> Void) -> some View {
        Button {
            act()
            light(n)
        } label: {
            Image(systemName: symbol).font(font).foregroundStyle(pressed == n ? Color.red : Color.secondary)
        }
        .help("\(name): \(what)").accessibilityLabel(name)
    }

    /// Red for three seconds, so it's plain which one was pressed. The iPhone does the same.
    private func light(_ n: Int) {
        fading?.cancel()
        pressed = n
        fading = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            withAnimation(.easeInOut(duration: 0.5)) { pressed = 0 }
        }
    }
}

extension MusicPlayer {
    /// The open playlist's albums, grouped as on the album wall, without the one that's playing.
    private func albumsToPick() -> [[MusicTrack]] {
        let lazy = lazyMode
        let groups = Dictionary(grouping: tracks.filter { !$0.missing && !$0.temporary }) { (t: MusicTrack) -> String in
            if lazy && t.album.isEmpty && !hasTags(t) { return t.url.deletingLastPathComponent().lastPathComponent }
            return t.album
        }
        // Songs with no album aren't one, unless that's all there is.
        let named = groups.filter { !$0.key.isEmpty }
        let all = Array((named.isEmpty ? groups : named).values)
        let playing = nowPlaying?.id
        let others = all.filter { album in !album.contains { $0.id == playing } }
        return others.isEmpty ? all : others
    }

    private func playWhole(_ album: [MusicTrack]?) {
        guard let album else { return }
        playList(AlbumOrder.sorted(album).map(\.id))
    }

    func surpriseMe() { playWhole(albumsToPick().randomElement()) }

    /// Play counts are kept for every song, so this works without the listening history.
    func playForgotten() {
        let albums = albumsToPick()
        let heard = albums.map { $0.map { AlbumPick.Heard(plays: $0.plays, last: lastPlayedDate($0)) } }
        playWhole(AlbumPick.forgotten(heard).randomElement().map { albums[$0] })
    }
}
