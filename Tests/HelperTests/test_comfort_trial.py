"""Recovery behavior of the opt-in live-trial tool, using synthetic sessions only."""
import copy
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch
from test_comfort_settings import inventory, state

path=Path(__file__).resolve().parents[2]/'tools/comfort-settings/live_trial.py'
spec=importlib.util.spec_from_file_location('comfort_trial_tool',path)
trial=importlib.util.module_from_spec(spec);spec.loader.exec_module(trial)

class TrialTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.marker=Path(self.temp.name)/'recovery.json'
        self.primary={'AccessoryPairingID':'synthetic-accessory','AccessoryLTPK':'synthetic-public-key'}
        self.state=state();self.state['activeProfile']='sleep'
        self.writes=[]
        async def command(request):
            if request['command']=='write_comfort_settings':
                self.writes.append(request)
                self.state['profiles'][0]['heat']['value']=request['changes']['heat']
            return {'comfort':copy.deepcopy(self.state),'confirmed':True}
        bridge=Mock();bridge.command=AsyncMock(side_effect=command)
        bridge.snapshot=AsyncMock(return_value={'model':'ECB701','firmware':'4.10.40048','thermostats':[{'id':'1.10'}]})
        self.session=Mock();self.session.bridge=bridge;self.session.connect=AsyncMock(return_value=self.session);self.session.close=AsyncMock()
        self.sessionPatch=patch.object(trial,'Session',return_value=self.session);self.sessionPatch.start();self.addCleanup(self.sessionPatch.stop)
        self.sleepPatch=patch.object(trial.asyncio,'sleep',new=AsyncMock());self.sleepPatch.start();self.addCleanup(self.sleepPatch.stop)
        self.env=patch.dict(os.environ,{'ECOBEE_COMFORT_TRIAL_APPROVED':'yes','ECOBEE_COMFORT_TRIAL_PROFILE':'home',
            'ECOBEE_COMFORT_TRIAL_EXPECTED_HEAT':'20','ECOBEE_COMFORT_TRIAL_EXPECTED_COOL':'24','ECOBEE_COMFORT_TRIAL_TEMPORARY_HEAT':'20.5'})
        self.env.start();self.addCleanup(self.env.stop)
        self.say=patch.object(trial,'say');self.say.start();self.addCleanup(self.say.stop)

    async def test_approved_trial_restores_exact_baseline_and_removes_marker(self):
        await trial.run(self.primary,self.marker,False)
        self.assertEqual([w['changes'] for w in self.writes],[{'heat':20.5},{'heat':20.0}])
        self.assertTrue(all(w['profileID']=='home' and set(w['changes'])=={'heat'} for w in self.writes))
        self.assertFalse(self.marker.exists());self.assertEqual(self.state['profiles'][0]['heat']['value'],20)

    async def test_unapproved_active_or_changed_baseline_never_writes(self):
        with patch.dict(os.environ,{'ECOBEE_COMFORT_TRIAL_APPROVED':'no'}):
            with self.assertRaises(trial.SafetyError):await trial.run(self.primary,self.marker,False)
        self.state['activeProfile']='home'
        with self.assertRaises(trial.SafetyError):await trial.run(self.primary,self.marker,False)
        self.state['activeProfile']='sleep';self.state['profiles'][0]['heat']['value']=19
        with self.assertRaises(trial.SafetyError):await trial.run(self.primary,self.marker,False)
        self.assertEqual(self.writes,[]);self.assertFalse(self.marker.exists())

    def record(self):
        trial.save_marker(self.marker,dict(version=1,accessoryDigest=trial.accessory_digest(self.primary),thermostatID='1.10',
            profileID='home',field='heat',baseline={'heat':20,'cool':24},temporary=20.5))

    async def test_existing_recovery_record_prevents_a_second_trial(self):
        self.record()
        with self.assertRaises(trial.SafetyError):await trial.run(self.primary,self.marker,False)
        self.assertEqual(self.writes,[]);self.assertTrue(self.marker.exists())
        self.assertEqual(self.marker.stat().st_mode & 0o777,0o600)
        self.assertNotIn('synthetic-accessory',self.marker.read_text())

    async def test_cleanup_refuses_to_overwrite_external_changes(self):
        self.record();self.state['profiles'][0]['heat']['value']=21
        with self.assertRaises(trial.SafetyError):await trial.restore(self.session,self.primary,self.marker)
        self.assertEqual(self.writes,[]);self.assertTrue(self.marker.exists())

    async def test_cleanup_clears_already_restored_without_writing(self):
        self.record();await trial.restore(self.session,self.primary,self.marker)
        self.assertEqual(self.writes,[]);self.assertFalse(self.marker.exists())
