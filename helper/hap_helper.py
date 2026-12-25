"""Private JSON-lines IPC helper. Credentials only travel over inherited pipes.

IP HomeKit only: no cloud endpoints, listening web server, Bluetooth, or credential files.
"""
import asyncio
import access_sharing
import comfort_settings
import json
import logging
import math
import re
import sys
import time
from datetime import datetime, timedelta, timezone

BASE = "-0000-1000-8000-0026BB765291"
def uuid(short):
    return short.upper().zfill(8) + BASE if len(short) <= 8 else short.upper()

TYPES = {"current": "11", "humidity": "10", "mode": "33", "state": "0F",
         "fanState": "AF",  # Current operation, distinct from the requested fan mode.
         "target": "35", "heat": "12", "cool": "0D",
         "fan": "C35DA3C0-E004-40E3-B153-46655CDD9214",
         "resume": "FA128DE6-9D7D-49A4-B6D8-4E4E234DEE38"}
WRITABLE = {"mode", "target", "heat", "cool", "fan", "resume"}

def by_type(service, kind):
    return next((c for c in service.get("characteristics", []) if uuid(c["type"]) == uuid(kind)), None)

def numeric(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)

def parse_accessories(accessories):
    thermostats, sensors = [], []
    model, firmware, root_name = "Ecobee", "Unknown", "My thermostat"
    for accessory in accessories:
        aid = accessory["aid"]
        info = next((s for s in accessory.get("services", []) if uuid(s["type"]) == uuid("3E")), {})
        def info_value(kind, default):
            return (by_type(info, kind) or {}).get("value", default)
        name = info_value("23", f"Accessory {aid}")
        for service in accessory.get("services", []):
            if uuid(service["type"]) == uuid("4A"):
                model = info_value("21", model)
                firmware = info_value("52", firmware)
                root_name = name
                item = {"id": f"{aid}.{service['iid']}", "name": name, "fields": {}}
                mode = comfort_settings.current_mode(service)
                if mode is not None:
                    item["comfortMode"] = mode
                for field, kind in TYPES.items():
                    char = by_type(service, kind)
                    if not char:
                        continue
                    # Error-valued characteristics must never masquerade as fresh readings.
                    if char.get("status", 0) != 0:
                        continue
                    value = char.get("value")
                    if numeric(value):
                        item[field] = value
                    if field in WRITABLE and "pw" in char.get("perms", []):
                        meta = {"aid": aid, "iid": char["iid"], "format": char.get("format", "float")}
                        for src, dst in [("minValue", "minimum"), ("maxValue", "maximum"), ("minStep", "step"), ("valid-values", "validValues")]:
                            if src in char:
                                meta[dst] = char[src]
                        item["fields"][field] = meta
                thermostats.append(item)
            elif uuid(service["type"]) in {uuid("8A"), uuid("86")}:
                temperature_field = by_type(service, "11") or {}
                occupancy_field = by_type(service, "71") or {}
                temperature = temperature_field.get("value") if temperature_field.get("status", 0) == 0 else None
                occupancy = occupancy_field.get("value") if occupancy_field.get("status", 0) == 0 else None
                sensor = next((s for s in sensors if s["id"] == str(aid)), None)
                if sensor is None:
                    sensor = {"id": str(aid), "name": name}
                    sensors.append(sensor)
                if numeric(temperature):
                    sensor["temperature"] = temperature
                if occupancy in (0, 1):
                    sensor["occupied"] = bool(occupancy)
    return {"name": root_name, "model": model, "firmware": firmware, "thermostats": thermostats, "sensors": sensors}

# Inspection only: these UUIDs are deliberately NOT in WRITABLE.
TIMER_INSPECTION_TYPES = {
    "holdEnd": "1621F556-1367-443C-AF19-82AF018E99DE",
    "setHoldSchedule": "1B300BC2-CFFC-47FF-89F9-BD6CCF5F2853",
    "currentComfort": comfort_settings.CURRENT_PROFILE,
    "fanRequested": TYPES["fan"],
    "fanReadback": "48F62AEC-4171-4B4A-8F0E-1EEB6708B3FB",
    "fanState": "AF", "fanTarget": "BF",
    "setDuration": "D3", "remainingDuration": "D4",
    "mode": "33", "state": "0F", "target": "35", "heat": "12", "cool": "0D",
}

