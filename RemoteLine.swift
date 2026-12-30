// One connection between the iPhone and the Mac, over the home network. The same file is in both apps.
// Everything happens on the main queue.

import Foundation
import Network

final class RemoteLine {
    private let wire: NWConnection
    private var frames = RemoteFrames()
    private var over = false
    /// Set once each side has shown it is paired. From then on everything is sealed.
    var session: RemoteSession? { didSet { frames.limit = session == nil ? Remote.strangerLimit : Remote.limit } }
    private(set) var lastHeard = Date()

    var ready: () -> Void = {}
    /// The first messages, before there is a session.
    var hello: (Data) throws -> Void = { _ in }
    var note: (RemoteNote) -> Void = { _ in }
    /// Called once, however it ends. Not called after `close`.
    var ended: (Error?) -> Void = { _ in }

    /// Where the other side really is, once connected. It can be rung again without looking for it by name.
    var far: NWEndpoint? { wire.currentPath?.remoteEndpoint }

    init(_ wire: NWConnection) { self.wire = wire }
    deinit { wire.cancel() }

    static var settings: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        return NWParameters(tls: nil, tcp: tcp)
    }
    func start() {
        wire.stateUpdateHandler = { [weak self] state in
            guard let self, !self.over else { return }
            switch state {
            case .ready: self.lastHeard = Date(); self.ready(); self.listen()
            case .failed(let error): self.finish(error)
            case .cancelled: self.finish(nil)
            default: break
            }
        }
        wire.start(queue: .main)
    }
    private func listen() {
        guard !over else { return }
        wire.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] bytes, _, done, error in
            guard let self, !self.over else { return }
            if let bytes, !bytes.isEmpty {
                self.lastHeard = Date()
                self.frames.add(bytes)
                do {
                    while !self.over, let message = try self.frames.next() {
                        if self.session == nil { try self.hello(message) }
                        else if let plain = try self.session?.open(message), let note = try RemoteNote.read(plain) { self.note(note) }
                    }
                } catch { self.finish(error); return }
            }
            if done || error != nil { self.finish(error) } else { self.listen() }
        }
    }
    /// A first message, not sealed. `last` hangs up once it has gone.
    func say(_ message: Data, last: Bool = false) {
        guard !over else { return }
        if last {
            over = true
            // Holds on to the line until the words have gone, even if nobody else does.
            wire.send(content: RemoteFrames.wrap(message), completion: .contentProcessed { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.wire.cancel() }
            })
            return
        }
        wire.send(content: RemoteFrames.wrap(message), completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(error) }
        })
    }
    func tell(_ note: RemoteNote) {
        guard !over, let sealed = try? session?.close(note.data) else { return }
        say(sealed)
    }
    func close() {
        over = true
        wire.cancel()
    }
    private func finish(_ error: Error?) {
        guard !over else { return }
        close()
        ended(error)
    }
}
