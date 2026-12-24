import Foundation
import Combine
@preconcurrency import HomeKit
import LocalCore

struct AppleHomeChoice: Identifiable, Hashable { let id: String; let name: String }
struct AppleThermostatChoice: Identifiable, Hashable { let id: String; let name: String }

/// Apple owns pairing and authorization. This adapter never exports keys or changes Home membership.
@MainActor final class AppleHomeModel: NSObject, ObservableObject {
    @Published private(set) var homes: [AppleHomeChoice] = []
    @Published private(set) var thermostats: [AppleThermostatChoice] = []
    @Published private(set) var snapshot: HomeSnapshot?
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published private(set) var status = "Allow access to select a thermostat already in Apple Home."
    @Published var error: String?
    @Published private(set) var selectedHomeID: String?
    @Published private(set) var selectedThermostatID: String?
    private var manager: HMHomeManager?
    private var accessory: HMAccessory?
    private var services: [HMService] = []
    private var bindings: [String: [String: HMCharacteristic]] = [:]
    private var pollTask: Task<Void, Never>?
    private var loadingTask: Task<Void, Never>?
    private var generation = 0
    private var writeInFlight = false
    private var uncertainWriteMessage: String?
    private let defaults: UserDefaults
    private var readValues: [String: [String: AppleHomeValue]] = [:]
    private var hasReceivedHomes = false
    private var authorized: Bool { manager?.authorizationStatus.contains(.authorized) == true }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults; super.init() }

    func start() {
        if let manager {
            synchronize(manager)
            return
        }
        busy = true; error = nil; status = "Waiting for Apple Home access…"
        let manager = HMHomeManager()
        self.manager = manager
        manager.delegate = self
        loadingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, let self, !self.hasReceivedHomes else { return }
            self.busy = false
            self.status = "Apple Home has not finished loading. Check Home access in System Settings, then retry."
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.authorized, !self.busy, self.accessory != nil { await self.refresh() }
            }
        }
    }
    deinit { pollTask?.cancel(); loadingTask?.cancel() }

    private func resetConnection() {
        generation += 1; connected = false; busy = writeInFlight; snapshot = nil; readValues = [:]
        accessory?.delegate = nil; accessory = nil; bindings = [:]; services = []
    }
    private func synchronize(_ manager: HMHomeManager) {
        guard authorized else {
            resetConnection(); homes = []; thermostats = []
            if manager.authorizationStatus.contains(.restricted) {
                status = "Apple Home access is restricted on this Mac."
            } else if manager.authorizationStatus.contains(.determined) {
                status = "Apple Home access was denied. Enable it in System Settings → Privacy & Security → HomeKit, then retry."
            } else { status = "Waiting for Apple Home permission…" }
            return
        }
        guard hasReceivedHomes else { status = "Loading your Apple Homes…"; return }
        if accessory == nil, !writeInFlight { busy = false }
        for home in manager.homes { home.delegate = self }
        homes = manager.homes.map { AppleHomeChoice(id: $0.uniqueIdentifier.uuidString, name: $0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !homes.isEmpty else {
            resetConnection(); thermostats = []; selectedHomeID = nil; selectedThermostatID = nil
            status = "No Apple Homes are available. Use the Apple Account that has access to your existing Home."
            return
        }
        let saved = selectedHomeID ?? defaults.string(forKey: "appleHome.homeID")
        let choice = homes.first(where: { $0.id == saved }) ?? (homes.count == 1 ? homes.first : nil)
        if let choice { selectHome(choice.id) }
        else { resetConnection(); selectedHomeID = nil; selectedThermostatID = nil; thermostats = []; status = "Choose an Apple Home." }
    }
    func selectHome(_ id: String) {
        guard authorized, let home = manager?.homes.first(where: { $0.uniqueIdentifier.uuidString == id }) else { return }
        let priorThermostat = selectedHomeID == id ? selectedThermostatID : nil
        let candidates = home.accessories.filter {
            $0.services.contains(where: { $0.serviceType == HMServiceTypeThermostat }) &&
            (($0.manufacturer ?? "").localizedCaseInsensitiveContains("ecobee") || ($0.model ?? "").localizedCaseInsensitiveContains("ecobee"))
        }
        thermostats = candidates.map { AppleThermostatChoice(id: $0.uniqueIdentifier.uuidString, name: $0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let saved = priorThermostat ?? defaults.string(forKey: "appleHome.thermostat.\(id)")
        let choice = thermostats.first(where: { $0.id == saved }) ?? (thermostats.count == 1 ? thermostats.first : nil)
        // Unrelated Home edits must not cancel an in-flight thermostat operation.
        if selectedHomeID == id, let choice, choice.id == selectedThermostatID,
           let current = accessory, candidates.contains(where: { $0 === current }) {
            if !busy { Task { await refresh() } }
            return
        }
        resetConnection(); error = uncertainWriteMessage; selectedHomeID = id; defaults.set(id, forKey: "appleHome.homeID")
        if let choice { selectThermostat(choice.id) }
        else {
            selectedThermostatID = nil
            status = thermostats.isEmpty ? "No ecobee thermostats were found in this Apple Home. Check that the thermostat is already visible in Apple’s Home app." : "Choose your ecobee thermostat."
        }
    }
    func selectThermostat(_ id: String) {
        guard authorized, thermostats.contains(where: { $0.id == id }),
              let home = manager?.homes.first(where: { $0.uniqueIdentifier.uuidString == selectedHomeID }),
              let device = home.accessories.first(where: { $0.uniqueIdentifier.uuidString == id }) else { return }
        resetConnection(); error = uncertainWriteMessage; selectedThermostatID = id
        defaults.set(id, forKey: "appleHome.thermostat.\(home.uniqueIdentifier.uuidString)")
        accessory = device; device.delegate = self
        services = device.services.filter { $0.serviceType == HMServiceTypeThermostat }
        buildBindings(device)
        status = "Connecting through Apple Home…"
        let token = generation
        Task {
            await refresh()
            guard token == generation, connected else { return }
            for characteristic in bindings.values.flatMap({ $0.values }) where characteristic.properties.contains(HMCharacteristicPropertySupportsEventNotification) {
                // Polling remains the fallback; subscribing never changes an equipment setting.
                subscribe(characteristic)
            }
        }
    }
    private func subscribe(_ characteristic: HMCharacteristic) {
        characteristic.enableNotification(true) { _ in }
    }
    private func buildBindings(_ device: HMAccessory) {
        let types = ["current": HMCharacteristicTypeCurrentTemperature, "humidity": HMCharacteristicTypeCurrentRelativeHumidity,
                     "mode": HMCharacteristicTypeTargetHeatingCooling, "state": HMCharacteristicTypeCurrentHeatingCooling,
                     "target": HMCharacteristicTypeTargetTemperature, "heat": HMCharacteristicTypeHeatingThreshold,
                     "cool": HMCharacteristicTypeCoolingThreshold]
        for service in services {
            var map: [String: HMCharacteristic] = [:]
            for (key, type) in types { map[key] = service.characteristics.first(where: { $0.characteristicType == type }) }
            let fanServices = device.services.filter { $0.serviceType == HMServiceTypeFan || $0.serviceType == HMServiceTypeVentilationFan }
            let linked = fanServices.filter { service.linkedServices?.contains($0) == true }
            let fanService = linked.count == 1 ? linked[0] : (services.count == 1 && fanServices.count == 1 ? fanServices[0] : nil)
            let fanCharacteristics = fanService?.characteristics ?? service.characteristics
            if let target = fanCharacteristics.first(where: { $0.characteristicType == HMCharacteristicTypeTargetFanState }),
               let active = fanCharacteristics.first(where: { $0.characteristicType == HMCharacteristicTypeActive }),
               active.properties.contains(HMCharacteristicPropertyReadable), active.properties.contains(HMCharacteristicPropertyWritable) {
                map["fan"] = target; map["fanActive"] = active
            }
            map["fanState"] = fanCharacteristics.first(where: { $0.characteristicType == HMCharacteristicTypeCurrentFanState })
            bindings[service.uniqueIdentifier.uuidString] = map.filter { $0.value.properties.contains(HMCharacteristicPropertyReadable) }
        }
    }
    private func check(_ token: Int) throws {
        guard token == generation, authorized, let accessory, accessory.isReachable else {
            throw AppleHomeFailure("The Apple Home connection changed or the thermostat is unreachable. Refresh before trying again.")
        }
    }
    func refresh() async {
        guard !busy, accessory != nil else { return }
        busy = true; let token = generation
        defer { if token == generation { busy = false } }
        do { try await readSnapshot(token); error = uncertainWriteMessage; status = "Connected through Apple Home" }
        catch { guard token == generation else { return }; connected = false; self.error = [uncertainWriteMessage, error.localizedDescription].compactMap { $0 }.joined(separator: " "); status = "Apple Home connection unavailable" }
    }
    private func readSnapshot(_ token: Int) async throws {
        try check(token)
        let all = bindings.values.flatMap { $0.values }
        // Reads are concurrent but every callback is bounded; one stale required value never authorizes writes.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for characteristic in all {
                group.addTask { @MainActor in
                    try await self.perform("Reading thermostat") { completion in characteristic.readValue(completionHandler: completion) }
                }
            }
            try await group.waitForAll()
        }
        try check(token)
        var projected: [LocalThermostat] = []
        var values: [String: [String: AppleHomeValue]] = [:]
        for service in services {
            let id = service.uniqueIdentifier.uuidString
            var entries: [String: AppleHomeValue] = [:]
            for (key, characteristic) in bindings[id] ?? [:] {
                let metadata = characteristic.metadata
                entries[key] = AppleHomeValue((characteristic.value as? NSNumber)?.doubleValue,
                    writable: characteristic.properties.contains(HMCharacteristicPropertyWritable),
                    minimum: metadata?.minimumValue?.doubleValue, maximum: metadata?.maximumValue?.doubleValue,
                    step: metadata?.stepValue?.doubleValue, validValues: metadata?.validValues?.map(\.doubleValue))
            }
            values[id] = entries
            projected.append(AppleHomeMapping.thermostat(id: id, name: service.name, values: entries))
        }
        guard let accessory, !projected.isEmpty, projected.contains(where: { $0.current != nil }) else {
            throw AppleHomeFailure("Apple Home returned no fresh thermostat temperature.")
        }
        readValues = values
        snapshot = AppleHomeMapping.snapshot(name: accessory.name, model: accessory.model ?? "ecobee", firmware: accessory.firmwareVersion ?? "Unknown", thermostats: projected)
        connected = true
    }
    func apply(thermostat: LocalThermostat, mode: Int, target: Double, heat: Double, cool: Double) async {
        await write(thermostatID: thermostat.id, message: "Applying changes…") { current in
            try AppleHomeWritePlan.make(current: current, mode: mode, target: target, heat: heat, cool: cool)
        }
    }
    func setFan(thermostat: LocalThermostat, on: Bool) async {
        await write(thermostatID: thermostat.id, message: on ? "Starting fan…" : "Returning fan to Auto…") { current in
            guard current.fields["fan"] != nil else { throw AppleHomeFailure("Apple Home does not expose a compatible fan control.") }
            guard let active = self.readValues[current.id]?["fanActive"]?.value, [0.0, 1].contains(active) else {
                throw AppleHomeFailure("The fan’s active state is unavailable. Refresh before trying again.")
            }
            // Configure the mode before enabling the fan service, including automatic operation.
            var writes = [AppleHomeWrite(field: "fan", value: on ? 0 : 1)]
            if active != 1 { writes.append(AppleHomeWrite(field: "fanActive", value: 1)) }
            return writes
        }
    }
    private func write(thermostatID: String, message: String, plan: (LocalThermostat) throws -> [AppleHomeWrite]) async {
        guard !busy, connected else { return }
        writeInFlight = true; busy = true; error = uncertainWriteMessage; status = message; let token = generation
        defer {
            writeInFlight = false; busy = false
            if token != generation, authorized, accessory != nil { Task { await refresh() } }
        }
        var attempted = false
        do {
            try await readSnapshot(token)
            guard let current = snapshot?.thermostats.first(where: { $0.id == thermostatID }), let map = bindings[thermostatID] else {
                throw AppleHomeFailure("The selected thermostat changed. Refresh before trying again.")
            }
            let writes = try plan(current)
            // Validate the entire plan before sending its first command, including fan characteristics.
            for write in writes {
                guard let value = readValues[thermostatID]?[write.field] else { throw AppleHomeFailure("Control metadata is unavailable.") }
                try AppleHomeWritePlan.validateRaw(write.value, against: value)
            }
            for write in writes {
                try check(token)
                guard let characteristic = map[write.field], characteristic.properties.contains(HMCharacteristicPropertyWritable) else {
                    throw AppleHomeFailure("This control is no longer writable in Apple Home.")
                }
                attempted = true
                try await perform("Changing thermostat") { completion in characteristic.writeValue(NSNumber(value: write.value), completionHandler: completion) }
            }
            try await readSnapshot(token)
            let mismatches = writes.filter { write in
                guard let actual = readValues[thermostatID]?[write.field]?.value else { return true }
                return abs(actual - write.value) > 0.001
            }
            status = mismatches.isEmpty ? (writes.isEmpty ? "No changes needed" : "Settings confirmed by Apple Home") : "Command sent; the requested settings are not yet confirmed. Refresh to check."
            if writes.contains(where: { $0.field == "fan" }), mismatches.isEmpty {
                status = "Fan setting confirmed. Actual fan operation may take a moment to change."
            }
        } catch {
            guard token == generation else {
                if attempted {
                    self.uncertainWriteMessage = "The connection changed during a command. A previous change may have applied; check that thermostat before retrying. This warning remains until you quit the Apple Home companion."
                    self.error = self.uncertainWriteMessage
                }
                return
            }
            connected = false
            let message = (attempted ? "A change may have been applied. Check the thermostat before retrying. " : "") + error.localizedDescription
            if attempted { uncertainWriteMessage = message }
            self.error = message
            status = "Unable to confirm changes"
        }
    }
    /// HomeKit callbacks cannot be cancelled. A single-use continuation ignores late callbacks after timeout.
    private func perform(_ operation: String, _ begin: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let completion = HomeOperationCompletion(continuation)
            let timeout = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { return }
                completion.finish(AppleHomeFailure("\(operation) timed out. Check the connection and refresh."))
            }
            begin { error in Task { @MainActor in timeout.cancel(); completion.finish(error) } }
        }
    }
}

