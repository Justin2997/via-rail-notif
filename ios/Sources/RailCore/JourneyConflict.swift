import Foundation

/// Source evidence retained at normalization time, before conflicting data is discarded.
public struct JourneyConflict: Codable, Equatable, Sendable {
    public var code: String
    public var kind: String
    /// A missing stop ID is a service-wide conflict, including older saved journeys.
    public var stopID: String? = nil
    public var station: String? = nil
    public var scheduleValue: String? = nil
    public var liveValue: String? = nil

    func blocks(_ id: String?) -> Bool { stopID == nil || stopID == id }

    static func scheduledTime(_ date: Date, zone: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: zone)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXX"
        return formatter.string(from: date)
    }

    public var explanation: String {
        switch kind {
        case "arrival": String(localized: "Les heures d’arrivée prévues diffèrent.", bundle: .module)
        case "departure": String(localized: "Les heures de départ prévues diffèrent.", bundle: .module)
        case "unknownStops": String(localized: "Le suivi contient des gares absentes de l’horaire.", bundle: .module)
        case "duplicateStops": String(localized: "Le suivi répète une gare.", bundle: .module)
        case "stopOrder": String(localized: "L’ordre des gares diffère entre les sources.", bundle: .module)
        case "AMBIGUOUS_TRIP": String(localized: "Plusieurs trajets de l’horaire correspondent à ce numéro de train.", bundle: .module)
        case "STOP_CODE_AMBIGUOUS": String(localized: "Les codes de gare de l’horaire ne sont pas uniques.", bundle: .module)
        case "AMBIGUOUS_LIVE_TRIP": String(localized: "Plusieurs trajets du suivi correspondent à ce train et à cette date.", bundle: .module)
        case "identityDate": String(localized: "La date indiquée dans la clé du suivi ne correspond pas à la date du service.", bundle: .module)
        case "identityDeparture": String(localized: "Le départ du suivi ne permet pas de confirmer le trajet.", bundle: .module)
        case "plannedOrder": String(localized: "Les heures de l’horaire ne suivent pas l’ordre du trajet.", bundle: .module)
        case "estimatedOrder": String(localized: "Le départ estimé précède l’arrivée estimée.", bundle: .module)
        case "OBSERVATION_REGRESSION": String(localized: "Le suivi contient une observation plus ancienne que la précédente.", bundle: .module)
        case "UNORDERED_FORECAST": String(localized: "Le suivi a changé les prévisions sans avancer la date d’observation.", bundle: .module)
        case "SERVICE_CONFLICT": String(localized: "Les gares du suivi ne correspondent pas à l’horaire.", bundle: .module)
        case "SCHEDULE_CONFLICT": String(localized: "Les heures prévues ne correspondent pas entre les sources.", bundle: .module)
        case "IDENTITY_UNRESOLVED": String(localized: "L’identité du trajet ne peut pas être confirmée.", bundle: .module)
        case "TEMPORAL_CONFLICT": String(localized: "Les heures du trajet ne sont pas dans l’ordre.", bundle: .module)
        default: String(localized: "Un problème de données empêche de confirmer ce trajet.", bundle: .module)
        }
    }
}
