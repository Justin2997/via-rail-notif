import RailCore
import SwiftUI

struct AlarmEditor: View {
    @Bindable var model: JourneyModel
    @State private var choosing = false
    @State private var confirmImmediate = false
    @State private var leadText: String
    @FocusState private var editingLead: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss

    init(model: JourneyModel) {
        self.model = model
        _leadText = State(initialValue: String(model.leadMinutes))
    }

    private var invalidLead: Bool { !(1...1440).contains(model.leadMinutes) }

    var body: some View {
        if let journey = model.selected {
            editor(for: journey)
        } else {
            AlarmTrainPicker(model: model)
        }
    }

    private func editor(for journey: Journey) -> some View {
        NavigationStack {
            List {
                Section(String(localized: "Votre trajet")) {
                    Button { choosing = true } label: {
                        LabeledContent(String(localized: "Train \(String(journey.number))"), value: String(localized: "Changer"))
                    }
                    Text("\(journey.origin) → \(journey.destination)")
                        .font(.subheadline).foregroundStyle(Color("SecondaryText"))
                    Text(railServiceDate(journey.serviceDate)).font(.caption).foregroundStyle(Color("SecondaryText"))
                    if let untimed = journey.untimedStops, !untimed.isEmpty {
                        Text(String(localized: "Certaines gares n’ont pas d’heure publiée et ne permettent pas de programmer un réveil."))
                            .font(.caption).foregroundStyle(Color("SecondaryText"))
                    }
                    Picker(String(localized: "Me réveiller avant"), selection: $model.stopID) {
                        ForEach(journey.stops.dropFirst()) {
                            Text($0.name).tag($0.id)
                        }
                    }
                }.listRowBackground(Color("WakeSurface"))
                Section {
                    AnyLayout(typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 8))) {
                        ForEach([10, 15, 30], id: \.self) { minutes in
                            Button {
                                leadText = String(minutes)
                                model.leadMinutes = minutes
                                editingLead = false
                            } label: {
                                Text("\(minutes) min")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity, minHeight: 52)
                                    .foregroundStyle(model.leadMinutes == minutes ? Color(red: 0.04, green: 0.07, blue: 0.1) : Color("WakeInk"))
                                    .background(model.leadMinutes == minutes ? Color("WakeGold") : Color("WakeBackground"),
                                                in: RoundedRectangle(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(model.leadMinutes == minutes ? .isSelected : [])
                        }
                    }.listRowSeparator(.hidden)
                    HStack {
                        Text(String(localized: "Autre avance"))
                        Spacer()
                        TextField(String(localized: "Minutes"), text: Binding(
                            get: { leadText },
                            set: {
                                leadText = $0
                                model.leadMinutes = Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                            }))
                            .keyboardType(.numberPad).focused($editingLead)
                            .multilineTextAlignment(.trailing)
                            .frame(minWidth: 60)
                            .accessibilityLabel(String(localized: "Avance en minutes"))
                            .accessibilityHint(invalidLead ? WakeError.invalidLead.localizedDescription : "")
                            .accessibilityIdentifier("alarm-lead-minutes")
                        Text("min").foregroundStyle(Color("SecondaryText"))
                    }
                    if invalidLead {
                        Label(WakeError.invalidLead.localizedDescription, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(Color("StatusWarning"))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("alarm-lead-error")
                    }
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        let desired = try? WakePolicy.alarmDate(for: journey, stopID: model.stopID,
                                                               leadMinutes: model.leadMinutes, now: context.date)
                        let blocked = journey.hasConflict(at: model.stopID)
                        if let stop = model.stop {
                            let estimated = WakePolicy.isEstimated(stop, in: journey, now: context.date)
                            let arrival = estimated ? stop.arrival : stop.plannedArrival
                            LabeledContent(estimated ? String(localized: "Arrivée estimée") : String(localized: "Arrivée prévue")) {
                                Text(railTime(arrival, zone: stop.timeZone, includeDate: true)).foregroundStyle(.primary)
                            }
                            if let desired {
                                LabeledContent(String(localized: "Réveil souhaité")) {
                                    Text(railTime(desired, zone: stop.timeZone, includeDate: true)).foregroundStyle(.primary)
                                }.fontWeight(.semibold)
                            }
                            if !blocked, stop.source == .estimated, !estimated {
                                Text(WakeError.stale.localizedDescription)
                                    .font(.footnote).foregroundStyle(Color("StatusWarning"))
                                Button(String(localized: "Actualiser")) { Task { await model.load() } }
                                    .disabled(model.isLoading)
                            }
                        }
                        Button {
                            editingLead = false
                            if let desired, desired <= .now { confirmImmediate = true }
                            else { Task { await activate() } }
                        } label: {
                            Label(model.alarm.session?.active == true ? String(localized: "Modifier le réveil") : String(localized: "Activer le réveil"), systemImage: "alarm")
                                .frame(maxWidth: .infinity)
                        }.buttonStyle(WakePrimaryButtonStyle())
                            .disabled(model.alarm.isBusy || desired == nil)
                            .accessibilityIdentifier("activate-alarm")
                        if blocked {
                            Label(String(localized: "VIA ne confirme pas l’heure à cette gare. Réveil indisponible."), systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(Color("StatusWarning"))
                        }
                    }
                    if !journey.issues.isEmpty { ConflictDetailsView(journey: journey) }
                } header: {
                    Text(String(localized: "Avance du réveil"))
                } footer: {
                    Text(String(localized: "L’alarme est enregistrée après activation. Un réveil existant reste actif jusque-là."))
                }.listRowBackground(Color("WakeSurface"))
                if let error = model.alarm.error {
                    Section { Text(error).font(.footnote).foregroundStyle(.red) }
                }
                Section {
                    InformationButton()
                }.listRowBackground(Color("WakeSurface"))
            }
            .scrollContentBackground(.hidden)
            .onChange(of: model.leadMinutes) { _, minutes in
                if (Int(leadText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) != minutes {
                    leadText = String(minutes)
                }
            }
            .background { CanadianNatureBackground() }
            .navigationTitle(String(localized: "Votre réveil"))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $choosing) { AlarmTrainPicker(model: model) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Fermer")) { dismiss() }
                        .disabled(model.alarm.isBusy)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer(); Button(String(localized: "Terminé")) { editingLead = false }
                }
            }
            .confirmationDialog(String(localized: "L’avance est déjà impossible"), isPresented: $confirmImmediate, titleVisibility: .visible) {
                Button(String(localized: "La gare est à venir : sonner maintenant")) { Task { await activate(immediate: true) } }
            } message: {
                Text(String(localized: "Une alarme sera demandée dans cinq secondes. Confirmez que la gare est encore à venir, ou modifiez l’avance."))
            }
        }
    }

