"""Packaging contract tests; simulated signatures cannot certify HomeKit access."""
from pathlib import Path
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

class AppleHomePackagingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.parent = self.root / 'Ecobee Local.app'
        self.companion = self.root / 'Ecobee Apple Home.app'
        for app in (self.parent, self.companion):
            (app / 'Contents').mkdir(parents=True)
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'test.fixture'}))
        self.profile = self.companion / 'Contents/embedded.provisionprofile'
        self.profile.write_text('fixture-profile-not-a-real-credential')
        self.payload = self.companion / 'Contents/payload'
        self.payload.write_text('original signed payload fixture')
        self.tools = self.root / 'tools'
        self.tools.mkdir()
        self.log = self.root / 'calls'
        signing = self.tools / 'codesign'
        signing.write_text(f'#!{sys.executable}\n' + '''import json,os,plistlib,sys
with open(os.environ['TEST_CALLS'],'a') as log: log.write(json.dumps(sys.argv[1:])+'\\n')
if '-d' in sys.argv:
    sys.stdout.buffer.write(plistlib.dumps({'com.apple.developer.homekit': os.environ.get('TEST_HOMEKIT','1') == '1'}))
sys.exit(int(os.environ.get('TEST_SIGN_FAILURE','0')))
''')
        signing.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.tools)+os.pathsep+os.environ['PATH'],TEST_CALLS=str(self.log))
    def run_embed(self):
        return subprocess.run(['bash',str(ROOT/'scripts/embed-apple-home.sh'),str(self.parent),str(self.companion)],env=self.env,capture_output=True,text=True,timeout=20)
    def test_unsigned_compile_output_cannot_be_embedded(self):
        self.profile.unlink()
        result=self.run_embed()
        self.assertNotEqual(result.returncode,0)
        self.assertIn('requires provisioning',result.stderr)
        self.assertFalse(self.log.exists())
    def test_missing_signed_entitlement_is_rejected(self):
        self.env['TEST_HOMEKIT']='0'
        self.assertNotEqual(self.run_embed().returncode,0)
        self.assertFalse((self.parent/'Contents/Helpers').exists())
    def test_signature_failure_stops_before_copy(self):
        self.env['TEST_SIGN_FAILURE']='1'
        self.assertNotEqual(self.run_embed().returncode,0)
        self.assertFalse((self.parent/'Contents/Helpers').exists())
    def test_only_parent_is_resigned_without_deep(self):
        import json
        result=self.run_embed()
        self.assertEqual(result.returncode,0,result.stderr)
        destination=self.parent/'Contents/Helpers/Ecobee Apple Home.app'
        self.assertEqual((destination/'Contents/payload').read_bytes(),self.payload.read_bytes())
        self.assertEqual((destination/'Contents/embedded.provisionprofile').read_bytes(),self.profile.read_bytes())
        mutations=[json.loads(line) for line in self.log.read_text().splitlines() if '--force' in json.loads(line)]
        self.assertEqual(mutations,[['--force','--sign','-',str(self.parent)]])
    def test_existing_companion_is_not_overwritten(self):
        self.assertEqual(self.run_embed().returncode,0)
        destination=self.parent/'Contents/Helpers/Ecobee Apple Home.app/Contents/payload'
        destination.write_text('existing user build')
        self.assertNotEqual(self.run_embed().returncode,0)
        self.assertEqual(destination.read_text(),'existing user build')
    def test_development_build_requires_explicit_team(self):
        self.env.pop('ECOBEE_APPLE_TEAM',None)
        result=subprocess.run(['bash',str(ROOT/'scripts/build-apple-home.sh')],env=self.env,capture_output=True,text=True,timeout=10)
        self.assertNotEqual(result.returncode,0)
        self.assertIn('ECOBEE_APPLE_TEAM',result.stderr)
