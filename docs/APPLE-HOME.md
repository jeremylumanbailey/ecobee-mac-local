# Existing Apple Home support (experimental)

Ecobee Local can open a separate **Ecobee Apple Home** companion window for a thermostat already visible in Apple's Home app on this Mac. Apple supplies authorization and pairing. The companion never imports pairing keys, resets a thermostat, or changes Home membership. Direct pairing remains available for setups without Apple Home.

The `v0.2.1-testing` DMG supports direct pairing and excludes the Apple Home companion. Compilation and automated checks do not establish live HomeKit compatibility. A provisioned build and a thermostat in Apple Home are required for live testing.

## User flow

1. Verify that Apple's Home app on the Mac can already see and control the thermostat, using the Apple Account with access to that Home.
2. In a build containing the provisioned companion, choose **Use an existing Apple Home** on the connection screen or **File > Use an Existing Apple Home...**. Alternatively, run the provisioned companion directly from Xcode.
3. Click **Continue with Apple Home** and approve Apple's Home-data permission prompt.
4. Select your Home and ecobee thermostat. A sole available Home/thermostat is selected automatically; otherwise the last valid selection is restored.
5. Wait for fresh readings before editing settings. Changes require **Apply changes**. A lost connection disables controls; **Refresh** retries reads, never settings writes.

Only selection identifiers and the temperature display unit are saved by the companion. No setup code is needed. This does not connect to Home Assistant or authorize a second direct-pairing Mac. A thermostat paired only to Ecobee Local will not appear in Apple Home automatically. Do not remove or reset an existing pairing just to test this feature.

## Controls and limits

- Temperature, humidity, HVAC mode and operating state, when readable through Apple's framework.
- Writable target temperature and heat/cool thresholds with fresh metadata validation and safe threshold write ordering.
- Standard fan Auto/manual controls only when an unambiguous fan service exposes the required writable characteristics. Actual fan state is separate from requested fan mode. Ecobee-specific fan characteristics may not be exposed by Apple Home; unsupported controls are omitted.
- Event updates plus 20-second polling. Reads/writes have bounded timeouts, stale-selection protection, and no automatic write retries.
- No interval timers, resume-schedule command, additional room sensors, or menu-bar controls in the companion yet. Existing direct-pairing features remain available in the native app.
- Connectivity follows the user's existing Apple Home configuration; the companion makes no guarantee of remote access.

## Xcode and signing prerequisites

The main app remains a native macOS Swift package. The companion uses Mac Catalyst because Apple supports the HomeKit framework on Mac through Catalyst. `EcobeeAppleHome.xcodeproj` builds a static `LocalCore` library and the companion, sharing production command validation.

Live Home access requires full Xcode with first-launch setup complete, paid Apple Developer Program membership, an Apple Development certificate, and a HomeKit-enabled App ID and development provisioning profile covering the test Mac. The Mac must already have access to an Apple Home containing an ecobee thermostat.

Open `EcobeeAppleHome.xcodeproj`, select the **EcobeeAppleHome** target, configure your team under **Signing & Capabilities**, choose a unique bundle identifier if necessary, and select **My Mac (Mac Catalyst)**. Enable automatic signing and let Xcode provision the development build. Do not commit certificates, profiles, account settings, or device identifiers.

An ad-hoc signature or Developer ID signing alone does **not** provide HomeKit framework access. The GitHub testing DMG remains for direct pairing; public Apple Home distribution requires a separately planned supported distribution route. See [Apple's capability table](https://developer.apple.com/help/account/reference/supported-capabilities-macos), [HomeKit provisioning guidance](https://developer.apple.com/forums/thread/849288), and [Catalyst guidance](https://developer.apple.com/forums/thread/822517).

## Build and validate

From the repository root:

```sh
# Compilation only: this output cannot access Apple Home.
bash scripts/build-apple-home.sh --compile-only

# After configuring the certificate and profile in Xcode:
ECOBEE_APPLE_TEAM=YOUR_TEAM_ID \
ECOBEE_APPLE_HOME_BUNDLE_ID=YOUR_UNIQUE_BUNDLE_ID \
bash scripts/build-apple-home.sh

# Pure logic, existing app, helper, and packaging checks; no real thermostat writes.
bash scripts/test.sh
```

Output: `.build-app/apple-home.noindex/Build/Products/Debug-maccatalyst/Ecobee Apple Home.app`. Use the same bundle ID in Xcode and scripts. `ECOBEE_APPLE_HOME_CONFIGURATION`, `ECOBEE_APPLE_HOME_BUILD_ROOT`, and `DEVELOPER_DIR` override configuration, build location, and Xcode path.

To include a **provisioned** companion in a new native build:

```sh
ECOBEE_APPLE_HOME_APP="$PWD/.build-app/apple-home.noindex/Build/Products/Debug-maccatalyst/Ecobee Apple Home.app" \
ECOBEE_APP_OUTPUT="$PWD/dist/Builds.noindex/apple-home-test/Ecobee Local.app" \
bash scripts/build-app.sh
```

Use a fresh output location. Packaging rejects an unprovisioned companion and never re-signs the companion with the native app's ad-hoc identity. Development profiles restrict which Macs can run the companion; do not publish this build as a generally installable release.

## Live acceptance test before distributing the companion

1. Grant access and compare temperature/humidity with Apple's Home app. Opening, selecting, and refreshing must change no settings.
2. Quit/reopen the companion, continue, and verify the previous valid selection returns.
3. Deny/revoke Home access and verify a recovery message and disabled controls; restore access and retry.
4. Disconnect the thermostat/network, verify disabled writes, then reconnect and refresh.
5. Make one intentional small setpoint change; confirm it on the thermostat and restore the original value manually.
6. If fan controls appear, test On/Auto, comparing requested mode separately from actual operation. Leave controls hidden if unsupported.
7. Confirm Home membership and automations remain intact. Check direct mode separately without resetting either pairing.

Record live results before distributing the companion. Automated mapper/write-plan tests do not exercise Apple's authorization UI, HomeKit callbacks, provisioning, or a real thermostat.
