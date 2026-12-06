import Foundation
import EventKit
import AppKit

enum CalendarAccess: Equatable {
    case notDetermined, granted, denied
}

struct CalendarInfo: Identifiable {
    let id: String
    let title: String
    let account: String
    let color: NSColor
}

/// Where calendar events come from. EventKit in the app; a fake in tests.
@MainActor
protocol CalendarEventSource: AnyObject {
    var access: CalendarAccess { get }
    func requestAccess() async -> CalendarAccess
    func calendars() -> [CalendarInfo]
    /// Events overlapping the range, from every calendar.
    func events(from start: Date, to end: Date) -> [CalendarEvent]
}

/// Supplies the busy calendar events that hold breaks. Reads only start,
/// end, availability, all-day, and the user's own participation status —
/// nothing ever leaves the Mac.
@MainActor
final class CalendarManager: ObservableObject {
    static let shared = CalendarManager()

    @Published private(set) var access: CalendarAccess = .notDetermined
    @Published private(set) var calendars: [CalendarInfo] = []

    private let settings = AppSettings.shared
    private var cachedEvents: [CalendarEvent] = []
    private var cacheStart: Date?
    private var storeObserver: NSObjectProtocol?

    /// Breaks are at most an hour or two apart, so this covers any event
    /// that could matter for the next one.
    private static let lookahead: TimeInterval = 12 * 3600
    private static let cacheLifetime: TimeInterval = 60

    private lazy var eventKitSource: EventKitCalendarSource = {
        let source = EventKitCalendarSource()
        storeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: source.store, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.invalidateCache()
                self?.refreshCalendars()
            }
        }
        return source
    }()

    private var source: CalendarEventSource {
        sourceOverrideForTesting ?? eventKitSource
    }

    private init() {}

    func now() -> Date {
        nowOverrideForTesting ?? Date()
    }

    /// Re-reads authorization (it can change in System Settings while the
    /// app runs) and the calendar list.
    func refreshAccess() {
        access = source.access
        refreshCalendars()
    }

    /// Asks for full calendar access if the user hasn't decided yet. Only
    /// called when the user turns the calendar feature on.
    func requestAccessIfNeeded() async {
        if source.access == .notDetermined {
            access = await source.requestAccess()
        }
        refreshAccess()
        invalidateCache()
    }

    private func refreshCalendars() {
        calendars = source.access == .granted ? source.calendars() : []
    }

    func invalidateCache() {
        cacheStart = nil
    }

    /// Busy events from the calendars the user chose, overlapping the next
    /// several hours.
    func busyEvents() -> [CalendarEvent] {
        guard settings.calendarPauseEnabled, source.access == .granted else { return [] }

        let now = now()
        let isFresh = cacheStart.map { now >= $0 && now.timeIntervalSince($0) < Self.cacheLifetime } ?? false
        if !isFresh {
            cachedEvents = source.events(from: now, to: now.addingTimeInterval(Self.lookahead))
            cacheStart = now
        }

        let excluded = Set(settings.calendarExcludedIDs)
        return cachedEvents.filter { $0.countsAsBusy && !excluded.contains($0.calendarID) }
    }

    // MARK: - Testing Support

    var sourceOverrideForTesting: CalendarEventSource? {
        didSet { invalidateCache() }
    }
    var nowOverrideForTesting: Date?
}

// MARK: - EventKit

@MainActor
final class EventKitCalendarSource: CalendarEventSource {
    let store = EKEventStore()

    var access: CalendarAccess {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    func requestAccess() async -> CalendarAccess {
        _ = try? await store.requestFullAccessToEvents()
        return access
    }

    func calendars() -> [CalendarInfo] {
        store.calendars(for: .event)
            .map { CalendarInfo(id: $0.calendarIdentifier, title: $0.title, account: $0.source?.title ?? "", color: $0.color ?? .controlAccentColor) }
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    func events(from start: Date, to end: Date) -> [CalendarEvent] {
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).map { event in
            CalendarEvent(
                start: event.startDate,
                end: event.endDate,
                isAllDay: event.isAllDay,
                availability: Self.availability(event.availability),
                isDeclined: event.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined,
                isCanceled: event.status == .canceled,
                calendarID: event.calendar?.calendarIdentifier ?? ""
            )
        }
    }

    private static func availability(_ value: EKEventAvailability) -> CalendarEvent.Availability {
        switch value {
        case .busy: return .busy
        case .free: return .free
        case .tentative: return .tentative
        case .unavailable: return .unavailable
        default: return .notSupported
        }
    }
}
