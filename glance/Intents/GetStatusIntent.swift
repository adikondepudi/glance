import AppIntents

struct GlanceStatusEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Glance Status"
    static var defaultQuery = GlanceStatusQuery()

    /// Which state the status describes. Drives the spoken dialog, so
    /// `stateName` can be localized freely.
    enum Kind: Sendable {
        case working, reminding, shortBreak, longBreak, paused, smartPaused, idle, outsideSchedule, unknown
    }

    var id: String
    var kind: Kind
    var stateName: LocalizedStringResource
    var timeUntilBreak: String
    var breakTimeRemaining: String
    var breaksTaken: Int
    var isPaused: Bool

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: stateName, subtitle: "Next break in \(timeUntilBreak)")
    }
}

struct GlanceStatusQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [GlanceStatusEntity] {
        let status = await fetchStatus()
        if identifiers.contains(status.id) {
            return [status]
        }
        return []
    }

    func suggestedEntities() async throws -> [GlanceStatusEntity] {
        [await fetchStatus()]
    }

    private func fetchStatus() async -> GlanceStatusEntity {
        await MainActor.run {
            let manager = BreakManager.shared
            let kind: GlanceStatusEntity.Kind
            let stateName: LocalizedStringResource
            switch manager.state {
            case .working:
                kind = .working
                stateName = "Working"
            case .reminding:
                kind = .reminding
                stateName = "Break reminder"
            case .onBreak(let isLong):
                kind = isLong ? .longBreak : .shortBreak
                stateName = isLong ? "Long break" : "Short break"
            case .paused:
                kind = .paused
                stateName = "Paused"
            case .smartPaused(let reason):
                kind = .smartPaused
                stateName = "Smart paused (\(reason))"
            case .idle:
                kind = .idle
                stateName = "Idle"
            case .outsideSchedule:
                kind = .outsideSchedule
                stateName = "Outside schedule"
            }

            return GlanceStatusEntity(
                id: "current",
                kind: kind,
                stateName: stateName,
                timeUntilBreak: manager.formattedTimeUntilBreak,
                breakTimeRemaining: manager.formattedBreakTimeRemaining,
                breaksTaken: manager.shortBreakCount,
                isPaused: manager.isPausedByUser
            )
        }
    }
}

struct GetStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Glance Status"
    static var description = IntentDescription("Check the current status of Glance, including time until next break.")

    func perform() async throws -> some IntentResult & ReturnsValue<GlanceStatusEntity> & ProvidesDialog {
        let status = try await GlanceStatusQuery().suggestedEntities().first
            ?? GlanceStatusEntity(id: "current", kind: .unknown, stateName: "Unknown", timeUntilBreak: "--:--", breakTimeRemaining: "--:--", breaksTaken: 0, isPaused: false)

        let taken = String(localized: "You've taken \(status.breaksTaken) breaks so far.")
        let dialog: IntentDialog
        switch status.kind {
        case .working:
            dialog = "Glance is in working mode. Next break in \(status.timeUntilBreak). \(taken)"
        case .paused:
            dialog = "Glance is paused. \(taken)"
        case .shortBreak:
            dialog = "You're on a short break. Time remaining: \(status.breakTimeRemaining)."
        case .longBreak:
            dialog = "You're on a long break. Time remaining: \(status.breakTimeRemaining)."
        default:
            dialog = "Glance status: \(status.stateName)."
        }

        return .result(value: status, dialog: dialog)
    }
}
