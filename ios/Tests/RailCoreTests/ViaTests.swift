import Foundation
import Testing
import ZIPFoundation
@testable import RailCore

private enum Fixture {
    static let now = ViaTime.instant("2026-09-22T13:00:00Z")!
    static let day = "2026-09-22"
    static let csv: [String: String] = [
        "feed_info": "feed_start_date,feed_end_date\n20260101,20261231\n",
        "agency": "agency_id,agency_timezone\n1,America/Toronto\n",
        "routes": "route_id,agency_id\nr,1\n",
        "trips": "trip_id,trip_short_name,service_id,route_id\nt,20,s,r\n",
        "stops": "stop_id,stop_code,stop_name\na,MTRL,Montréal\nb,QBEC,Québec\n",
        "stop_times": "trip_id,stop_id,stop_sequence,arrival_time,departure_time\nt,a,1,08:00:00,08:00:00\nt,b,2,11:00:00,11:00:00\n",
        "calendar": "service_id,start_date,end_date,monday,tuesday,wednesday,thursday,friday,saturday,sunday\ns,20260101,20261231,1,1,1,1,1,1,1\n",
        "calendar_dates": "service_id,date,exception_type\n"
    ]
    static var tables: [String: [GTFSSchedule.Row]] { get throws {
        try csv.mapValues { try CSV.rows(Data($0.utf8)) }
    } }
    static let json = Data(#"{"20":{"instance":"2026-09-22","poll":"2026-09-22T13:00:00Z","times":[{"code":"MTRL","tz":"America/Toronto","departure":{"scheduled":"2026-09-22T08:00:00-04:00"}},{"code":"QBEC","tz":"America/Toronto","arrival":{"scheduled":"2026-09-22T11:00:00-04:00","estimated":"2026-09-22T11:15:00-04:00"}}]}}"#.utf8)
    static var live: [String: LiveTrain] { get throws { try JSONDecoder().decode([String: LiveTrain].self, from: json) } }
    static func zip() throws -> Data {
        let archive = try Archive(accessMode: .create)
        for (name, text) in csv {
            let bytes = Data(text.utf8)
            try archive.addEntry(with: name + ".txt", type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { position, size in
                bytes.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        return try #require(archive.data)
    }
    static func journey(tables: [String: [GTFSSchedule.Row]]? = nil,
                        live: [String: LiveTrain]? = nil, now: Date = now) throws -> Journey {
        let schedule = try GTFSSchedule(tables: tables ?? Self.tables)
        return try #require(schedule.journeys(day: day, live: live ?? Self.live,
                                             receivedAt: Self.now, now: now).first)
    }
}

private actor FakeVIA: ViaTransport {
    var calls: [ViaSource] = []
    var offline = false
    let delay: Duration?
    let zip: Data
    var live = Fixture.json
    init(delay: Duration? = nil) throws { self.delay = delay; zip = try Fixture.zip() }
    func download(_ source: ViaSource) async throws -> Data {
        calls.append(source)
        if let delay { try await Task.sleep(for: delay) }
        if offline { throw URLError(.notConnectedToInternet) }
        return source == .schedule ? zip : live
    }
    func disconnect() { offline = true }
    func corruptLive() { live = Data("invalid json".utf8) }
}

@Suite struct ViaTests {
    @Test func csvHandlesQuotedFieldsBOMAndNewlines() throws {
        let data = Data("\u{FEFF}code,name,comment\r\nA,\"Québec, gare\",\"dit \"\"bonjour\"\"\nencore\"\r\n".utf8)
        let rows = try CSV.rows(data)
        #expect(rows == [["code": "A", "name": "Québec, gare", "comment": "dit \"bonjour\"\nencore"]])
    }

    @Test(arguments: ["a,a\n1,2", "a,b\n1", "a\n\"unterminated", "a\n\"closed\"oops"])
    func rejectsMalformedCSV(_ raw: String) {
        #expect(throws: (any Error).self) { try CSV.rows(Data(raw.utf8)) }
    }

    @Test func compressedZIPIsParsedEntirelyInSwift() throws {
        let schedule = try GTFSSchedule(zip: Fixture.zip())
        let trip = try #require(schedule.journeys(day: Fixture.day, live: Fixture.live,
                                                 receivedAt: Fixture.now, now: Fixture.now).first)
        #expect(trip.stops.last?.arrival == ViaTime.instant("2026-09-22T15:15:00Z"))
        #expect(trip.stops.last?.plannedArrival == ViaTime.instant("2026-09-22T15:00:00Z"))
        #expect(trip.stops.last?.canArm == true)
        #expect(trip.stops.first?.canArm == false)
    }

