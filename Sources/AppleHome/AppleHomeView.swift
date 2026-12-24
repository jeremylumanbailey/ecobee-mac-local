import SwiftUI
import LocalCore

private let homeMint = Color(red: 0.58, green: 0.87, blue: 0.71)
private let homeCanvas = Color(red: 0.075, green: 0.095, blue: 0.085)
private let homePanel = Color(red: 0.12, green: 0.15, blue: 0.13)

struct AppleHomeView: View {
    @EnvironmentObject private var model: AppleHomeModel
    @AppStorage("appleHome.displayUnit") private var storedUnit = DisplayUnit.fahrenheit.rawValue
    @State private var requestedAccess = false
    private var unit: DisplayUnit { DisplayUnit(rawValue: storedUnit) ?? .fahrenheit }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                if !requestedAccess { welcome } else {
                    connectionStatus
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true).homeCard()
                    }
                    if !model.homes.isEmpty { selectors }
                    if let snapshot = model.snapshot {
                        ForEach(snapshot.thermostats) { thermostat in
                            AppleHomeThermostatCard(thermostat: thermostat, unit: unit).id(thermostat.id)
                        }
                        HStack {
                            Text(snapshot.model)
                            Spacer()
                            if !snapshot.firmware.isEmpty { Text("Firmware \(snapshot.firmware)") }
                        }.font(.caption).foregroundStyle(.secondary)
                    } else if !model.busy { emptyState }
                    Text("Apple Home manages access to your existing thermostat. This connection does not change its pairing or remove it from your Home.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(30).frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
        }.background(homeCanvas.ignoresSafeArea()).preferredColorScheme(.dark).tint(homeMint)
    }
    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "house.fill").font(.system(size: 30)).foregroundStyle(homeMint)
            VStack(alignment: .leading, spacing: 4) {
                Text("ecobee local").font(.title.bold())
                Text("APPLE HOME COMPANION").font(.system(size: 9, weight: .semibold))
                    .tracking(1.6).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Picker("Temperature unit", selection: $storedUnit) {
                Text("°F").tag(DisplayUnit.fahrenheit.rawValue)
                Text("°C").tag(DisplayUnit.celsius.rawValue)
            }.pickerStyle(.segmented).frame(width: 105)
        }
    }
    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Use your existing Apple Home").font(.title2.bold())
            Text("Choose a thermostat that is already in Apple Home. No setup code or new thermostat pairing is needed.").foregroundStyle(.secondary)
            Text("Your Mac must have access to that Home through your Apple Account. When prompted, allow Ecobee Local to access your Home data.").foregroundStyle(.secondary)
            Button("Continue with Apple Home") { requestedAccess = true; model.start() }.buttonStyle(.borderedProminent)
            Text("If your thermostat is paired directly to Ecobee Local or another controller and is not in Apple Home, use that existing connection instead.")
                .font(.caption).foregroundStyle(.secondary)
        }.fixedSize(horizontal: false, vertical: true).homeCard()
    }
    private var connectionStatus: some View {
        HStack(spacing: 12) {
            if model.busy { ProgressView().accessibilityLabel("Connecting or updating thermostat") }
            else { Image(systemName: model.connected ? "checkmark.shield" : "house").foregroundStyle(homeMint) }
            Text(model.status).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Refresh") { Task { await model.refresh() } }.disabled(model.busy || model.selectedThermostatID == nil)
        }.homeCard()
    }
    private var selectors: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Home", selection: Binding<String?>(get: { model.selectedHomeID }, set: { if let id = $0 { model.selectHome(id) } })) {
                Text("Choose a home").tag(String?.none)
                ForEach(model.homes) { home in Text(home.name).tag(Optional(home.id)) }
            }
            if !model.thermostats.isEmpty {
                Picker("Thermostat", selection: Binding<String?>(get: { model.selectedThermostatID }, set: { if let id = $0 { model.selectThermostat(id) } })) {
                    Text("Choose a thermostat").tag(String?.none)
                    ForEach(model.thermostats) { thermostat in Text(thermostat.name).tag(Optional(thermostat.id)) }
                }
            }
        }.disabled(model.busy).homeCard()
    }
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.homes.isEmpty ? "No Apple Home is available" : "Choose an available Ecobee thermostat").font(.headline)
            Text(model.homes.isEmpty
                 ? "Check that the Home is visible in Apple's Home app on this Mac and that access is enabled in System Settings → Privacy & Security → HomeKit. Then try again."
                 : "If your thermostat is missing, check its access and connection in Apple's Home app. Only Ecobee thermostat accessories exposed by Apple Home are listed.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Try again") { model.start() }.buttonStyle(.bordered)
        }.fixedSize(horizontal: false, vertical: true).homeCard()
    }
}

