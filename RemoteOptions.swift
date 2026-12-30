// The "iPhone remote" part of Options.

import SwiftUI

/// One paired iPhone. Its name can be changed, because they all start out as "iPhone".
private struct PairedPhone: View {
    @ObservedObject var remote: MacRemote
    let phone: RemotePair
    let isConnected: Bool
    @ViewState private var renaming = false
    @ViewState private var name = ""

    var body: some View {
        HStack {
            Image(systemName: "iphone")
            if renaming {
                TextField("Name", text: $name).labelsHidden().textFieldStyle(.roundedBorder).frame(maxWidth: 240)
                    .onSubmit(done)
                Button("Save", action: done)
                Button("Cancel") { renaming = false }
            } else {
                Text(phone.name)
                if isConnected { Text("Connected").font(.footnote).foregroundStyle(.green) }
            }
            Spacer()
            if !renaming {
                Button("Rename") { name = phone.name; renaming = true }
                Button("Remove") { remote.remove(phone.id) }
            }
        }
    }
    private func done() {
        remote.setName(phone.id, name)
        renaming = false
    }
}

struct RemoteOptions: View {
    @ObservedObject var remote: MacRemote

    var body: some View {
        Section("iPhone remote") {
            Toggle("Let an iPhone control Mizzle Audio", isOn: $remote.isOn)
                .help("Off by default. Works with Mizzle Audio for iPhone on the same Wi-Fi.")
            Text("A paired iPhone on your own network can see what is playing, use the play controls and the volume, play songs that are already in your library here, and copy them to play on the iPhone. It can't open other files or change your library. Nothing goes over the internet.")
                .font(.footnote).foregroundStyle(.secondary)
            if remote.isOn {
                ForEach(remote.phones) { phone in
                    PairedPhone(remote: remote, phone: phone, isConnected: remote.connected.contains(phone.id))
                }
                pairing
            }
            if let trouble = remote.trouble { Text(trouble).font(.footnote).foregroundStyle(.orange) }
        }
    }

    @ViewBuilder private var pairing: some View {
        switch remote.pairing {
        case .off:
            Button("Pair an iPhone\u{2026}") { remote.startPairing() }
        case .waiting:
            HStack {
                ProgressView().controlSize(.small)
                Text("On the iPhone, open Mizzle Audio, then Settings, Pair with your Mac.")
                Spacer()
                Button("Cancel") { remote.stopPairing() }
            }
        case .asking(let name, let number):
            VStack(alignment: .leading, spacing: 10) {
                Text("\(name) wants to control Mizzle Audio")
                Text(number).font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit().textSelection(.enabled)
                Text("Click Allow only if the iPhone in your hand shows this same number.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Allow") { remote.allow() }.buttonStyle(.borderedProminent)
                    Button("Don\u{2019}t Allow") { remote.stopPairing() }
                }
            }
        case .done(let name):
            HStack {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("\(name) is paired.")
                Spacer()
                Button("OK") { remote.stopPairing() }
            }
        }
    }
}