def inspect_fan_timer(accessories):
    """Return an allowlisted, read-only report; never export raw accessory data or keys."""
    snapshot = parse_accessories(accessories)
    services = []
    for accessory in accessories:
        for service in accessory.get("services", []):
            if uuid(service["type"]) not in {uuid("4A"), uuid("40"), uuid("B7")}:
                continue
            fields = {}
            for name, kind in TIMER_INSPECTION_TYPES.items():
                char = by_type(service, kind)
                if char is None:
                    fields[name] = {"present": False}
                    continue
                entry = {"present": True, "iid": char["iid"], "type": uuid(kind),
                         "format": char.get("format"), "perms": char.get("perms", [])}
                status = char.get("status", 0)
                if status:
                    entry["status"] = status
                elif "pr" in char.get("perms", []):
                    value = char.get("value")
                    if name == "holdEnd":
                        if isinstance(value, str) and re.fullmatch(r"[0-9TQZ:+.\-]{1,64}", value):
                            entry["value"] = value
                    elif numeric(value):
                        entry["value"] = value
                fields[name] = entry
            services.append({"aid": accessory["aid"], "serviceIID": service["iid"], "fields": fields})
    return {"model": snapshot["model"], "firmware": snapshot["firmware"], "services": services}

def prepare_fan_deadline_trial(accessories, expected_end, now=None):
    """Bounded investigation only: shorten an existing native fan hold with HVAC off."""
    report = inspect_fan_timer(accessories)
    if report["model"] != "ECB701" or report["firmware"] != "4.10.40048":
        raise ValueError("This trial is limited to the Essential firmware inspected during development.")
    services = report["services"]
    if len(services) != 1:
        raise ValueError("This trial requires exactly one thermostat/fan service.")
    service = services[0]; fields = service["fields"]
    required = {"mode": 0, "state": 0, "currentComfort": 3, "fanRequested": 100,
                "fanReadback": 100, "fanTarget": 0, "fanState": 2}
    if any(fields[key].get("value") != value for key, value in required.items()):
        raise ValueError("Start a native fan-only hold with heating/cooling Off before this trial.")
    field = fields["holdEnd"]
    raw = field.get("value")
    if not isinstance(raw, str) or raw != expected_end or "pw" not in field.get("perms", []):
        raise ValueError("The hold changed or its deadline cannot be written. Inspect it again first.")
    suffix = raw[-1:] if raw[-1:] in ("T", "Q") else ""
    try:
        end = datetime.fromisoformat(raw[:-1] if suffix else raw)
    except ValueError:
        raise ValueError("The thermostat deadline format is not supported for this trial.") from None
    if end.utcoffset() is None:
        raise ValueError("The thermostat did not supply a timezone offset for this trial.")
    now = now or datetime.now(timezone.utc)
    seconds_left = (end - now).total_seconds()
    if not 180 <= seconds_left <= 6 * 3600:
        raise ValueError("The native fan hold must have between 3 minutes and 6 hours remaining.")
    new_end = (now.astimezone(end.tzinfo) + timedelta(minutes=2)).replace(microsecond=0)
    # Essential 4.10.40048 shifts offset-bearing writes by four hours in live testing.
    # Send thermostat-local wall time without offset/suffix, matching HA PR 130736.
    value = new_end.strftime("%Y-%m-%dT%H:%M:%S")
    expected_readback = new_end.isoformat(timespec="seconds") + suffix
    baseline = {key: fields[key].get("value") for key in ("mode", "state", "heat", "cool", "target")}
    if any(not numeric(value) for value in baseline.values()):
        raise ValueError("Current climate settings must be readable before the trial.")
    return [(service["aid"], field["iid"], value)], expected_readback, baseline

