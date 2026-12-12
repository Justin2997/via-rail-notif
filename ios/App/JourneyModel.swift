import Foundation
import Observation
import RailCore

@MainActor @Observable final class JourneyModel {
    private var feed: Feed?
    private var latest: Journey?
    var showAlarmEditor = false
    var selected: Journey?
    var stopID = ""
    var feedDate: String?
    var leadMinutes = 15
    var date = Date.now
    var number = ""
    private let via = ViaClient(cacheURL: URL.applicationSupportDirectory
        .appending(path: "VIA/sources-v1.json"))
    var isLoading = false
    var error: String?
    private let activity = TripActivityController()
    let alarm: AlarmController

    init() {
        alarm = AlarmController(driver: AlarmKitDriver(), persistence: FileWakeStore())
        if let session = alarm.session, session.active, session.journey.id != "synthetic-demo" {
            selected = session.journey
            stopID = session.stopID
            leadMinutes = session.leadMinutes
        }
    }

    var activityMessage: String? { activity.message }

    var stop: StationStop? { selected?.stops.first { $0.id == stopID } }
    var trackedJourney: Journey? {
        guard let session = alarm.session,
              session.journey.id != "synthetic-demo",
              session.active || !alarm.observed.isEmpty else { return nil }
        if let latest, latest.matches(session.journey, at: session.stopID) { return latest }
        return session.journey
    }

    var serviceDate: String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "America/Toronto")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    var filtered: [(journey: Journey, stop: StationStop)] {
        guard let feed, feedDate == serviceDate else { return [] }
        return JourneyDisplay.search(feed.journeys, query: number, previous: selected, stopID: stopID)
    }

    func configure(_ journey: Journey, stopID: String) {
        selected = journey
        self.stopID = stopID
        if let session = alarm.session, session.journey.id == journey.id {
            leadMinutes = session.leadMinutes
        }
        showAlarmEditor = true
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        error = nil
        var loaded: Feed?
        do {
            let requestedDate = serviceDate
            let incoming = try await via.load(serviceDate: requestedDate)
            try Task.checkCancellation()
            guard requestedDate == serviceDate else { return }
            feed = incoming
            feedDate = requestedDate
            error = incoming.error
            loaded = incoming
            if let selected {
                let update = incoming.journeys.first { $0.id == selected.id }
                if update != nil || requestedDate == selected.serviceDate {
                    self.selected = selected.refreshed(with: update, at: stopID)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = String(localized: "Actualisation impossible : \(String(error.localizedDescription))")
        }
        guard !Task.isCancelled else { return }
        await updateActiveAlarm(using: loaded)
        await syncActivity()
    }

    private func updateActiveAlarm(using loaded: Feed? = nil) async {
        guard let started = alarm.session else { return }
        do {
            // Multi-day services also appear on travel days after departure.
            var incoming = loaded?.journeys.first { $0.id == started.journey.id }
            if incoming == nil && (loaded == nil || feedDate != started.journey.serviceDate) {
                guard TrackingPolicy.shouldFetch(started) else { return }
                let active = try await via.load(serviceDate: started.journey.serviceDate)
                incoming = active.journeys.first { $0.id == started.journey.id }
            }
            try Task.checkCancellation()
            guard TrackingPolicy.mayApplyResponse(started: started, current: alarm.session),
                  let displayed = trackedJourney else { return }
            let update = displayed.refreshed(with: incoming, at: started.stopID)
            latest = update
            if let selected, selected.id == update.id {
                self.selected = selected.refreshed(with: incoming, at: stopID)
            }
            if TrackingPolicy.shouldFetch(alarm.session) {
                await alarm.apply(journey: update)
            }
        } catch is CancellationError { return }
        catch { self.error = String(localized: "Suivi du réveil indisponible. L’heure enregistrée est conservée.") }
    }

    func refreshForeground() async {
        alarm.reconcile()
        await load()
    }

    func syncActivity() async {
        let conflict = alarm.session.map { trackedJourney?.hasConflict(at: $0.stopID) == true } ?? false
        await activity.sync(alarm, warning: conflict || error != nil || alarm.error != nil)
    }

    func reconcile() async {
        alarm.reconcile()
        await syncActivity()
    }

    func scheduleBackground() {
        BackgroundRefresh.schedule(for: alarm.session)
    }

    func runBackgroundRefresh() async {
        // Resubmit first: iOS may expire this execution at any point.
        scheduleBackground()
        guard !Task.isCancelled else { return }
        alarm.reconcile()
        await updateActiveAlarm()
        guard !Task.isCancelled else { return }
        await syncActivity()
    }

    func activate(immediate: Bool = false) async {
        guard let selected, selected.id != "synthetic-demo" else { return }
        await alarm.activate(journey: selected, stopID: stopID,
                             leadMinutes: leadMinutes, immediate: immediate)
        if alarm.error == nil { latest = nil }
        scheduleBackground()
        await syncActivity()
    }

    func stopAlarm() async {
        alarm.stop()
        scheduleBackground()
        await syncActivity()
    }

}
