"""Local Ecobee comfort temperatures only. Never select a profile or edit a schedule."""
import asyncio
import math

# Explicit UUID mapping: older aiohomekit versions interchanged Away and Sleep.
# Verify labels against the thermostat/app before a model's first live write trial.
PROFILE_TYPES = {
    'home': ('Home', 'E4489BBC-5227-4569-93E5-B345E3E5508F', '7D381BAA-20F9-40E5-9BE9-AEB92D4BECEF'),
    'away': ('Away', '73AAB542-892A-4439-879A-D2A883724B69', '5DA985F0-898A-4850-B987-B76C6C78D670'),
    'sleep': ('Sleep', '05B97374-6DC0-439B-A0FA-CA33F612D425', 'A251F6E7-AC46-4190-9C5D-3D06277BDF9F'),
}
CURRENT_PROFILE = 'B7DDB9A3-54BB-4572-91D2-F1F5B0510F8C'
THERMOSTAT = '0000004A-0000-1000-8000-0026BB765291'


def normalized(kind):
    return kind.upper().zfill(8) + '-0000-1000-8000-0026BB765291' if len(kind) <= 8 else kind.upper()


def number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def equal(left, right):
    return number(left) and number(right) and abs(left - right) <= 0.00001


def field(service, aid, kind):
    matches = [c for c in service.get('characteristics', []) if normalized(c['type']) == kind]
    if len(matches) != 1:
        return {'reason': 'This temperature is not exposed uniquely over the local connection.'}
    char = matches[0]
    if char.get('status', 0) != 0 or 'pr' not in char.get('perms', []):
        return {'reason': 'This temperature cannot currently be read.'}
    if char.get('unit') != 'celsius' or not number(char.get('value')):
        return {'reason': 'This temperature has an unsupported unit or reading.'}
    result = {'value': char['value']}
    if 'pw' not in char.get('perms', []):
        return {**result, 'reason': 'The thermostat exposes this temperature as read-only.'}
    low, high, step = (char.get(k) for k in ('minValue', 'maxValue', 'minStep'))
    if (char.get('format') != 'float' or not all(number(v) for v in (low, high, step))
            or low >= high or step <= 0 or step > high - low or not low <= char['value'] <= high):
        return {**result, 'reason': 'Reliable temperature limits or increments are unavailable.'}
    result['metadata'] = {'aid': aid, 'iid': char['iid'], 'format': 'float',
                          'minimum': low, 'maximum': high, 'step': step}
    return result


def current_mode(service):
    """Only the three named modes identify stored profiles. Code 3 is not a profile ID."""
    codes = [c for c in service.get('characteristics', []) if normalized(c['type']) == CURRENT_PROFILE]
    if len(codes) != 1:
        return None
    char = codes[0]
    if (char.get('status', 0) != 0 or 'pr' not in char.get('perms', [])
            or char.get('format') != 'uint8' or type(char.get('value')) is not int):
        return None
    return {0: 'home', 1: 'sleep', 2: 'away', 3: 'temporary'}.get(char['value'])


def parse(accessories, thermostat_id):
    matches = [(a, s) for a in accessories for s in a.get('services', [])
               if normalized(s['type']) == THERMOSTAT and f"{a['aid']}.{s['iid']}" == thermostat_id]
    if len(matches) != 1:
        raise ValueError('The selected thermostat is unavailable. Reconnect and reopen Comfort Settings.')
    accessory, service = matches[0]
    profiles = [{'id': key, 'name': name, 'heat': field(service, accessory['aid'], heat),
                 'cool': field(service, accessory['aid'], cool)}
                for key, (name, heat, cool) in PROFILE_TYPES.items()]
    mode = current_mode(service)
    return {'thermostatID': thermostat_id, 'profiles': profiles,
            'activeProfile': mode if mode in PROFILE_TYPES else None}


async def read(pairing, thermostat_id):
    return parse(await pairing.list_accessories_and_characteristics(), thermostat_id)


def profile(state, profile_id):
    if not isinstance(profile_id, str) or profile_id not in PROFILE_TYPES:
        raise ValueError('Only Home, Away, and Sleep comfort temperatures can be edited.')
    return next(p for p in state['profiles'] if p['id'] == profile_id)


def validate(state, profile_id, baseline, changes):
    current = profile(state, profile_id)
    if not isinstance(baseline, dict) or set(baseline) != {'heat', 'cool'} or not all(number(v) for v in baseline.values()):
        raise ValueError('Fresh heating and cooling readings are required before saving.')
    if not all(equal(current[k].get('value'), baseline[k]) for k in ('heat', 'cool')):
        raise ValueError('This profile changed elsewhere. Review the latest readings and discard or re-enter your edits.')
    if not isinstance(changes, dict) or not changes or not set(changes) <= {'heat', 'cool'}:
        raise ValueError('Choose heating or cooling temperature changes only.')
    values = dict(baseline)
    writes = {}
    for name, value in changes.items():
        meta = current[name].get('metadata')
        if not meta:
            raise ValueError('That comfort temperature is not writable with reliable limits.')
        if not number(value) or not meta['minimum'] <= value <= meta['maximum']:
            raise ValueError('A temperature is outside the thermostat’s supported range.')
        steps = (value - meta['minimum']) / meta['step']
        if abs(steps - round(steps)) > 0.00001:
            raise ValueError('A temperature does not match the thermostat’s supported increments.')
        values[name] = value
        if not equal(value, baseline[name]): writes[name] = value
    if values['heat'] >= values['cool']:
        raise ValueError('The heating temperature must be below the cooling temperature.')
    # Prevent a transient crossing while moving both temperatures up or down.
    order = ('cool', 'heat') if values['heat'] >= baseline['cool'] else ('heat', 'cool')
    return [(name, writes[name]) for name in order if name in writes], values


async def write(pairing, thermostat_id, profile_id, baseline, changes):
    state = await read(pairing, thermostat_id)
    try:
        pending, desired = validate(state, profile_id, baseline, changes)
    except ValueError as error:
        return {'comfort': state, 'confirmed': False, 'warning': str(error)}
    if not pending:
        return {'comfort': state, 'confirmed': True}
    expected = dict(baseline)
    try:
        for name, value in pending:
            # The current state was read before this step (and after any preceding write).
            validate(state, profile_id, expected, {name: value})
            meta = profile(state, profile_id)[name]['metadata']
            results = await pairing.put_characteristics([(meta['aid'], meta['iid'], value)])
            if any(r.get('status', 0) != 0 for r in results.values()):
                raise ValueError('The thermostat rejected a comfort change. Some changes may have applied.')
            expected[name] = value
            state = await read(pairing, thermostat_id)
            current = profile(state, profile_id)
            if not all(equal(current[k].get('value'), expected[k]) for k in ('heat', 'cool')):
                raise ValueError('The readback differs from the requested values. No further changes were sent.')
        # A second fresh read avoids declaring success from only the immediate echo.
        await asyncio.sleep(0.5)
        state = await read(pairing, thermostat_id)
        if not all(equal(profile(state, profile_id)[k].get('value'), desired[k]) for k in ('heat', 'cool')):
            raise ValueError('The thermostat did not retain all requested comfort temperatures.')
        return {'comfort': state, 'confirmed': True}
    except Exception as error:
        warning = str(error) if isinstance(error, ValueError) else 'A comfort change could not be confirmed. Some changes may have applied.'
        result = {'confirmed': False, 'warning': warning + ' No automatic retry or rollback was attempted.'}
        try:
            result['comfort'] = await read(pairing, thermostat_id)
        except Exception:
            result['warning'] += ' Reconnect and reload Comfort Settings before trying again.'
        return result