def validate_writes(snapshot, thermostat_id, changes):
    """Resolve addresses from a fresh accessory inventory, never trust client-provided IIDs."""
    thermostat = next((t for t in snapshot["thermostats"] if t["id"] == thermostat_id), None)
    if thermostat is None:
        raise ValueError("The selected thermostat is no longer available. Refresh and retry.")
    if not isinstance(changes, dict) or not changes or set(changes) - WRITABLE:
        raise ValueError("Unsupported thermostat command.")
    if "resume" in changes and len(changes) != 1:
        raise ValueError("Resume schedule must be sent separately.")
    writes = []
    for field, value in changes.items():
        metadata = thermostat["fields"].get(field)
        if metadata is None:
            raise ValueError(f"The thermostat does not expose a writable {field} control.")
        if field == "resume":
            if value is not True:
                raise ValueError("Invalid resume command.")
        else:
            if not numeric(value):
                raise ValueError("A control value must be a finite number.")
            if field == "mode" and value not in [0, 1, 2, 3]:
                raise ValueError("Unsupported heating/cooling mode.")
            if field == "fan" and value not in [0, 100]:
                raise ValueError("Fan must be auto or on.")
            if field in {"target", "heat", "cool"} and not 4 <= value <= 35:
                raise ValueError("Choose a temperature between 4°C and 35°C.")
            if "minimum" in metadata and value < metadata["minimum"] - 1e-6:
                raise ValueError("The temperature is below the thermostat’s allowed range.")
            if "maximum" in metadata and value > metadata["maximum"] + 1e-6:
                raise ValueError("The temperature is above the thermostat’s allowed range.")
            if metadata.get("validValues") and value not in metadata["validValues"]:
                raise ValueError("That setting is not supported by the thermostat.")
            step = metadata.get("step", 0)
            if step and abs((value - metadata.get("minimum", 0)) / step - round((value - metadata.get("minimum", 0)) / step)) > 1e-5:
                raise ValueError("That temperature does not match the thermostat’s supported increments.")
            if metadata.get("format") in {"uint8", "uint16", "uint32", "int"}:
                if value != int(value):
                    raise ValueError("This control requires a whole number.")
                value = int(value)
        writes.append((metadata["aid"], metadata["iid"], value))
    if "heat" in changes or "cool" in changes:
        heat, cool = changes.get("heat", thermostat.get("heat")), changes.get("cool", thermostat.get("cool"))
        if not numeric(heat) or not numeric(cool) or heat >= cool:
            raise ValueError("The heating target must be below the cooling target.")
    return writes

