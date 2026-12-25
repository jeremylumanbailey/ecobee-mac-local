import SwiftUI
import LocalCore

@MainActor final class AppModel: ObservableObject {
    @Published var snapshot: HomeSnapshot?
    @Published var devices: [DiscoveredDevice] = []
    @Published var selectedDevice: DiscoveredDevice?
    @Published var busy = false
    @Published var paired = false
    @Published var pairingReady = false
    @Published var demo = false
    @Published var error: String?
    @Published var notice: String?
    @Published var lastUpdated: Date?
    @Published var hasUnsavedPairing = false
    @Published var didSearch = false
    @Published var connected = false
    @Published private(set) var connectionStage: String? = "Preparing your thermostat…"
    var canControl: Bool { !busy && (connected || demo) && !hasUnsavedPairing }
    var isConnecting: Bool { connectionStage != nil }
    @Published var timerTrialMessage: String?
    private var inspectedHoldEnd: String?
    @Published var timerDiagnostics: String?
    @Published var showTimerDiagnostics = false
    @Published private(set) var fanRun: FanRun?
    @Published private(set) var resumingThermostatID: String?
    @Published private(set) var resumeFeedback: (id: String, message: String)?
    @Published private(set) var fanFeedback: FanFeedback?
    private var nextFanFeedbackRead = Date.distantPast
    @Published var unitRaw: String { didSet { preferences.set(unitRaw, forKey: "temperatureUnit") } }
    var unit: DisplayUnit { DisplayUnit(rawValue: unitRaw) ?? .fahrenheit }
    let helper: any HelperRequesting
    private let discovery: any ThermostatDiscovering
    @Published var showComfortSettings = false
    @Published private(set) var comfortSettings: ComfortSettings?
    @Published private(set) var comfortDrafts: [String: ComfortDraft] = [:]
    @Published private(set) var comfortMessages: [String: String] = [:]
    @Published private(set) var comfortFresh = false
    @Published private(set) var comfortLoading = false
    @Published private(set) var savingComfortProfile: String?
    @Published private(set) var comfortError: String?
    @Published var showMacAccess = false
    @Published private(set) var accessState = AccessSharingState()
    @Published private(set) var accessLoaded = false
    @Published private(set) var requestFingerprint: String?
    @Published private(set) var reviewedRequest: AccessRequest?
    @Published private(set) var reviewedRequestFingerprint: String?
    @Published private(set) var reviewedApproval: AccessApproval?
    @Published private(set) var reviewedApprovalFingerprint: String?
    private let sharingStore: any PairingStoring
    var isAuthorizedMac: Bool {
        guard let data = pairingData,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["EcobeeLocalAccess"] as? String == "user"
    }
    private let store: any PairingStoring
    private let preferences: UserDefaults
    private let now: () -> Date
    private let automaticTasks: Bool
    private let arguments: [String]

    init(helper: (any HelperRequesting)? = nil, discovery: (any ThermostatDiscovering)? = nil,
         store: any PairingStoring = PairingStore(), sharingStore: any PairingStoring = PairingStore(service: "local.ecobee.mac.access-sharing.v1"), preferences: UserDefaults = .standard,
         now: @escaping () -> Date = { Date() }, automaticTasks: Bool = true,
         arguments: [String] = ProcessInfo.processInfo.arguments) {
        self.helper = helper ?? HelperConnection()
        self.discovery = discovery ?? BonjourDiscovery()
        self.store = store; self.sharingStore = sharingStore; self.preferences = preferences; self.now = now
        self.automaticTasks = automaticTasks; self.arguments = arguments
        unitRaw = preferences.string(forKey: "temperatureUnit") ?? DisplayUnit.fahrenheit.rawValue
    }
    private var pairingData: Data?
    private var started = false
    private var pollTask: Task<Void, Never>?
    private var fanTimerTask: Task<Void, Never>?
    private let snapshotCacheKey = "lastHomeSnapshot.v1"
    private let fanRunKey = "localFanRun.v1"
    private var accessoryID: String? {
        if demo { return "demo" }
        guard let pairingData,
              let pairing = try? JSONSerialization.jsonObject(with: pairingData) as? [String: Any]
        else { return nil }
        return (pairing["AccessoryPairingID"] as? String)?.lowercased()
    }