private struct AppleHomeThermostatCard: View {
    @EnvironmentObject private var model: AppleHomeModel
    let thermostat: LocalThermostat
    let unit: DisplayUnit
    @State private var mode = 0
    @State private var target = 22.0
    @State private var heat = 20.0
    @State private var cool = 24.0
    @State private var edited = false
    @State private var fanRequest: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var canControl: Bool { model.connected && !model.busy }
    private var hasRequiredReadings: Bool {
        switch mode {
        case 0: return true
        case 3: return (thermostat.fields["heat"] == nil || thermostat.heat != nil) && (thermostat.fields["cool"] == nil || thermostat.cool != nil)
        default: return thermostat.fields["target"] == nil || thermostat.target != nil
        }
    }
    private var crossedThresholds: Bool { mode == 3 && heat >= cool }
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Text(thermostat.name).font(.headline)
                Spacer()
                Text(model.connected ? thermostat.stateName : "Readings unavailable").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                systemIndicator.frame(maxWidth: .infinity)
                VStack(spacing: 6) {
                    Text("INDOOR TEMPERATURE").font(.system(size: 10, weight: .semibold)).tracking(1.7).foregroundStyle(.secondary)
                    Text(unit.text(model.connected ? thermostat.current : nil))
                        .font(.system(size: 72, weight: .light, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                    HStack(spacing: 12) {
                        if model.connected, let humidity = thermostat.humidity { Label("\(Int(humidity))%", systemImage: "humidity") }
                        Text(unit.symbol)
                    }.font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
                fanIndicator.frame(maxWidth: .infinity)
            }
            if !thermostat.allowedModes.isEmpty {
                Picker("System mode", selection: $mode) {
                    ForEach(thermostat.allowedModes, id: \.self) { value in Text(LocalThermostat.modeNames[value] ?? "Unknown").tag(value) }
                }.pickerStyle(.segmented).disabled(!canControl)
                    .onChange(of: mode) { _, value in if value != Int(thermostat.mode ?? -1) { edited = true } }
            }
            if mode == 3 {
                HStack(spacing: 12) {
                    if thermostat.fields["heat"] != nil, thermostat.heat != nil { temperatureControl("Heat to", field: "heat", value: $heat) }
                    if thermostat.fields["cool"] != nil, thermostat.cool != nil { temperatureControl("Cool to", field: "cool", value: $cool) }
                }
            } else if mode != 0, thermostat.fields["target"] != nil, thermostat.target != nil {
                temperatureControl("Target temperature", field: "target", value: $target)
            }
            if crossedThresholds { Text("The heating target must be below the cooling target.").font(.callout).foregroundStyle(.orange) }
            if !hasRequiredReadings { Text("Refresh to retrieve temperature settings before applying changes.").font(.callout).foregroundStyle(.secondary) }
            HStack {
                if edited { Button("Discard changes") { sync() }.disabled(model.busy) }
                Spacer()
                Button("Apply changes") { applyDraft() }.buttonStyle(.borderedProminent).disabled(!canControl || !edited || !hasRequiredReadings || crossedThresholds)
            }
            Text("Only controls exposed by Apple Home are available here. Temperature changes follow your thermostat's hold settings.")
                .font(.caption).foregroundStyle(.secondary)
            if thermostat.fields["fan"] != nil { Divider(); fanControls }
        }.homeCard()
            .onAppear { sync() }
            .onChange(of: thermostat.mode) { _, _ in if !edited { sync() } }
            .onChange(of: thermostat.target) { _, _ in if !edited { sync() } }
            .onChange(of: thermostat.heat) { _, _ in if !edited { sync() } }
            .onChange(of: thermostat.cool) { _, _ in if !edited { sync() } }
            .onChange(of: model.connected) { _, _ in sync() }
    }
    private var systemIndicator: some View {
        let status = thermostat.systemIndicator(isCurrent: model.connected)
        return VStack(spacing: 10) {
            Text("SYSTEM").font(.system(size: 10, weight: .semibold)).tracking(1.7).foregroundStyle(.secondary)
            Group {
                switch status {
                case .off: Text("OFF").foregroundStyle(.gray)
                case .cooling(let active): Image(systemName: "snowflake").foregroundStyle(active ? Color.blue : .gray)
                case .heating(let active): Image(systemName: "flame.fill").foregroundStyle(active ? Color.red : .gray)
                case .automaticIdle: HStack(spacing: 6) { Image(systemName: "flame.fill"); Image(systemName: "snowflake") }.foregroundStyle(.gray)
                case .unknown: Text("—").foregroundStyle(.gray)
                }
            }.font(.system(size: 32, weight: .light)).frame(height: 60)
        }.accessibilityElement(children: .ignore).accessibilityLabel(status.description)
    }
    private var fanIndicator: some View {
        let running = model.connected ? thermostat.fanRunning : nil
        return VStack(spacing: 10) {
            Text(running == nil ? "FAN UNKNOWN" : running == true ? "FAN RUNNING" : "FAN OFF")
                .font(.system(size: 10, weight: .semibold)).tracking(1.7).foregroundStyle(.secondary)
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: running != true || reduceMotion)) { context in
                Image(systemName: "fanblades").font(.system(size: 40, weight: .light))
                    .rotationEffect(.degrees(running == true && !reduceMotion
                        ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) * 180 : 0))
                    .foregroundStyle(running == true ? homeMint : .gray).frame(height: 60)
            }.accessibilityHidden(true)
        }
    }
    private var fanControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Fan control", systemImage: "fanblades").font(.headline)
            HStack {
                Button("Run fan") { requestFan(on: true) }.buttonStyle(.borderedProminent)
                Button("Stop / Auto") { requestFan(on: false) }.buttonStyle(.bordered)
                if let fanRequest {
                    ProgressView().controlSize(.small)
                    Text(fanRequest ? "Requesting fan On…" : "Requesting fan Auto…").font(.callout)
                }
            }.disabled(!canControl || fanRequest != nil)
            Text("Fan runs are manual in Apple Home mode; interval timers are not available. Auto allows heating, cooling, or scheduled circulation to run the fan. The indicator reflects reported operation, which may take time to change.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func temperatureControl(_ title: String, field: String, value: Binding<Double>) -> some View {
        let lower = thermostat.adjustedTemperature(value.wrappedValue, field: field, direction: -1, unit: unit)
        let higher = thermostat.adjustedTemperature(value.wrappedValue, field: field, direction: 1, unit: unit)
        func adjust(to next: Double) {
            value.wrappedValue = next
            edited = mode != Int(thermostat.mode ?? 0) || target != (thermostat.target ?? 22)
                || heat != (thermostat.heat ?? 20) || cool != (thermostat.cool ?? 24)
        }
        return VStack(spacing: 12) {
            Text(title).font(.callout).foregroundStyle(homeMint)
            HStack {
                Button { adjust(to: lower) } label: { Image(systemName: "minus") }
                    .disabled(lower == value.wrappedValue)
                    .accessibilityLabel("Decrease \(title)")
                Spacer()
                Text(unit.text(value.wrappedValue)).font(.system(size: 28, weight: .medium, design: .rounded)).monospacedDigit()
                Spacer()
                Button { adjust(to: higher) } label: { Image(systemName: "plus") }
                    .disabled(higher == value.wrappedValue)
                    .accessibilityLabel("Increase \(title)")
            }.buttonStyle(.bordered).disabled(!canControl)
        }.padding(16).frame(maxWidth: .infinity).background(.black.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
    }
    private func sync() {
        let latest = model.snapshot?.thermostats.first { $0.id == thermostat.id } ?? thermostat
        mode = Int(latest.mode ?? 0); target = latest.target ?? 22; heat = latest.heat ?? 20; cool = latest.cool ?? 24; edited = false
    }
    private func applyDraft() {
        // Capture the reviewed draft before scheduling work. A subsequent refresh must
        // not substitute new values into the command the user just approved.
        let draftMode = mode, draftTarget = target, draftHeat = heat, draftCool = cool
        let source = thermostat
        Task {
            await model.apply(thermostat: source, mode: draftMode, target: draftTarget, heat: draftHeat, cool: draftCool)
            if model.error == nil { sync() }
        }
    }
    private func requestFan(on: Bool) {
        fanRequest = on
        Task { await model.setFan(thermostat: thermostat, on: on); fanRequest = nil }
    }
}
private extension View {
    func homeCard() -> some View {
        self.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(homePanel, in: RoundedRectangle(cornerRadius: 18))
    }
}
