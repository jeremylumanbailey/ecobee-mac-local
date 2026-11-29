import Foundation
import Security

// This executable performs a scoped READ only. No Keychain writes/deletes or credential export.
func loadPairing() throws -> Data {
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.ecobee.mac.homekit.v1",
        kSecAttrAccount as String: "homekit-pairing",
        kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data else {
        throw NSError(domain: "KeychainRead", code: Int(status))
    }
    return data
}
let args = CommandLine.arguments
if args.count < 3 || args.count > 4 || (args.count == 4 && args[3] != "--cleanup") {
    print("Usage: KeychainProbe /absolute/python /absolute/probe.py [--cleanup]"); exit(2)
}
do {
    let before = try loadPairing()
    guard before.count <= 65536 else { throw NSError(domain: "PairingTooLarge", code: 1) }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: args[1])
    task.arguments = ["-B", args[2]] + (args.count == 4 ? [args[3]] : [])
    let pipe = Pipe(); task.standardInput = pipe
    task.standardOutput = FileHandle.standardOutput
    task.standardError = FileHandle.nullDevice
    try task.run()
    try pipe.fileHandleForWriting.write(contentsOf: before)
    try pipe.fileHandleForWriting.close()
    task.waitUntilExit()
    guard try loadPairing() == before else { throw NSError(domain: "KeychainChanged", code: 1) }
    print("{\"event\":\"original_keychain_data_unchanged\"}")
    exit(task.terminationStatus)
} catch {
    let failure = error as NSError
    // Scoped status only; never include Keychain contents or subprocess environment.
    print("Probe launcher failed: \(failure.domain) status \(failure.code)")
    exit(1)
}
