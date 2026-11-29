# Second direct HomeKit controller proof of concept

Branch: `feature/second-controller-poc`, based on `main` in a separate worktree. The installed app and previous experimental branches remain unchanged.

This tests a second direct HomeKit identity on the same Mac. It does not use Apple Home, Shortcuts, an iPhone/iPad, a home hub, or Apple's HomeKit framework entitlement. It requires an already working Ecobee Local pairing with administrator permission.

## Test operations

1. A small Swift executable reads only the existing `local.ecobee.mac.homekit.v1` / `homekit-pairing` Keychain item. macOS may request approval. It passes credentials through an anonymous pipe to the pinned Python helper environment. Credentials are never printed or written to disk.
2. The probe authenticates as the current controller, reads temperatures, lists controllers, and verifies that the current public key has administrator permission.
3. It generates a fresh Ed25519 key pair and UUID, then registers that identity as a **non-admin User**. This grants accessory access; it is not a protocol-enforced read-only permission. The experiment itself performs no characteristic writes.
4. A separate controller instance authenticates using only the new identity and reads temperature data. A read count is reported, not names, addresses, keys, or actual readings.
5. The original administrator removes only the temporary identity. The probe verifies the original controller list is restored, establishes a fresh connection with the original identity, and verifies a temperature read and administrator status.
6. Swift reads the original Keychain item again and checks that its bytes are unchanged.

No calls change HVAC modes, setpoints, fan state, schedules, or existing pairings. There is no broad reset/unpair operation. Every removal validates that its target differs from the original identity and exactly matches the generated public key with non-admin permissions.

## Run

```sh
ECOBEE_TEST_PYTHON=/absolute/path/to/app-helper-environment/bin/python \
    bash tools/second-controller/run.sh
```

Use the existing pinned environment (`helper/requirements.lock`). The test uses the local network and macOS Keychain; execution inside a restricted agent sandbox may require explicit access. It does not replace or launch the normal app. Approve expected Keychain prompts directly on your Mac; never paste a pairing code, password, or exported credential into chat.

## Interrupted test recovery

Before adding the controller, the probe writes `.build-app/second-controller-cleanup.json` with mode 0600. It contains only the test controller UUID/public key and a digest tying the record to the accessory. It contains no private key or primary controller identity. The directory is git-ignored.

If an error, crash, or network interruption prevents verified cleanup, the file remains and further new experiments are refused. Restore the connection and run:

```sh
ECOBEE_TEST_PYTHON=/absolute/path/to/app-helper-environment/bin/python \
    bash tools/second-controller/run.sh --cleanup
```

Cleanup uses the original saved administrator identity and validates the marker against the connected accessory. It never removes the original controller or a controller whose key/permissions do not match the marker. Do not delete a remaining marker to bypass this check. No automatic retries add more controllers.

## Validation

The fixture tests cover independent identities/keys, preserving other controllers, rejecting non-admin or mismatched original credentials, cleanup after failed connection/read/transport close/uncertain addition, preserving recovery information on failed removal, refusing an existing marker, and refusing cleanup of the original controller, a different accessory, or a mismatched controller key/permission. They never contact a real thermostat or read Keychain.

Run the new tests with the helper environment's Python:

```sh
python -m unittest discover -s Tests/HelperTests -p test_second_controller.py
```

Live results are recorded separately after the authorized experiment. A successful test establishes direct additional-controller access for this thermostat/firmware only; it does not establish interoperability with Apple Home or provide a user-facing "Authorize another Mac" feature yet.

## Live result — November 28, 2026: passed

After the user approved the scoped Keychain read, the probe completed with exit status 0:

- Original controller authenticated successfully.
- A distinct non-admin controller was authorized while the original administrator remained present.
- The second controller independently authenticated and returned one valid temperature reading.
- The original administrator removed the temporary controller.
- The final controller list exactly matched the original baseline (one original controller).
- A fresh connection using the original identity succeeded and read temperature again.
- The original Keychain data was byte-for-byte unchanged.
- No cleanup record remained, and no private test keys were written to disk.
- No temperature, HVAC, fan, schedule, or other accessory-setting command was sent.

All 78 Python tests passed, including 13 new second-controller fixture tests. The Swift Keychain probe compiled and was ad-hoc signed successfully. `git diff --check` and shell syntax validation passed. Native app sources, installed app, and `main` were unchanged. No commit, merge, push, or release was made.

This proves the additional-controller authentication/read/cleanup path on the user's thermostat. A future production implementation still needs a secure cross-Mac authorization exchange, persistence of each new Mac's own credentials in its Keychain, clear approval/revocation UI, and recovery handling. This experiment intentionally discards the temporary identity after verification.

## Production follow-up

The original experiment above is historical. The app now includes the [Authorize another Mac workflow](AUTHORIZE-ANOTHER-MAC.md). `feature_probe.py` exercises its production helper routes using independent temporary credentials, verifies revocation, and checks that the original administrator reconnects. It uses the same scoped `KeychainProbe` launcher, with `.build-app/mac-authorization-cleanup.json` as its recovery marker. Pass `--cleanup` to that launcher/script combination only if this marker remains after an interrupted feature test. Never delete a remaining marker to bypass recovery.
