import Foundation
import Observation

public struct DeviceAlarm: Equatable, Sendable {
    public var id: UUID
    public var date: Date
    public var ringing: Bool
    public init(id: UUID, date: Date, ringing: Bool = false) {
        self.id = id; self.date = date; self.ringing = ringing
    }

    fileprivate func matches(id: UUID?, date: Date) -> Bool {
        !ringing && self.id == id && abs(self.date.timeIntervalSince(date)) < 1
    }
}

@MainActor public protocol AlarmDriver {
    func authorize() async throws
    func alarms() throws -> [DeviceAlarm]
    func schedule(id: UUID, date: Date, station: String) async throws
    func cancel(id: UUID) throws
}

public struct WakeSession: Codable, Sendable {
    public var generation: UUID
    public var journey: Journey
    public var stopID: String
    public var leadMinutes: Int
    public var desiredDate: Date
    public var active: Bool
    public var stopRequested = false
    public var alarmIDs: [UUID]
    public var primaryID: UUID?
    public var pendingID: UUID?
    public var verifiedAt: Date?
    public var stop: StationStop? { journey.stops.first { $0.id == stopID } }
}

@MainActor public protocol WakePersistence {
    func load() throws -> WakeSession?
    func save(_ session: WakeSession) throws
}

@MainActor @Observable public final class AlarmController {
    public private(set) var session: WakeSession?
    public private(set) var observed: [DeviceAlarm] = []
    public private(set) var isBusy = false
    public private(set) var status = String(localized: "Aucun réveil actif", bundle: .module)
    public private(set) var error: String?

    /// A pending replacement may still have the previous trip’s alarm on the device.
    public var verifiedAlarm: DeviceAlarm? {
        guard let session, session.active, !session.stopRequested, session.pendingID == nil,
              observed.count == 1, let alarm = observed.first,
              alarm.matches(id: session.primaryID, date: session.desiredDate) else { return nil }
        return alarm
    }

    private let driver: any AlarmDriver
    private let persistence: any WakePersistence

    public init(driver: any AlarmDriver, persistence: any WakePersistence) {
        self.driver = driver
        self.persistence = persistence
        do { session = try persistence.load() }
        catch { self.error = String(localized: "Lecture du réveil sauvegardé impossible : \(String(error.localizedDescription))", bundle: .module) }
    }

    private func persist(_ value: WakeSession) throws {
        try persistence.save(value)
        session = value
    }

    public func reconcile() {
        guard !isBusy else { return }
        do { try refresh() }
        catch {
            observed = []
            status = String(localized: "État actuel inconnu", bundle: .module)
            self.error = error.localizedDescription
        }
    }

    private func refresh() throws {
        guard var current = session else { return }
        let all = try driver.alarms()
        observed = all.filter { current.alarmIDs.contains($0.id) }
        if current.stopRequested {
            for alarm in observed { try driver.cancel(id: alarm.id) }
            observed = try driver.alarms().filter { current.alarmIDs.contains($0.id) }
            guard observed.isEmpty else { throw WakeError.unverified }
            current.verifiedAt = .now
            try persist(current)
            status = String(localized: "Réveil arrêté", bundle: .module)
        } else if !current.active {
            status = observed.contains(where: { $0.ringing }) ? String(localized: "Sonnerie en cours", bundle: .module) :
                String(localized: "Réveil terminé — réactivation nécessaire", bundle: .module)
        } else if let pending = current.pendingID,
                  !observed.contains(where: { $0.ringing }),
                  observed.contains(where: { $0.matches(id: pending, date: current.desiredDate) }) {
            // A crash between scheduling and persistence can be recovered from the OS.
            for alarm in observed where alarm.id != pending { try driver.cancel(id: alarm.id) }
            observed = try driver.alarms().filter { current.alarmIDs.contains($0.id) }
            guard observed.count == 1, observed.first?.matches(id: pending, date: current.desiredDate) == true else {
                throw WakeError.unverified
            }
            current.primaryID = pending
            current.pendingID = nil
            current.alarmIDs = [pending]
            current.verifiedAt = .now
            try persist(current)
            status = String(localized: "Programmation vérifiée", bundle: .module)
        } else if observed.contains(where: { $0.ringing }) {
            current.active = false
            try persist(current)
            // Do not stop a ringing alarm merely because it was observed.
            status = String(localized: "Sonnerie en cours — réactivation ensuite nécessaire", bundle: .module)
        } else if observed.isEmpty {
            current.active = false
            try persist(current)
            status = String(localized: "Alarme absente — réactivation nécessaire", bundle: .module)
        } else {
            current.verifiedAt = verifiedAlarm == nil ? nil : .now
            try persist(current)
            if observed.count > 1 {
                status = String(localized: "Plusieurs alarmes — arrêt ou modification nécessaire", bundle: .module)
            } else if current.verifiedAt != nil {
                status = String(localized: "Programmation vérifiée", bundle: .module)
            } else {
                status = String(localized: "Modification non appliquée — heure enregistrée conservée", bundle: .module)
            }
        }
    }

