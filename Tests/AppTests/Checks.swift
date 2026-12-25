import Foundation
import Security
import LocalCore

@MainActor private var checks = 0
@MainActor private func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    guard condition() else { fatalError("FAILED: \(label)") }
    checks += 1
    print("PASS: \(label)")
}
@MainActor private func rejects(_ label: String, _ work: () async throws -> Void) async {
    do { try await work(); fatalError("FAILED: \(label) did not reject") }
    catch { check(true, label) }
}
private let pairingFixture = Data(#"{"Connection":"IP","AccessoryPairingID":"fixture-accessory"}"#.utf8)
private func reply(_ snapshot: HomeSnapshot = PreviewData.snapshot) -> [String: Any] {
    ["snapshot": try! JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))]
}
@MainActor private final class FakeHelper: HelperRequesting {
    var calls: [(String, [String: Any])] = []
    var stopped = false
    var handler: ((String, [String: Any]) async throws -> [String: Any])?
    func request(_ command: String, _ fields: [String: Any]) async throws -> [String: Any] {
        calls.append((command, fields))
        return try await handler?(command, fields) ?? reply()
    }
    func stop() { stopped = true }
}
@MainActor private final class FakeDiscovery: ThermostatDiscovering {
    var targets: [String?] = []
    var failure = false
    var devices: [DiscoveredDevice] = []
    func discover(matching deviceID: String?) async throws -> [DiscoveredDevice] {
        targets.append(deviceID)
        if failure { throw AppFailure("Synthetic discovery failure") }
        return devices
    }
}
private final class FakeStore: PairingStoring {
    var data: Data? = pairingFixture
    var failLoad = false, failSave = false, failDelete = false
    var saves = 0, deletes = 0
    func load() throws -> Data? { if failLoad { throw AppFailure("Synthetic load failure") }; return data }
    func save(_ data: Data) throws { saves += 1; if failSave { throw AppFailure("Synthetic save failure") }; self.data = data }
    func delete() throws { deletes += 1; if failDelete { throw AppFailure("Synthetic delete failure") }; data = nil }
}
private final class FakeTime { var date = Date(timeIntervalSince1970: 1_800_000_000) }
@MainActor private struct Fixture {
    let suite = "local.ecobee.tests.\(UUID().uuidString)"
    let preferences: UserDefaults
    let helper = FakeHelper()
    let discovery = FakeDiscovery()
    let store = FakeStore()
    let clock = FakeTime()
    let sharingStore = FakeStore()
    let model: AppModel
    init(arguments: [String] = []) {
        preferences = UserDefaults(suiteName: suite)!
        sharingStore.data = nil
        model = AppModel(helper: helper, discovery: discovery, store: store, sharingStore: sharingStore, preferences: preferences,
                         now: { [clock] in clock.date }, automaticTasks: false, arguments: arguments)
    }
    func cleanup() { helper.handler = nil; preferences.removePersistentDomain(forName: suite) }
}
private final class FakeService: NetService {
    var resolved = false, stopped = false
    override func resolve(withTimeout timeout: TimeInterval) { resolved = true }
    override func stop() { stopped = true }
    var record: Data?
    var rawAddresses: [Data]?
    override func txtRecordData() -> Data? { record }
    override var addresses: [Data]? { rawAddresses }
}

private final class FakeBrowser: NetServiceBrowser {
    var searched = false, stopped = false
    var serviceType: String?
    override func searchForServices(ofType type: String, inDomain domain: String) { searched = true; serviceType = type }
    override func stop() { stopped = true }
}