class Bridge:
    def __init__(self):
        self.zc = self.browser = self.controller = self.pairing = None
        self.finish_pairing = None
        self.pair_deadline = 0

    async def start(self):
        if self.controller:
            return
        from zeroconf.asyncio import AsyncZeroconf, AsyncServiceBrowser
        from aiohomekit.controller.ip.controller import IpController
        from aiohomekit.characteristic_cache import CharacteristicCacheMemory
        self.zc = AsyncZeroconf()
        self.browser = AsyncServiceBrowser(self.zc.zeroconf, "_hap._tcp.local.", handlers=[lambda **kwargs: None])
        self.controller = IpController(CharacteristicCacheMemory(), self.zc)
        await self.controller.async_start()

    async def snapshot(self):
        if self.pairing is None:
            raise ValueError("Pair with a thermostat first.")
        return parse_accessories(await self.pairing.list_accessories_and_characteristics())

    async def command(self, request):
        command = request.get("command")
        if command == "hello":
            return {"version": 1, "transport": "HomeKit over local Wi-Fi"}
        if command == "make_access_request":
            pending = access_sharing.create_pending(request.get("name", ""))
            return {"pending": pending, "fingerprint": access_sharing.fingerprint(pending["request"])}
        if command == "inspect_access_request":
            value = access_sharing.validate_request(request.get("request"))
            return {"fingerprint": access_sharing.fingerprint(value)}
        if command == "inspect_access_approval":
            access_sharing.pairing_for_approval(request.get("approval"), request.get("pending"))
            return {"fingerprint": access_sharing.fingerprint(request["approval"])}
        await self.start()
        if command in {"authorize_mac", "revoke_mac"}:
            if self.pairing is None:
                raise ValueError("Reconnect before managing Mac access.")
            expected = request.get("accessoryID")
            if not isinstance(expected, str) or not expected:
                raise ValueError("An accessory identity is required.")
            if command == "authorize_mac":
                approval = await access_sharing.authorize(self.pairing, request.get("request"), expected)
                return {"approval": approval, "fingerprint": access_sharing.fingerprint(approval)}
            return await access_sharing.revoke(self.pairing, request.get("request"), expected)
        if command == "accept_mac_approval":
            if self.pairing is not None:
                raise ValueError("This Mac is already connected. Its pairing will not be replaced.")
            data = access_sharing.pairing_for_approval(request.get("approval"), request.get("pending"))
            data["EcobeeLocalAccess"] = "user"
            self.pairing = self.controller.load_pairing("thermostat", data)
            try:
                snapshot = await self.snapshot()
                if not snapshot["thermostats"]:
                    raise ValueError("The approved accessory exposes no thermostat.")
            except Exception:
                await self.close()
                raise
            return {"pairing": data, "snapshot": snapshot}
        if command == "discover":
            await asyncio.sleep(6)
            devices = []
            async for discovery in self.controller.async_discover():
                d = discovery.description
                if int(d.category) != 9 and "ecobee" not in (d.name + d.model).lower():
                    continue
                devices.append({"id": d.id, "name": d.name, "model": d.model,
                                "address": d.address, "available": bool(int(d.status_flags) & 1)})
            return {"devices": devices}
        if command == "start_pairing":
            if endpoint := request.get("endpoint"):
                from aiohomekit.zeroconf import HomeKitService
                from aiohomekit.controller.ip.discovery import IpDiscovery
                from aiohomekit.model.feature_flags import FeatureFlags
                from aiohomekit.model.status_flags import StatusFlags
                from aiohomekit.model.categories import Categories
                if endpoint["id"].lower() != request["deviceID"].lower():
                    raise ValueError("The discovery identity changed. Search again.")
                description = HomeKitService(name=endpoint["name"], id=endpoint["id"], model=endpoint["model"],
                    feature_flags=FeatureFlags(endpoint["featureFlags"]), status_flags=StatusFlags(endpoint["statusFlags"]),
                    config_num=endpoint["configNumber"], state_num=1, category=Categories(9), protocol_version="1.1",
                    type="_hap._tcp.local.", address=endpoint["address"], addresses=[endpoint["address"]], port=endpoint["port"])
                discovery = IpDiscovery(self.controller, description)
            else:
                discovery = await self.controller.async_find(request["deviceID"], timeout=10)
            if not int(discovery.description.status_flags) & 1:
                raise ValueError("This thermostat is already paired to a HomeKit controller.")
            self.finish_pairing = await discovery.async_start_pairing("thermostat")
            self.pair_deadline = time.monotonic() + 180
            return {"ready": True}
        if command == "finish_pairing":
            if not self.finish_pairing or time.monotonic() > self.pair_deadline:
                raise ValueError("The pairing session expired. Select the thermostat and start again.")
            pin = re.sub(r"[- ]", "", request.get("pin", ""))
            if not re.fullmatch(r"\d{8}", pin):
                raise ValueError("Enter the eight-digit code shown on the thermostat.")
            finish, self.finish_pairing = self.finish_pairing, None
            self.pairing = await finish(f"{pin[:3]}-{pin[3:5]}-{pin[5:]}")
            # Return keys immediately, before any optional reads can fail. Swift saves to Keychain.
            return {"pairing": self.pairing.pairing_data}
        if command == "connect":
            if self.pairing:
                await self.pairing.close()
            data = request.get("pairing")
            if not isinstance(data, dict) or data.get("Connection") != "IP":
                raise ValueError("The saved pairing is not a local IP pairing.")
            if endpoint := request.get("endpoint"):
                if endpoint["id"].lower() != data["AccessoryPairingID"].lower():
                    raise ValueError("Discovery returned a different thermostat.")
                data = dict(data, AccessoryIP=endpoint["address"], AccessoryIPs=[endpoint["address"]], AccessoryPort=endpoint["port"])
            self.pairing = self.controller.load_pairing("thermostat", data)
            if self.pairing is None:
                raise ValueError("The saved pairing could not be loaded.")
            return {"snapshot": await self.snapshot()}
        if command == "refresh":
            return {"snapshot": await self.snapshot()}
        if command in {"read_comfort_settings", "write_comfort_settings"}:
            if self.pairing is None:
                raise ValueError("Reconnect before reading or editing Comfort Settings.")
            if command == "read_comfort_settings":
                return {"comfort": await comfort_settings.read(self.pairing, request.get("thermostatID"))}
            return await comfort_settings.write(self.pairing, request.get("thermostatID"),
                                                request.get("profileID"), request.get("baseline"), request.get("changes"))
        if command == "inspect_fan_timer":
            if self.pairing is None:
                raise ValueError("Reconnect before inspecting timer capabilities.")
            accessories = await self.pairing.list_accessories_and_characteristics()
            return {"diagnostics": inspect_fan_timer(accessories)}
        if command == "test_fan_deadline":
            if self.pairing is None:
                raise ValueError("Reconnect before testing a fan deadline.")
            accessories = await self.pairing.list_accessories_and_characteristics()
            writes, deadline, baseline = prepare_fan_deadline_trial(accessories, request.get("expectedEnd"))
            results = await self.pairing.put_characteristics(writes)
            if any(r.get("status", 0) != 0 for r in results.values()):
                raise ValueError("The deadline write was rejected. Check the native fan hold before trying again.")
            try:
                # /accessories can briefly echo the write before firmware normalizes it.
                await asyncio.sleep(4)
                report = inspect_fan_timer(await self.pairing.list_accessories_and_characteristics())
                fields = report["services"][0]["fields"]
                confirmed = fields["holdEnd"].get("value") == deadline
                climate_unchanged = all(fields[key].get("value") == value for key, value in baseline.items())
                return {"diagnostics": report, "deadline": deadline,
                        "deadlineConfirmed": confirmed, "climateUnchanged": climate_unchanged}
            except Exception:
                return {"deadline": deadline, "deadlineConfirmed": False, "climateUnchanged": False}
        if command == "write":
            snapshot = await self.snapshot()
            writes = validate_writes(snapshot, request.get("thermostatID"), request.get("changes"))
            results = await self.pairing.put_characteristics(writes)
            if any(r.get("status", 0) != 0 for r in results.values()):
                raise ValueError("The thermostat rejected one or more changes. Refresh to check its current settings; some changes may have applied.")
            try:
                latest = await self.snapshot()
                if request["changes"].get("resume") is True:
                    # A clear-hold write can be acknowledged before the mode updates.
                    # Re-read only. Neither a timestamp nor the write-only command is a hold flag.
                    for delay in (1, 2):
                        selected = next((t for t in latest["thermostats"] if t["id"] == request["thermostatID"]), None)
                        if not selected or selected.get("comfortMode") != "temporary":
                            break
                        await asyncio.sleep(delay)
                        latest = await self.snapshot()
                return {"snapshot": latest}
            except Exception:
                return {"warning": "The command was accepted, but updated readings are unavailable. Refresh to confirm the current settings."}
        if command == "unpair":
            if self.pairing is None:
                raise ValueError("Reconnect before removing the pairing.")
            if self.pairing.pairing_data.get("EcobeeLocalAccess") == "user":
                raise ValueError("Ask the authorizing Mac to revoke this Mac, then use Forget this Mac locally.")
            rows = await self.pairing.list_pairings()
            if len(rows) > 1:
                raise ValueError("Other controllers still use this thermostat. Revoke their access before removing the original administrator pairing.")
            result = await self.pairing.remove_pairing(self.pairing.pairing_data["iOSPairingId"])
            if result is not True:
                raise ValueError("The thermostat did not confirm that pairing was removed.")
            await self.pairing.close()
            self.pairing = None
            return {"removed": True}
        raise ValueError("Unknown command.")

    async def close(self):
        # A revoked identity can re-raise its authentication error during close.
        # Release every resource anyway, and make repeated close calls harmless.
        resources = [(self.pairing, 'close'), (self.controller, 'async_stop'),
                     (self.browser, 'async_cancel'), (self.zc, 'async_close')]
        self.pairing = self.controller = self.browser = self.zc = None
        self.finish_pairing = None
        for resource, method in resources:
            if resource is not None:
                try:
                    await getattr(resource, method)()
                except Exception:
                    pass  # The original command failure is reported by the caller.

