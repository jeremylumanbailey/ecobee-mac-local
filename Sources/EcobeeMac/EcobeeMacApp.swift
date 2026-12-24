import SwiftUI
import LocalCore

@main struct EcobeeMacApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        Window("Ecobee Local", id: "main") {
            ContentView().environmentObject(model)
                .frame(minWidth: 880, minHeight: 650)
                .task { await model.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.helper.stop() }
        }
        .defaultSize(width: 1020, height: 780)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Comfort Settings…") { Task { await model.openComfortSettings() } }.disabled(model.busy || model.snapshot?.thermostats.isEmpty != false)
                Button("Authorize another Mac…") { Task { await model.openMacAccess() } }.disabled(model.busy || model.demo)
                if AppleHomeLauncher.isAvailable {
                    Button("Use an Existing Apple Home…") {
                        Task {
                            do { try await AppleHomeLauncher.open() }
                            catch { model.error = error.localizedDescription }
                        }
                    }
                }
                Button("Refresh Thermostat") { Task { await model.refresh() } }
                    .keyboardShortcut("r").disabled(model.busy || model.snapshot == nil)
                Button("Inspect Fan Timer Capabilities…") { Task { await model.inspectFanTimer() } }
                    .disabled(model.busy || !model.connected || model.demo)
            }
        }
        MenuBarExtra {
            MenuPanel().environmentObject(model)
        } label: {
            Label(model.connected || model.demo ? (model.snapshot?.thermostats.first.map { (model.demo ? "Demo " : "") + model.unit.text($0.current) } ?? "Ecobee") : (model.isConnecting ? "Connecting…" : "Ecobee Offline"), systemImage: "thermometer.medium")
        }
    }
}

struct MenuPanel: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if let thermostat = model.snapshot?.thermostats.first {
            Text("\(model.demo ? "Demo · " : "")\(model.snapshot?.name ?? "Ecobee")")
            Text("\(model.unit.text(thermostat.current)) · \(thermostat.modeName)")
            if !model.demo && !model.connected { Text(model.isConnecting ? "Connecting · last known reading" : "Disconnected · last known reading") }
        } else { Text("Ecobee Local") }
        Divider()
        Button("Open Thermostat") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Button("Refresh") { Task { await model.refresh() } }.disabled(model.busy || model.snapshot == nil)
        Divider()
        Button("Quit Ecobee Local") { model.helper.stop(); NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
