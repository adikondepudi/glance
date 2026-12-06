import Foundation

// Break mirroring: a break that starts on one Mac shows on the user's other
// Macs with the same time left, and skipping or ending it on any Mac ends it
// everywhere. Each Mac still runs its own break timer, applies its own
// "Keep the break up until I end it" and skip-difficulty rules to its own
// overlay, and records only the breaks it actually showed.

// MARK: - Wire

/// A discrete transition, sent as `{"type":"event","event":{...}}`. Wire
/// form: `{"kind": "<name>", "<name>": {...body}}`. Unknown kinds (from newer
/// builds) decode as `.unknown` and are ignored.
enum SyncEvent: Equatable {
    case breakStarted(SyncBreakStart)
    /// Snoozed on the sending Mac.
    case breakExtended(SyncBreakRetime)
    /// "Make it quick" on the sending Mac.
    case breakShortened(SyncBreakRetime)
    case breakEnded(SyncBreakEnd)
    case unknown(kind: String)

    var kind: String {
        switch self {
        case .breakStarted: return "breakStarted"
        case .breakExtended: return "breakExtended"
        case .breakShortened: return "breakShortened"
        case .breakEnded: return "breakEnded"
        case .unknown(let kind): return kind
        }
    }
}

extension SyncEvent: Codable {
    private enum CodingKeys: String, CodingKey { case kind, breakStarted, breakExtended, breakShortened, breakEnded }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "breakStarted": self = .breakStarted(try container.decode(SyncBreakStart.self, forKey: .breakStarted))
        case "breakExtended": self = .breakExtended(try container.decode(SyncBreakRetime.self, forKey: .breakExtended))
        case "breakShortened": self = .breakShortened(try container.decode(SyncBreakRetime.self, forKey: .breakShortened))
        case "breakEnded": self = .breakEnded(try container.decode(SyncBreakEnd.self, forKey: .breakEnded))
        default: self = .unknown(kind: kind)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        switch self {
        case .breakStarted(let body): try container.encode(body, forKey: .breakStarted)
        case .breakExtended(let body): try container.encode(body, forKey: .breakExtended)
        case .breakShortened(let body): try container.encode(body, forKey: .breakShortened)
        case .breakEnded(let body): try container.encode(body, forKey: .breakEnded)
        case .unknown: break
        }
    }
}

struct SyncBreakStart: Codable, Equatable {
    var breakID: UUID
    var isLong: Bool
    var duration: Int
    /// Seconds left when sent. Receivers show this, not `duration`.
    var remaining: Int
    var message: String
    /// When and where the break began: milliseconds since 1970 on the
    /// `origin` Mac's clock. Only used to pick one break when two Macs start
    /// one at nearly the same moment, and every Mac compares the same pair of
    /// values, so clock skew can change which break wins but never whether
    /// the Macs agree.
    var startedAt: Int64
    var origin: DeviceID
}

struct SyncBreakRetime: Codable, Equatable {
    var breakID: UUID
    var remaining: Int
}

struct SyncBreakEnd: Codable, Equatable {
    var breakID: UUID
    var ending: BreakEnding

    init(breakID: UUID, ending: BreakEnding) {
        self.breakID = breakID
        self.ending = ending
    }

    private enum CodingKeys: String, CodingKey { case breakID, ending }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        breakID = try container.decode(UUID.self, forKey: .breakID)
        // A way of ending from a newer build still ends the break here.
        let raw = try container.decode(String.self, forKey: .ending)
        ending = BreakEnding(rawValue: raw) ?? .endedEarly
    }
}

// MARK: - Mirror

/// Turns this Mac's break transitions into events for other Macs, and other
/// Macs' events into transitions here. Owned by `SyncCoordinator`, which
/// decides who is trusted and who speaks `breakMirror`; this decides what
/// an event means for this Mac.
///
/// Rules for incoming events:
/// - A start shows only while this Mac is working (or showing the heads-up)
///   and "Show breaks from my other Macs" is on. Paused, smart-paused, idle,
///   asleep or outside its schedule, this Mac ignores it, and later events
///   for that break are ignored too.
/// - Every event names its break. Extends, trims and ends apply only to the
///   break on screen; anything else (late, repeated, already over) is ignored.
/// - Two Macs starting breaks at nearly the same moment converge on the
///   break with the lower (startedAt, origin, ID). The Mac holding the other
///   one adopts the winner's ID and time left, keeping its overlay and its
///   single stats entry; the winner re-sends its start so the loser learns
///   about it even if the first copy crossed on the wire.
@MainActor
final class SyncBreakMirror {
    static let capability = "breakMirror"
    /// Bounds on what another Mac can ask for.
    static let maxBreakSeconds = 2 * 60 * 60
    static let maxMessageLength = 300
    private static let finishedMemory = 64

    /// Sends to one Mac, or to every Mac that mirrors breaks when `to` is nil.
    var send: ((_ event: SyncEvent, _ to: DeviceID?) -> Void)?

    private let breaks: BreakControlling
    private let showsRemoteBreaks: () -> Bool
    private let now: () -> Date
    private var localID: DeviceID?
    /// Where and when the break on screen began.
    private var current: SyncBreakStart?
    /// Breaks that ended or lost a tie here, oldest first.
    private var finished: [UUID] = []

    init(breaks: BreakControlling, showsRemoteBreaks: @escaping () -> Bool, now: @escaping () -> Date) {
        self.breaks = breaks
        self.showsRemoteBreaks = showsRemoteBreaks
        self.now = now
    }

