@preconcurrency import ActivityKit
import Foundation
import Observation
import RailCore
import UIKit

@MainActor @Observable final class TripActivityController {
    private(set) var message: String?

    private var updating = false
    private var pendingWarning: Bool?

    // Serialize across async ActivityKit calls. Re-read the controller after each await.
    func sync(_ alarm: AlarmController, warning: Bool) async {
        guard !alarm.isBusy else { return }
        pendingWarning = warning
        if updating { return }
        updating = true
        defer { updating = false }
        while let warning = pendingWarning {
            pendingWarning = nil
            message = nil
            let generation = (alarm.verifiedAlarm?.date ?? .distantPast) > .now ? alarm.session?.generation : nil
            for activity in Activity<TripActivityAttributes>.activities where
                activity.attributes.generation != generation {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            guard let current = alarm.session, current.generation == generation,
                  let registered = alarm.verifiedAlarm, registered.date > .now,
                  let stop = current.stop, let verified = current.verifiedAt else { continue }
            let freshness = WakePolicy.freshness(observed: current.journey.observedAt, received: current.journey.receivedAt)
            let content = ActivityContent(state: TripActivityAttributes.ContentState(
                station: stop.name, arrival: stop.arrival, alarm: registered.date,
                estimated: stop.source == .estimated, verifiedAt: verified,
                receivedAt: current.journey.receivedAt,
                timeZone: stop.timeZone,
                departure: current.journey.departure,
                warning: warning || freshness?.contains(.now) != true),
                staleDate: min(freshness?.upperBound ?? .now, registered.date))
            if let existing = Activity<TripActivityAttributes>.activities.first(where: {
                $0.attributes.generation == current.generation &&
                    ($0.activityState == .active || $0.activityState == .stale)
            }) {
                await existing.update(content)
            } else if UIApplication.shared.applicationState == .active {
                guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                    message = String(localized: "Activités en direct désactivées : activez-les dans les réglages de RailNap pour afficher le réveil sur l’écran verrouillé.")
                    continue
                }
                // An ended activity cannot resume. Start a new one when the
                // traveler reopens the app, including on multi-day journeys.
                for expired in Activity<TripActivityAttributes>.activities where
                    expired.attributes.generation == current.generation && expired.activityState == .ended {
                    await expired.end(nil, dismissalPolicy: .immediate)
                }
                do {
                    _ = try Activity.request(attributes: TripActivityAttributes(
                        generation: current.generation, train: current.journey.number), content: content)
                } catch {
                    message = String(localized: "Affichage sur l’écran verrouillé indisponible. Rouvrez l’app pour réessayer; le réveil reste programmé.")
                }
            }
        }
    }
}
