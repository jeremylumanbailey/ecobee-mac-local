# Local Comfort Settings

Open **File → Comfort Settings…** or **Comfort Settings…** in the sidebar after connecting. The editor reads Home, Away, and Sleep temperatures directly from the paired thermostat; it needs no cloud account or developer API key.

Use the heating/cooling minus and plus buttons, then **Save** on the individual profile. The editor follows the main window's Fahrenheit/Celsius preference and quantizes values to the thermostat's advertised increments. **Discard** restores the latest readings without sending a command. Closing with unsaved edits offers a discard confirmation.

Saving changes the stored comfort temperatures. If that profile is active, this can affect operation immediately. The editor does not select a profile, create a hold, send Resume Schedule, or change the HVAC mode or fan settings. The thermostat remains responsible for applying its existing schedule.

## Availability and limits

- The Smart Thermostat Essential inspected here exposed stored heating and cooling targets only for Home, Away, and Sleep. It exposed no additional profile names or target pairs for custom settings. Use the ecobee app to edit those profiles and the weekly timetable. Changing the live targets would create a hold and would leave the stored custom profile unchanged.
- Missing, duplicate, unreadable, unsupported-unit, or read-only characteristics are shown as unavailable or read-only. Saving requires fresh readable heating/cooling values and usable device-reported limits for each changed field.
- The current sheet targets the first thermostat service displayed by the paired accessory. One Smart Thermostat Essential with one thermostat service has been live inspected; other models and firmware require validation.
- Drafts and comfort readings stay in memory and are separate from the main screen's startup cache. No new credentials, exports, cloud services, or background schedule runner are introduced.
- “Active at last read” describes the thermostat's report at the time of the last comfort read. It is not a continuously monitored indicator.

## Resuming the schedule

The dashboard shows a calendar menu such as **Sleep active** for a named profile. A manual hold can use that same profile. Open the menu and choose **Resume schedule** to clear a hold. If the thermostat reports temporary mode or no recognizable profile, the action appears directly as a button.

While the request is in progress, the dashboard shows **Resuming schedule…**. The app sends one command. If the first reading still shows temporary mode, it checks up to twice more. A transition from temporary mode to a named profile after an accepted command is the app’s signal for **Schedule resumed**. Otherwise it reports acceptance and the available readback. The thermostat has no separate readable hold flag. The next event time alone cannot distinguish a schedule change from a hold deadline.

## Save verification and recovery

Before a write, the helper fetches the current profile and compares both temperatures to the edit's baseline. If another controller changed it, the save is rejected. Review the latest readings and choose **Discard**, then re-enter the intended change. Reloading preserves unsaved drafts rather than silently replacing them.

Only changed temperatures are sent. When both change, the helper orders writes so heating/cooling do not temporarily cross, reads between writes, and stops if a write is rejected or the readback differs. A second read checks that the requested values remain before showing **Saved and verified**. These checks reduce conflicts; HomeKit does not provide an atomic compare-and-swap transaction across controllers.

If a connection or readback fails, some changes may already have applied. The editor explains this and shows fresh readings when available. Otherwise editing stays disabled until **Reload readings** succeeds. There are no automatic write retries or rollbacks. Temperature limits and additional constraints enforced by the thermostat can still cause a rejection.

## Developer verification

Run `scripts/test.sh` with the pinned helper Python environment. Tests cover explicit profile UUID mappings, metadata availability, limits/increments, Celsius/Fahrenheit conversion, conflicts, partial writes, ordering, uncertain responses, readback mismatch, and UI model state.

`tools/comfort-settings/capability_probe.py` is read-only and is launched through the existing scoped `KeychainProbe` reader. It exports only the six known comfort fields and model/firmware information; credential bytes stay in anonymous process pipes. Do not name a Python probe `inspect.py`, which shadows Python's standard library.

`tools/comfort-settings/live_trial.py` is a separate developer acceptance test, not app behavior. It requires explicit user agreement and environment parameters for the exact baseline/temporary Home/Away/Sleep heating value. It checks that the profile is inactive, permits only a positive change of at most 0.5°C, verifies a fresh connection, waits two minutes, and restores the approved baseline. This deliberate restoration is separate from the editor's no-rollback policy.

Before that test writes, it saves a credential-free recovery record at `.build-app/comfort-trial-recovery.json` with owner-only permissions. A remaining record blocks new trials. If interrupted, restore connectivity and run the same scoped launcher with `live_trial.py --cleanup`. Recovery checks the accessory digest and exact temporary values and refuses to overwrite conflicting external edits. Do not delete a remaining recovery record to bypass these checks.

Use an actual thermostat/Pixel comparison to confirm profile labels before any first write on another model or firmware. Older library versions have interchanged the Away/Sleep UUID names; this implementation uses an explicit mapping validated against the user's app.
