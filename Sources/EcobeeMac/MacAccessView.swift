import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct MacAccessView: View {
    @EnvironmentObject private var model: AppModel
    @State<String> private var macName = Host.current().localizedName ?? "My Mac"
    @State<Bool> private var requestCompared = false
    @State<Bool> private var approvalCompared = false
    @State<MacAccessGrant?> private var revokeTarget = nil
    @State<Bool> private var discardRequest = false
    @State<Bool> private var forgetLocal = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Authorize another Mac").font(.title2.bold())
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button("Done") { model.showMacAccess = false }.disabled(model.busy)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Each Mac keeps its own private keys in Keychain. Exchange only the request and approval files, using AirDrop or another trusted channel. Both Macs and the thermostat must be on the home network to connect.")
                    if let error = model.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    if let notice = model.notice { Text(notice).foregroundStyle(.secondary) }
                    if !model.accessLoaded {
                        Button("Load saved access data") { Task { await model.openMacAccess() } }.disabled(model.busy)
                    } else if model.demo {
                        Text("Exit demo to manage real Mac access.")
                    } else if !model.paired { requestingMac }
                    else if model.isAuthorizedMac {
                        Text("This Mac has thermostat-control access. To authorize or revoke other Macs, use the original administrator Mac.")
                        Button("Forget this Mac locally…", role: .destructive) { forgetLocal = true }.disabled(model.busy || model.fanRun != nil)
                        Text("Have the administrator revoke this Mac first. Forgetting removes local keys only.").font(.caption).foregroundStyle(.secondary)
                        if model.accessState.pending != nil { Button("Discard completed request copy…") { discardRequest = true }.disabled(model.busy) }
                    } else { authorizingMac }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }.padding(24).frame(width: 720, height: 680)
            .onChange(of: model.reviewedRequestFingerprint) { _, _ in requestCompared = false }
            .onChange(of: model.reviewedApprovalFingerprint) { _, _ in approvalCompared = false }
            .alert("Revoke this Mac’s access?", isPresented: Binding(get: { revokeTarget != nil }, set: { if !$0 { revokeTarget = nil } })) {
                Button("Cancel", role: .cancel) { revokeTarget = nil }
                Button("Revoke access", role: .destructive) {
                    if let grant = revokeTarget { Task { await model.revokeMac(grant) } }
                    revokeTarget = nil
                }
            } message: { Text("Only \(revokeTarget?.request.name ?? "this Mac") will lose access. This administrator Mac’s pairing stays intact. Stop any fan timer on that Mac first.") }
            .alert("Discard the pending request?", isPresented: $discardRequest) {
                Button("Cancel", role: .cancel) {}
                Button("Discard request", role: .destructive) { Task { await model.discardAccessRequest() } }
            } message: { Text("This deletes the pending private key on this Mac. If the request was already approved, revoke it on the administrator Mac too.") }
            .alert("Forget this Mac locally?", isPresented: $forgetLocal) {
                Button("Cancel", role: .cancel) {}
                Button("Forget locally", role: .destructive) { Task { await model.forgetAuthorizedMac() } }
            } message: { Text("The saved pairing on this Mac will be deleted. This does not revoke its permission on the thermostat; do that from the administrator Mac.") }
    }
    private var requestingMac: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("On the new Mac").font(.headline)
            if let pending = model.accessState.pending {
                Text("Request for \(pending.request.name)")
                verificationCode(model.requestFingerprint)
                Button("Export access request…") { save(pending.request, name: "Mac.ecobee-request.json") }.disabled(model.busy)
                Text("Send this request to the connected administrator Mac. Compare the request code shown on both Macs before approving it.").font(.callout)
                Divider()
                Button("Import approval…") {
                    load(AccessApproval.self) { value in Task { await model.reviewAccessApproval(value) } }
                }.disabled(model.busy)
                if model.reviewedApproval != nil {
                    Text("Approval verification code").font(.headline)
                    verificationCode(model.reviewedApprovalFingerprint)
                    Toggle("This code matches the approval shown on the administrator Mac", isOn: $approvalCompared)
                    Button("Connect this Mac") { Task { await model.acceptAccessApproval() } }
                        .buttonStyle(.borderedProminent).disabled(model.busy || !approvalCompared)
                }
                Button("Discard pending request…", role: .destructive) { discardRequest = true }.disabled(model.busy)
            } else {
                TextField("Name for this Mac", text: $macName).textFieldStyle(.roundedBorder)
                Button("Create access request") { Task { await model.createAccessRequest(name: macName) } }
                    .buttonStyle(.borderedProminent).disabled(model.busy || macName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text("The private key is saved before an export is offered. You will not need the thermostat’s setup code.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private var authorizingMac: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("On the administrator Mac").font(.headline)
            if !model.connected { Text("Reconnect to the thermostat before granting or revoking access.").foregroundStyle(.orange) }
            Button("Import another Mac’s request…") {
                load(AccessRequest.self) { value in Task { await model.reviewAccessRequest(value) } }
            }.disabled(model.busy)
            if let request = model.reviewedRequest {
                Text("Authorize \(request.name)?").font(.headline)
                verificationCode(model.reviewedRequestFingerprint)
                Toggle("This request code matches the code shown on the new Mac", isOn: $requestCompared)
                Text("This grants thermostat controls, including heating, cooling and fan settings. It does not allow that Mac to authorize other controllers.").font(.callout)
                Button("Authorize this Mac") { Task { await model.authorizeMac(request) } }
                    .buttonStyle(.borderedProminent).disabled(model.busy || !model.connected || model.hasUnsavedPairing || !requestCompared)
            }
            Divider()
            Text("Mac access records").font(.headline)
            if model.accessState.grants.isEmpty { Text("No Macs have been authorized through this app yet.").foregroundStyle(.secondary) }
            ForEach(model.accessState.grants) { grant in
                VStack(alignment: .leading, spacing: 10) {
                    Text(grant.request.name).font(.headline)
                    if let approval = grant.approval {
                        Text("Authorization confirmed").font(.caption).foregroundStyle(.secondary)
                        verificationCode(grant.fingerprint)
                        Button("Export approval…") { save(approval, name: "Mac.ecobee-approval.json") }.disabled(model.busy)
                    } else {
                        Text("Authorization pending or unconfirmed. Check / Finish verifies this same request; it will not create a different identity.").font(.callout).foregroundStyle(.orange)
                    }
                    HStack {
                        Button("Check / Finish") { Task { await model.authorizeMac(grant.request) } }
                        Button("Revoke…", role: .destructive) { revokeTarget = grant }
                    }.disabled(model.busy || !model.connected || model.hasUnsavedPairing)
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(.gray.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
    private func verificationCode(_ code: String?) -> some View {
        Text(code ?? "Code unavailable — reload saved access data.").font(.system(.caption, design: .monospaced))
            .fixedSize(horizontal: false, vertical: true).padding(10).background(.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }
    private func save<T: Encodable>(_ value: T, name: String) {
        do {
            let data = try AccessFiles.encode(value)
            let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = name
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try data.write(to: url, options: [.atomic])
        } catch { model.error = "Could not export access file: \(error.localizedDescription)" }
    }
    private func load<T: Decodable>(_ type: T.Type, use: (T) -> Void) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { use(try AccessFiles.read(type, from: url)) }
        catch { model.error = "Could not read this access file. Select a valid Ecobee Local request or approval." }
    }
}
