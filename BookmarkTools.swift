import SwiftUI

private typealias MarkState<Value> = SwiftUI.State<Value>

/// Capture the transport time before opening the naming sheet. The clock can
/// keep advancing without moving the pending bookmark.
struct BookmarkTools: View {
    let title: String
    let marks: [RecordingMark]
    let duration: Double
    let position: () -> Double
    let save: (RecordingMark, Bool) -> Bool
    let jump: (RecordingMark) -> Bool
    private struct Request: Identifiable {
        var id = UUID()
        var captured: RecordingMark?
    }
    #if os(iOS)
    @EnvironmentObject private var look: Look
    private var accent: Color { look.accent }
    #else
    private var accent: Color { .accentColor }
    #endif
    @MarkState private var request: Request?
    var body: some View {
        HStack(spacing: 6) {
            Button {
                if let mark = RecordingMark(position(), duration: duration) {
                    request = Request(captured: mark)
                }
            } label: {
                Image(systemName: marks.isEmpty ? "bookmark" : "bookmark.fill").frame(minWidth: edge, minHeight: high).contentShape(Rectangle())
            }
            .accessibilityLabel("Add bookmark here")
            .help("Add a bookmark at the current position")
            if !marks.isEmpty {
                Button { request = Request(captured: nil) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "list.bullet")
                        Text(marks.count.formatted()).monospacedDigit()
                    }.frame(minWidth: edge, minHeight: high).contentShape(Rectangle())
                }
                .accessibilityLabel("Show bookmarks, " + marks.count.formatted())
                .help("Show this recording's bookmarks")
            }
        }
        .buttonStyle(.plain).foregroundStyle(accent)
        .disabled(!duration.isFinite || duration <= 0)
        .sheet(item: $request) { start in
            MarkPanel(title: title, entries: marks, draft: start.captured, duration: duration,
                      position: position, save: save, jump: jump)
        }
    }
    private var edge: CGFloat {
        #if os(macOS)
        return 23
        #else
        return 44
        #endif
    }
    /// It sits between the two times, under the bar.
    private var high: CGFloat {
        #if os(macOS)
        return 23
        #else
        return 36
        #endif
    }
}

private struct MarkPanel: View {
    let title: String
    @MarkState var entries: [RecordingMark]
    @MarkState var draft: RecordingMark?
    let duration: Double
    let position: () -> Double
    let save: (RecordingMark, Bool) -> Bool
    let jump: (RecordingMark) -> Bool
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @EnvironmentObject private var look: Look
    private var accent: Color { look.accent }
    #else
    private var accent: Color { .accentColor }
    #endif
    @MarkState private var name = ""
    @MarkState private var deleting: RecordingMark?
    @MarkState private var problem = ""
    @FocusState private var naming: Bool

    init(title: String, entries: [RecordingMark], draft: RecordingMark?, duration: Double,
         position: @escaping () -> Double, save: @escaping (RecordingMark, Bool) -> Bool,
         jump: @escaping (RecordingMark) -> Bool) {
        self.title = title
        self._entries = MarkState(wrappedValue: entries)
        self._draft = MarkState(wrappedValue: draft)
        self.duration = duration
        self.position = position
        self.save = save
        self.jump = jump
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Bookmarks", systemImage: "bookmark.fill").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            if let draft {
                HStack {
                    Text(draft.time).monospacedDigit().font(.headline).foregroundStyle(accent)
                    Spacer()
                    Button("Cancel") { self.draft = nil; name = "" }
                    Button("Save") { commit(draft) }.buttonStyle(.borderedProminent)
                }
                TextField("Name (optional)", text: $name)
                    .textFieldStyle(.roundedBorder).focused($naming)
                    .onSubmit { commit(draft) }
            } else {
                Button {
                    draft = RecordingMark(position(), duration: duration)
                    name = ""
                } label: { Label("Bookmark current position", systemImage: "plus") }
            }
            if !problem.isEmpty { Text(problem).font(.callout).foregroundStyle(.orange) }
            Divider()
            if entries.isEmpty {
                Text("Save a moment to jump back to it later.").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(entries) { entry in
                            row(entry)
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(18)
        #if os(macOS)
        .frame(width: 470, height: 440)
        #else
        .tint(accent)
        .presentationDetents([.medium, .large])
        #endif
        .onAppear { naming = draft != nil }
        #if os(iOS)
        .onChange(of: draft?.id) { _, _ in naming = draft != nil }
        #else
        .onChange(of: draft?.id) { _ in naming = draft != nil }
        #endif
        .alert("Delete this bookmark?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { entry in
            Button("Delete", role: .destructive) {
                if save(entry, true) { entries.removeAll { $0.id == entry.id } } else { failed() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.label) }
    }
    private func row(_ entry: RecordingMark) -> some View {
        HStack(spacing: 6) {
            Button {
                if jump(entry) { dismiss() } else { failed() }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.time).font(.body.monospacedDigit()).foregroundStyle(accent)
                    if !entry.name.isEmpty { Text(entry.name).multilineTextAlignment(.leading).lineLimit(3) }
                    if !entry.fits(duration) { Text("Outside this recording").font(.caption) }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.disabled(!entry.fits(duration)).accessibilityHint("Jump to this position")
            Button { name = entry.name; draft = entry } label: {
                Image(systemName: "pencil").frame(width: 38,height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Rename bookmark").help("Rename bookmark")
            Button { deleting = entry } label: {
                Image(systemName: "trash").foregroundStyle(.red).frame(width: 38,height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Delete bookmark").help("Delete bookmark")
        }.buttonStyle(.plain).disabled(draft != nil)
    }
    private func commit(_ captured: RecordingMark) {
        var mark = captured
        mark.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard save(mark, false) else { failed(); return }
        entries.removeAll { $0.id == mark.id }
        entries.append(mark)
        entries.sort { $0.seconds < $1.seconds }
        draft = nil
        name = ""
        problem = ""
        naming = false
    }
    private func failed() {
        problem = "Check the library is unlocked and this recording is still open. Then try again."
    }
}
