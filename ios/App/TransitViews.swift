import RailCore
import SwiftUI

func railTime(_ date: Date, zone: String = "America/Toronto", includeDate: Bool = false) -> String {
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.timeZone = TimeZone(identifier: zone)
    formatter.setLocalizedDateFormatFromTemplate(includeDate ? "dMMMjmz" : "jm")
    return formatter.string(from: date)
}

func railServiceDate(_ value: String) -> String {
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.timeZone = TimeZone(identifier: "America/Toronto")
    parser.dateFormat = "yyyy-MM-dd"
    guard let date = parser.date(from: value) else { return value }
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.timeZone = parser.timeZone
    formatter.setLocalizedDateFormatFromTemplate("dMMMyyyy")
    return formatter.string(from: date)
}

struct TrainStatus: View {
    let journey: Journey
    let stopID: String
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let blocked = journey.hasConflict(at: stopID)
            let live = JourneyDisplay.hasLiveEstimate(journey, stopID: stopID, now: context.date)
            Label(JourneyDisplay.status(journey, stopID: stopID, now: context.date),
                  systemImage: blocked ? "exclamationmark.triangle" :
                    live ? "dot.radiowaves.left.and.right" : "clock")
                .font(.caption.weight(.medium))
                .foregroundStyle(blocked ? Color("StatusWarning") :
                    live ? Color("StatusPositive") : Color("SecondaryText"))
        }
    }
}

struct TrainRow: View {
    let journey: Journey
    let stop: StationStop
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AnyLayout(typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline))) {
                Text(String(localized: "Train \(String(journey.number))")).font(.headline)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                TrainStatus(journey: journey, stopID: stop.id)
            }
            Text("\(journey.origin) → \(journey.destination)")
                .font(.subheadline).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Départ \(String(railTime(journey.departure, zone: journey.stops.first?.timeZone ?? "America/Toronto", includeDate: true)))"))
                    let estimated = WakePolicy.isEstimated(stop, in: journey, now: context.date)
                    let time = railTime(estimated ? stop.arrival : stop.plannedArrival, zone: stop.timeZone, includeDate: true)
                    Text("\(stop.name) · \(estimated ? String(localized: "Estimée") : String(localized: "Prévue")) \(time)")
                }.font(.caption).monospacedDigit().foregroundStyle(Color("SecondaryText"))
            }
        }.padding(.vertical, 8)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            .accessibilityElement(children: .combine)
    }
}

struct DataReceipt: View {
    let loading: Bool
    var receivedAt: Date? = nil
    var body: some View {
        if let receipt = receivedAt {
            Text(loading ? String(localized: "Actualisation… · données du \(String(railTime(receipt, includeDate: true)))") :
                 String(localized: "Mis à jour à \(String(railTime(receipt, includeDate: true)))"))
                .font(.caption).foregroundStyle(Color("SecondaryText"))
        } else if loading {
            Text(String(localized: "Actualisation…"))
                .font(.caption).foregroundStyle(Color("SecondaryText"))
        }
    }
}
