"""Temporary non-admin HAP controller experiment; never writes HVAC characteristics.
Credentials arrive on stdin from a scoped Keychain reader and remain in memory.
"""
import asyncio
import hashlib
import json
import logging
import math
import os
from pathlib import Path
import sys
import uuid

class SafetyError(Exception):
    pass

def say(event, **values):
    print(json.dumps(dict(event=event, **values)), flush=True)

def normalize(rows):
    result = {}
    for row in rows:
        identifier = row.get('pairingId')
        if not isinstance(identifier, str) or identifier in result:
            raise SafetyError('Invalid or duplicate controller identity')
        result[identifier] = (row['publicKey'].lower(), row['permissions'])
    return result

def require_admin(rows, primary):
    before = normalize(rows)
    if before.get(primary['iOSPairingId']) != (primary['iOSDeviceLTPK'].lower(), 1):
        raise SafetyError('Existing controller must be a confirmed administrator')
    return before

def generate_secondary(primary):
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    from cryptography.hazmat.primitives import serialization
    key = Ed25519PrivateKey.generate()
    identifier = str(uuid.uuid4())
    public = key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw).hex()
    data = {k: primary[k] for k in ('Connection', 'AccessoryPairingID', 'AccessoryLTPK')}
    for k in ('AccessoryIP','AccessoryIPs','AccessoryPort'):
        if k in primary: data[k] = primary[k]
    data.update(iOSPairingId=identifier, iOSDeviceLTPK=public,
                iOSDeviceLTSK=key.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption()).hex())
    return data

def accessory_digest(primary):
    return hashlib.sha256((primary['AccessoryPairingID'] + ':' + primary['AccessoryLTPK']).encode()).hexdigest()

def read_marker(path, primary):
    record = json.loads(path.read_text())
    if set(record) != {'version','controller','public_key','accessory_digest'} or record['version'] != 1:
        raise SafetyError('Invalid cleanup record')
    if str(uuid.UUID(record['controller'])) != record['controller'] or record['controller'].casefold() == primary['iOSPairingId'].casefold():
        raise SafetyError('Cleanup must never target the current controller')
    if record['accessory_digest'] != accessory_digest(primary):
        raise SafetyError('Cleanup record belongs to a different accessory')
    if len(bytes.fromhex(record['public_key'])) != 32:
        raise SafetyError('Invalid cleanup public key')
    return record

def write_marker(path, secondary):
    # This record contains NO private keys, thermostat address, or primary identity.
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as stream:
        json.dump({'version':1,'controller':secondary['iOSPairingId'],'public_key':secondary['iOSDeviceLTPK'], 'accessory_digest':accessory_digest(secondary)},stream)
        stream.flush(); os.fsync(stream.fileno())

async def bounded(awaitable):
    return await asyncio.wait_for(awaitable, timeout=20)

async def cleanup(admin, primary, marker):
    record = read_marker(marker, primary)
    current = require_admin(await bounded(admin.list_pairings()), primary)
    target = record['controller']
    if target in current:
        if current[target] != (record['public_key'], 0):
            raise SafetyError('Cleanup identity or permissions do not match the temporary controller')
        if await bounded(admin.remove_pairing(target)) is not True:
            raise SafetyError('Removal was not acknowledged')
    after = require_admin(await bounded(admin.list_pairings()), primary)
    if target in after or after != {k:v for k,v in current.items() if k != target}:
        raise SafetyError('Controller list did not match after cleanup')
    marker.unlink()
    say('temporary_controller_removed', original_admin_preserved=True)