@MainActor private final class HomeOperationCompletion {
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func finish(_ error: Error?) {
        guard let continuation else { return }; self.continuation = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
}

extension AppleHomeModel: HMHomeManagerDelegate, HMHomeDelegate, HMAccessoryDelegate {
    nonisolated func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
        Task { @MainActor in self.hasReceivedHomes = true; self.loadingTask?.cancel(); self.synchronize(manager) }
    }
    nonisolated func homeManager(_ manager: HMHomeManager, didUpdate status: HMHomeManagerAuthorizationStatus) {
        Task { @MainActor in self.synchronize(manager) }
    }
    nonisolated func home(_ home: HMHome, didAdd accessory: HMAccessory) {
        Task { @MainActor in if self.selectedHomeID == home.uniqueIdentifier.uuidString { self.selectHome(home.uniqueIdentifier.uuidString) } }
    }
    nonisolated func home(_ home: HMHome, didRemove accessory: HMAccessory) {
        Task { @MainActor in if self.selectedHomeID == home.uniqueIdentifier.uuidString { self.selectHome(home.uniqueIdentifier.uuidString) } }
    }
    nonisolated func accessoryDidUpdateReachability(_ accessory: HMAccessory) {
        Task { @MainActor in
            guard self.accessory === accessory else { return }
            if !accessory.isReachable {
                self.generation += 1; self.connected = false; self.busy = self.writeInFlight
                self.status = "Thermostat is unreachable in Apple Home"
            }
            else { await self.refresh() }
        }
    }
    nonisolated func accessory(_ accessory: HMAccessory, service: HMService, didUpdateValueFor characteristic: HMCharacteristic) {
        Task { @MainActor in guard self.accessory === accessory else { return }; await self.refresh() }
    }
    nonisolated func accessoryDidUpdateServices(_ accessory: HMAccessory) {
        Task { @MainActor in guard self.accessory === accessory else { return }; self.selectThermostat(accessory.uniqueIdentifier.uuidString) }
    }
}
