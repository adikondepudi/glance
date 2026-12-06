import Foundation

// The seam between `BreakManager` and sync. BreakManager knows nothing about
// networking: it reports its own break transitions through `onLocalEvent`
// and accepts transitions from other Macs through `applyRemote(_:)`. Sync
// code never touches `BreakManager.shared`; it gets a `BreakControlling`
// at setup, so tests can run several Macs in one process with fakes.

/// How a break ended, on whichever Mac ended it.
enum BreakEnding: String, Codable, Equatable {
    /// The countdown ran out. With "Keep the break up until I end it" the
    /// overlay stays up for "Back to work", which is reported separately.
    case completed
    case skipped
    case endedEarly
    /// "Back to work" on a finished break that was kept up.
    case backToWork
    /// Paused mid-break, which takes the overlay down.
    case paused
}

/// The break on screen on this Mac.
struct RunningBreak: Equatable {
    /// Shared by every Mac showing this break.
    var id: UUID
    var isLong: Bool
    var duration: Int
    var remaining: Int
    var message: String
    /// The countdown finished; the overlay waits for "Back to work".
    var isAwaitingBackToWork: Bool
}

/// A break transition that happened on this Mac (not one applied from
/// another Mac). Fired exactly once per transition.
enum BreakLocalEvent: Equatable {
    case breakStarted(id: UUID, isLong: Bool, duration: Int, remaining: Int, message: String)
    /// Snoozed: the running break got longer.
    case breakExtended(id: UUID, remaining: Int)
    /// "Make it quick": the running long break was trimmed.
    case breakShortened(id: UUID, remaining: Int)
    /// The countdown finished, or the break was left. A break kept up until
    /// ended reports `.completed` when its countdown finishes and then
    /// `.backToWork` (or `.paused`) when the overlay comes down.
    case breakEnded(id: UUID, ending: BreakEnding)
}

/// A break transition from another Mac, already vetted by sync.
enum RemoteBreakEvent: Equatable {
    /// Show this break now with `remaining` seconds left. Only from working.
    case start(id: UUID, isLong: Bool, duration: Int, remaining: Int, message: String)
    /// Already on a different break that lost a simultaneous start: become
    /// this break (its ID and timing) without a second overlay or stats entry.
    case adopt(id: UUID, duration: Int, remaining: Int)
    case extend(id: UUID, remaining: Int)
    case shorten(id: UUID, remaining: Int)
    /// Skips and ends from another Mac are honored whatever this Mac's skip
    /// difficulty. `.completed` finishes the countdown here, so this Mac's
    /// own "Keep the break up until I end it" still applies.
    case end(id: UUID, ending: BreakEnding)
}

/// What sync needs from "a break manager". `BreakManager` conforms.
@MainActor
protocol BreakControlling: AnyObject {
    /// Set by sync while it runs; nil otherwise, which changes nothing.
    var onLocalEvent: ((BreakLocalEvent) -> Void)? { get set }
    var state: BreakState { get }
    var runningBreak: RunningBreak? { get }
    /// This Mac's long-break length: the most another Mac can extend a
    /// running break to (unless the break itself is longer).
    var longBreakSeconds: Int { get }
    /// Applies a transition from another Mac without reporting it back
    /// through `onLocalEvent`.
    func applyRemote(_ event: RemoteBreakEvent)
}