async def experiment(admin, primary, connect_secondary, marker, emit=say):
    if marker.exists():
        raise SafetyError('A prior cleanup record exists; use --cleanup before another test')
    baseline = require_admin(await bounded(admin.list_pairings()), primary)
    secondary = generate_secondary(primary)
    if secondary['iOSPairingId'] in baseline:
        raise SafetyError('Controller identity collision')
    write_marker(marker, secondary)
    session = None
    try:
        # Register User, never Admin. User can control accessories, but this probe only reads.
        if await bounded(admin.add_pairing(secondary['iOSPairingId'], secondary['iOSDeviceLTPK'], 'User')) is not True:
            raise SafetyError('Addition was not acknowledged')
        actual = require_admin(await bounded(admin.list_pairings()), primary)
        expected = dict(baseline, **{secondary['iOSPairingId']:(secondary['iOSDeviceLTPK'],0)})
        if actual != expected: raise SafetyError('Controller list did not match the expected addition')
        emit('second_controller_authorized', original_admin_preserved=True)
        session = await connect_secondary(secondary)
        readings = await bounded(session.read_temperatures())
        if not readings or not all(isinstance(v,(int,float)) and not isinstance(v,bool) and math.isfinite(v) for v in readings):
            raise SafetyError('No valid temperature readings from the second controller')
        emit('independent_temperature_read_succeeded', reading_count=len(readings))
    finally:
        # Closing a secondary transport must not prevent targeted cleanup.
        try:
            if session is not None: await bounded(session.close())
        finally:
            await cleanup(admin, primary, marker)
    if require_admin(await bounded(admin.list_pairings()), primary) != baseline:
        raise SafetyError('Original controller list differs from baseline')
    emit('original_controller_list_restored', controller_count=len(baseline))

class Session:
    def __init__(self): self.bridge = None
    async def connect(self, data):
        from hap_helper import Bridge
        self.bridge = Bridge()
        try:
            await self.bridge.start()
            data = dict(data)
            try:
                found = await self.bridge.controller.async_find(data['AccessoryPairingID'], timeout=8)
                d = found.description
                data.update(AccessoryIP=d.address, AccessoryIPs=d.addresses, AccessoryPort=d.port)
            except Exception:
                pass  # Authenticated connection will fail safely if the saved endpoint is stale.
            self.bridge.pairing = self.bridge.controller.load_pairing('probe',data)
            if self.bridge.pairing is None: raise SafetyError('Could not load controller identity')
            return self
        except BaseException:
            await self.close()
            raise
    async def read_temperatures(self):
        snapshot = await self.bridge.snapshot()
        return [t['current'] for t in snapshot['thermostats'] if t.get('current') is not None]
    @property
    def admin(self): return self.bridge.pairing
    async def close(self):
        if self.bridge:
            await self.bridge.close()
            self.bridge = None

async def run(primary, marker, cleanup_only):
    if primary.get('Connection') != 'IP': raise SafetyError('An existing IP pairing is required')
    admin = await Session().connect(primary)
    original_error = None
    try:
        await bounded(admin.read_temperatures())
        say('existing_controller_connected')
        if cleanup_only:
            await cleanup(admin.admin, primary, marker)
        else:
            await experiment(admin.admin, primary, lambda data: Session().connect(data), marker)
    except Exception as error:
        original_error = error
    finally:
        await bounded(admin.close())
    # New transport with the original identity, not reuse of its pre-existing authenticated session.
    verify = await Session().connect(primary)
    try:
        temperatures = await bounded(verify.read_temperatures())
        if not temperatures: raise SafetyError('Original identity could not read after the test')
        require_admin(await bounded(verify.admin.list_pairings()), primary)
        say('original_controller_reconnected', temperature_read_succeeded=True)
    finally:
        await bounded(verify.close())
    if original_error: raise original_error

if __name__ == '__main__':
    logging.disable(logging.CRITICAL)
    sys.path.insert(0,str(Path(__file__).resolve().parents[2]/'helper'))
    marker = Path(__file__).resolve().parents[2]/'.build-app/second-controller-cleanup.json'
    try:
        raw = sys.stdin.buffer.read(65537)
        if len(raw)>65536: raise SafetyError('Oversized pairing')
        primary = json.loads(raw)
        asyncio.run(run(primary,marker,sys.argv[1:]==['--cleanup']))
    except BaseException as error:
        # Never print exception strings/tracebacks: libraries may include credentials or addresses.
        say('probe_failed', error_type=type(error).__name__, cleanup_record_present=marker.exists())
        sys.exit(1)
