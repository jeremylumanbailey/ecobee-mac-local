"""Read-only comfort capability inspection through the scoped KeychainProbe.
No writes, pairing changes, raw accessory dumps, or credential exports.
"""
import asyncio
import json
import logging
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'helper'))
sys.path.insert(0, str(ROOT / 'tools/second-controller'))
from probe import Session, bounded
from hap_helper import parse_accessories, uuid

CANDIDATES = {
    'homeHeat': 'E4489BBC-5227-4569-93E5-B345E3E5508F',
    'homeCool': '7D381BAA-20F9-40E5-9BE9-AEB92D4BECEF',
    'sleepHeat': '05B97374-6DC0-439B-A0FA-CA33F612D425',
    'sleepCool': 'A251F6E7-AC46-4190-9C5D-3D06277BDF9F',
    'awayHeat': '73AAB542-892A-4439-879A-D2A883724B69',
    'awayCool': '5DA985F0-898A-4850-B987-B76C6C78D670',
}

async def run(data):
    session = await Session().connect(data)
    try:
        accessories = await bounded(session.admin.list_accessories_and_characteristics())
        snapshot = parse_accessories(accessories)
        reports = []
        for accessory in accessories:
            for service in accessory.get('services', []):
                if uuid(service['type']) != uuid('4A'): continue
                fields = {}
                for label, kind in CANDIDATES.items():
                    matches = [c for c in service['characteristics'] if uuid(c['type']) == kind]
                    fields[label] = [{k:c[k] for k in ('type','format','unit','perms','status','value','minValue','maxValue','minStep') if k in c} for c in matches]
                current = next((c.get('value') for c in service['characteristics'] if uuid(c['type']) == 'B7DDB9A3-54BB-4572-91D2-F1F5B0510F8C'), None)
                reports.append(dict(candidateProfiles=fields, currentComfortCode=current))
        print(json.dumps(dict(model=snapshot['model'],firmware=snapshot['firmware'],services=reports)),flush=True)
    finally: await bounded(session.close())

if __name__ == '__main__':
    logging.disable(logging.CRITICAL)
    try:
        raw = sys.stdin.buffer.read(65537)
        if len(raw)>65536: raise ValueError('Oversized pairing')
        asyncio.run(run(json.loads(raw)))
    except BaseException as error:
        print(json.dumps({'inspectionFailed':type(error).__name__}),flush=True)
        sys.exit(1)
