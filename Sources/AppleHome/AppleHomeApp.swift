import SwiftUI

/// Separate process for the HomeKit entitlement and Apple Home consent boundary.
@main struct AppleHomeApp: App {
    @StateObject private var model = AppleHomeModel()
    var body: some Scene {
        WindowGroup("Ecobee Local · Apple Home") {
            AppleHomeView().environmentObject(model)
        }
    }
}