    @Test(arguments: ["08:bad:00:00", "08::00:00", "241:00:00", "999999999999:00:00", "08:00:00:00", "08:60:00"])
    func malformedGTFSClocksCannotBeReinterpreted(_ clock: String) throws {
        let service = try GTFSClock(day: Fixture.day, zone: "America/Toronto")
        #expect(throws: ViaDataError.self) { try service.time(clock) }
    }

    @Test func malformedZIPFails() {
        #expect(throws: (any Error).self) { try GTFSSchedule(zip: Data("invalid zip".utf8)) }
    }

    @Test func gtfsNoonAnchorHandlesDSTAndOvernight() throws {
        #expect(try ViaTime.iso(GTFSClock(day: "2026-11-01", zone: "America/Toronto").time("01:15:00")) == "2026-11-01T06:15:00Z")
        #expect(try ViaTime.iso(GTFSClock(day: "2026-03-08", zone: "America/Toronto").time("25:10:00")) == "2026-03-09T05:10:00Z")
    }

    @Test(arguments: ["&mdash;", "2026-11-01T01:15:00", "bad", "2026-09-22T11:00:00-05:00"])
    func neverGuessesTimestamp(_ value: String) {
        #expect(ViaTime.instant(value, zone: "America/Toronto") == nil)
    }

    @Test func fractionalObservationsExpireEvenWhenJustDownloaded() throws {
        var live = try Fixture.live
        live["20"]!.poll = "2026-09-22T12:55:10.500Z"
        let trip = try Fixture.journey(live: live)
        let stop = try #require(trip.stops.last)
        #expect(WakePolicy.isEstimated(stop, in: trip, now: Fixture.now.addingTimeInterval(10.5)))
        #expect(!WakePolicy.isEstimated(stop, in: trip, now: Fixture.now.addingTimeInterval(11)))
    }

    @Test func blocksServiceScheduleAndIdentityConflicts() throws {
        var live = try Fixture.live
        live["20"]!.times.append(LiveStop(code: "COTO"))
        let conflicting = try Fixture.journey(live: live)
        #expect(conflicting.issues.contains("SERVICE_CONFLICT"))
        #expect(conflicting.stops.allSatisfy { !$0.canArm })
        live = try Fixture.live
        live["20"]!.times[1].arrival?.scheduled = "2026-09-22T11:01:00-04:00"
        #expect(try Fixture.journey(live: live).issues.contains("SCHEDULE_CONFLICT"))
        live = try Fixture.live
        live["20"]!.instance = "2026-09-21"
        #expect(try !Fixture.journey(live: live).liveAvailable)
    }

    @Test func conflictEvidenceIdentifiesArrivalAndDepartureAtTheAffectedStation() throws {
        var live = try Fixture.live
        live["20"]!.times[1].arrival?.scheduled = "2026-09-22T11:01:00-04:00"
        live["20"]!.times[0].departure?.scheduled = "2026-09-22T08:02:00-04:00"
        let trip = try Fixture.journey(live: live)
        let arrival = try #require(trip.conflictDetails.first { $0.kind == "arrival" })
        #expect(arrival.station == "Québec (QBEC) · America/Toronto")
        #expect(arrival.scheduleValue == "2026-09-22T11:00:00-04:00")
        #expect(arrival.liveValue == "2026-09-22T11:01:00-04:00")
        let departure = try #require(trip.conflictDetails.first { $0.kind == "departure" })
        #expect(departure.station?.contains("Montréal") == true)
        #expect(departure.liveValue == "2026-09-22T08:02:00-04:00")
        #expect(trip.conflictDetails.contains { $0.kind == "identityDeparture" })
        #expect(trip.stops.allSatisfy { !$0.canArm })
        let restored = try JSONDecoder().decode(Journey.self, from: JSONEncoder().encode(trip))
        #expect(restored.conflictDetails == trip.conflictDetails)
    }

