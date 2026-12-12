import Foundation

public struct Feed: Sendable {
    public var journeys: [Journey]
    public var receivedAt: Date?
    public var error: String?
}

public struct Journey: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var number: String
    public var serviceDate: String
    public var origin: String
    public var destination: String
    public var departure: Date
    public var stops: [StationStop]
    public var untimedStops: [UntimedStop]? = nil
    public var position: Position?
    public var positionObservedAt: Date?
    public var observedAt: Date?
    public var receivedAt: Date?
    public var issues: [String]
    public var liveAvailable: Bool
    public var conflicts: [JourneyConflict]? = nil

    public var conflictDetails: [JourneyConflict] {
        let recorded = conflicts ?? []
        return recorded + issues.filter { code in !recorded.contains { $0.code == code } }
            .map { JourneyConflict(code: $0, kind: $0) }
    }

    public func selectedStopID(previous: Journey?, stopID: String, query: String = "") -> String {
        if !query.isEmpty, !number.contains(query),
           untimedStops?.contains(where: { $0.name.localizedStandardContains(query) }) != true {
            let matches = stops.filter { $0.name.localizedStandardContains(query) }
            if matches.count == 1, let match = matches.first, match.id != stops.first?.id { return match.id }
        }
        if let previous, matches(previous, at: stopID), stops.first?.id != stopID { return stopID }
        return stops.last?.id ?? ""
    }

    public func hasConflict(at stopID: String?) -> Bool {
        guard !issues.isEmpty else { return false }
        return conflictDetails.contains { $0.blocks(stopID) }
    }

    /// Keep the saved station visible on a mismatch, without offering its old time for a new alarm.
    public func refreshed(with incoming: Journey?, at stopID: String) -> Journey {
        guard var incoming, incoming.matches(self, at: stopID) else {
            var blocked = self
            if !blocked.issues.contains("IDENTITY_UNRESOLVED") { blocked.issues.append("IDENTITY_UNRESOLVED") }
            return blocked
        }
        if incoming.position == nil {
            incoming.position = position
            incoming.positionObservedAt = positionObservedAt
        }
        return incoming
    }

    public func matches(_ previous: Journey, at stopID: String) -> Bool {
        guard id == previous.id, let old = previous.stops.first(where: { $0.id == stopID }),
              let stop = stops.first(where: { $0.id == stopID }) else { return false }
        return stop.code == old.code && stop.plannedArrival == old.plannedArrival
    }
}

public struct Position: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
}

public struct UntimedStop: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var code: String
    public var name: String
}

public struct StationStop: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var code: String
    public var name: String
    public var timeZone: String
    public var plannedArrival: Date
    public var estimatedArrival: Date?
    public enum Source: String, Codable, Sendable { case planned, estimated }
    public var source: Source
    public var canArm: Bool
    public var arrival: Date { source == .estimated ? estimatedArrival ?? plannedArrival : plannedArrival }

    // Keep the saved session readable by builds that stored the effective arrival and copied issue codes.
    public func encode(to encoder: Encoder) throws {
        enum Keys: CodingKey { case id, code, name, timeZone, plannedArrival, estimatedArrival, source, canArm, arrival, issues }
        var values = encoder.container(keyedBy: Keys.self)
        try values.encode(id, forKey: .id)
        try values.encode(code, forKey: .code)
        try values.encode(name, forKey: .name)
        try values.encode(timeZone, forKey: .timeZone)
        try values.encode(plannedArrival, forKey: .plannedArrival)
        try values.encodeIfPresent(estimatedArrival, forKey: .estimatedArrival)
        try values.encode(source, forKey: .source)
        try values.encode(canArm, forKey: .canArm)
        try values.encode(arrival, forKey: .arrival)
        try values.encode([String](), forKey: .issues)
    }
}

public enum WakePolicy {
    public static func freshness(observed: Date?, received: Date?) -> ClosedRange<Date>? {
        guard let observed, let received else { return nil }
        let start = max(observed, received).addingTimeInterval(-30)
        let end = min(observed.addingTimeInterval(300), received.addingTimeInterval(120))
        return start <= end ? start...end : nil
    }

    public static func hasRecentObservation(_ journey: Journey, now: Date) -> Bool {
        freshness(observed: journey.observedAt, received: journey.receivedAt)?.contains(now) == true
    }

    public static func isEstimated(_ stop: StationStop, in journey: Journey, now: Date) -> Bool {
        stop.source == .estimated && stop.estimatedArrival != nil && journey.liveAvailable &&
            !journey.hasConflict(at: stop.id) && hasRecentObservation(journey, now: now)
    }

    public static func alarmDate(for journey: Journey, stopID: String, leadMinutes: Int, now: Date) throws -> Date {
        guard let stop = journey.stops.first(where: { $0.id == stopID }),
              stop.canArm, !journey.hasConflict(at: stopID) else { throw WakeError.blocked }
        if stop.source == .estimated && !isEstimated(stop, in: journey, now: now) {
            throw WakeError.stale
        }
        return try desiredDate(arrival: stop.arrival, leadMinutes: leadMinutes)
    }

    public static func desiredDate(arrival: Date, leadMinutes: Int) throws -> Date {
        guard (1...1440).contains(leadMinutes) else { throw WakeError.invalidLead }
        return arrival.addingTimeInterval(-Double(leadMinutes) * 60)
    }

    public static func acceptUpdate(previous: Journey, incoming: Journey,
                                    stopID: String, now: Date) -> Bool {
        guard incoming.matches(previous, at: stopID),
              let observation = incoming.observedAt,
              observation > (previous.observedAt ?? .distantPast),
              let stop = incoming.stops.first(where: { $0.id == stopID }) else { return false }
        return stop.canArm && isEstimated(stop, in: incoming, now: now)
    }
}

public enum WakeError: LocalizedError {
    case invalidLead, blocked, immediateConfirmation, denied, unverified, inactive, stale

    public var errorDescription: String? {
        switch self {
        case .invalidLead: String(localized: "Choisissez une avance de 1 à 1 440 minutes.", bundle: .module)
        case .blocked: String(localized: "Cette desserte ne peut pas être utilisée pour le réveil.", bundle: .module)
        case .immediateConfirmation: String(localized: "L’avance est déjà impossible. Confirmez une sonnerie immédiate.", bundle: .module)
        case .denied: String(localized: "Autorisez les alarmes dans les réglages de l’iPhone.", bundle: .module)
        case .unverified: String(localized: "La programmation n’a pas pu être vérifiée. Consultez l’état des alarmes.", bundle: .module)
        case .inactive: String(localized: "Le réveil n’est plus actif. Une nouvelle activation est nécessaire.", bundle: .module)
        case .stale: String(localized: "Actualisez les données avant d’activer ce réveil.", bundle: .module)
        }
    }
}