    private func activate(immediate: Bool = false) async {
        await model.activate(immediate: immediate)
        if model.alarm.error == nil, model.alarm.verifiedAlarm != nil {
            dismiss()
        }
    }

}

private struct InformationButton: View {
    @State private var showing = false

    var body: some View {
        Button(String(localized: "Confidentialité et sources")) { showing = true }
            .font(.footnote)
            .sheet(isPresented: $showing) { AppInformationView() }
    }
}

private struct AlarmTrainPicker: View {
    @Bindable var model: JourneyModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    DatePicker(String(localized: "Date du voyage"), selection: $model.date, displayedComponents: .date)
                        .environment(\.timeZone, TimeZone(identifier: "America/Toronto")!)
                        .disabled(model.isLoading)
                    if model.isLoading { ProgressView(String(localized: "Chargement VIA…")) }
                    if let error = model.error { Text(error).font(.footnote).foregroundStyle(Color("SecondaryText")) }
                    if model.selected == nil { InformationButton() }
                }
                let results = model.filtered
                ForEach(results, id: \.journey.id) { result in
                    Button {
                        let changing = model.selected != nil
                        model.selected = result.journey
                        model.stopID = result.stop.id
                        if changing { dismiss() }
                    } label: { TrainRow(journey: result.journey, stop: result.stop) }
                        .foregroundStyle(.primary)
                }
                if results.isEmpty && !model.isLoading {
                    Text(String(localized: "Aucun train pour cette recherche.")).foregroundStyle(Color("SecondaryText"))
                    Button(String(localized: "Actualiser")) { Task { await model.load() } }
                }
            }
            .scrollContentBackground(.hidden)
            .background { CanadianNatureBackground() }
            .navigationTitle(String(localized: "Choisir un train"))
            .searchable(text: $model.number, prompt: String(localized: "Train ou gare"))
            .toolbar { Button(String(localized: "Fermer")) { dismiss() } }
            .onChange(of: model.serviceDate) { _, _ in Task { await model.load() } }
            .task { if model.feedDate != model.serviceDate { await model.load() } }
        }
    }
}

private struct ConflictDetailsView: View {
    let journey: Journey

    var body: some View {
        DisclosureGroup(String(localized: "Détails du conflit")) {
            VStack(alignment: .leading, spacing: 16) {
                Text("\(journey.number) · \(journey.serviceDate)")
                    .fontWeight(.semibold)
                ForEach(Array(journey.conflictDetails.enumerated()), id: \.offset) { _, conflict in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(conflict.explanation).fontWeight(.semibold)
                        if let station = conflict.station {
                            Text(station)
                        }
                        if let value = conflict.scheduleValue {
                            Text(String(localized: "Horaire publié (VIA GTFS)")).fontWeight(.medium)
                            Text(value).foregroundStyle(Color("SecondaryText"))
                        }
                        if let value = conflict.liveValue {
                            Text(String(localized: "Suivi en direct (VIA)")).fontWeight(.medium)
                            Text(value).foregroundStyle(Color("SecondaryText"))
                        }
                        Text(conflict.code)
                            .font(.caption2.monospaced())
                            .foregroundStyle(Color("SecondaryText"))
                    }
                }
            }
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.vertical, 8)
        }
        .accessibilityIdentifier("alarm-conflict-details")
    }
}