    @Test func serviceConflictEvidenceDistinguishesMissingDuplicateAndReorderedStations() throws {
        var live = try Fixture.live
        live["20"]!.times.append(LiveStop(code: "COTO"))
        let unknown = try #require(Fixture.journey(live: live).conflictDetails.first { $0.kind == "unknownStops" })
        #expect(unknown.station == "COTO")
        #expect(unknown.scheduleValue == "MTRL → QBEC")
        #expect(unknown.liveValue == "MTRL → QBEC → COTO")
        live = try Fixture.live
        live["20"]!.times.append(live["20"]!.times[1])
        let duplicate = try #require(Fixture.journey(live: live).conflictDetails.first { $0.kind == "duplicateStops" })
        #expect(duplicate.station == "QBEC")
        live = try Fixture.live
        live["20"]!.times.reverse()
        let order = try #require(Fixture.journey(live: live).conflictDetails.first { $0.kind == "stopOrder" })
        #expect(order.liveValue == "QBEC → MTRL")
        #expect(try Fixture.journey().conflictDetails.isEmpty)
    }

    @Test(arguments: [0, 1, 71, 119, 120, 121, 180])
    func smallEstimatedTimeOverlapsDoNotBlockAlarms(_ seconds: Int) throws {
        var live = try Fixture.live
        let arrival = ViaTime.instant("2026-09-22T11:15:00-04:00")!
        live["20"]!.times[1].departure = LiveEvent(estimated:
            JourneyConflict.scheduledTime(arrival.addingTimeInterval(-Double(seconds)), zone: "America/Toronto"))
        let trip = try Fixture.journey(live: live)
        #expect(trip.stops.last?.canArm == (seconds <= 120))
        #expect(trip.issues.contains("TEMPORAL_CONFLICT") == (seconds > 120))
        #expect(trip.conflictDetails.contains { $0.kind == "estimatedOrder" } == (seconds > 120))
        #expect(trip.stops.last?.estimatedArrival == arrival)
        #expect(trip.stops.last?.arrival == arrival)
    }