@main @MainActor private enum AppChecks {
    static func main() async throws {
        let thermostat = PreviewData.snapshot.thermostats[0]
        do {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            check(f.model.connected && f.model.paired && !f.model.isConnecting && !f.model.busy, "Startup finishes connected and unlocked")
            check(f.discovery.targets.count == 1 && f.discovery.targets[0] == "fixture-accessory", "Reconnect discovers only the saved accessory")
            check(f.preferences.data(forKey: "lastHomeSnapshot.v1") != nil, "Fresh connection persists display cache")
            await f.model.start()
            check(f.helper.calls.count == 1, "Starting twice does not create duplicate connections")
            f.model.unitRaw = "celsius"
            check(f.preferences.string(forKey: "temperatureUnit") == "celsius" && f.model.unit == .celsius, "Unit selection uses injected preferences")
            f.model.unitRaw = "invalid"
            check(f.model.unit == .fahrenheit, "Invalid stored unit falls back safely")
            f.model.busy = true
            let count = f.helper.calls.count
            _ = await f.model.write(["mode": 0.0], thermostat: thermostat)
            check(f.helper.calls.count == count, "Busy state serializes commands")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            let old = f.clock.date.addingTimeInterval(-60)
            f.preferences.set(try JSONEncoder().encode(CachedHomeSnapshot(snapshot: PreviewData.snapshot, accessoryID: "fixture-accessory", savedAt: old)), forKey: "lastHomeSnapshot.v1")
            f.helper.handler = { _, _ in
                check(f.model.snapshot != nil && f.model.lastUpdated == old, "Cached screen is restored before live reply")
                check(!f.model.connected && !f.model.canControl && f.model.isConnecting, "Cached capabilities cannot unlock controls")
                check(f.model.snapshot?.thermostats.first?.comfortMode == nil && f.model.scheduleControl(for: thermostat) == .offline,
                      "A cached profile never appears as current")
                throw AppFailure("Offline fixture")
            }
            await f.model.start()
            check(!f.model.connected && !f.model.isConnecting && !f.model.busy && f.model.error != nil, "Failed connection ends loading but preserves offline readings")
            check(f.model.snapshot != nil, "Connection failure preserves cached layout")
            let before = f.helper.calls.count
            _ = await f.model.write(["target": 22.0], thermostat: thermostat)
            check(f.helper.calls.count == before, "Disconnected write never reaches helper")
            f.helper.handler = nil
            await f.model.reconnect()
            check(f.model.canControl && f.model.lastUpdated == f.clock.date, "Only fresh authenticated readings unlock cached UI")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            check(f.model.scheduleControl(for: thermostat) == .active("Home"), "A reported profile exposes the schedule menu")
            f.model.hasUnsavedPairing = true
            let blocked = await f.model.resumeSchedule(for: thermostat)
            check(!blocked && f.helper.calls.count == 1, "Unsaved pairing blocks Resume")
            f.model.hasUnsavedPairing = false
            f.model.snapshot?.thermostats[0].comfortMode = .temporary
            let manual = f.model.snapshot!.thermostats[0]
            check(f.model.scheduleControl(for: manual) == .resume, "Temporary mode shows the direct Resume button")
            f.helper.handler = { command, fields in
                check(command == "write" && fields["thermostatID"] as? String == manual.id &&
                      fields["changes"] as? [String: Bool] == ["resume": true], "Resume sends only the clear-hold command")
                check(f.model.scheduleControl(for: manual) == .resuming && !f.model.canControl, "Pending Resume shows progress")
                let duplicate = await f.model.resumeSchedule(for: manual)
                check(!duplicate, "Double-clicking Resume cannot resend the command")
                var fresh = PreviewData.snapshot
                fresh.thermostats[0].comfortMode = .sleep
                return reply(fresh)
            }
            let accepted = await f.model.resumeSchedule(for: manual)
            check(accepted && f.helper.calls.count == 2 && f.model.resumingThermostatID == nil, "Resume completes once")
            check(f.model.scheduleControl(for: f.model.snapshot!.thermostats[0]) == .active("Sleep")
                  && f.model.resumeFeedback?.message == "Schedule resumed. Sleep is active.", "Readback reports the new active profile")
            f.helper.handler = nil
            await f.model.refresh()
            check(f.model.resumeFeedback == nil, "A fresh reading retires old feedback")
            await f.model.resumeSchedule(for: thermostat)
            check(f.model.resumeFeedback?.message == "Resume accepted. Home is active.", "An unchanged named hold is not called confirmed")
        }
        for mode: ComfortMode? in [.temporary, nil] {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            var state = PreviewData.snapshot
            state.thermostats[0].comfortMode = mode
            f.helper.handler = { _, _ in reply(state) }
            await f.model.resumeSchedule(for: thermostat)
            check(f.model.scheduleControl(for: state.thermostats[0]) == .resume &&
                  f.model.resumeFeedback?.message.contains("hasn’t confirmed") == true, "Unconfirmed readback keeps Resume available")
        }
        for warning in [true, false] {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            f.helper.handler = { _, _ in
                if warning { return ["warning": "Readback unavailable"] }
                throw AppFailure("Synthetic write failure")
            }
            let accepted = await f.model.resumeSchedule(for: thermostat)
            check(!accepted && f.model.resumingThermostatID == nil && f.model.resumeFeedback == nil &&
                  f.model.scheduleControl(for: thermostat) == .offline, "A lost reply cannot claim schedule success")
            check(warning ? f.model.notice != nil : f.model.error != nil, "Write failure or warning remains visible")
        }
        for mode in ["missing", "mismatch", "corrupt", "expired"] {
            let f = Fixture(); defer { f.cleanup() }
            if mode == "missing" { f.store.data = nil }
            let cached = CachedHomeSnapshot(snapshot: PreviewData.snapshot, accessoryID: mode == "mismatch" ? "other" : "fixture-accessory", savedAt: f.clock.date.addingTimeInterval(mode == "expired" ? -700_000 : 0))
            f.preferences.set(mode == "corrupt" ? Data("broken".utf8) : try JSONEncoder().encode(cached), forKey: "lastHomeSnapshot.v1")
            f.discovery.failure = true
            await f.model.start()
            check(f.model.snapshot == nil && f.preferences.data(forKey: "lastHomeSnapshot.v1") == nil, "Startup removes \(mode) pairing/cache")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; f.store.failLoad = true
            await f.model.start()
            check(!f.model.isConnecting && f.model.error != nil && f.helper.calls.isEmpty, "Keychain load failure ends startup without connecting")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            f.helper.handler = { _, _ in ["snapshot": ["invalid": true]] }
            await f.model.refresh()
            check(!f.model.connected && !f.model.busy && f.model.error != nil, "Malformed refresh locks controls")
            f.helper.handler = { _, _ in [:] }
            await f.model.reconnect()
            check(!f.model.connected && f.model.error != nil, "Missing snapshot cannot establish a connection")
            f.helper.handler = { _, _ in ["warning": "Accepted; readback failed"] }
            f.model.connected = true
            let accepted = await f.model.write(["fan": 100], thermostat: thermostat)
            check(accepted && !f.model.connected && f.model.notice == "Accepted; readback failed", "Accepted write with missing readback is explicit and locks controls")
            f.helper.handler = { _, _ in throw AppFailure("uncertain write") }
            f.model.connected = true
            let count = f.helper.calls.count
            let failed = await f.model.write(["fan": 0], thermostat: thermostat)
            check(!failed && f.helper.calls.count == count + 1 && !f.model.connected, "Uncertain write is sent once and never retried")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; f.store.data = nil
            await f.model.start()
            f.helper.handler = { command, _ in command == "finish_pairing" ? ["pairing": ["Connection":"IP", "AccessoryPairingID":"fixture-accessory"]] : reply() }
            f.store.failSave = true
            await f.model.finishPairing(pin: "111-22-333")
            check(f.model.hasUnsavedPairing && f.model.paired && !f.model.canControl, "Failed Keychain save retains pairing and disables controls")
            check(!f.helper.calls.contains { $0.0 == "refresh" }, "Pairing is saved before optional readings")
            f.store.failSave = false; f.model.retrySave()
            check(!f.model.hasUnsavedPairing && f.model.error == nil && f.store.saves == 2, "User can retry saving pairing without pairing again")
            await f.model.reconnect()
            f.store.failDelete = true
            await f.model.unpair()
            check(f.model.paired && f.model.error != nil, "Keychain delete failure cannot claim pairing removal succeeded")
            f.store.failDelete = false
            await f.model.unpair()
            check(!f.model.paired && !f.model.connected && f.model.snapshot == nil && f.helper.stopped, "Unpair clears live state and stops helper")
            check(f.preferences.data(forKey: "lastHomeSnapshot.v1") == nil, "Unpair removes startup cache")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; f.store.data = nil
            await f.model.start()
            await f.model.discover()
            check(f.model.didSearch && !f.model.pairingReady, "Discovery records completed search")
            let device = try JSONDecoder().decode(DiscoveredDevice.self, from: Data(#"{"id":"fixture-accessory","name":"Fixture","model":"ECB701","address":"192.0.2.1","port":1234,"available":true,"featureFlags":0,"statusFlags":1,"configNumber":1}"#.utf8))
            await f.model.beginPairing(device)
            check(f.model.pairingReady && f.model.selectedDevice?.id == device.id, "Starting pairing records selected endpoint")
            await f.model.finishPairing(pin: "111-22-333")
            check(!f.model.paired && !f.model.pairingReady && f.model.error != nil, "Missing pairing payload resets unfinished setup")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            await f.model.setFan(on: true, duration: .fifteen, thermostat: thermostat)
            check(f.model.fanRun?.endsAt == f.clock.date.addingTimeInterval(900) && f.model.fanRun?.startConfirmed == true, "Timed fan starts and persists a deterministic deadline")
            check(f.preferences.data(forKey: "localFanRun.v1") != nil, "Pending fan deadline is persisted")
            await f.model.unpair()
            check(!f.helper.calls.contains { $0.0 == "unpair" }, "Unpair is blocked while a fan deadline is active")
            f.clock.date = f.clock.date.addingTimeInterval(901)
            var off = PreviewData.snapshot; off.thermostats[0].fan = 0; off.thermostats[0].fanState = 0
            f.helper.handler = { _, _ in reply(off) }
            await f.model.finishFanRunIfDue()
            check(f.model.fanRun == nil && f.model.fanFeedback?.phase == .confirmed, "Expired fan timer requests Auto and confirms off")
            let count = f.helper.calls.count
            await f.model.finishFanRunIfDue()
            check(f.helper.calls.count == count, "Completed deadline does not write twice")
            check(f.preferences.data(forKey: "localFanRun.v1") == nil, "Completed fan deadline is removed")
            await f.model.setFan(on: true, duration: .continuous, thermostat: thermostat)
            check(f.model.fanRun == nil && f.model.fanFeedback?.action == .start, "Continuous run replaces stop feedback without a deadline")
            f.model.hasUnsavedPairing = true
            let before = f.helper.calls.count
            await f.model.setFan(on: false, thermostat: thermostat)
            check(f.helper.calls.count == before, "Unsaved pairing blocks fan commands")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            await f.model.setFan(on: true, duration: .fifteen, thermostat: thermostat)
            f.clock.date = f.clock.date.addingTimeInterval(901)
            f.helper.handler = { _, _ in throw AppFailure("uncertain Auto") }
            await f.model.finishFanRunIfDue()
            check(f.model.fanRun?.returnAttempted == true, "Failed timer return remains marked attempted")
            let count = f.helper.calls.count
            f.model.connected = true
            await f.model.finishFanRunIfDue()
            check(f.helper.calls.count == count, "Failed timer return is not retried automatically")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            let run = FanRun(accessoryID: "fixture-accessory", thermostatID: thermostat.id, duration: .fifteen, now: f.clock.date)
            f.preferences.set(try JSONEncoder().encode(run), forKey: "localFanRun.v1")
            await f.model.start()
            check(f.model.fanRun?.id == run.id, "Startup restores the same saved fan deadline")
            await f.model.setFan(on: false, thermostat: thermostat)
            check(f.model.fanRun == nil, "Accepted manual stop clears restored deadline")
            f.clock.date = f.clock.date.addingTimeInterval(3)
            f.model.checkFanFeedback()
            for _ in 0..<1000 { if !f.model.busy { break }; await Task.yield() }
            check(f.helper.calls.last?.0 == "refresh", "Pending fan feedback performs a read-only refresh")
            f.clock.date = f.clock.date.addingTimeInterval(31)
            f.model.checkFanFeedback()
            check(f.model.fanFeedback?.isPending == false, "Feedback watchdog stops waiting after deadline")
        }
        do {
            let f = Fixture(arguments: ["--demo"]); defer { f.cleanup() }
            await f.model.start()
            check(f.model.demo && !f.model.connected && f.helper.calls.isEmpty && f.model.canControl, "Demo is isolated from real pairing and transport")
            _ = await f.model.write(["mode": 0.0, "target": 23.0, "heat": 19.0, "cool": 25.0, "fan": 100], thermostat: thermostat)
            check(f.model.snapshot?.thermostats[0].fanRunning == true && f.helper.calls.isEmpty, "Demo writes update simulated readings only")
            await f.model.setFan(on: false, thermostat: thermostat)
            check(f.model.snapshot?.thermostats[0].fanRunning == false, "Demo stop respects simulated HVAC state")
            check(f.model.snapshot?.thermostats[0].comfortMode == .temporary, "Demo temperature change enables Resume")
            await f.model.resumeSchedule(for: thermostat)
            check(f.model.snapshot?.thermostats[0].comfortMode == .home && f.helper.calls.isEmpty, "Demo Resume restores profile locally")
            check(f.model.snapshot?.thermostats[0].mode == 3, "Demo schedule resume restores sample settings")
            check(f.preferences.data(forKey: "lastHomeSnapshot.v1") == nil, "Demo never persists a real startup snapshot")
            let beforeRefresh = f.clock.date
            await f.model.refresh()
            check(f.model.lastUpdated == beforeRefresh && f.helper.calls.isEmpty, "Demo refresh never contacts a thermostat")
            f.model.exitDemo()
            check(f.model.snapshot == nil && !f.model.demo && f.model.fanFeedback == nil, "Exiting demo clears simulated state")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            f.helper.handler = { command, _ in
                if command == "inspect_fan_timer" { return ["diagnostics": ["services": [["fields": ["holdEnd": ["value": "fixture-deadline"]]]]]] }
                return ["deadline":"fixture-shortened", "deadlineConfirmed":true, "climateUnchanged":true]
            }
            await f.model.inspectFanTimer()
            check(f.model.showTimerDiagnostics && f.model.timerDiagnostics != nil, "Timer diagnostics display returned allowlisted report")
            await f.model.testFanDeadline()
            check(f.helper.calls.last?.1["expectedEnd"] as? String == "fixture-deadline" && f.model.timerTrialMessage?.contains("readback matches") == true, "Deadline trial uses inspected value and verified result")
            f.helper.handler = { _, _ in ["deadlineConfirmed": false] }
            await f.model.testFanDeadline()
            check(f.model.timerTrialMessage?.contains("could not be verified") == true, "Unconfirmed trial is never labeled successful")
            f.helper.handler = { _, _ in throw AppFailure("fixture failure") }
            await f.model.testFanDeadline()
            check(f.model.timerTrialMessage?.contains("could not be confirmed") == true, "Trial failure is visible")
            f.helper.handler = { _, _ in [:] }
            await f.model.inspectFanTimer()
            check(f.model.error != nil, "Missing diagnostic report is rejected")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; f.store.data = nil
            await f.model.start()
            await f.model.reconnect()
            check(f.helper.calls.isEmpty && f.model.error != nil, "Missing pairing rejects reconnect without contacting helper")
            f.helper.handler = { command, _ in command == "finish_pairing" ? ["pairing": ["Connection":"IP", "AccessoryPairingID":"fixture-accessory"]] : reply() }
            await f.model.finishPairing(pin: "111-22-333")
            check(f.model.connected && !f.model.hasUnsavedPairing && f.store.saves == 1, "Successful pairing saves keys and then accepts fresh readings")
            let device = try JSONDecoder().decode(DiscoveredDevice.self, from: Data(#"{"id":"fixture-accessory","name":"Fixture","model":"ECB701","address":"192.0.2.1","port":1234,"available":false,"featureFlags":0,"statusFlags":0,"configNumber":1}"#.utf8))
            f.discovery.devices = [device]
            await f.model.reconnect()
            let endpoint = f.helper.calls.last?.1["endpoint"] as? [String: Any]
            check(endpoint?["address"] as? String == "192.0.2.1", "Reconnect passes newly discovered endpoint for saved accessory")
            f.discovery.failure = true
            let before = f.helper.calls.count
            await f.model.reconnect()
            check(!f.model.connected && !f.model.isConnecting && f.model.error != nil && f.helper.calls.count == before, "Discovery failure ends reconnect and keeps controls locked")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start()
            await f.model.testFanDeadline()
            check(f.model.error != nil && !f.helper.calls.contains { $0.0 == "test_fan_deadline" }, "Experimental deadline requires prior inspection")
            await f.model.setFan(on: true, duration: .fifteen, thermostat: thermostat)
            let runID = f.model.fanRun?.id
            var other = try JSONSerialization.jsonObject(with: JSONEncoder().encode(thermostat)) as! [String: Any]
            other["id"] = "other-service"
            let second = try JSONDecoder().decode(LocalThermostat.self, from: JSONSerialization.data(withJSONObject: other))
            let before = f.helper.calls.count
            await f.model.setFan(on: true, thermostat: second)
            check(f.helper.calls.count == before && f.model.fanRun?.id == runID, "Another thermostat cannot replace an existing fan deadline")
            f.helper.handler = { _, _ in throw AppFailure("Lost feedback connection") }
            f.clock.date = f.clock.date.addingTimeInterval(3)
            f.model.checkFanFeedback()
            for _ in 0..<1000 { if !f.model.busy { break }; await Task.yield() }
            check(!f.model.connected && f.model.fanFeedback?.phase == .unconfirmed && f.model.error != nil, "Failed feedback read ends spinner and disables controls")
            f.model.connected = true; f.model.snapshot = nil
            f.clock.date = f.clock.date.addingTimeInterval(901)
            let count = f.helper.calls.count
            await f.model.finishFanRunIfDue()
            check(f.model.fanRun?.returnAttempted == true && f.model.error?.contains("unavailable") == true && f.helper.calls.count == count, "Expired timer with missing control reports failure without sending a guessed command")
        }
        try keychainTests()
        try await discoveryTests()
        try await comfortTests()
        try await accessSharingTests()
        await transportTests()
        print("\(checks) app/adapter checks passed.")
    }

    static func keychainTests() throws {
        var query: [String: Any] = [:]
        var store = PairingStore()
        store.access.copy = { query = $0; return (errSecItemNotFound, nil) }
        let missing = try store.load()
        check(missing == nil, "Missing Keychain item is an unpaired state")
        check(query[kSecAttrAccount as String] as? String == "homekit-pairing", "Keychain access is scoped to pairing account")
        store.access.copy = { _ in (errSecSuccess, Data("fixture".utf8) as CFData) }
        let loaded = try store.load()
        check(loaded == Data("fixture".utf8), "Keychain load returns stored bytes")
        store.access.copy = { _ in (errSecUserCanceled, nil) }
        do { _ = try store.load(); fatalError("Expected canceled Keychain error") } catch { check(error is KeychainFailure, "Canceled Keychain access is surfaced") }
        var added: [String: Any] = [:]
        store.access.update = { _, _ in errSecItemNotFound }
        store.access.add = { added = $0; return errSecSuccess }
        try store.save(Data("fixture".utf8))
        check(added[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String, "New pairing is device-only and requires unlocked Keychain")
        check(added[kSecAttrSynchronizable as String] == nil, "Pairing is not marked synchronizable")
        store.access.update = { _, fields in check(fields[kSecValueData as String] as? Data == Data("updated".utf8), "Existing pairing update carries new bytes"); return errSecSuccess }
        store.access.add = { _ in fatalError("Update must not add duplicate item") }
        try store.save(Data("updated".utf8))
        for status in [errSecSuccess, errSecItemNotFound] {
            store.access.delete = { _ in status }; try store.delete()
            check(true, "Keychain deletion tolerates success or missing item")
        }
        store.access.update = { _, _ in errSecAuthFailed }
        do { try store.save(Data()); fatalError("Expected save error") } catch { check(true, "Keychain update failure is surfaced") }
        store.access.update = { _, _ in errSecItemNotFound }; store.access.add = { _ in errSecAuthFailed }
        do { try store.save(Data()); fatalError("Expected add error") } catch { check(true, "Keychain add failure is surfaced") }
        store.access.delete = { _ in errSecAuthFailed }
        do { try store.delete(); fatalError("Expected delete error") } catch { check(true, "Keychain delete failure is surfaced") }
        check(KeychainFailure(errSecAuthFailed).localizedDescription.contains("Keychain"), "Keychain errors explain recovery")
    }

    static func discoveryTests() async throws {
        let service = FakeService(domain: "local.", type: "_hap._tcp.", name: "Fixture Ecobee", port: 1234)
        check(BonjourDiscovery.parse(service) == nil, "Discovery ignores absent TXT records")
        service.record = NetService.data(fromTXTRecord: ["id": Data("FIXTURE".utf8), "ci": Data("9".utf8), "sf": Data("1".utf8)])
        check(BonjourDiscovery.parse(service) == nil, "Discovery ignores unresolved addresses")
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("192.0.2.1")
        service.rawAddresses = [Data([1]), withUnsafeBytes(of: &addr) { Data($0) }]
        let parsed = BonjourDiscovery.parse(service)
        check(parsed?.id == "fixture" && parsed?.address == "192.0.2.1" && parsed?.available == true, "Discovery parses and normalizes a resolved thermostat")
        check(parsed?.configNumber == 1 && parsed?.featureFlags == 0, "Missing optional discovery metadata has safe defaults")
        service.record = NetService.data(fromTXTRecord: ["ci": Data("9".utf8)])
        check(BonjourDiscovery.parse(service) == nil, "Discovery rejects missing accessory identity")
        let lamp = FakeService(domain: "local.", type: "_hap._tcp.", name: "Lamp", port: 1234)
        lamp.record = NetService.data(fromTXTRecord: ["id":Data("fixture".utf8), "ci":Data("5".utf8)])
        lamp.rawAddresses = service.rawAddresses
        check(BonjourDiscovery.parse(lamp) == nil, "Discovery filters non-thermostat accessories")
        service.record = NetService.data(fromTXTRecord: ["id": Data("FIXTURE".utf8), "ci": Data("9".utf8)])
        do {
            let browser = FakeBrowser()
            let discovery = BonjourDiscovery(browserFactory: { browser }, timeout: .seconds(2))
            let pending = Task { try await discovery.discover(matching: "FIXTURE") }
            for _ in 0..<1000 { if browser.searched { break }; await Task.yield() }
            check(browser.searched && browser.serviceType == "_hap._tcp.", "Discovery searches the HomeKit service type")
            await rejects("Overlapping discoveries cannot replace pending continuation") { _ = try await discovery.discover() }
            discovery.netServiceBrowser(browser, didFind: service, moreComing: false)
            check(service.resolved, "Found services are resolved before parsing")
            discovery.netServiceDidResolveAddress(lamp)
            check(!browser.stopped, "Unrelated accessories cannot complete a targeted scan")
            discovery.netServiceDidResolveAddress(service)
            let devices = try await pending.value
            check(devices.count == 1 && devices.first?.id == "fixture", "Saved accessory match ends discovery early regardless of ID case")
            check(browser.stopped && browser.delegate == nil && service.stopped && service.delegate == nil, "Discovery cleans up browser and services")
        }
        do {
            let browser = FakeBrowser()
            let discovery = BonjourDiscovery(browserFactory: { browser }, timeout: .milliseconds(100))
            let pending = Task { try await discovery.discover() }
            for _ in 0..<1000 { if browser.searched { break }; await Task.yield() }
            let second = FakeService(domain: "local.", type: "_hap._tcp.", name: "A thermostat", port: 1234)
            second.record = NetService.data(fromTXTRecord: ["id": Data("other".utf8), "ci": Data("9".utf8)])
            second.rawAddresses = service.rawAddresses
            for item in [service, second, service] {
                discovery.netServiceBrowser(browser, didFind: item, moreComing: true)
                discovery.netServiceDidResolveAddress(item)
            }
            let devices = try await pending.value
            check(devices.map(\.id) == ["other", "fixture"], "Full discovery waits, sorts names, and deduplicates identities")
            let empty = try await discovery.discover()
            check(empty.isEmpty, "A subsequent discovery clears prior results")
        }
        do {
            let browser = FakeBrowser()
            let discovery = BonjourDiscovery(browserFactory: { browser })
            let pending = Task { try await discovery.discover() }
            for _ in 0..<1000 { if browser.searched { break }; await Task.yield() }
            discovery.netServiceBrowser(browser, didNotSearch: [:])
            await rejects("Bonjour search failure resolves caller with an error") { _ = try await pending.value }
            check(browser.stopped && browser.delegate == nil, "Failed discovery also releases browser")
        }
    }

    static func comfortTests() async throws {
        let original = ComfortSettings.preview
        let home = original.profiles[0]
        let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original))
        do {
            var draft = ComfortDraft(profile: home)
            check(!draft.dirty && draft.validationMessage(for: home) == nil, "Comfort draft starts from a valid readable profile")
            draft.heat = ComfortDraft.adjusted(20, direction: 1, unit: .fahrenheit, field: home.heat)
            check(ComfortDraft.same(draft.heat, 20.6) && draft.changes.keys.sorted() == ["heat"], "Fahrenheit comfort edits quantize to device increments and send only changed fields")
            check(ComfortDraft.same(ComfortDraft.adjusted(20, direction: -1, unit: .celsius, field: home.heat), 19), "Celsius comfort adjustment moves a whole degree")
            var fractional = home
            fractional.heat.value = 18.8
            var cycle = ComfortDraft(profile: fractional)
            cycle.heat = ComfortDraft.adjusted(18.8, direction: 1, unit: .fahrenheit, field: fractional.heat)
            check(cycle.changes == ["heat":19.4] && cycle.baseline?["heat"] == 18.8, "Whole Fahrenheit edit retains precise comfort baseline")
            cycle.heat = ComfortDraft.adjusted(cycle.heat!, direction: -1, unit: .fahrenheit, field: fractional.heat)
            check(!cycle.dirty && cycle.changes.isEmpty, "Reversing a comfort step cancels the edit")
            fractional.heat.value = 18.9
            check(cycle.stale(comparedTo: fractional), "A hidden fractional change still triggers conflict protection")
            check(ComfortDraft.same(ComfortDraft.adjusted(26.1, direction: 1, unit: .fahrenheit, field: home.heat), 26.1), "Comfort adjustment respects device maximum")
            check(ComfortDraft.same(ComfortDraft.adjusted(7.2, direction: -1, unit: .fahrenheit, field: home.heat), 7.2), "Comfort adjustment respects device minimum")
            draft.heat = 24
            check(draft.validationMessage(for: home) != nil, "Comfort draft rejects crossed targets")
            draft.heat = .nan
            check(draft.validationMessage(for: home) != nil, "Comfort draft rejects nonfinite targets")
            draft.heat = 20.05
            check(draft.validationMessage(for: home) != nil, "Comfort draft rejects unsupported increments")
            draft.heat = 30
            check(draft.validationMessage(for: home) != nil, "Comfort draft rejects unsupported range")
            var changed = home; changed.heat.value = 21
            check(ComfortDraft(profile: home).stale(comparedTo: changed), "Comfort draft detects external changes")
            changed.heat.value = nil
            check(!changed.readable && ComfortDraft(profile: changed).baseline == nil, "Missing comfort readings cannot become a save baseline")
            let unsupported = try JSONDecoder().decode(ComfortProfile.self, from: Data(#"{"id":"home","name":"Home","heat":{"value":20,"reason":"Read only"},"cool":{"value":24,"reason":"Read only"}}"#.utf8))
            var readonlyDraft = ComfortDraft(profile: unsupported); readonlyDraft.heat = 21
            check(!unsupported.heat.editable && readonlyDraft.validationMessage(for: unsupported) != nil, "Read-only comfort metadata disables writes")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; await f.model.start()
            f.helper.handler = { _, _ in ["comfort":raw] }
            await f.model.openComfortSettings()
            check(f.model.showComfortSettings && f.model.comfortFresh && f.model.canEditComfort, "Opening editor loads fresh comfort data")
            f.model.adjustComfort(profileID:"home", heating:true, direction:1)
            let expected = f.model.comfortDrafts["home"]!.heat!
            f.helper.handler = { command, fields in
                check(command == "write_comfort_settings" && fields["profileID"] as? String == "home", "Comfort save uses dedicated profile command")
                check((fields["changes"] as? [String:Double]) == ["heat":expected], "Comfort save never includes mode, hold, schedule, or fan fields")
                check(f.model.savingComfortProfile == "home" && f.model.busy && !f.model.canEditComfort, "Saving shows progress and serializes comfort controls")
                var updated = original; updated.profiles[0].heat.value = expected
                return ["comfort":try JSONSerialization.jsonObject(with: JSONEncoder().encode(updated)),"confirmed":true]
            }
            await f.model.saveComfort(profileID:"home")
            check(f.model.comfortDrafts["home"]?.dirty == false && f.model.comfortMessages["home"]?.contains("verified") == true, "Confirmed comfort readback clears only saved draft")
            check(f.store.saves == 0 && f.sharingStore.saves == 0, "Comfort edits do not touch credential stores")
            f.model.adjustComfort(profileID:"away", heating:false, direction:1)
            check(f.model.comfortDrafts["away"]?.dirty == true, "Profiles maintain independent drafts")
            f.model.discardComfort(profileID:"away")
            check(f.model.comfortDrafts["away"]?.dirty == false, "Discard restores latest comfort readings without sending a write")
            f.model.closeComfortSettings()
            check(f.model.comfortSettings == nil && f.model.comfortDrafts.isEmpty, "Closing editor discards memory-only comfort state")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; await f.model.start()
            f.helper.handler = { _, _ in ["comfort":raw] }; await f.model.openComfortSettings()
            f.model.adjustComfort(profileID:"home", heating:true, direction:1)
            var other = original; other.profiles[0].heat.value = 21
            let changed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(other))
            f.helper.handler = { _, _ in ["comfort":changed,"confirmed":false,"warning":"Changed elsewhere"] }
            await f.model.saveComfort(profileID:"home")
            check(f.model.comfortDrafts["home"]?.dirty == true && f.model.comfortMessages["home"] == "Changed elsewhere", "Conflict retains the user draft and latest thermostat reading")
            let count = f.helper.calls.count
            await f.model.saveComfort(profileID:"home")
            check(f.helper.calls.count == count, "Stale comfort draft cannot be retried until reviewed and discarded")
            f.model.discardComfort(profileID:"home")
            check(f.model.comfortDrafts["home"]?.heat == 21, "Discard after conflict loads the externally updated temperature")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; await f.model.start()
            f.helper.handler = { _, _ in ["comfort":raw] }; await f.model.openComfortSettings()
            f.model.adjustComfort(profileID:"home", heating:true, direction:1)
            f.helper.handler = { _, _ in throw AppFailure("Synthetic timeout") }
            await f.model.saveComfort(profileID:"home")
            check(!f.model.comfortFresh && !f.model.canEditComfort && f.model.comfortDrafts["home"]?.dirty == true, "Uncertain save disables editing and preserves draft for explicit recovery")
            let count = f.helper.calls.count
            await f.model.saveComfort(profileID:"home")
            check(f.helper.calls.count == count, "Uncertain comfort save is never automatically retried")
            await f.model.reloadComfortSettings()
            check(f.model.comfortError != nil && !f.model.comfortFresh, "Failed reload cannot enable stale comfort controls")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; await f.model.start()
            f.helper.handler = { _, _ in ["comfort":raw] }; await f.model.openComfortSettings()
            f.model.adjustComfort(profileID:"home", heating:true, direction:1)
            let count = f.helper.calls.count
            f.model.hasUnsavedPairing = true; await f.model.saveComfort(profileID:"home")
            f.model.hasUnsavedPairing = false; f.model.connected = false; await f.model.saveComfort(profileID:"home")
            f.model.connected = true; f.model.busy = true; await f.model.saveComfort(profileID:"home"); f.model.busy = false
            check(f.helper.calls.count == count, "Offline, busy, or unsaved pairing blocks comfort writes")
            f.helper.handler = { _, _ in ["comfort":raw,"confirmed":true] }
            await f.model.saveComfort(profileID:"home")
            check(f.model.comfortDrafts["home"]?.dirty == true && f.model.comfortMessages["home"]?.contains("not be verified") == true, "Claimed success with mismatched readback is not shown as saved")
        }
        do {
            let f = Fixture(arguments:["--demo"]); defer { f.cleanup() }
            await f.model.start(); await f.model.openComfortSettings()
            f.model.adjustComfort(profileID:"sleep", heating:false, direction:-1)
            await f.model.saveComfort(profileID:"sleep")
            check(f.helper.calls.isEmpty && f.model.comfortMessages["sleep"]?.contains("demo") == true, "Comfort demo edits use memory only and never call a thermostat")
        }
    }

    static func accessSharingTests() async throws {
        let request = AccessRequest(version: 1, kind: "ecobee-access-request", controllerID: "synthetic-controller", publicKey: "public-fixture", nonce: "nonce-fixture", name: "Test Mac", signature: "signature-fixture")
        let pending = PendingAccess(request: request, privateKey: "PRIVATE_TEST_FIXTURE")
        let approval = AccessApproval(version: 1, kind: "ecobee-access-approval", request: request, accessoryID: "fixture-accessory", accessoryPublicKey: "public-accessory-fixture", address: "192.168.1.9", port: 12345)
        let grant = MacAccessGrant(request: request, accessoryID: "fixture-accessory", approval: approval, fingerprint: "code")
        let pendingObject = try AccessFiles.object(pending)
        let approvalObject = try AccessFiles.object(approval)
        for data in [try AccessFiles.encode(request), try AccessFiles.encode(approval)] {
            check(!String(decoding: data, as: UTF8.self).contains(pending.privateKey), "Public export excludes private keys")
        }
        await rejects("Oversized access files rejected") { _ = try AccessFiles.decode(AccessRequest.self, Data(repeating: 32, count: AccessFiles.maximumBytes + 1)) }
        await rejects("Malformed access files rejected") { _ = try AccessFiles.decode(AccessRequest.self, Data("{}".utf8)) }
        do {
            let f = Fixture(); defer { f.cleanup() }; f.store.data = nil
            await f.model.start(); await f.model.openMacAccess()
            f.helper.handler = { _, _ in ["pending": pendingObject, "fingerprint": "request-code"] }
            f.sharingStore.failSave = true
            await f.model.createAccessRequest(name: "Test Mac")
            check(f.model.accessState.pending == nil && f.model.error != nil, "Request cannot be exported before its key is saved")
            f.sharingStore.failSave = false
            await f.model.createAccessRequest(name: "Test Mac")
            check(f.model.accessState.pending?.request == request && f.sharingStore.data != nil, "Request key persists before public request becomes available")
            f.helper.handler = { command, _ in
                if command == "accept_mac_approval" {
                    var result = reply(); result["pairing"] = ["Connection": "IP", "AccessoryPairingID": "fixture-accessory", "EcobeeLocalAccess": "user"]
                    return result
                }
                return ["fingerprint": "approval-code"]
            }
            await f.model.reviewAccessApproval(approval)
            await f.model.acceptAccessApproval()
            check(f.model.paired && f.model.connected && f.model.isAuthorizedMac && !f.model.hasUnsavedPairing, "Approval authenticates and saves a separate regular-user pairing")
            check(f.model.accessState.pending == nil && f.model.reviewedApproval == nil, "Successful acceptance clears pending credential copy")
            let count = f.helper.calls.count
            await f.model.authorizeMac(request)
            check(f.helper.calls.count == count, "Authorized user Mac cannot grant access")
            await f.model.acceptAccessApproval()
            check(f.helper.calls.count == count, "Approval cannot overwrite an existing pairing")
            await f.model.forgetAuthorizedMac()
            check(!f.model.paired && !f.model.connected && f.store.data == nil && f.helper.stopped, "Authorized Mac can forget locally without remote removal")
            check(!f.helper.calls.contains { $0.0 == "unpair" }, "Local forgetting never removes an administrator")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }
            await f.model.start(); await f.model.openMacAccess()
            f.sharingStore.failSave = true
            let count = f.helper.calls.count
            await f.model.authorizeMac(request)
            check(f.helper.calls.count == count && f.model.accessState.grants.isEmpty, "Grant is blocked when its recovery journal cannot be saved")
            f.sharingStore.failSave = false
            f.helper.handler = { command, _ in
                check(command == "authorize_mac" && f.model.accessState.grants.count == 1, "Grant intent is journaled before network mutation")
                throw AppFailure("Uncertain write fixture")
            }
            await f.model.authorizeMac(request)
            check(f.model.accessState.grants.count == 1 && f.model.accessState.grants[0].approval == nil, "Uncertain grant remains available for recovery or revocation")
            check(f.store.saves == 0 && f.store.data == pairingFixture, "Authorizing never modifies original pairing storage")
            f.helper.handler = { _, _ in ["approval": approvalObject, "fingerprint": "approval-code"] }
            await f.model.authorizeMac(request)
            check(f.model.accessState.grants.count == 1 && f.model.accessState.grants[0].approval != nil, "Check / Finish completes the same recorded identity")
            f.helper.handler = { _, _ in ["revoked": false] }
            await f.model.revokeMac(grant)
            check(f.model.accessState.grants.count == 1, "Unconfirmed revocation retains its recovery record")
            f.helper.handler = { _, _ in ["revoked": true] }; f.sharingStore.failSave = true
            await f.model.revokeMac(grant)
            check(f.model.accessState.grants.count == 1 && f.model.error != nil, "Failed cleanup persistence retains a retryable record")
            f.sharingStore.failSave = false; await f.model.revokeMac(grant)
            check(f.model.accessState.grants.isEmpty && f.store.data == pairingFixture, "Confirmed revocation removes only the additional Mac record")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; f.store.data = nil
            f.sharingStore.data = try JSONEncoder().encode(AccessSharingState(pending: pending))
            f.helper.handler = { command, _ in
                if command == "accept_mac_approval" {
                    var result = reply(); result["pairing"] = ["Connection":"IP", "AccessoryPairingID":"fixture-accessory", "EcobeeLocalAccess":"user"]; return result
                }
                if command == "connect" { return reply() }
                return ["fingerprint":"restored-code"]
            }
            await f.model.start(); await f.model.openMacAccess()
            check(f.model.accessState.pending?.request == request && f.model.requestFingerprint == "restored-code", "Restart restores the same pending request and code")
            await f.model.reviewAccessApproval(approval); f.store.failSave = true
            await f.model.acceptAccessApproval()
            check(f.model.hasUnsavedPairing && !f.model.canControl && f.model.accessState.pending != nil, "Failed pairing save keeps pending recovery key and disables controls")
            f.store.failSave = false; f.model.retrySave()
            await f.model.reconnect()
            check(!f.model.hasUnsavedPairing && f.model.connected, "Authenticated approval can recover from Keychain save failure")
            await f.model.discardAccessRequest()
            check(f.model.accessState.pending == nil && f.model.paired, "Discard completed request leaves saved pairing intact")
        }
        do {
            let f = Fixture(); defer { f.cleanup() }; f.sharingStore.failLoad = true
            await f.model.openMacAccess()
            check(!f.model.accessLoaded && f.model.error != nil, "Keychain cancellation does not expose a replacement state")
            await f.model.createAccessRequest(name: "Test")
            check(f.helper.calls.isEmpty, "Failed access loading prevents key replacement")
        }
    }

    static func transportTests() async {
        let env = ProcessInfo.processInfo.environment
        let helper = HelperConnection(executableURL: URL(fileURLWithPath: env["TEST_PYTHON"]!), arguments: [env["TEST_HELPER_SCRIPT"]!], requestTimeout: .seconds(2))
        defer { helper.stop() }
        for command in ["hello", "fragmented", "wrong-id", "malformed"] {
            do { let result = try await helper.request(command); check(result["echo"] as? String == command, "Pipe RPC handles \(command)") }
            catch { fatalError("Unexpected helper failure: \(error)") }
        }
        await rejects("Helper rejection propagates to caller") { _ = try await helper.request("error") }
        let pending = Task { try await helper.request("wait") }
        for _ in 0..<1000 { if helper.hasPendingRequest { break }; await Task.yield() }
        await rejects("Concurrent helper requests are rejected") { _ = try await helper.request("hello") }
        helper.stop()
        await rejects("Stopping helper resolves outstanding request") { _ = try await pending.value }
        do { let result = try await helper.request("hello"); check(result["echo"] as? String == "hello", "Helper can restart after stop") } catch { fatalError("Restart failed") }
        await rejects("Oversized response is rejected") { _ = try await helper.request("oversize") }
        await rejects("Process exit resolves pending request") { _ = try await helper.request("exit") }
        let slow = HelperConnection(executableURL: URL(fileURLWithPath: env["TEST_PYTHON"]!), arguments: [env["TEST_HELPER_SCRIPT"]!], requestTimeout: .milliseconds(100))
        await rejects("Timeout resolves request without retry") { _ = try await slow.request("wait") }; slow.stop()
        let missing = HelperConnection(executableURL: URL(fileURLWithPath: "/nonexistent/ecobee-unit-test-helper"))
        await rejects("Missing helper executable produces an error") { _ = try await missing.request("hello") }; missing.stop()
    }
}
