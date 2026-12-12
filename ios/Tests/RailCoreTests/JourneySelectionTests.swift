import Foundation
import Testing
@testable import RailCore

struct JourneySelectionTests {
    private func journey() -> Journey {
        var trip = Journey.demo()
        let destination = trip.stops[0]
        var origin = destination
        origin.id = "origin"
        origin.name = "Ottawa"
        var intermediate = destination
        intermediate.id = "intermediate"
        intermediate.name = "Montréal"
        trip.stops = [origin, intermediate, destination]
        return trip
    }

    @Test func reselectingSameServiceKeepsIntermediateStation() {
        let previous = journey()
        var refreshed = previous
        refreshed.stops[1].estimatedArrival = refreshed.stops[1].arrival.addingTimeInterval(300)
        #expect(refreshed.selectedStopID(previous: previous, stopID: "intermediate") == "intermediate")
    }

    @Test func differentServiceDefaultsToDestinationEvenWithMatchingStationIDs() {
        let previous = journey()
        var next = previous
        next.id = "next-service"
        #expect(next.selectedStopID(previous: previous, stopID: "intermediate") == next.stops.last?.id)
        #expect(next.selectedStopID(previous: nil, stopID: "intermediate") == next.stops.last?.id)
    }

    @Test func stationSearchSuggestsOnlyAnUnambiguousTimedDestination() {
        var trip = journey()
        #expect(trip.selectedStopID(previous: nil, stopID: "", query: "montreal") == "intermediate")
        #expect(trip.selectedStopID(previous: trip, stopID: "2", query: "Montréal") == "intermediate")
        for query in ["Ottawa", "20", ""] {
            #expect(trip.selectedStopID(previous: nil, stopID: "", query: query) == "2")
        }
        trip.untimedStops = [UntimedStop(id: "flag", code: "FLAG", name: "Montréal Ouest")]
        #expect(trip.selectedStopID(previous: nil, stopID: "", query: "Montréal") == "2")
    }

    @Test func searchRanksTheNextArrivalAtTheMatchedStationBeforeTrainsAlreadyPastIt() {
        let now = Date.now
        var departed = journey()
        departed.stops[1].estimatedArrival = now.addingTimeInterval(-60)
        var upcoming = journey()
        upcoming.id = "next"
        upcoming.departure = now.addingTimeInterval(60)
        let results = JourneyDisplay.search([departed, upcoming], query: " montréal ", previous: nil, stopID: "", now: now)
        #expect(results.map { $0.journey.id } == ["next", departed.id])
        #expect(results.map { $0.stop.id } == ["intermediate", "intermediate"])
    }

    @Test func aMissingOrChangedStopCannotRearmFromTheSavedTimetable() throws {
        let now = Date.now
        var saved = journey()
        saved.stops[1].source = .planned
        var another = saved
        another.stops[1].code = "TOR"
        for incoming in [another, nil] {
            let refreshed = saved.refreshed(with: incoming, at: "intermediate")
            #expect(refreshed.stops[1].name == "Montréal")
            #expect(throws: WakeError.blocked) {
                try WakePolicy.alarmDate(for: refreshed, stopID: "intermediate", leadMinutes: 10, now: now)
            }
            let resolved = refreshed.refreshed(with: saved, at: "intermediate")
            #expect(try WakePolicy.alarmDate(for: resolved, stopID: "intermediate", leadMinutes: 10, now: now) ==
                    saved.stops[1].plannedArrival.addingTimeInterval(-600))
        }
    }

    @Test func removedStationAndOriginCannotRemainSelected() {
        let previous = journey()
        var next = previous
        next.stops.removeAll { $0.id == "intermediate" }
        #expect(next.selectedStopID(previous: previous, stopID: "intermediate") == next.stops.last?.id)
        #expect(next.selectedStopID(previous: previous, stopID: "origin") == next.stops.last?.id)
        next.stops = []
        #expect(next.selectedStopID(previous: previous, stopID: "intermediate") == "")
    }
}