def safe_error(error, command):
    if isinstance(error, ValueError):
        return str(error)
    name = type(error).__name__
    if name in {"AuthenticationError", "InvalidSignatureError", "UnpairedError"}:
        return "Pairing was not accepted. Check the code, or whether HomeKit pairing was reset on the thermostat."
    if name in {"MaxTriesError", "BackoffError", "BusyError"}:
        return "The thermostat asked us to wait. Close its pairing screen, wait a minute, then try again."
    if isinstance(error, (TimeoutError, OSError)) or "Connection" in name or "NotFound" in name:
        message = "The thermostat could not be reached. Check the same local network and macOS Local Network permission."
    else:
        message = f"Local connection failed ({name}). Retry discovery or reconnect."
    if command in {"write", "test_fan_deadline", "authorize_mac", "revoke_mac", "write_comfort_settings"}:
        message += " A change may have reached the thermostat. Refresh before trying again."
    return message

async def main():
    logging.basicConfig(level=logging.CRITICAL, stream=sys.stderr)
    bridge = Bridge()
    try:
        while line := await asyncio.to_thread(sys.stdin.readline):
            request_id, command = None, None
            try:
                request = json.loads(line)
                if not isinstance(request, dict):
                    raise ValueError("Invalid request.")
                request_id, command = request.get("id"), request.get("command")
                result = await asyncio.wait_for(bridge.command(request), timeout=40)
                response = {"id": request_id, "ok": True, "result": result}
            except Exception as error:
                response = {"id": request_id, "ok": False, "error": safe_error(error, command)}
            print(json.dumps(response, allow_nan=False), flush=True)
    finally:
        await bridge.close()

if __name__ == "__main__":
    asyncio.run(main())
