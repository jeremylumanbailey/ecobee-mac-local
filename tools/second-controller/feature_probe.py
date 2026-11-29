"""Live acceptance test of production authorization RPCs. No HVAC writes.
Run through KeychainProbe; credentials stay in anonymous pipes/process memory.
"""
import asyncio
import json
import logging
from pathlib import Path
import sys
import probe

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'helper'))
import access_sharing
from hap_helper import Bridge

async def run(primary, marker, cleanup_only):
    if cleanup_only:
        return await probe.run(primary, marker, True)
    if marker.exists():
        raise probe.SafetyError('Cleanup required before another test')
    admin = await probe.Session().connect(primary)
    secondary = Bridge()
    try:
        await probe.bounded(admin.read_temperatures())
        baseline = probe.require_admin(await probe.bounded(admin.admin.list_pairings()), primary)
        created = await secondary.command({'command':'make_access_request','name':'Temporary acceptance-test Mac'})
        pending = created['pending']; request = pending['request']
        inspected = await admin.bridge.command({'command':'inspect_access_request','request':request})
        if inspected['fingerprint'] != created['fingerprint']:
            raise probe.SafetyError('Request code mismatch')
        # Non-secret recovery journal, written before the only add-controller command.
        marker_data = dict(primary, iOSPairingId=request['controllerID'], iOSDeviceLTPK=request['publicKey'])
        probe.write_marker(marker, marker_data)
        try:
            command = dict(command='authorize_mac', request=request, accessoryID=primary['AccessoryPairingID'])
            granted = await probe.bounded(admin.bridge.command(command))
            probe.say('production_authorization_confirmed', original_admin_preserved=True)
            repeated = await probe.bounded(admin.bridge.command(command))
            if repeated != granted: raise probe.SafetyError('Idempotent result differs')
            probe.say('same_request_recovery_confirmed')
            inspected = await secondary.command(dict(command='inspect_access_approval',pending=pending,approval=granted['approval']))
            if inspected['fingerprint'] != granted['fingerprint']:
                raise probe.SafetyError('Approval code mismatch')
            accepted = await probe.bounded(secondary.command(dict(command='accept_mac_approval',pending=pending,approval=granted['approval'])))
            data = accepted['pairing']
            if data.get('EcobeeLocalAccess') != 'user' or not accepted['snapshot']['thermostats']:
                raise probe.SafetyError('Independent thermostat authentication not confirmed')
            if data['iOSDeviceLTSK'] == primary['iOSDeviceLTSK']:
                raise probe.SafetyError('Secondary must use its own key')
            probe.say('production_approval_authenticated', independent_key=True, thermostat_read_succeeded=True)
            try:
                await probe.bounded(access_sharing.administrator(secondary.pairing))
            except Exception:
                probe.say('secondary_admin_access_denied')
            else: raise probe.SafetyError('Secondary unexpectedly has administrator access')
            await probe.bounded(secondary.close())
            secondary = None
            result = await probe.bounded(admin.bridge.command(dict(command='revoke_mac',request=request,accessoryID=primary['AccessoryPairingID'])))
            if result.get('revoked') is not True: raise probe.SafetyError('Revocation unconfirmed')
            if probe.require_admin(await probe.bounded(admin.admin.list_pairings()),primary) != baseline:
                raise probe.SafetyError('Original controller list not restored')
            probe.say('production_revocation_confirmed', original_controller_list_restored=True)
            # A fresh transport must no longer authenticate using the revoked identity.
            revoked = await probe.Session().connect(data)
            try:
                try: await probe.bounded(revoked.read_temperatures())
                except Exception: probe.say('revoked_identity_cannot_read')
                else: raise probe.SafetyError('Revoked identity still has access')
            finally: await probe.bounded(revoked.close())
        finally:
            try:
                if secondary is not None: await probe.bounded(secondary.close())
            finally: await probe.cleanup(admin.admin, primary, marker)
    finally:
        await probe.bounded(admin.close())
    verify = await probe.Session().connect(primary)
    try:
        if not await probe.bounded(verify.read_temperatures()):
            raise probe.SafetyError('Original identity no longer reads')
        probe.require_admin(await probe.bounded(verify.admin.list_pairings()),primary)
        probe.say('original_controller_reconnected', temperature_read_succeeded=True)
    finally: await probe.bounded(verify.close())

if __name__ == '__main__':
    logging.disable(logging.CRITICAL)
    marker = ROOT / '.build-app/mac-authorization-cleanup.json'
    try:
        raw = sys.stdin.buffer.read(65537)
        if len(raw)>65536: raise probe.SafetyError('Oversized pairing')
        asyncio.run(run(json.loads(raw), marker, sys.argv[1:]==['--cleanup']))
    except BaseException as error:
        import traceback
        frames = [dict(file=Path(f.filename).name, line=f.lineno) for f in traceback.extract_tb(error.__traceback__)]
        probe.say('feature_probe_failed', error_type=type(error).__name__, cleanup_record_present=marker.exists(), locations=frames)
        sys.exit(1)