    @Test func anImpossibleEstimateOnlyBlocksTheAffectedStop() throws {
        var tables = try Fixture.tables
        tables["stops"]!.append(["stop_id": "c", "stop_code": "STLA", "stop_name": "Saint-Lambert"])
        tables["stop_times"]![1]["stop_sequence"] = "3"
        tables["stop_times"]!.append(["trip_id": "t", "stop_id": "c", "stop_sequence": "2",
                                     "arrival_time": "08:20:00", "departure_time": "08:21:00"])
        let previous = try Fixture.journey(tables: tables)
        var live = try Fixture.live
        live["20"]!.poll = "2026-09-22T13:00:01Z"
        live["20"]!.times.insert(LiveStop(code: "STLA",
                                         arrival: LiveEvent(estimated: "2026-09-22T08:26:00-04:00"),
                                         departure: LiveEvent(estimated: "2026-09-22T08:23:00-04:00")), at: 1)
        let trip = try Fixture.journey(tables: tables, live: live)
        #expect(trip.stops.map(\.canArm) == [false, false, true])
        #expect(trip.conflictDetails.first?.station == "Saint-Lambert")
        #expect(!WakePolicy.isEstimated(trip.stops[1], in: trip, now: Fixture.now))
        #expect(JourneyDisplay.arrival(trip.stops[2], in: trip, now: Fixture.now) == ViaTime.instant("2026-09-22T15:15:00Z"))
        #expect(WakePolicy.acceptUpdate(previous: previous, incoming: trip, stopID: "3", now: Fixture.now))
        #expect(!WakePolicy.acceptUpdate(previous: previous, incoming: trip, stopID: "2", now: Fixture.now))
        #expect(try WakePolicy.alarmDate(for: trip, stopID: "3", leadMinutes: 15, now: Fixture.now) ==
                ViaTime.instant("2026-09-22T15:00:00Z"))
        #expect(throws: WakeError.blocked) {
            try WakePolicy.alarmDate(for: trip, stopID: "2", leadMinutes: 15, now: Fixture.now)
        }

        live["20"]!.times.reverse()
        let ambiguous = try Fixture.journey(tables: tables, live: live)
        #expect(ambiguous.stops.allSatisfy { !$0.canArm })
        #expect(!WakePolicy.acceptUpdate(previous: previous, incoming: ambiguous, stopID: "3", now: Fixture.now))
    }

    @Test func liveTemporalConflictPreservesBothEstimates() throws {
        var live = try Fixture.live
        live["20"]!.times[1].departure = LiveEvent(estimated: "2026-09-22T11:12:00-04:00")
        let trip = try Fixture.journey(live: live)
        let conflict = try #require(trip.conflictDetails.first { $0.kind == "estimatedOrder" })
        #expect(conflict.station == "Québec")
        #expect(conflict.scheduleValue == nil)
        #expect(conflict.liveValue == "2026-09-22T15:15:00Z → 2026-09-22T15:12:00Z")
        #expect(trip.stops.allSatisfy { !$0.canArm })
    }

    @Test func olderSavedJourneysAndObservationIssuesStillHaveExplanations() throws {
        var trip = try Fixture.journey()
        trip.issues = ["OBSERVATION_REGRESSION", "UNORDERED_FORECAST"]
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(trip)) as? [String: Any])
        object.removeValue(forKey: "conflicts")
        let restored = try JSONDecoder().decode(Journey.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(restored.conflicts == nil)
        #expect(restored.conflictDetails.map(\.code) == trip.issues)
        #expect(restored.conflictDetails.allSatisfy { !$0.explanation.isEmpty })
    }

    @Test func duplicateIDsAndAmbiguousTripsAreNotArbitrated() throws {
        var tables = try Fixture.tables
        tables["stops"]!.append(tables["stops"]![0])
        #expect(throws: (any Error).self) { try GTFSSchedule(tables: tables) }
        tables = try Fixture.tables
        var other = tables["trips"]![0]; other["trip_id"] = "other"
        tables["trips"]!.append(other)
        #expect(try Fixture.journey(tables: tables).issues.contains("AMBIGUOUS_TRIP"))
    }

    @Test func calendarsExceptionsAndFeedHorizon() throws {
        var tables = try Fixture.tables
        tables["calendar_dates"] = [["service_id": "s", "date": "20260922", "exception_type": "2"]]
        let schedule = try GTFSSchedule(tables: tables)
        #expect(try schedule.journeys(day: Fixture.day, live: [:], receivedAt: nil, now: Fixture.now).isEmpty)
        #expect(throws: (any Error).self) {
            try schedule.journeys(day: "2027-01-01", live: [:], receivedAt: nil, now: Fixture.now)
        }
    }

    @Test func unnumberedTransfersDoNotPreventLoadingNumberedTrains() throws {
        var tables = try Fixture.tables
        tables["trips"]!.append(["trip_id": "transfer", "service_id": "s",
                                  "route_id": "r", "trip_short_name": ""])
        #expect(try Fixture.journey(tables: tables).number == "20")
    }

    @Test(arguments: ["1", "2", "14", "15", "185", "693", "97-64", "98-63"])
    func allNumberedServicesAreAvailable(_ number: String) throws {
        var tables = try Fixture.tables
        tables["trips"]![0]["trip_short_name"] = number
        #expect(try Fixture.journey(tables: tables, live: [:]).number == number)
    }

    @Test func partialLiveWindowMatchesByCodeAndLeavesUnpublishedStopsPlanned() throws {
        var live = try Fixture.live
        live["20"]!.times.removeFirst()
        let journey = try Fixture.journey(live: live)
        #expect(journey.issues.isEmpty)
        #expect(journey.stops.first?.source == .planned)
        #expect(journey.stops.last?.arrival == ViaTime.instant("2026-09-22T15:15:00Z"))
        #expect(journey.stops.last?.canArm == true)
        live["20"]!.times.append(live["20"]!.times[0])
        #expect(try Fixture.journey(live: live).issues.contains("SERVICE_CONFLICT"))
        live = try Fixture.live
        live["20"]!.times.reverse()
        #expect(try Fixture.journey(live: live).issues.contains("SERVICE_CONFLICT"))
    }

    @Test func malformedInactiveTripCannotExpandTheTravelDayLookback() throws {
        var tables = try Fixture.tables
        tables["trips"]!.append(["trip_id": "inactive", "trip_short_name": "999", "service_id": "inactive", "route_id": "r"])
        tables["stop_times"]!.append(["trip_id": "inactive", "stop_id": "a", "stop_sequence": "1", "arrival_time": "08:00:00", "departure_time": "08:00:00"])
        tables["stop_times"]!.append(["trip_id": "inactive", "stop_id": "b", "stop_sequence": "2", "arrival_time": "999999999999:00:00", "departure_time": "999999999999:00:00"])
        let schedule = try GTFSSchedule(tables: tables)
        let trips = try schedule.journeysAvailable(on: Fixture.day, live: [:], receivedAt: nil, now: Fixture.now)
        #expect(trips.count == 1)
        #expect(trips.first?.number == "20")
    }

    @Test func backwardsPlannedTimesBlockTheJourney() throws {
        var tables = try Fixture.tables
        tables["stop_times"]![1]["arrival_time"] = "07:00:00"
        tables["stop_times"]![1]["departure_time"] = "07:00:00"
        let trip = try Fixture.journey(tables: tables, live: [:])
        #expect(trip.issues.contains("TEMPORAL_CONFLICT"))
        #expect(trip.stops.allSatisfy { !$0.canArm })
    }

    @Test func upstreamZoneCannotOverrideTheStationZone() throws {
        var live = try Fixture.live
        live["20"]!.times[1].tz = "America/Winnipeg"
        live["20"]!.times[1].arrival?.scheduled = "2026-09-22T11:00:00-05:00"
        live["20"]!.times[1].arrival?.estimated = "2026-09-22T11:15:00-05:00"
        let trip = try Fixture.journey(live: live)
        #expect(trip.issues.contains("SCHEDULE_CONFLICT"))
        #expect(trip.stops.last?.estimatedArrival == nil)
        #expect(trip.stops.last?.canArm == false)
    }

    @Test func savedJourneysFromPreviousBuildStillDecode() throws {
        let original = try Fixture.journey()
        let bytes = try JSONEncoder().encode(original)
        var json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        json.removeValue(forKey: "untimedStops")
        let restored = try JSONDecoder().decode(Journey.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(restored.id == original.id)
        #expect(restored.stops == original.stops)
        #expect(restored.untimedStops == nil)
    }

    @Test func scheduledSecondsMatchOnlyTheirPublishedMinute() throws {
        var live = try Fixture.live
        live["20"]!.times[0].departure?.scheduled = "2026-09-22T08:00:22-04:00"
        live["20"]!.times[1].arrival?.scheduled = "2026-09-22T11:00:02-04:00"
        #expect(try Fixture.journey(live: live).issues.isEmpty)
        live["20"]!.times[1].arrival?.scheduled = "2026-09-22T10:59:59-04:00"
        #expect(try Fixture.journey(live: live).issues.contains("SCHEDULE_CONFLICT"))
    }

    @Test func untimedIntermediateStopsNeverInventAnAlarmTime() throws {
        var tables = try Fixture.tables
        tables["stops"]!.append(["stop_id": "c", "stop_code": "FLAG", "stop_name": "Arrêt sur demande"])
        tables["stop_times"]![1]["stop_sequence"] = "3"
        tables["stop_times"]!.append(["trip_id": "t", "stop_id": "c", "stop_sequence": "2", "arrival_time": "", "departure_time": ""])
        let trip = try Fixture.journey(tables: tables)
        #expect(trip.untimedStops?.first?.name == "Arrêt sur demande")
        #expect(trip.stops.count == 2)
        #expect(trip.stops.last?.canArm == true)
    }

    @Test func oceanUsesAgencyClockAndDestinationLocalZoneAcrossMidnight() throws {
        var tables = try Fixture.tables
        tables["trips"]![0]["trip_short_name"] = "15"
        tables["stops"]![0]["stop_timezone"] = "America/Halifax"
        tables["stops"]![1]["stop_timezone"] = "America/Toronto"
        tables["stop_times"]![0]["arrival_time"] = "10:30:00"
        tables["stop_times"]![0]["departure_time"] = "10:30:00"
        tables["stop_times"]![1]["arrival_time"] = "33:53:00"
        tables["stop_times"]![1]["departure_time"] = "33:53:00"
        let trip = try Fixture.journey(tables: tables, live: [:])
        #expect(trip.departure == ViaTime.instant("2026-09-22T11:30:00-03:00", zone: "America/Halifax"))
        #expect(trip.stops.last?.arrival == ViaTime.instant("2026-09-23T09:53:00-04:00"))
        #expect(trip.stops.first?.timeZone == "America/Halifax")
    }

    @Test func transcontinentalTripsRemainDiscoverableWithTheirOriginalIdentity() throws {
        var tables = try Fixture.tables
        tables["trips"]![0]["trip_short_name"] = "1"
        tables["stops"]![1]["stop_timezone"] = "America/Vancouver"
        tables["stop_times"]![1]["arrival_time"] = "107:00:00"
        tables["stop_times"]![1]["departure_time"] = "107:00:00"
        let schedule = try GTFSSchedule(tables: tables)
        let original = try Fixture.journey(tables: tables, live: [:])
        #expect(original.stops.last?.arrival == ViaTime.instant("2026-09-26T08:00:00-07:00"))
        let ongoing = try schedule.journeysAvailable(on: "2026-09-26", live: [:], receivedAt: nil, now: Fixture.now)
        #expect(ongoing.contains { $0.id == original.id && $0.serviceDate == Fixture.day })
        #expect(Set(ongoing.map(\.id)).count == ongoing.count)
        let finished = try schedule.journeysAvailable(on: "2026-09-27", live: [:], receivedAt: nil, now: Fixture.now)
        #expect(!finished.contains { $0.id == original.id })
    }

    @Test func missingAndStaleObservationUseLabelledSchedule() throws {
        var live = try Fixture.live; live["20"]!.poll = nil
        #expect(try Fixture.journey(live: live).stops.last?.source == .planned)
        #expect(try Fixture.journey(now: Fixture.now.addingTimeInterval(301)).stops.last?.source == .planned)
    }

    @Test func observationsCannotRegressOrChangeETAAtSamePoll() throws {
        var order = LiveOrdering(), live = try Fixture.live
        _ = order.validate(live)
        for shift in [-60.0, -30.0] {
            live["20"]!.poll = ViaTime.iso(Fixture.now.addingTimeInterval(shift))
            #expect(order.validate(live)["20"]!.issues.contains("OBSERVATION_REGRESSION"))
        }
        live = try Fixture.live
        live["20"]!.times[1].arrival?.estimated = "2026-09-22T11:20:00-04:00"
        for _ in 0..<2 { #expect(order.validate(live)["20"]!.issues.contains("UNORDERED_FORECAST")) }
        live["20"]!.poll = ViaTime.iso(Fixture.now.addingTimeInterval(1))
        #expect(order.validate(live)["20"]!.issues.isEmpty)
    }

    @Test func directClientSharesTransfersAndThrottlesRepeatedLoads() async throws {
        let transport = try FakeVIA()
        let client = ViaClient(transport: transport, clock: { Fixture.now })
        async let first = client.load(serviceDate: Fixture.day)
        async let second = client.load(serviceDate: Fixture.day)
        let feeds = try await [first, second]
        #expect(feeds.allSatisfy { $0.journeys.count == 1 })
        _ = try await client.load(serviceDate: Fixture.day)
        #expect(await transport.calls == [.schedule, .live])
    }

    @Test func invalidBrowsingDateDoesNotFailAConcurrentValidDate() async throws {
        let transport = try FakeVIA(delay: .milliseconds(50))
        let client = ViaClient(transport: transport, clock: { Fixture.now })
        let outside = Task { try await client.load(serviceDate: "2027-01-01") }
        while await transport.calls.isEmpty { await Task.yield() }
        let valid = try await client.load(serviceDate: Fixture.day)
        await #expect(throws: (any Error).self) { try await outside.value }
        #expect(valid.journeys.first?.number == "20")
        #expect(await transport.calls == [.schedule, .live])
    }

    @Test func persistentCacheWorksOfflineAfterRestartAndKeepsOriginalReceipt() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "cache.json")
        let transport = try FakeVIA()
        let online = ViaClient(transport: transport, cacheURL: path, clock: { Fixture.now })
        let first = try await online.load(serviceDate: Fixture.day)
        await transport.disconnect()
        let offline = ViaClient(transport: transport, cacheURL: path,
                                clock: { Fixture.now.addingTimeInterval(21700) })
        let second = try await offline.load(serviceDate: Fixture.day)
        #expect(second.journeys.first?.id == first.journeys.first?.id)
        #expect(second.receivedAt == first.receivedAt)
        #expect(second.journeys.first?.stops.last?.source == .planned)
        #expect(second.error?.contains(String(localized: "Horaires sauvegardés sur l’iPhone : actualisation indisponible.", bundle: RailLocalization.bundle)) == true)
        await #expect(throws: (any Error).self) { try await offline.load(serviceDate: "2027-01-01") }
    }

    @Test func malformedLiveStillAllowsGTFSAndColdOfflineReportsFailure() async throws {
        let transport = try FakeVIA()
        await transport.corruptLive()
        let client = ViaClient(transport: transport, clock: { Fixture.now })
        let feed = try await client.load(serviceDate: Fixture.day)
        #expect(feed.receivedAt == nil)
        #expect(feed.journeys.first?.stops.last?.source == .planned)
        #expect(feed.error != nil)
        await transport.disconnect()
        let cold = ViaClient(transport: transport)
        await #expect(throws: (any Error).self) { try await cold.load(serviceDate: Fixture.day) }
    }

    @Test func dashboardNeverLabelsTimetablesOrStaleEstimatesAsLive() throws {
        var trip = try Fixture.journey()
        let stop = try #require(trip.stops.last)
        #expect(JourneyDisplay.hasLiveEstimate(trip, now: Fixture.now))
        #expect(JourneyDisplay.arrival(stop, in: trip, now: Fixture.now) == stop.estimatedArrival)
        let stale = Fixture.now.addingTimeInterval(121)
        #expect(!WakePolicy.isEstimated(stop, in: trip, now: stale))
        #expect(JourneyDisplay.arrival(stop, in: trip, now: stale) == stop.plannedArrival)
        #expect(JourneyDisplay.status(trip, now: stale) == String(localized: "Suivi à actualiser", bundle: RailLocalization.bundle))
        trip.issues = ["SERVICE_CONFLICT"]
        #expect(!JourneyDisplay.hasLiveEstimate(trip, now: Fixture.now))
        #expect(JourneyDisplay.arrival(stop, in: trip, now: Fixture.now) == stop.plannedArrival)
        #expect(JourneyDisplay.status(trip, now: Fixture.now) == String(localized: "Desserte à vérifier", bundle: RailLocalization.bundle))
        trip.issues = []; trip.liveAvailable = false
        #expect(JourneyDisplay.status(trip, now: Fixture.now) == String(localized: "Horaire prévu", bundle: RailLocalization.bundle))
    }

    @Test func browsingAnotherDateKeepsActiveJourneyAvailableWithoutExtraTransfers() async throws {
        let transport = try FakeVIA()
        let client = ViaClient(transport: transport, clock: { Fixture.now })
        let active = try await client.load(serviceDate: Fixture.day)
        let tomorrow = try await client.load(serviceDate: "2026-09-23")
        let refreshedActive = try await client.load(serviceDate: Fixture.day)
        #expect(tomorrow.journeys.first?.serviceDate == "2026-09-23")
        #expect(tomorrow.journeys.first?.liveAvailable == false)
        #expect(refreshedActive.journeys.first?.id == active.journeys.first?.id)
        #expect(refreshedActive.journeys.first?.liveAvailable == true)
        #expect(await transport.calls == [.schedule, .live])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIA_LIVE_SMOKE"] == "1"))
    func officialSourcesWithoutAnyBackend() async throws {
        let client = ViaClient()
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(identifier: "America/Toronto")
        formatter.dateFormat = "yyyy-MM-dd"
        let feed = try await client.load(serviceDate: formatter.string(from: .now))
        #expect(!feed.journeys.isEmpty)
        #expect(feed.error == nil)
        #expect(feed.receivedAt != nil)
        for journey in feed.journeys where ["1", "2", "14", "15", "693"].contains(journey.number) {
            print("Long-distance: \(journey.number) · \(journey.serviceDate) · \(journey.origin) → \(journey.destination) · issues \(journey.issues)")
        }
        print("Direct VIA smoke: \(feed.journeys.count) journeys; \(feed.journeys.filter { $0.hasConflict(at: nil) }.count) blocked service-wide; no backend.")
    }
}