    public func activate(journey: Journey, stopID: String, leadMinutes: Int,
                         immediate: Bool = false, now: Date = .now) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        error = nil
        do {
            func requestedDate(at instant: Date) throws -> Date {
                let desired = try WakePolicy.alarmDate(for: journey, stopID: stopID, leadMinutes: leadMinutes, now: instant)
                guard desired > instant || immediate else { throw WakeError.immediateConfirmation }
                return desired > instant ? desired : instant.addingTimeInterval(5)
            }
            _ = try requestedDate(at: now)
            try await driver.authorize()
            let desired = try requestedDate(at: max(now, .now))
            let previousIDs = session?.alarmIDs ?? []
            let current = WakeSession(generation: UUID(), journey: journey, stopID: stopID,
                                      leadMinutes: leadMinutes,
                                      desiredDate: desired,
                                      active: true, alarmIDs: previousIDs)
            try await replace(current)
        } catch {
            self.error = error.localizedDescription
            try? refresh()
        }
    }

    private func replace(_ value: WakeSession) async throws {
        let previous = session
        var current = value
        let newID = UUID()
        current.pendingID = newID
        current.alarmIDs.append(newID)
        // Persist intent before OS mutation, and keep the old alarm until the new one is read back.
        try persist(current)
        do {
            try await driver.schedule(id: newID, date: current.desiredDate,
                                      station: current.stop?.name ?? String(localized: "Gare suivie", bundle: .module))
        } catch {
            // A driver can throw after installing the alarm. Roll back only when
            // the OS confirms that the replacement was never installed.
            let schedulingError = error
            let installed = try driver.alarms()
            if !installed.contains(where: { $0.id == newID }) {
                if let previous { try persist(previous) }
                throw schedulingError
            }
        }
        try refresh()
        guard verifiedAlarm?.id == newID else {
            throw WakeError.unverified
        }
        error = nil
    }

    public func apply(journey: Journey, now: Date = .now) async {
        guard !isBusy, session?.active == true else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try refresh()
            guard var current = session, let existing = verifiedAlarm, existing.date > now else { return }
            if journey.id == current.journey.id, journey.observedAt == current.journey.observedAt,
               let stop = current.stop, journey.stops.contains(stop),
               WakePolicy.isEstimated(stop, in: journey, now: now) {
                // A fresh download can repeat the same observation without extending its lifetime.
                if let receipt = journey.receivedAt, receipt > (current.journey.receivedAt ?? .distantPast) {
                    current.journey.receivedAt = receipt
                    try persist(current)
                }
                return
            }
            guard WakePolicy.acceptUpdate(previous: current.journey, incoming: journey,
                                          stopID: current.stopID, now: now),
                  let stop = journey.stops.first(where: { $0.id == current.stopID }) else {
                status = String(localized: "Mise à jour inexploitable — heure programmée conservée", bundle: .module)
                return
            }
            let desired = try WakePolicy.desiredDate(arrival: stop.arrival,
                                                    leadMinutes: current.leadMinutes)
            guard desired > now else {
                status = String(localized: "Avance devenue impossible — confirmez une sonnerie immédiate", bundle: .module)
                return // The feed does not establish that the station is still ahead.
            }
            current.journey = journey
            current.desiredDate = desired
            if abs(existing.date.timeIntervalSince(desired)) < 1 {
                try persist(current)
                return
            }
            try await replace(current)
        } catch {
            self.error = error.localizedDescription
            try? refresh()
        }
    }

    public func stop() {
        guard !isBusy, var current = session else { return }
        do {
            current.active = false
            current.stopRequested = true
            current.generation = UUID()
            try persist(current) // Stops survive a failed cancellation or process interruption.
            try refresh()
            error = nil
        } catch {
            status = String(localized: "Arrêt non confirmé", bundle: .module)
            self.error = error.localizedDescription
        }
    }
}
