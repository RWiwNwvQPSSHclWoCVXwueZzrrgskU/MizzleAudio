import AppKit
import SwiftUI

/// Covers that scroll, with the letters and a handle beside them.
struct CoverWall<Content: View>: View {
    let letters: [LetterStop]
    let content: Content
    @StateObject private var place = ScrollPlace()
    @AppStorage("musicWallStrip") private var strip = false     // Options, Look

    init(letters: [LetterStop], @ViewBuilder content: () -> Content) {
        self.letters = letters
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { reader in
            HStack(spacing: 0) {
                ScrollView { content.background { ScrollFinder(place: place) } }
                    .scrollIndicators(strip ? .hidden : .automatic)
                    .frame(maxWidth: .infinity)
                if strip {
                    if !letters.isEmpty { LetterStrip(stops: letters) { reader.scrollTo($0, anchor: .top) } }
                    ScrollHandle(place: place)
                }
            }
        }
    }
}

/// Where a scrolling view is, and a way to move it.
final class ScrollPlace: ObservableObject {
    @Published private(set) var at = 0.0        // 0 at the top, 1 at the end
    @Published private(set) var shows = 1.0     // how much of it fits on screen
    private weak var view: NSScrollView?
    private var watching: [NSObjectProtocol] = []

    deinit { watching.forEach(NotificationCenter.default.removeObserver) }

    func follow(_ found: NSScrollView) {
        guard found !== view else { return }
        watching.forEach(NotificationCenter.default.removeObserver)
        watching = []
        view = found
        found.contentView.postsBoundsChangedNotifications = true
        found.contentView.postsFrameChangedNotifications = true
        found.documentView?.postsFrameChangedNotifications = true
        watch(NSView.boundsDidChangeNotification, found.contentView)
        watch(NSView.frameDidChangeNotification, found.contentView)
        if let inside = found.documentView { watch(NSView.frameDidChangeNotification, inside) }
        look()
    }
    private func watch(_ name: Notification.Name, _ object: NSView) {
        watching.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
            // Not in the middle of the screen being laid out.
            DispatchQueue.main.async { self?.look() }
        })
    }

    private var room: CGFloat {
        guard let view, let inside = view.documentView else { return 0 }
        return max(0, inside.frame.height - view.contentView.bounds.height)
    }
    private func look() {
        guard let view, let inside = view.documentView, inside.frame.height > 0 else { return }
        let fits = min(1, Double(view.contentView.bounds.height / inside.frame.height))
        let down = room > 0 ? min(1, max(0, Double(view.contentView.bounds.minY / room))) : 0
        let now = inside.isFlipped ? down : 1 - down
        if abs(fits - shows) > 0.0001 { shows = fits }
        if abs(now - at) > 0.00001 { at = now }
    }

    func move(to wanted: Double) {
        guard let view, let inside = view.documentView, room > 0 else { return }
        let now = min(1, max(0, wanted))
        let y = CGFloat(inside.isFlipped ? now : 1 - now) * room
        view.contentView.scroll(to: NSPoint(x: view.contentView.bounds.minX, y: y))
        view.reflectScrolledClipView(view.contentView)
        at = now
    }
}

/// Sits among the covers to find the view that scrolls them.
private struct ScrollFinder: NSViewRepresentable {
    let place: ScrollPlace

    final class Finder: NSView {
        var place: ScrollPlace?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            find()
        }
        func find() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let found = self.enclosingScrollView else { return }
                self.place?.follow(found)
            }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Finder {
        let view = Finder()
        view.place = place
        return view
    }
    func updateNSView(_ view: Finder, context: Context) {
        view.place = place
        view.find()
    }
}

/// A thin scroll bar that is always there, unlike the Mac's own. Drag the handle, or click anywhere on the bar.
private struct ScrollHandle: View {
    @ObservedObject var place: ScrollPlace
    @ViewState private var grabbed: CGFloat?      // how far down the handle it was picked up
    @ViewState private var over = false

    var body: some View {
        GeometryReader { area in
            let height = area.size.height
            let size = min(height, max(36, height * CGFloat(place.shows)))
            let room = max(1, height - size), top = room * CGFloat(place.at)
            ZStack(alignment: .top) {
                if place.shows < 1 {
                    Capsule()
                        .fill(Color.primary.opacity(grabbed != nil ? 0.65 : over ? 0.55 : 0.38))
                        .frame(width: over || grabbed != nil ? 7 : 5, height: size)
                        .offset(y: top)
                }
            }
            .frame(width: area.size.width, height: height, alignment: .top)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { touch in
                    let start = touch.startLocation.y
                    let hold = grabbed ?? (start >= top && start <= top + size ? start - top : size / 2)
                    if grabbed == nil { grabbed = hold }
                    place.move(to: Double((touch.location.y - hold) / room))
                }
                .onEnded { _ in grabbed = nil })
            .onHover { over = $0 }
        }
        .frame(width: 14)
        .padding(.vertical, 4)
        .help("Drag up and down to scroll")
        .accessibilityHidden(true)
    }
}
