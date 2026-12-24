import AppKit

/// Apple manages the companion's Home access. Never transfer direct-pairing keys to it.
@MainActor enum AppleHomeLauncher {
    static var companionURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Ecobee Apple Home.app")
    }

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: companionURL.appendingPathComponent("Contents/Info.plist").path)
    }

    static func open() async throws {
        guard isAvailable else {
            throw AppFailure("This build does not include Apple Home support. Build and provision the Apple Home companion using the instructions in docs/APPLE-HOME.md. Your existing direct pairing is unchanged.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: companionURL, configuration: configuration)
    }
}
