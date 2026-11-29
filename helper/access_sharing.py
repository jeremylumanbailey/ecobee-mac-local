"""Explicit, user-reviewed additional-controller enrollment. No HVAC writes."""
import hashlib
import json
import re
import uuid
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey

REQUEST_KEYS = {'version','kind','controllerID','publicKey','nonce','name','signature'}
APPROVAL_KEYS = {'version','kind','request','accessoryID','accessoryPublicKey','address','port'}

def canonical(value):
    return json.dumps(value,sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()

def fingerprint(value):
    digest=hashlib.sha256(canonical(value)).hexdigest().upper()
    return ' '.join(digest[i:i+8] for i in range(0,len(digest),8))

def key(value,size=32):
    if not isinstance(value,str) or re.fullmatch('[0-9a-f]{'+str(size*2)+'}',value) is None:
        raise ValueError('Invalid authorization key.')
    return bytes.fromhex(value)

def identifier(value):
    if not isinstance(value,str) or str(uuid.UUID(value))!=value:
        raise ValueError('Invalid authorization identifier.')
    return value

def validate_request(request):
    if not isinstance(request,dict) or set(request)!=REQUEST_KEYS or type(request['version']) is not int or request['version']!=1 or request['kind']!='ecobee-access-request':
        raise ValueError('This is not an Ecobee Local access request.')
    identifier(request['controllerID']);identifier(request['nonce'])
    name=request['name']
    if not isinstance(name,str) or not name.strip() or len(name)>64 or any(ord(c)<32 or ord(c)==127 for c in name):
        raise ValueError('Use a Mac name of 1–64 printable characters.')
    try:
        Ed25519PublicKey.from_public_bytes(key(request['publicKey'])).verify(key(request['signature'],64),canonical({k:v for k,v in request.items() if k!='signature'}))
    except Exception:
        raise ValueError('The access request signature is invalid.') from None
    return request

def create_pending(name):
    private=Ed25519PrivateKey.generate()
    request={'version':1,'kind':'ecobee-access-request','controllerID':str(uuid.uuid4()),'nonce':str(uuid.uuid4()),'name':name,
             'publicKey':private.public_key().public_bytes(serialization.Encoding.Raw,serialization.PublicFormat.Raw).hex()}
    request['signature']=private.sign(canonical(request)).hex()
    validate_request(request)
    return {'request':request,'privateKey':private.private_bytes(serialization.Encoding.Raw,serialization.PrivateFormat.Raw,serialization.NoEncryption()).hex()}

def pairing_for_approval(approval,pending):
    if not isinstance(approval,dict) or set(approval)!=APPROVAL_KEYS or type(approval['version']) is not int or approval['version']!=1 or approval['kind']!='ecobee-access-approval':
        raise ValueError('This is not an Ecobee Local approval file.')
    request=validate_request(approval['request'])
    if request!=validate_request(pending['request']):
        raise ValueError('This approval belongs to another request or Mac.')
    private=Ed25519PrivateKey.from_private_bytes(key(pending['privateKey']))
    if private.public_key().public_bytes(serialization.Encoding.Raw,serialization.PublicFormat.Raw).hex()!=request['publicKey']:
        raise ValueError('The saved request key does not match.')
    key(approval['accessoryPublicKey'])
    if not isinstance(approval['accessoryID'],str) or not re.fullmatch(r'[0-9a-fA-F]{2}(?::[0-9a-fA-F]{2}){5}',approval['accessoryID']):
        raise ValueError('Invalid thermostat identity.')
    # Local numeric endpoints only; never turn an imported file into an arbitrary URL request.
    import ipaddress
    try:
        address=ipaddress.ip_address(approval['address'])
        if address.is_multicast or address.is_unspecified or address.is_loopback or not (address.is_private or address.is_link_local):raise ValueError()
    except Exception:raise ValueError('The approval must use a local network address.') from None
    if type(approval['port']) is not int or not 1<=approval['port']<=65535:raise ValueError('Invalid thermostat port.')
    return {'Connection':'IP','AccessoryPairingID':approval['accessoryID'],'AccessoryLTPK':approval['accessoryPublicKey'],
            'AccessoryIP':approval['address'],'AccessoryIPs':[approval['address']],'AccessoryPort':approval['port'],
            'iOSPairingId':request['controllerID'],'iOSDeviceLTPK':request['publicKey'],'iOSDeviceLTSK':pending['privateKey']}

def controller_map(rows):
    result={}
    for row in rows:
        uid=row.get('pairingId')
        if not isinstance(uid,str) or uid in result:raise ValueError('Invalid controller list.')
        result[uid]=(row['publicKey'].lower(),row['permissions'])
    return result

async def administrator(pairing,accessory_id=None):
    data=pairing.pairing_data
    if accessory_id is not None and accessory_id.lower()!=data['AccessoryPairingID'].lower():
        raise ValueError('This access record belongs to a different thermostat.')
    rows=controller_map(await pairing.list_pairings())
    if rows.get(data['iOSPairingId'])!=(data['iOSDeviceLTPK'].lower(),1):
        raise ValueError('Only an administrator Mac can authorize or revoke other Macs. Use the Mac that originally paired.')
    return rows

async def authorize(pairing,request,accessory_id):
    request=validate_request(request)
    before=await administrator(pairing,accessory_id)
    data=pairing.pairing_data; uid=request['controllerID']
    if uid.casefold()==data['iOSPairingId'].casefold():raise ValueError('Cannot replace the current controller.')
    expected=(request['publicKey'],0)
    if uid in before and before[uid]!=expected:raise ValueError('That controller already exists with different credentials or permissions.')
    # Idempotent only for this exact explicitly reapproved request; never silently retry writes.
    if uid not in before:
        if await pairing.add_pairing(uid,request['publicKey'],'User') is not True:raise ValueError('Authorization was not acknowledged; use Check / Finish on this request.')
    after=await administrator(pairing,accessory_id)
    if after!={**before,uid:expected}:raise ValueError('Authorization could not be confirmed. Check this request before trying again.')
    connection=pairing.connection
    return {'version':1,'kind':'ecobee-access-approval','request':request,'accessoryID':data['AccessoryPairingID'],
            'accessoryPublicKey':data['AccessoryLTPK'],'address':connection.connected_host or connection.hosts[0],'port':connection.port}

async def revoke(pairing,request,accessory_id):
    request=validate_request(request)
    before=await administrator(pairing,accessory_id)
    uid=request['controllerID']
    if uid.casefold()==pairing.pairing_data['iOSPairingId'].casefold():raise ValueError('Cannot revoke the current controller through this screen.')
    if uid in before:
        if before[uid]!=(request['publicKey'],0):raise ValueError('Controller credentials or permissions changed; no access was removed.')
        if await pairing.remove_pairing(uid) is not True:raise ValueError('Revocation was not acknowledged. Check the connection before retrying.')
    after=await administrator(pairing,accessory_id)
    if after!={k:v for k,v in before.items() if k!=uid}:raise ValueError('Revocation could not be confirmed.')
    return {'revoked':True}