    func start(localID: DeviceID) {
        self.localID = localID
        breaks.onLocalEvent = { [weak self] event in self?.handleLocal(event) }
    }

    func stop() {
        breaks.onLocalEvent = nil
        localID = nil
        current = nil
        finished.removeAll()
    }

    // MARK: Outgoing

    private func handleLocal(_ event: BreakLocalEvent) {
        guard let localID else { return }
        switch event {
        case let .breakStarted(id, isLong, duration, remaining, message):
            let start = SyncBreakStart(breakID: id, isLong: isLong, duration: duration, remaining: remaining,
                                       message: message, startedAt: Self.millis(now()), origin: localID)
            current = start
            send?(.breakStarted(start), nil)
        case let .breakExtended(id, remaining):
            send?(.breakExtended(SyncBreakRetime(breakID: id, remaining: remaining)), nil)
        case let .breakShortened(id, remaining):
            send?(.breakShortened(SyncBreakRetime(breakID: id, remaining: remaining)), nil)
        case let .breakEnded(id, ending):
            markFinished(id)
            send?(.breakEnded(SyncBreakEnd(breakID: id, ending: ending)), nil)
        }
    }

    // MARK: Incoming

    /// An event from a trusted Mac.
    func receive(_ event: SyncEvent, from peer: DeviceID) {
        guard let localID else { return }
        switch event {
        case .breakStarted(let start):
            receiveStart(start, from: peer, localID: localID)
        case .breakExtended(let retime):
            guard let running = breaks.runningBreak, running.id == retime.breakID else { return }
            // Snoozing adds a minute or so; another Mac can't keep this one
            // on a break longer than its own long break (or the break itself).
            let limit = max(breaks.longBreakSeconds, running.duration)
            breaks.applyRemote(.extend(id: retime.breakID, remaining: min(Self.clamped(retime.remaining), limit)))
        case .breakShortened(let retime):
            guard breaks.runningBreak?.id == retime.breakID else { return }
            breaks.applyRemote(.shorten(id: retime.breakID, remaining: Self.clamped(retime.remaining)))
        case .breakEnded(let end):
            guard breaks.runningBreak?.id == end.breakID else { return }
            breaks.applyRemote(.end(id: end.breakID, ending: end.ending))
            markFinished(end.breakID)
        case .unknown:
            break
        }
    }

    private func receiveStart(_ incoming: SyncBreakStart, from peer: DeviceID, localID: DeviceID) {
        guard showsRemoteBreaks(), !finished.contains(incoming.breakID) else { return }
        let start = Self.sanitized(incoming)
        guard start.remaining > 0 else { return }

        if let running = breaks.runningBreak {
            // The same break again, or this Mac's own break is already over
            // and waiting for "Back to work".
            guard running.id != start.breakID, !running.isAwaitingBackToWork else { return }
            let mine = meta(for: running, localID: localID)
            if Self.precedes(start, mine) {
                breaks.applyRemote(.adopt(id: start.breakID, duration: start.duration, remaining: start.remaining))
                guard breaks.runningBreak?.id == start.breakID else { return }
                markFinished(running.id)
                current = start
            } else {
                markFinished(start.breakID)
                var reply = mine
                reply.duration = running.duration
                reply.remaining = running.remaining
                send?(.breakStarted(reply), peer)
            }
            return
        }

        switch breaks.state {
        case .working, .reminding:
            breaks.applyRemote(.start(id: start.breakID, isLong: start.isLong, duration: start.duration,
                                      remaining: start.remaining, message: start.message))
            if breaks.runningBreak?.id == start.breakID { current = start }
        case .onBreak, .paused, .smartPaused, .idle, .outsideSchedule:
            break
        }
    }

    // MARK: Helpers

    /// Where and when `running` began. A break that was already up when sync
    /// started is dated from its progress.
    private func meta(for running: RunningBreak, localID: DeviceID) -> SyncBreakStart {
        if let current, current.breakID == running.id { return current }
        let elapsed = TimeInterval(max(0, running.duration - running.remaining))
        let meta = SyncBreakStart(breakID: running.id, isLong: running.isLong, duration: running.duration,
                                  remaining: running.remaining, message: running.message,
                                  startedAt: Self.millis(now().addingTimeInterval(-elapsed)),
                                  origin: localID)
        current = meta
        return meta
    }

    /// The simultaneous-start rule: earlier start wins, then the lower origin
    /// Mac, then the lower break ID. A pure function of the two breaks.
    static func precedes(_ a: SyncBreakStart, _ b: SyncBreakStart) -> Bool {
        if a.startedAt != b.startedAt { return a.startedAt < b.startedAt }
        if a.origin != b.origin { return a.origin < b.origin }
        return a.breakID.uuidString < b.breakID.uuidString
    }

    private func markFinished(_ id: UUID) {
        if current?.breakID == id { current = nil }
        guard !finished.contains(id) else { return }
        finished.append(id)
        if finished.count > Self.finishedMemory { finished.removeFirst() }
    }

    private static func millis(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func clamped(_ seconds: Int) -> Int {
        min(max(seconds, 0), maxBreakSeconds)
    }

    /// Values from another Mac, kept within bounds this Mac can display.
    private static func sanitized(_ start: SyncBreakStart) -> SyncBreakStart {
        var copy = start
        copy.duration = min(max(start.duration, 1), maxBreakSeconds)
        copy.remaining = min(start.remaining, copy.duration)
        let printable = start.message.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        copy.message = String(String(String.UnicodeScalarView(printable))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(maxMessageLength))
        return copy
    }
}
