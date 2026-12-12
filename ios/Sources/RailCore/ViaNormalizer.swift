import Foundation

struct LiveEvent: Codable, Equatable, Sendable {
    var scheduled: String?
    var estimated: String?
}

struct LiveStop: Codable, Equatable, Sendable {
    var code: String
    var tz: String?
    var arrival: LiveEvent?
    var departure: LiveEvent?
}

struct LiveTrain: Codable, Sendable {
    var instance: String
    var times: [LiveStop]
    var poll: String?
    var lat: Double?
    var lng: Double?
    var issues: [String] = []

    // Quality flags are computed on device, never accepted from the upstream JSON.
    enum CodingKeys: String, CodingKey { case instance, times, poll, lat, lng }
}

// Independently published estimates can briefly overlap at a station.
// Accept up to two minutes of overlap without changing either source timestamp.
private let estimatedTimeOverlapTolerance: TimeInterval = 120

extension GTFSSchedule {
    /// Browse a travel day, preserving the departure-day identity of ongoing trips.
    func journeysAvailable(on day: String, live: [String: LiveTrain], receivedAt: Date?, now: Date) throws -> [Journey] {
        let selected = try ViaTime.day(day)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyy-MM-dd"
        var result = try journeys(day: day, live: live, receivedAt: receivedAt, now: now)
        for offset in 1...lookbackDays {
            let previous = formatter.string(from: calendar.date(byAdding: .day, value: -offset, to: selected)!)
            let compact = previous.replacingOccurrences(of: "-", with: "")
            guard start <= compact && compact <= end else { continue }
            let candidates = try journeys(day: previous, live: live, receivedAt: receivedAt, now: now, minimumHour: (offset - 1) * 24)
            result += candidates.filter { journey in
                guard let last = journey.stops.last else { return false }
                // Calendar dates at the destination include transcontinental arrivals
                // even when local midnight differs from the agency's midnight.
                formatter.timeZone = TimeZone(identifier: last.timeZone)
                let arrivalDay = formatter.string(from: max(last.plannedArrival, last.arrival))
                formatter.timeZone = .gmt
                return arrivalDay >= day
            }
        }
        return result.sorted {
            if $0.number != $1.number { return $0.number.compare($1.number, options: .numeric) == .orderedAscending }
            return ($0.departure, $0.id) < ($1.departure, $1.id)
        }
    }

