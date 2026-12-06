import Foundation

/// What a transport reports to `SyncCoordinator`.
enum SyncTransportEvent: Equatable {
    /// A Mac is advertising sync on the local network (or changed its
    /// advertisement). Not connected yet.
    case peerDiscovered(SyncAdvertisement)
    /// A Mac stopped advertising.
    case peerLost(DeviceID)
    /// A channel to `peer` is open; envelopes sent to it are delivered. The
    /// coordinator says hello on every `connected`.
    case connected(DeviceID)
    /// The channel to `peer` closed. While the peer is still advertised, the
    /// transport reconnects on its own (backoff 1, 2, 5, then every 15 s).
    /// When the transport rebuilds itself (after the Mac wakes or the network
    /// changes), every connected peer is reported `disconnected` and every
    /// known one `peerLost`, then found and connected again from scratch.
    case disconnected(DeviceID)
    /// An envelope from a connected peer. The transport has checked that
    /// `sender` matches the peer on that channel.
    case received(SyncEnvelope)
    /// Whether this Mac can look for others on the local network. Reported
    /// when it changes; never sent over the wire.
    case networkStatus(SyncNetworkStatus)
}

/// What the transport knows about this Mac's access to the local network.
enum SyncNetworkStatus: Equatable {
    /// Browsing works (or nothing says otherwise).
    case ok
    /// macOS refused local network access: on macOS 15 and later, glance is
    /// turned off in System Settings → Privacy & Security → Local Network.
    case localNetworkDenied
}

/// The seam between `SyncCoordinator` and the network. Production uses
/// `BonjourSyncTransport`; tests use an in-memory transport that is pumped
/// manually. Call every method from the main thread; `onEvent` is always
/// invoked on the main thread.
protocol SyncTransport: AnyObject {
    var onEvent: (@MainActor (SyncTransportEvent) -> Void)? { get set }

    /// Starts advertising this Mac, browsing for others, and accepting and
    /// dialing connections.
    func start(advertising: SyncAdvertisement)
    /// Re-publishes this Mac's advertisement (e.g. after a rename).
    func updateAdvertisement(_ advertisement: SyncAdvertisement)
    /// Closes everything and stops advertising. Reports no further events.
    func stop()
    /// Sends to a connected peer; silently dropped if there's no channel.
    func send(_ envelope: SyncEnvelope, to peer: DeviceID)
    /// Drops the channel to `peer` (e.g. it went silent). Reported as
    /// `disconnected`, then retried like any other failure.
    func disconnect(_ peer: DeviceID)
    /// `peer` proved itself on its current channel; keep that channel over
    /// any new one claiming the same DeviceID (`SyncLinkCore.markAuthenticated`).
    func markAuthenticated(_ peer: DeviceID)
    /// Macs that always get a place in the transport's bounded tables (the
    /// paired ones), however many others advertise. Kept across restarts.
    func setPreferredPeers(_ peers: Set<DeviceID>)
}

/// One bidirectional byte stream to another Mac: an NWConnection in
/// production, an in-memory pipe in tests.
protocol SyncChannel: AnyObject {
    func write(_ data: Data)
    /// Tears the stream down. `SyncLinkCore` forgets a channel before closing
    /// it, so a later "closed" report from the transport is a no-op.
    func close()
}
