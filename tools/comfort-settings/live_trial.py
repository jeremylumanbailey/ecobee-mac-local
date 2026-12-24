"""Explicitly approved, bounded inactive-profile trial using production RPCs.
Only temperature values/digest go in the ignored recovery marker, never credentials.
Run via KeychainProbe; --cleanup restores an interrupted trial without reapplying it.
"""
import asyncio
import json
import logging
import math
import os
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'helper'))
sys.path.insert(0, str(ROOT / 'tools/second-controller'))
from probe import Session, bounded, accessory_digest, say, SafetyError
from comfort_settings import equal, profile, PROFILE_TYPES


def save_marker(path, record):
    path.parent.mkdir(parents=True, exist_ok=True)
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as output:
        json.dump(record, output); output.flush(); os.fsync(output.fileno())


async def readings(session, thermostat_id):
    result = await bounded(session.bridge.command(dict(command='read_comfort_settings',thermostatID=thermostat_id)))
    return result['comfort']


async def restore(session, primary, marker):
    record = json.loads(marker.read_text())
    if (record.get('accessoryDigest') != accessory_digest(primary) or record.get('version') != 1
            or record.get('profileID') not in PROFILE_TYPES or record.get('field') != 'heat'):
        raise SafetyError('Recovery record does not match this trial')
    state = await readings(session, record['thermostatID'])
    current = profile(state, record['profileID'])
    baseline = record['baseline']; temporary = record['temporary']
    if all(equal(current[k].get('value'), baseline[k]) for k in ('heat','cool')):
        marker.unlink(); say('original_comfort_values_already_restored'); return
    if not equal(current['heat'].get('value'),temporary) or not equal(current['cool'].get('value'),baseline['cool']):
        raise SafetyError('Profile changed elsewhere; manual recovery required')
    result = await bounded(session.bridge.command(dict(command='write_comfort_settings',thermostatID=record['thermostatID'],
        profileID=record['profileID'],baseline={'heat':temporary,'cool':baseline['cool']},changes={'heat':baseline['heat']})))
    if result.get('confirmed') is not True:
        raise SafetyError('Restoration is unconfirmed; keep recovery record')
    # A fresh authenticated transport checks that restoration persists.
    verify = await Session().connect(primary)
    try:
        after = profile(await readings(verify,record['thermostatID']),record['profileID'])
        if not all(equal(after[k].get('value'),baseline[k]) for k in ('heat','cool')):
            raise SafetyError('Restoration did not persist')
    finally: await bounded(verify.close())
    marker.unlink(); say('original_comfort_values_restored_and_reconnected')


async def run(primary, marker, cleanup_only):
    if not cleanup_only and marker.exists():raise SafetyError('Recover the existing trial before starting another')
    if not cleanup_only and os.environ.get('ECOBEE_COMFORT_TRIAL_APPROVED') != 'yes':raise SafetyError('Explicit trial approval required')
    admin = await Session().connect(primary)
    try:
        if cleanup_only:
            await restore(admin,primary,marker);return
        snapshot = await bounded(admin.bridge.snapshot())
        if snapshot['model'] != 'ECB701' or snapshot['firmware'] != '4.10.40048' or len(snapshot['thermostats']) != 1:
            raise SafetyError('Trial limited to the inspected Essential')
        thermostat_id = snapshot['thermostats'][0]['id']
        state = await readings(admin,thermostat_id)
        profile_id = os.environ['ECOBEE_COMFORT_TRIAL_PROFILE']
        if state['activeProfile'] is None or state['activeProfile'] == profile_id:
            raise SafetyError('Chosen profile is active or current profile is unknown')
        expected = {'heat':float(os.environ['ECOBEE_COMFORT_TRIAL_EXPECTED_HEAT']), 'cool':float(os.environ['ECOBEE_COMFORT_TRIAL_EXPECTED_COOL'])}
        temporary = float(os.environ['ECOBEE_COMFORT_TRIAL_TEMPORARY_HEAT'])
        if not all(math.isfinite(v) for v in [*expected.values(),temporary]) or not 0 < temporary-expected['heat'] <= 0.5+1e-5:
            raise SafetyError('Trial must raise heating by at most half a Celsius degree')
        current = profile(state,profile_id)
        if not all(equal(current[k].get('value'),expected[k]) for k in ('heat','cool')):
            raise SafetyError('Profile differs from approved baseline')
        save_marker(marker,dict(version=1,accessoryDigest=accessory_digest(primary),thermostatID=thermostat_id,
            profileID=profile_id,field='heat',baseline=expected,temporary=temporary))
        try:
            result = await bounded(admin.bridge.command(dict(command='write_comfort_settings',thermostatID=thermostat_id,
                profileID=profile_id,baseline=expected,changes={'heat':temporary})))
            if result.get('confirmed') is not True:raise SafetyError('Trial write not confirmed')
            verify = await Session().connect(primary)
            try:
                actual = profile(await readings(verify,thermostat_id),profile_id)
                if not equal(actual['heat'].get('value'),temporary):raise SafetyError('Trial write did not persist')
            finally:await bounded(verify.close())
            say('temporary_comfort_value_confirmed',profile=profile_id,heatCelsius=temporary,restoreAfterSeconds=120)
            await asyncio.sleep(120)
        finally:
            await restore(admin,primary,marker)
    finally:await bounded(admin.close())


if __name__ == '__main__':
    logging.disable(logging.CRITICAL)
    marker = ROOT / '.build-app/comfort-trial-recovery.json'
    try:
        raw = sys.stdin.buffer.read(65537)
        if len(raw)>65536:raise SafetyError('Oversized pairing')
        asyncio.run(run(json.loads(raw),marker,sys.argv[1:]==['--cleanup']))
    except BaseException as error:
        say('comfort_trial_failed',error_type=type(error).__name__,recovery_record_present=marker.exists())
        sys.exit(1)