    func journeys(day: String, live: [String: LiveTrain], receivedAt: Date?, now: Date, minimumHour: Int = 0) throws -> [Journey] {
        let activeTrips = try activeTrips(on: day)
        var clocks: [String: GTFSClock] = [:]
        let numberCounts = Dictionary(grouping: activeTrips, by: { $0["trip_short_name"] ?? "" }).mapValues(\.count)
        var result: [Journey] = []
        for trip in activeTrips {
            // Optional in GTFS: VIA includes an unnumbered Dorval transfer.
            guard let number = trip["trip_short_name"],
                  number.range(of: #"^\d+(?:-\d+)*$"#, options: .regularExpression) != nil,
                  let rows = times[try trip.required("trip_id")], rows.count > 1 else { continue }
            if minimumHour > 0, let hour = rows.last?["arrival_time"]?.split(separator: ":").first.flatMap({ Int($0) }), hour < minimumHour { continue }
            guard let route = routes[try trip.required("route_id")],
                  let agency = agencies[try route.required("agency_id")] else {
                throw ViaDataError.invalid(String(localized: "agence ou route GTFS", bundle: .module))
            }
            let zone = try agency.required("agency_timezone")
            let clock = try clocks[zone] ?? GTFSClock(day: day, zone: zone)
            clocks[zone] = clock
            let stations = rows.map { self.stations[$0["stop_id"]!]! }
            let codes = try stations.map { try $0.required("stop_code") }
            var conflicts: [JourneyConflict] = []
            if numberCounts[number] != 1 {
                conflicts.append(JourneyConflict(code: "AMBIGUOUS_TRIP", kind: "AMBIGUOUS_TRIP",
                    scheduleValue: activeTrips.filter { $0["trip_short_name"] == number }
                        .compactMap { $0["trip_id"] }.sorted().joined(separator: ", ")))
            }
            if Set(codes).count != codes.count || codes.contains(where: { codeCounts[$0] != 1 }) {
                conflicts.append(JourneyConflict(code: "STOP_CODE_AMBIGUOUS", kind: "STOP_CODE_AMBIGUOUS",
                    scheduleValue: codes.joined(separator: " → ")))
            }
            let candidates = live.filter { key, train in
                train.instance == day && key.prefix(while: { $0 != " " }) == number &&
                    key.wholeMatch(of: /[0-9]+(?:-[0-9]+)*(?: \([0-9]{2}-[0-9]{2}\))?/) != nil
            }
            if candidates.count > 1 {
                conflicts.append(JourneyConflict(code: "AMBIGUOUS_LIVE_TRIP", kind: "AMBIGUOUS_LIVE_TRIP",
                    scheduleValue: "\(number) · \(day)", liveValue: candidates.keys.sorted().joined(separator: ", ")))
            }
            let pair = candidates.count == 1 ? candidates.first : nil
            if let key = pair?.key, key.contains("("), !key.hasSuffix("(\(day.suffix(5)))") {
                conflicts.append(JourneyConflict(code: "IDENTITY_UNRESOLVED", kind: "identityDate",
                    scheduleValue: day, liveValue: key))
            }
            let train = pair?.value
            conflicts += (train?.issues ?? []).map { JourneyConflict(code: $0, kind: $0) }
            let liveStops = train?.times ?? []
            // VIA publishes windows of stops for long-distance trips. Match by code,
            // accepting only a unique, ordered subset of the scheduled service.
            let liveCodes = liveStops.map(\.code)
            let indices = liveCodes.compactMap { codes.firstIndex(of: $0) }
            let unknownCodes = liveCodes.filter { !codes.contains($0) }
            let liveByCode = Dictionary(grouping: liveStops, by: \.code)
            let duplicateCodes = liveByCode.filter { $0.value.count > 1 }.keys.sorted()
            let outOfOrder = zip(indices, indices.dropFirst()).contains(where: { $0 >= $1 })
            func serviceConflict(_ kind: String, _ affected: [String] = []) -> JourneyConflict {
                JourneyConflict(code: "SERVICE_CONFLICT", kind: kind,
                                station: affected.isEmpty ? nil : affected.joined(separator: ", "),
                                scheduleValue: codes.joined(separator: " → "), liveValue: liveCodes.joined(separator: " → "))
            }
            if !unknownCodes.isEmpty { conflicts.append(serviceConflict("unknownStops", unknownCodes)) }
            if !duplicateCodes.isEmpty { conflicts.append(serviceConflict("duplicateStops", duplicateCodes)) }
            else if outOfOrder { conflicts.append(serviceConflict("stopOrder")) }
            let observation = ViaTime.instant(train?.poll)
            let usable = WakePolicy.freshness(observed: observation, received: receivedAt)?.contains(now) == true
            var stops: [StationStop] = []
            var untimedStops: [UntimedStop] = []
            var originDeparture: Date?
            var previousDeparture: Date?
            for (index, row) in rows.enumerated() {
                let station = stations[index]
                let stopID = try row.required("stop_sequence")
                guard let arrivalClock = row["arrival_time"], !arrivalClock.isEmpty,
                      let departureClock = row["departure_time"], !departureClock.isEmpty else {
                    untimedStops.append(UntimedStop(id: stopID,
                                                   code: codes[index], name: try station.required("stop_name")))
                    continue
                }
                let planned = try clock.time(arrivalClock)
                let departure = try clock.time(departureClock)
                if index == 0 { originDeparture = departure }
                if departure < planned || previousDeparture.map({ planned < $0 }) == true {
                    conflicts.append(JourneyConflict(code: "TEMPORAL_CONFLICT", kind: "plannedOrder",
                        station: station["stop_name"],
                        scheduleValue: [previousDeparture.map(ViaTime.iso), ViaTime.iso(planned), ViaTime.iso(departure)]
                            .compactMap { $0 }.joined(separator: " → ")))
                }
                previousDeparture = departure
                let current = liveByCode[codes[index]]?.first
                let stationZone = station["stop_timezone"].flatMap { $0.isEmpty ? nil : $0 } ?? zone
                guard TimeZone(identifier: stationZone) != nil else {
                    throw ViaDataError.invalid(String(localized: "fuseau de gare", bundle: .module))
                }
                // Offset validation uses the station's published GTFS zone;
                // upstream metadata cannot redefine where this station is.
                let estimate = ViaTime.instant(current?.arrival?.estimated, zone: stationZone)
                let departureEstimate = ViaTime.instant(current?.departure?.estimated, zone: stationZone)
                if let current {
                    for (kind, raw, expected) in [("arrival", current.arrival?.scheduled, planned), ("departure", current.departure?.scheduled, departure)] {
                        if let raw, !ViaTime.matchesSchedule(raw, expected: expected, zone: stationZone) {
                            conflicts.append(JourneyConflict(code: "SCHEDULE_CONFLICT", kind: kind,
                                station: "\(station["stop_name"] ?? codes[index]) (\(codes[index])) · \(stationZone)",
                                scheduleValue: JourneyConflict.scheduledTime(expected, zone: stationZone), liveValue: raw))
                        }
                    }
                    if index == 0 && !ViaTime.matchesSchedule(current.departure?.scheduled, expected: departure, zone: stationZone) {
                        conflicts.append(JourneyConflict(code: "IDENTITY_UNRESOLVED", kind: "identityDeparture",
                            station: station["stop_name"], scheduleValue: JourneyConflict.scheduledTime(departure, zone: stationZone),
                            liveValue: current.departure?.scheduled ?? String(localized: "Valeur absente", bundle: .module)))
                    }
                    if let estimate, let departureEstimate,
                       estimate.timeIntervalSince(departureEstimate) > estimatedTimeOverlapTolerance {
                        conflicts.append(JourneyConflict(code: "TEMPORAL_CONFLICT", kind: "estimatedOrder",
                            stopID: stopID, station: station["stop_name"],
                            liveValue: "\(ViaTime.iso(estimate)) → \(ViaTime.iso(departureEstimate))"))
                    }
                }
                stops.append(StationStop(id: stopID, code: codes[index],
                                         name: try station.required("stop_name"), timeZone: stationZone,
                                         plannedArrival: planned, estimatedArrival: estimate,
                                         source: estimate != nil && usable ? .estimated : .planned, canArm: index > 0))
            }
            // A trip needs published endpoint times to offer an arrival alarm.
            guard let departure = originDeparture, stops.last?.code == codes.last else { continue }
            let issues = Set(conflicts.map(\.code)).sorted()
            for index in stops.indices where conflicts.contains(where: { $0.blocks(stops[index].id) }) {
                stops[index].canArm = false
            }
            var position: Position?
            if let lat = train?.lat, let lng = train?.lng, lat.isFinite, lng.isFinite,
               (-90...90).contains(lat), (-180...180).contains(lng) {
                position = Position(latitude: lat, longitude: lng)
            }
            let id = ["via", number, day, codes[0], codes[codes.count - 1], ViaTime.iso(departure)].joined(separator: ":")
            result.append(Journey(id: id, number: number, serviceDate: day,
                                  origin: try stations[0].required("stop_name"),
                                  destination: try stations[stations.count - 1].required("stop_name"),
                                  departure: departure, stops: stops, untimedStops: untimedStops, position: position,
                                  positionObservedAt: position == nil ? nil : observation,
                                  observedAt: observation, receivedAt: receivedAt,
                                  issues: issues, liveAvailable: train != nil, conflicts: conflicts))
        }
        return result
    }
}

struct LiveOrdering: Codable, Sendable {
    private var accepted: [String: LiveTrain] = [:]

    mutating func validate(_ incoming: [String: LiveTrain]) -> [String: LiveTrain] {
        var result = incoming
        for (key, var train) in incoming {
            let identity = key + ":" + train.instance
            if let previous = accepted[identity], let old = ViaTime.instant(previous.poll),
               let new = ViaTime.instant(train.poll) {
                if new < old { train.issues.append("OBSERVATION_REGRESSION") }
                else if new == old && train.times != previous.times { train.issues.append("UNORDERED_FORECAST") }
            }
            if train.issues.isEmpty && (ViaTime.instant(train.poll) != nil || accepted[identity] == nil) {
                accepted[identity] = train
            }
            result[key] = train
        }
        let keys = Set(incoming.map { $0.key + ":" + $0.value.instance })
        accepted = accepted.filter { keys.contains($0.key) }
        return result
    }
}