    func start() async {
        guard !started else { return }; started = true
        defer { connectionStage = nil }
        if arguments.contains("--demo") { showDemo() }
        else {
            do {
                connectionStage = "Loading saved pairing…"
                pairingData = try store.load()
                paired = pairingData != nil
                if let data = preferences.data(forKey: fanRunKey),
                   let saved = try? JSONDecoder().decode(FanRun.self, from: data),
                   saved.accessoryID == accessoryID { fanRun = saved }
                if paired {
                    restoreSnapshot()
                    await reconnect()
                } else { preferences.removeObject(forKey: snapshotCacheKey) }
            } catch { self.error = error.localizedDescription }
        }
        guard automaticTasks else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self else { return }
                if self.paired && !self.demo && !self.busy && self.fanFeedback?.isPending != true {
                    if self.connected { await self.refresh() } else { await self.reconnect() }
                }
            }
        }
        fanTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.checkFanFeedback()
                await self?.finishFanRunIfDue()
            }
        }
    }
    func perform(_ work: () async throws -> Void) async {
        guard !busy else { return }
        busy = true; error = nil; notice = nil
        defer { busy = false }
        do { try await work() } catch { self.error = error.localizedDescription }
    }
    func discover() async {
        await perform {
            pairingReady = false; selectedDevice = nil
            devices = try await discovery.discover()
            didSearch = true
        }
    }
    func beginPairing(_ device: DiscoveredDevice) async {
        await perform {
            pairingReady = false
            let endpoint = try JSONSerialization.jsonObject(with: JSONEncoder().encode(device))
            _ = try await helper.request("start_pairing", ["deviceID": device.id, "endpoint": endpoint])
            selectedDevice = device; pairingReady = true
        }
    }
    func finishPairing(pin: String) async {
        await perform {
            let result = try await helper.request("finish_pairing", ["pin": pin])
            guard let pairing = result["pairing"] as? [String: Any] else { throw AppFailure("The thermostat returned an invalid pairing.") }
            pairingData = try JSONSerialization.data(withJSONObject: pairing)
            paired = true; pairingReady = false; hasUnsavedPairing = true
            try savePairing()
            let state = try await helper.request("refresh")
            try accept(state)
        }
        if !paired { pairingReady = false }
    }
    func savePairing() throws {
        guard let pairingData else { return }
        try store.save(pairingData)
        hasUnsavedPairing = false
    }
    func retrySave() {
        do { try savePairing(); error = nil; notice = "Pairing saved securely in Keychain." }
        catch { self.error = error.localizedDescription }
    }
    func reconnect() async {
        await perform {
            guard let pairingData else { throw AppFailure("No saved pairing is available.") }
            connected = false
            connectionStage = "Finding your thermostat on the local network…"
            defer { connectionStage = nil }
            let pairing = try JSONSerialization.jsonObject(with: pairingData) as? [String: Any] ?? [:]
            let deviceID = (pairing["AccessoryPairingID"] as? String)?.lowercased()
            let nearby = try await discovery.discover(matching: deviceID)
            connectionStage = "Establishing a secure connection…"
            var arguments: [String: Any] = ["pairing": pairing]
            if let device = nearby.first(where: { $0.id == deviceID }) {
                arguments["endpoint"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(device))
            }
            let result = try await helper.request("connect", arguments)
            try accept(result)
        }
    }
    func refresh() async {
        if demo { lastUpdated = now(); return }
        await perform {
            do { try accept(await helper.request("refresh")) }
            catch { connected = false; throw error }
        }
    }
    /// A named comfort mode is a reading, not proof that there is no manual hold.
    enum ScheduleControl: Equatable {
        case offline, resuming, resume, active(String)
    }

    func scheduleControl(for thermostat: LocalThermostat) -> ScheduleControl {
        guard connected || demo else { return .offline }
        if resumingThermostatID == thermostat.id { return .resuming }
        if let name = thermostat.comfortMode?.profileName { return .active(name) }
        return .resume
    }

    @discardableResult
    func resumeSchedule(for thermostat: LocalThermostat) async -> Bool {
        guard canControl, let current = snapshot?.thermostats.first(where: { $0.id == thermostat.id }),
              current.fields["resume"] != nil else { return false }
        resumingThermostatID = current.id
        defer { resumingThermostatID = nil }
        guard await write(["resume": true], thermostat: current), connected || demo else { return false }
        // The inline result replaces the generic write notification.
        notice = nil
        let mode = snapshot?.thermostats.first(where: { $0.id == current.id })?.comfortMode
        let message: String
        if let name = mode?.profileName {
            message = current.comfortMode == .temporary
                ? "Schedule resumed. \(name) is active."
                : "Resume accepted. \(name) is active."
        } else {
            message = "Resume accepted. The thermostat hasn’t confirmed a scheduled profile."
        }
        resumeFeedback = (current.id, message)
        return true
    }

    @discardableResult
    func write(_ changes: [String: Any], thermostat: LocalThermostat) async -> Bool {
        var accepted = false
        await perform {
            resumeFeedback = nil
            if demo {
                guard let index = snapshot?.thermostats.firstIndex(where: { $0.id == thermostat.id }) else { return }
                if let value = changes["mode"] as? Double { snapshot?.thermostats[index].mode = value }
                if let value = changes["target"] as? Double { snapshot?.thermostats[index].target = value }
                if let value = changes["heat"] as? Double { snapshot?.thermostats[index].heat = value }
                if let value = changes["cool"] as? Double { snapshot?.thermostats[index].cool = value }
                if changes.keys.contains(where: { ["heat", "cool", "target"].contains($0) }) {
                    snapshot?.thermostats[index].comfortMode = .temporary
                }
                if let value = changes["fan"] as? Int {
                    let hvacActive = [1.0, 2.0].contains(snapshot?.thermostats[index].state ?? 0)
                    snapshot?.thermostats[index].fan = Double(value)
                    snapshot?.thermostats[index].fanState = value == 100 || hvacActive ? 2 : 0
                }
                if changes["resume"] as? Bool == true { snapshot = PreviewData.snapshot }
                accepted = true
                lastUpdated = now(); notice = "Demo updated. No real thermostat was changed."
                return
            }
            guard connected else { throw AppFailure("Reconnect before changing the thermostat.") }
            do {
                let result = try await helper.request("write", ["thermostatID": thermostat.id, "changes": changes])
                accepted = true
                if let warning = result["warning"] as? String { connected = false; notice = warning }
                else { try accept(result); notice = "Changes accepted. Showing the thermostat’s latest readings." }
            } catch { connected = false; throw error }
        }
        return accepted
    }

    func setFan(on: Bool, duration: FanRunDuration = .continuous, thermostat: LocalThermostat) async {
        guard !busy else { return }
        guard (connected || demo), !hasUnsavedPairing, thermostat.fields["fan"] != nil, let accessoryID else {
            error = "Reconnect to a thermostat with local fan control before changing the fan."; return
        }
        if let fanRun, fanRun.thermostatID != thermostat.id {
            error = "Return the other thermostat’s timed fan run to Auto first."; return
        }
        fanFeedback = FanFeedback(thermostatID: thermostat.id, action: on ? .start : .stop)
        if on {
            fanRun = duration == .continuous ? nil : FanRun(accessoryID: accessoryID, thermostatID: thermostat.id, duration: duration, now: now())
        } else {
            fanRun?.markReturnAttempted()
        }
        // Save before sending: if the reply is lost, a timed run still has its return-to-Auto deadline.
        persistFanRun()
        let runID = fanRun?.id
        let accepted = await write(["fan": on ? 100 : 0], thermostat: thermostat)
        completeFanRequest(accepted: accepted)
        if on, fanRun?.id == runID { fanRun?.startConfirmed = accepted }
        if accepted && !on { fanRun = nil }
        persistFanRun()
    }

    func finishFanRunIfDue() async {
        guard var run = fanRun, let accessoryID,
              run.claimReturn(at: now(), accessoryID: accessoryID, connected: connected || demo, busy: busy || hasUnsavedPairing)
        else { return }
        fanRun = run; persistFanRun()
        guard let thermostat = snapshot?.thermostats.first(where: { $0.id == run.thermostatID }), thermostat.fields["fan"] != nil else {
            error = "The fan timer ended, but its thermostat control is unavailable. Check the fan on your thermostat."; return
        }
        fanFeedback = FanFeedback(thermostatID: thermostat.id, action: .stop)
        let accepted = await write(["fan": 0], thermostat: thermostat)
        completeFanRequest(accepted: accepted)
        if accepted {
            fanRun = nil; persistFanRun()
        }
    }

    private func completeFanRequest(accepted: Bool) {
        fanFeedback?.completeRequest(accepted: accepted, now: now())
        if connected || demo { updateFanFeedbackReading() }
        else { fanFeedback?.connectionLost() }
        nextFanFeedbackRead = now().addingTimeInterval(2)
        // The inline feedback owns the outcome; avoid a second, prematurely final notice.
        if accepted && (connected || demo) { notice = nil }
    }

    private func updateFanFeedbackReading() {
        guard let feedback = fanFeedback else { return }
        let thermostat = snapshot?.thermostats.first { $0.id == feedback.thermostatID }
        fanFeedback?.observe(mode: thermostat?.fan,
                                 running: thermostat?.fanRunning, now: now())
    }

    /// Called by the one-second clock, so even an in-flight read cannot leave the spinner stuck.
    func checkFanFeedback() {
        guard connected || demo else { fanFeedback?.connectionLost(); return }
        let wasWaiting = fanFeedback?.phase == .waiting
        fanFeedback?.expire(at: now())
        if wasWaiting && fanFeedback?.isPending == false { updateFanFeedbackReading() }
        guard fanFeedback?.isPending == true else { return }
        guard !busy, now() >= nextFanFeedbackRead, !demo, let id = fanFeedback?.id else { return }
        nextFanFeedbackRead = now().addingTimeInterval(2)
        busy = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.busy = false }
            do {
                let result = try await self.helper.request("refresh")
                guard self.fanFeedback?.id == id else { return }
                try self.accept(result)
            } catch {
                self.connected = false
                if self.fanFeedback?.id == id { self.fanFeedback?.connectionLost() }
                self.error = error.localizedDescription
            }
        }
    }

    private func persistFanRun() {
        guard !demo else { return }
        if let fanRun, let data = try? JSONEncoder().encode(fanRun) {
            preferences.set(data, forKey: fanRunKey)
        } else { preferences.removeObject(forKey: fanRunKey) }
    }

    func inspectFanTimer() async {
        await perform {
            guard connected, !demo else { throw AppFailure("Connect to your thermostat to inspect its timer capabilities.") }
            let result = try await helper.request("inspect_fan_timer")
            guard let report = result["diagnostics"] as? [String: Any] else { throw AppFailure("No timer report was returned.") }
            try acceptTimerReport(report)
            showTimerDiagnostics = true
        }
    }

    private func acceptTimerReport(_ report: [String: Any]) throws {
        let services = report["services"] as? [[String: Any]]
        let fields = services?.first?["fields"] as? [String: [String: Any]]
        inspectedHoldEnd = fields?["holdEnd"]?["value"] as? String
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        timerDiagnostics = String(decoding: data, as: UTF8.self)
    }

    func testFanDeadline() async {
        await perform {
            guard connected, !demo, fanRun == nil, let inspectedHoldEnd else {
                throw AppFailure("Inspect a native fan hold first. No Mac fan timer can be active during this test.")
            }
            timerTrialMessage = "Sending one two-minute deadline to the thermostat…"
            do {
                let result = try await helper.request("test_fan_deadline", ["expectedEnd": inspectedHoldEnd])
                if let report = result["diagnostics"] as? [String: Any] { try acceptTimerReport(report) }
                let deadline = result["deadline"] as? String ?? "unknown"
                if result["deadlineConfirmed"] as? Bool == true && result["climateUnchanged"] as? Bool == true {
                    timerTrialMessage = "Thermostat readback matches \(deadline). Climate settings are unchanged. Quit this app and observe whether the native fan hold ends on its own. No Mac timer was created."
                } else {
                    timerTrialMessage = "The write was accepted, but its deadline or unchanged climate settings could not be verified. Check the thermostat before continuing. No automatic retry will occur."
                }
            } catch {
                timerTrialMessage = "The deadline test could not be confirmed: \(error.localizedDescription)"
                throw error
            }
        }
    }

    var canEditComfort: Bool { comfortFresh && canControl && !comfortLoading }

    func openComfortSettings() async {
        guard !busy else { return }
        comfortSettings = nil; comfortDrafts = [:]; comfortMessages = [:]; comfortError = nil
        comfortFresh = false; showComfortSettings = true
        await reloadComfortSettings()
    }
    func reloadComfortSettings() async {
        guard !busy else { return }
        comfortError = nil; comfortFresh = false
        guard demo || connected, let id = snapshot?.thermostats.first?.id else {
            comfortError = "Reconnect to read Comfort Settings."; return
        }
        await perform {
            comfortLoading = true
            defer { comfortLoading = false }
            do {
                let state: ComfortSettings
                if demo { state = comfortSettings ?? .preview }
                else {
                    let result = try await helper.request("read_comfort_settings", ["thermostatID":id])
                    guard let raw = result["comfort"] else { throw AppFailure("No comfort readings were returned.") }
                    state = try decode(ComfortSettings.self, raw)
                }
                try acceptComfort(state, expectedID: id)
            } catch { comfortError = error.localizedDescription }
        }
    }
    private func acceptComfort(_ state: ComfortSettings, expectedID: String) throws {
        guard state.thermostatID == expectedID,
              state.profiles.map(\.id) == ["home", "away", "sleep"] else {
            throw AppFailure("The comfort readings do not match this thermostat.")
        }
        comfortSettings = state; comfortFresh = true
        for profile in state.profiles where comfortDrafts[profile.id]?.dirty != true {
            comfortDrafts[profile.id] = ComfortDraft(profile: profile)
        }
    }
    func adjustComfort(profileID: String, heating: Bool, direction: Double) {
        guard canEditComfort, let profile = comfortSettings?.profiles.first(where: { $0.id == profileID }),
              profile.readable, var draft = comfortDrafts[profileID] else { return }
        let field = heating ? profile.heat : profile.cool
        guard field.editable, let value = heating ? draft.heat : draft.cool else { return }
        let adjusted = ComfortDraft.adjusted(value, direction: direction, unit: unit, field: field)
        if heating { draft.heat = adjusted } else { draft.cool = adjusted }
        comfortDrafts[profileID] = draft; comfortMessages[profileID] = nil
    }
    func discardComfort(profileID: String) {
        guard !busy, let profile = comfortSettings?.profiles.first(where: { $0.id == profileID }) else { return }
        comfortDrafts[profileID] = ComfortDraft(profile: profile); comfortMessages[profileID] = nil
    }
    func saveComfort(profileID: String) async {
        guard canEditComfort, let state = comfortSettings,
              let profile = state.profiles.first(where: { $0.id == profileID }),
              let draft = comfortDrafts[profileID], draft.dirty, let baseline = draft.baseline else { return }
        if let message = draft.validationMessage(for: profile) { comfortMessages[profileID] = message; return }
        await perform {
            savingComfortProfile = profileID; comfortMessages[profileID] = nil; comfortError = nil
            defer { savingComfortProfile = nil }
            do {
                if demo {
                    var updated = state
                    let index = updated.profiles.firstIndex { $0.id == profileID }!
                    updated.profiles[index].heat.value = draft.heat; updated.profiles[index].cool.value = draft.cool
                    try acceptComfort(updated, expectedID: state.thermostatID)
                    comfortDrafts[profileID] = ComfortDraft(profile: updated.profiles[index])
                    comfortMessages[profileID] = "Saved in demo. No thermostat changes were sent."
                    return
                }
                let result = try await helper.request("write_comfort_settings", ["thermostatID":state.thermostatID,
                    "profileID":profileID, "baseline":baseline, "changes":draft.changes])
                comfortFresh = false
                if let raw = result["comfort"] {
                    try acceptComfort(decode(ComfortSettings.self, raw), expectedID: state.thermostatID)
                }
                if result["confirmed"] as? Bool == true, comfortFresh,
                   let confirmed = comfortSettings?.profiles.first(where: { $0.id == profileID }),
                   ComfortDraft.same(confirmed.heat.value, draft.heat), ComfortDraft.same(confirmed.cool.value, draft.cool) {
                    comfortDrafts[profileID] = ComfortDraft(profile: confirmed)
                    comfortMessages[profileID] = "Saved and verified on the thermostat."
                } else {
                    comfortMessages[profileID] = result["warning"] as? String ?? "Save could not be verified. Reload to check the thermostat before trying again."
                }
            } catch {
                comfortFresh = false
                comfortMessages[profileID] = "Save could not be confirmed: \(error.localizedDescription) Reload to check current values. No automatic retry was sent."
            }
        }
    }
    func closeComfortSettings() {
        showComfortSettings = false; comfortSettings = nil; comfortDrafts = [:]; comfortMessages = [:]
        comfortFresh = false; comfortError = nil
    }

    func openMacAccess() async {
        showMacAccess = true
        await perform {
            accessLoaded = false
            if let data = try sharingStore.load() {
                guard data.count <= 512_000 else { throw AppFailure("Saved access data is too large.") }
                accessState = try JSONDecoder().decode(AccessSharingState.self, from: data)
            } else { accessState = AccessSharingState() }
            accessLoaded = true
            if let pending = accessState.pending {
                let result = try await helper.request("inspect_access_request", ["request": try AccessFiles.object(pending.request)])
                requestFingerprint = result["fingerprint"] as? String
            }
        }
    }
    private func persistAccess(_ state: AccessSharingState) throws {
        let data = try JSONEncoder().encode(state)
        guard data.count <= 512_000 else { throw AppFailure("Too many access records. Revoke unused Macs first.") }
        try sharingStore.save(data)
        accessState = state
    }
    func createAccessRequest(name: String) async {
        await perform {
            guard accessLoaded, !paired, !demo, accessState.pending == nil else { throw AppFailure("Create a request on an unpaired Mac with no pending request.") }
            let result = try await helper.request("make_access_request", ["name": name])
            guard let raw = result["pending"] else { throw AppFailure("No access request was created.") }
            let pending = try decode(PendingAccess.self, raw)
            var state = accessState; state.pending = pending
            try persistAccess(state) // Private key must be saved before a request can be exported.
            requestFingerprint = result["fingerprint"] as? String
            notice = "Request saved securely. Export it and compare its code on the authorizing Mac."
        }
    }
    func reviewAccessRequest(_ request: AccessRequest) async {
        await perform {
            reviewedRequest = nil; reviewedRequestFingerprint = nil
            let result = try await helper.request("inspect_access_request", ["request": try AccessFiles.object(request)])
            reviewedRequest = request; reviewedRequestFingerprint = result["fingerprint"] as? String
        }
    }
    func authorizeMac(_ request: AccessRequest) async {
        await perform {
            guard accessLoaded, connected, paired, !demo, !isAuthorizedMac, !hasUnsavedPairing,
                  let accessoryID else { throw AppFailure("Connect using the original administrator Mac before authorizing access.") }
            var state = accessState
            if let existing = state.grants.first(where: { $0.id == request.controllerID }) {
                guard existing.request == request, existing.accessoryID == accessoryID else { throw AppFailure("That request conflicts with an existing access record.") }
            } else {
                guard state.grants.count < 32 else { throw AppFailure("Revoke unused Macs before adding more access records.") }
                state.grants.append(MacAccessGrant(request: request, accessoryID: accessoryID))
                try persistAccess(state) // Journal intent BEFORE granting access, including uncertain writes.
            }
            let result = try await helper.request("authorize_mac", ["request": try AccessFiles.object(request), "accessoryID": accessoryID])
            guard let raw = result["approval"], let index = state.grants.firstIndex(where: { $0.id == request.controllerID }) else { throw AppFailure("Approval could not be saved. Use Check / Finish for this request.") }
            state.grants[index].approval = try decode(AccessApproval.self, raw)
            state.grants[index].fingerprint = result["fingerprint"] as? String
            try persistAccess(state)
            reviewedRequest = nil; reviewedRequestFingerprint = nil
            notice = "Access confirmed. Export the approval and compare its code on the new Mac."
        }
    }
    func revokeMac(_ grant: MacAccessGrant) async {
        await perform {
            guard accessLoaded, connected, !demo, !hasUnsavedPairing, !isAuthorizedMac,
                  accessoryID == grant.accessoryID else { throw AppFailure("Connect to this record’s thermostat using the administrator Mac.") }
            let result = try await helper.request("revoke_mac", ["request": try AccessFiles.object(grant.request), "accessoryID": grant.accessoryID])
            guard result["revoked"] as? Bool == true else { throw AppFailure("Revocation was not confirmed.") }
            var state = accessState; state.grants.removeAll { $0.id == grant.id }
            try persistAccess(state)
            notice = "That Mac’s access has been revoked. This Mac’s pairing is unchanged."
        }
    }
    func reviewAccessApproval(_ approval: AccessApproval) async {
        await perform {
            reviewedApproval = nil; reviewedApprovalFingerprint = nil
            guard !paired, !demo, let pending = accessState.pending else { throw AppFailure("Create the request on this unpaired Mac first.") }
            let result = try await helper.request("inspect_access_approval", ["approval": try AccessFiles.object(approval), "pending": try AccessFiles.object(pending)])
            reviewedApproval = approval; reviewedApprovalFingerprint = result["fingerprint"] as? String
        }
    }
    func acceptAccessApproval() async {
        await perform {
            guard accessLoaded, !paired, !demo, let pending = accessState.pending, let approval = reviewedApproval else { throw AppFailure("Review this Mac’s approval first.") }
            let result = try await helper.request("accept_mac_approval", ["approval": try AccessFiles.object(approval), "pending": try AccessFiles.object(pending)])
            guard let raw = result["pairing"] else { throw AppFailure("No authenticated pairing was returned.") }
            pairingData = try JSONSerialization.data(withJSONObject: raw)
            paired = true; hasUnsavedPairing = true
            try savePairing()
            try accept(result)
            var state = accessState; state.pending = nil
            try persistAccess(state)
            reviewedApproval = nil; reviewedApprovalFingerprint = nil; requestFingerprint = nil
            notice = "This Mac is connected using its own saved credentials."
        }
    }
    func discardAccessRequest() async {
        await perform {
            guard accessLoaded else { throw AppFailure("Load saved access data first.") }
            var state = accessState; state.pending = nil
            try persistAccess(state)
            requestFingerprint = nil; reviewedApproval = nil; reviewedApprovalFingerprint = nil
            notice = "Pending request discarded locally. If it was approved, revoke it on the authorizing Mac."
        }
    }
    func forgetAuthorizedMac() async {
        await perform {
            guard isAuthorizedMac, fanRun == nil else { throw AppFailure("Only an authorized Mac with no pending fan timer can use local forgetting.") }
            try store.delete()
            helper.stop(); pairingData = nil; paired = false; connected = false; hasUnsavedPairing = false
            snapshot = nil; lastUpdated = nil; fanFeedback = nil
            preferences.removeObject(forKey: snapshotCacheKey)
            notice = "Local pairing forgotten. The administrator Mac must revoke this Mac to remove its thermostat permission."
        }
    }

    func unpair() async {
        await perform {
            guard fanRun == nil else { throw AppFailure("Return the fan to Auto before removing this Mac’s pairing.") }
            _ = try await helper.request("unpair")
            // If deleting Keychain fails, retain an explicit error instead of claiming success.
            try store.delete()
            helper.stop(); pairingData = nil; paired = false; connected = false
            fanFeedback = nil
            preferences.removeObject(forKey: snapshotCacheKey)
            snapshot = nil; lastUpdated = nil; devices = []; didSearch = false
            notice = "Pairing removed from the thermostat and this Mac."
        }
    }
    func showDemo() {
        guard !busy, !paired else { return }
        connectionStage = nil
        demo = true; connected = false; error = nil; notice = nil
        snapshot = PreviewData.snapshot; lastUpdated = now()
    }
    func exitDemo() {
        fanRun = nil; fanFeedback = nil
        demo = false; snapshot = nil; lastUpdated = nil; notice = nil; error = nil; resumeFeedback = nil
    }
    private func accept(_ result: [String: Any]) throws {
        guard let value = result["snapshot"] else { throw AppFailure("The thermostat returned no readings.") }
        snapshot = try decode(HomeSnapshot.self, value)
        resumeFeedback = nil
        lastUpdated = now(); connected = true
        updateFanFeedbackReading()
        if !demo, !hasUnsavedPairing, let accessoryID, let snapshot, let lastUpdated,
           let data = try? JSONEncoder().encode(CachedHomeSnapshot(snapshot: snapshot, accessoryID: accessoryID, savedAt: lastUpdated)),
           data.count <= 512_000 {
            preferences.set(data, forKey: snapshotCacheKey)
        }
    }
    private func restoreSnapshot() {
        guard let accessoryID, let data = preferences.data(forKey: snapshotCacheKey) else { return }
        guard let cached = CachedHomeSnapshot.restore(data, accessoryID: accessoryID, now: now()) else {
            preferences.removeObject(forKey: snapshotCacheKey); return
        }
        snapshot = cached.snapshot
        lastUpdated = cached.savedAt
        // Cached capabilities and readings never enable controls or claim current operation.
        connected = false
    }
    private func decode<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
    }
}
