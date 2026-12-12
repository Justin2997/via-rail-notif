import Foundation

/// Presentation never turns a stale estimate or a timetable into live tracking.
public enum JourneyDisplay {
    public static func search(_ journeys: [Journey], query: String, previous: Journey?, stopID: String,
                              now: Date = .now) -> [(journey: Journey, stop: StationStop)] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return journeys.compactMap { trip -> (journey: Journey, stop: StationStop)? in
            guard query.isEmpty || trip.number.contains(query) ||
                    trip.stops.contains(where: { $0.name.localizedStandardContains(query) }) ||
                    trip.untimedStops?.contains(where: { $0.name.localizedStandardContains(query) }) == true else { return nil }
            let id = trip.selectedStopID(previous: previous, stopID: stopID, query: query)
            guard let stop = trip.stops.first(where: { $0.id == id }) else { return nil }
            return (trip, stop)
        }.sorted { lhs, rhs in
            let left = arrival(lhs.stop, in: lhs.journey, now: now)
            let right = arrival(rhs.stop, in: rhs.journey, now: now)
            if (left > now) != (right > now) { return left > now }
            return query.isEmpty ? lhs.journey.departure < rhs.journey.departure : left < right
        }
    }

    /// Elapsed time from scheduled departure to the device's registered alarm.
    /// This is not a measured train position or distance.
    public static func wakeProgress(departure: Date, alarm: Date, now: Date = .now) -> Double? {
        let duration = alarm.timeIntervalSince(departure)
        guard duration > 0 else { return nil }
        return min(1, max(0, now.timeIntervalSince(departure) / duration))
    }

    public static func hasLiveEstimate(_ journey: Journey, stopID: String? = nil, now: Date = .now) -> Bool {
        journey.liveAvailable && !journey.hasConflict(at: stopID) &&
            WakePolicy.hasRecentObservation(journey, now: now)
    }

    public static func arrival(_ stop: StationStop, in journey: Journey, now: Date = .now) -> Date {
        WakePolicy.isEstimated(stop, in: journey, now: now) ? stop.arrival : stop.plannedArrival
    }

    public static func status(_ journey: Journey, stopID: String? = nil, now: Date = .now) -> String {
        if journey.hasConflict(at: stopID) { return String(localized: "Desserte à vérifier", bundle: .module) }
        if hasLiveEstimate(journey, stopID: stopID, now: now) { return String(localized: "Suivi récent", bundle: .module) }
        return journey.liveAvailable ? String(localized: "Suivi à actualiser", bundle: .module) : String(localized: "Horaire prévu", bundle: .module)
    }
}
