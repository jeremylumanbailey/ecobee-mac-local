import SwiftUI
import LocalCore

struct ComfortSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State<Bool> private var confirmClose = false
    private var dirty: Bool { model.comfortDrafts.values.contains { $0.dirty } }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Comfort Settings").font(.title2.bold())
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button("Done") {
                    if dirty { confirmClose = true } else { model.closeComfortSettings() }
                }.disabled(model.busy)
            }
            Text("Edit the stored heating and cooling temperatures for Home, Away, and Sleep. Saving an active profile may change how your system operates immediately.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("Custom comfort profiles and the weekly schedule are not available through this editor. Saving does not select a profile or create a hold.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if model.demo { Label("Demo · no real changes", systemImage: "play.rectangle") }
                else if !model.connected { Label("Disconnected · reconnect before editing", systemImage: "wifi.exclamationmark").foregroundStyle(.orange) }
                else if model.hasUnsavedPairing { Text("Save your pairing to Keychain before editing.").foregroundStyle(.orange) }
                else { Text(model.snapshot?.thermostats.first?.name ?? "Thermostat").foregroundStyle(.secondary) }
                Spacer()
                Text(model.unit.symbol).foregroundStyle(.secondary)
                Button("Reload readings") { Task { await model.reloadComfortSettings() } }
                    .disabled(model.busy || (!model.connected && !model.demo))
            }.font(.callout)
            if let error = model.comfortError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.comfortLoading {
                Spacer(); HStack { Spacer(); ProgressView("Reading comfort temperatures…"); Spacer() }; Spacer()
            } else if let state = model.comfortSettings {
                if !model.comfortFresh { Text("These readings need to be reloaded before editing.").foregroundStyle(.orange).font(.callout) }
                ScrollView {
                    VStack(spacing: 14) {
                        ForEach(state.profiles) { profile in
                            ComfortProfileCard(profile: profile, active: state.activeProfile == profile.id)
                        }
                    }.padding(.trailing, 4)
                }
            } else {
                Spacer()
                Text("Comfort readings are unavailable. Reconnect and choose Reload readings.").foregroundStyle(.secondary)
                Spacer()
            }
        }.padding(24).frame(width: 700, height: 720)
            .interactiveDismissDisabled(model.busy || dirty)
            .alert("Discard unsaved comfort edits?", isPresented: $confirmClose) {
                Button("Keep editing", role: .cancel) {}
                Button("Discard and close", role: .destructive) { model.closeComfortSettings() }
            } message: { Text("Your unsaved edits will be discarded. Values already saved on the thermostat remain unchanged.") }
    }
}

private struct ComfortProfileCard: View {
    @EnvironmentObject private var model: AppModel
    let profile: ComfortProfile
    let active: Bool
    private var draft: ComfortDraft { model.comfortDrafts[profile.id] ?? ComfortDraft(profile: profile) }
    private var validation: String? { draft.validationMessage(for: profile) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(profile.name, systemImage: profile.id == "home" ? "house" : (profile.id == "away" ? "figure.walk" : "moon"))
                    .font(.headline)
                Spacer()
                if active && model.connected && model.comfortFresh { Text("Active at last read").font(.caption).foregroundStyle(.secondary) }
            }
            HStack(alignment: .top, spacing: 20) {
                temperatureField("Heating", heating: true, field: profile.heat, value: draft.heat)
                temperatureField("Cooling", heating: false, field: profile.cool, value: draft.cool)
            }
            if let validation {
                Text(validation).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let message = model.comfortMessages[profile.id] {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if draft.dirty {
                Text("Latest thermostat reading: heat \(model.unit.text(profile.heat.value)), cool \(model.unit.text(profile.cool.value)).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Discard") { model.discardComfort(profileID: profile.id) }
                    .disabled(model.busy || !draft.dirty).accessibilityLabel("Discard \(profile.name) edits")
                Button(model.savingComfortProfile == profile.id ? "Saving…" : "Save") {
                    Task { await model.saveComfort(profileID: profile.id) }
                }.buttonStyle(.borderedProminent)
                    .disabled(!model.canEditComfort || !draft.dirty || validation != nil)
                    .accessibilityLabel("Save \(profile.name) comfort temperatures")
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.gray.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }
    private func temperatureField(_ title: String, heating: Bool, field: ComfortField, value: Double?) -> some View {
        func canStep(_ direction: Double) -> Bool {
            guard let value else { return false }
            return ComfortDraft.adjusted(value, direction: direction, unit: model.unit, field: field) != value
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button { model.adjustComfort(profileID: profile.id, heating: heating, direction: -1) } label: { Image(systemName: "minus") }
                    .disabled(!canStep(-1))
                    .accessibilityLabel("Decrease \(profile.name) \(title.lowercased()) temperature")
                Text(model.unit.text(value)).font(.title3).monospacedDigit().frame(minWidth: 70)
                    .accessibilityLabel("\(profile.name) \(title.lowercased()) \(model.unit.text(value)) \(model.unit.symbol)")
                Button { model.adjustComfort(profileID: profile.id, heating: heating, direction: 1) } label: { Image(systemName: "plus") }
                    .disabled(!canStep(1))
                    .accessibilityLabel("Increase \(profile.name) \(title.lowercased()) temperature")
            }.disabled(!model.canEditComfort || !profile.readable || !field.editable)
            if let reason = field.reason {
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let low = field.metadata?.minimum, let high = field.metadata?.maximum {
                Text("\(model.unit.text(low))–\(model.unit.text(high))").font(.caption).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
