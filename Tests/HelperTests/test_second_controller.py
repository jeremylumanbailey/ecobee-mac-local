"""Only fixtures: no network, Keychain, or HVAC commands."""
import copy
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

path=Path(__file__).resolve().parents[2]/'tools/second-controller/probe.py'
spec=importlib.util.spec_from_file_location('second_controller',path)
probe=importlib.util.module_from_spec(spec);spec.loader.exec_module(probe)
PRIMARY={'Connection':'IP','AccessoryPairingID':'fixture-accessory','AccessoryLTPK':'a'*64,
         'iOSPairingId':'00000000-0000-4000-8000-000000000001','iOSDeviceLTPK':'b'*64,'iOSDeviceLTSK':'c'*64}

class Admin:
    def __init__(self):
        self.rows=[dict(pairingId=PRIMARY['iOSPairingId'],publicKey=PRIMARY['iOSDeviceLTPK'],permissions=1)]
        self.removed=[];self.added=[];self.fail_add=False;self.fail_remove=False;self.add_reply=True
    async def list_pairings(self):return copy.deepcopy(self.rows)
    async def add_pairing(self,identifier,key,permission):
        assert permission=='User'
        self.added.append(identifier)
        self.rows.append(dict(pairingId=identifier,publicKey=key,permissions=0))
        if self.fail_add:raise TimeoutError()
        return self.add_reply
    async def remove_pairing(self,identifier):
        assert identifier!=PRIMARY['iOSPairingId'],'Never remove the original controller'
        self.removed.append(identifier)
        if self.fail_remove:raise TimeoutError()
        self.rows=[r for r in self.rows if r['pairingId']!=identifier]
        return True

class Secondary:
    def __init__(self,readings=None,fail_close=False):self.readings=[22.5] if readings is None else readings;self.fail_close=fail_close
    async def read_temperatures(self):return self.readings
    async def close(self):
        if self.fail_close:raise RuntimeError()

class ControllerTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.marker=Path(self.temp.name)/'cleanup.json';self.admin=Admin();self.seen=None
    async def connect(self,data):
        self.seen=data
        return Secondary()
    async def trial(self,connect=None):
        with patch.object(probe,'say'):
            await probe.experiment(self.admin,PRIMARY,connect or self.connect,self.marker,emit=lambda *a,**k:None)
    async def test_success_distinct_identity_and_keys_then_only_temporary_removal(self):
        before=copy.deepcopy(PRIMARY)
        await self.trial()
        self.assertEqual(PRIMARY,before)
        self.assertNotEqual(self.seen['iOSPairingId'],PRIMARY['iOSPairingId'])
        self.assertNotEqual(self.seen['iOSDeviceLTSK'],PRIMARY['iOSDeviceLTSK'])
        self.assertNotEqual(self.seen['iOSDeviceLTPK'],PRIMARY['iOSDeviceLTPK'])
        self.assertEqual(self.admin.added,self.admin.removed)
        self.assertEqual(len(self.admin.rows),1);self.assertFalse(self.marker.exists())
    async def test_requires_original_admin_before_adding(self):
        self.admin.rows[0]['permissions']=0
        with self.assertRaises(probe.SafetyError):await self.trial()
        self.assertEqual(self.admin.added,[])
    async def test_mismatched_original_key_rejected(self):
        self.admin.rows[0]['publicKey']='d'*64
        with self.assertRaises(probe.SafetyError):await self.trial()
        self.assertEqual(self.admin.added,[])
    async def test_unknown_add_result_still_cleans_up(self):
        self.admin.fail_add=True
        with self.assertRaises(TimeoutError):await self.trial()
        self.assertEqual(self.admin.added,self.admin.removed);self.assertFalse(self.marker.exists())
    async def test_connection_failure_still_cleans_up(self):
        async def fail(data):raise ConnectionError()
        with self.assertRaises(ConnectionError):await self.trial(fail)
        self.assertEqual(self.admin.added,self.admin.removed)
    async def test_invalid_reading_still_cleans_up(self):
        for reading in ([],[float('nan')],[True],['22']):
            async def connect(data):return Secondary(reading)
            with self.assertRaises(probe.SafetyError):await self.trial(connect)
            self.assertFalse(self.marker.exists())
    async def test_close_failure_still_cleans_up(self):
        async def connect(data):return Secondary(fail_close=True)
        with self.assertRaises(RuntimeError):await self.trial(connect)
        self.assertEqual(self.admin.added,self.admin.removed)
    async def test_removal_failure_keeps_recovery_marker_without_secrets(self):
        self.admin.fail_remove=True
        with self.assertRaises(TimeoutError):await self.trial()
        record=json.loads(self.marker.read_text())
        self.assertEqual(set(record),{'version','controller','public_key','accessory_digest'})
        self.assertNotIn(PRIMARY['iOSDeviceLTSK'],self.marker.read_text())
        self.assertEqual(self.marker.stat().st_mode & 0o777,0o600)
        self.admin.fail_remove=False
        with patch.object(probe,'say'):await probe.cleanup(self.admin,PRIMARY,self.marker)
        self.assertFalse(self.marker.exists());self.assertEqual(len(self.admin.rows),1)
    async def test_existing_marker_prevents_new_addition(self):
        self.marker.write_text('{}')
        with self.assertRaises(probe.SafetyError):await self.trial()
        self.assertFalse(self.admin.added)
    async def test_cleanup_refuses_original_identity(self):
        probe.write_marker(self.marker,PRIMARY)
        with self.assertRaises(probe.SafetyError):await probe.cleanup(self.admin,PRIMARY,self.marker)
        self.assertFalse(self.admin.removed);self.assertTrue(self.marker.exists())
    async def test_cleanup_refuses_changed_key_or_admin_permissions(self):
        secondary=probe.generate_secondary(PRIMARY);probe.write_marker(self.marker,secondary)
        self.admin.rows.append(dict(pairingId=secondary['iOSPairingId'],publicKey=secondary['iOSDeviceLTPK'],permissions=1))
        with self.assertRaises(probe.SafetyError):await probe.cleanup(self.admin,PRIMARY,self.marker)
        self.admin.rows[-1].update(permissions=0,publicKey='d'*64)
        with self.assertRaises(probe.SafetyError):await probe.cleanup(self.admin,PRIMARY,self.marker)
        self.assertFalse(self.admin.removed)
    async def test_cleanup_cannot_target_another_accessory(self):
        secondary=probe.generate_secondary(PRIMARY);secondary['AccessoryPairingID']='other'
        probe.write_marker(self.marker,secondary)
        with self.assertRaises(probe.SafetyError):await probe.cleanup(self.admin,PRIMARY,self.marker)
        self.assertFalse(self.admin.removed);self.assertTrue(self.marker.exists())
    async def test_other_existing_controller_preserved(self):
        extra=dict(pairingId='another-controller',publicKey='d'*64,permissions=0)
        self.admin.rows.append(extra)
        await self.trial()
        self.assertIn(extra,self.admin.rows);self.assertNotIn('another-controller',self.admin.removed)
