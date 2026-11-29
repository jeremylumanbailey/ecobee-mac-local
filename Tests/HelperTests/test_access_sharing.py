"""Synthetic identities only. Tests never contact a thermostat or Keychain."""
import copy
import types
import unittest
from unittest.mock import AsyncMock, Mock
from test_helper import helper, accessories

sharing = helper.access_sharing
ACCESSORY = '00:11:22:33:44:55'

def approval(pending):
    return dict(version=1, kind='ecobee-access-approval', request=pending['request'],
                accessoryID=ACCESSORY, accessoryPublicKey='ab'*32, address='192.168.1.9', port=12345)

class FileTests(unittest.TestCase):
    def setUp(self):
        self.pending = sharing.create_pending('Test Mac')
        self.approval = approval(self.pending)

    def test_request_proves_possession_without_exporting_secret(self):
        request = self.pending['request']
        self.assertEqual(sharing.validate_request(request), request)
        self.assertNotIn(self.pending['privateKey'], sharing.canonical(request).decode())
        self.assertNotIn(self.pending['privateKey'], sharing.canonical(self.approval).decode())
        self.assertEqual(sharing.fingerprint(request), sharing.fingerprint(dict(reversed(list(request.items())))))
        self.assertEqual(len(sharing.fingerprint(request).replace(' ','')),64)

    def test_signature_binds_every_request_field(self):
        for field, value in [('name','Changed'),('controllerID',str(__import__('uuid').uuid4())),
                             ('nonce',str(__import__('uuid').uuid4())),('publicKey','ff'*32),('signature','00'*64)]:
            request = dict(self.pending['request'], **{field:value})
            with self.subTest(field=field), self.assertRaises(ValueError): sharing.validate_request(request)

    def test_malformed_requests_rejected(self):
        base = self.pending['request']
        for request in [None, [], {}, dict(base, extra=True), dict(base,version=True),dict(base,version=2),
                        dict(base,kind='other'),dict(base,controllerID='bad'),dict(base,publicKey='xx'*32),
                        dict(base,name=''),dict(base,name='a'*65),dict(base,name='tab\t')]:
            with self.subTest(request_type=type(request).__name__),self.assertRaises(ValueError): sharing.validate_request(request)

    def test_approval_binds_saved_request_and_private_key(self):
        data = sharing.pairing_for_approval(self.approval,self.pending)
        self.assertEqual(data['iOSDeviceLTSK'],self.pending['privateKey'])
        self.assertEqual(data['iOSPairingId'],self.pending['request']['controllerID'])
        other = sharing.create_pending('Other')
        with self.assertRaises(ValueError): sharing.pairing_for_approval(self.approval,other)
        with self.assertRaises(ValueError): sharing.pairing_for_approval(self.approval,dict(self.pending,privateKey=other['privateKey']))

    def test_approval_schema_and_endpoint_validation(self):
        for field,value in [('version',True),('kind','other'),('port',False),('port',0),('port',65536),
                            ('address','example.com'),('address','8.8.8.8'),('address','127.0.0.1'),
                            ('address','0.0.0.0'),('address','224.0.0.1'),('address','::1'),
                            ('accessoryID','invalid'),('accessoryPublicKey','bad')]:
            with self.subTest(field=field,value=value),self.assertRaises(ValueError):
                sharing.pairing_for_approval(dict(self.approval,**{field:value}),self.pending)
        for malformed in [None, {}, dict(self.approval,extra=True)]:
            with self.assertRaises(ValueError): sharing.pairing_for_approval(malformed,self.pending)
        for address in ['10.0.0.9','192.168.0.2','fe80::1234%en0']:
            self.assertEqual(sharing.pairing_for_approval(dict(self.approval,address=address),self.pending)['AccessoryIP'],address)

class ControllerTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.pending=sharing.create_pending('New Mac'); self.request=self.pending['request']
        self.admin=sharing.create_pending('Admin')['request']
        self.rows={self.admin['controllerID']:(self.admin['publicKey'],1),'other-controller':('cd'*32,0)}
        self.before=copy.deepcopy(self.rows)
        self.pairing=Mock()
        self.pairing.pairing_data=dict(iOSPairingId=self.admin['controllerID'],iOSDeviceLTPK=self.admin['publicKey'],AccessoryPairingID=ACCESSORY,AccessoryLTPK='ab'*32)
        self.pairing.connection=types.SimpleNamespace(connected_host='192.168.1.9',hosts=['192.168.1.8'],port=12345)
        async def listing():return [dict(pairingId=uid,publicKey=pk,permissions=perm) for uid,(pk,perm) in self.rows.items()]
        async def adding(uid,pk,role):
            self.assertEqual(role,'User'); self.rows[uid]=(pk,0);return True
        async def removing(uid):del self.rows[uid];return True
        self.pairing.list_pairings=AsyncMock(side_effect=listing)
        self.pairing.add_pairing=AsyncMock(side_effect=adding)
        self.pairing.remove_pairing=AsyncMock(side_effect=removing)

    async def test_authorize_and_idempotent_retry_preserve_all_others(self):
        result=await sharing.authorize(self.pairing,self.request,ACCESSORY)
        self.assertEqual(result,approval(self.pending))
        self.assertEqual(await sharing.authorize(self.pairing,self.request,ACCESSORY),result)
        self.pairing.add_pairing.assert_awaited_once()
        await sharing.revoke(self.pairing,self.request,ACCESSORY)
        self.assertEqual(self.rows,self.before)
        await sharing.revoke(self.pairing,self.request,ACCESSORY)
        self.pairing.remove_pairing.assert_awaited_once()

    async def test_unknown_add_result_can_be_checked_with_same_request(self):
        async def interrupted(uid,pk,role):self.rows[uid]=(pk,0);raise TimeoutError()
        self.pairing.add_pairing.side_effect=interrupted
        with self.assertRaises(TimeoutError):await sharing.authorize(self.pairing,self.request,ACCESSORY)
        await sharing.authorize(self.pairing,self.request,ACCESSORY)
        self.pairing.add_pairing.assert_awaited_once()

    async def test_role_and_accessory_preconditions_prevent_mutation(self):
        for action in [sharing.authorize,sharing.revoke]:
            with self.assertRaises(ValueError):await action(self.pairing,self.request,'00:00:00:00:00:00')
            self.rows[self.admin['controllerID']]=(self.admin['publicKey'],0)
            with self.assertRaises(ValueError):await action(self.pairing,self.request,ACCESSORY)
            self.rows=copy.deepcopy(self.before)
        self.pairing.add_pairing.assert_not_called();self.pairing.remove_pairing.assert_not_called()

    async def test_never_replace_or_remove_admin_or_mismatched_controller(self):
        for action in [sharing.authorize,sharing.revoke]:
            with self.assertRaises(ValueError):await action(self.pairing,self.admin,ACCESSORY)
            for pk,role in [('ff'*32,0),(self.request['publicKey'],1)]:
                self.rows[self.request['controllerID']]=(pk,role)
                with self.assertRaises(ValueError):await action(self.pairing,self.request,ACCESSORY)
        self.pairing.add_pairing.assert_not_called();self.pairing.remove_pairing.assert_not_called()

    async def test_unacknowledged_or_unconfirmed_writes_not_success(self):
        self.pairing.add_pairing.side_effect=None;self.pairing.add_pairing.return_value=False
        with self.assertRaises(ValueError):await sharing.authorize(self.pairing,self.request,ACCESSORY)
        self.pairing.add_pairing.return_value=True
        with self.assertRaises(ValueError):await sharing.authorize(self.pairing,self.request,ACCESSORY)
        self.rows[self.request['controllerID']]=(self.request['publicKey'],0)
        self.pairing.remove_pairing.side_effect=None;self.pairing.remove_pairing.return_value=False
        with self.assertRaises(ValueError):await sharing.revoke(self.pairing,self.request,ACCESSORY)
        self.pairing.remove_pairing.return_value=True
        with self.assertRaises(ValueError):await sharing.revoke(self.pairing,self.request,ACCESSORY)

    async def test_fallback_endpoint(self):
        self.pairing.connection.connected_host=None
        self.assertEqual((await sharing.authorize(self.pairing,self.request,ACCESSORY))['address'],'192.168.1.8')

    def test_duplicate_or_missing_controller_id_rejected(self):
        for rows in [[{}],[dict(pairingId='a',publicKey='ab'*32,permissions=0)]*2]:
            with self.assertRaises(ValueError):sharing.controller_map(rows)

class RouteTests(unittest.IsolatedAsyncioTestCase):
    async def test_request_routes_need_no_network(self):
        bridge=helper.Bridge();bridge.start=AsyncMock(side_effect=AssertionError('No network expected'))
        result=await bridge.command(dict(command='make_access_request',name='New Mac'))
        pending=result['pending']
        inspected=await bridge.command(dict(command='inspect_access_request',request=pending['request']))
        self.assertEqual(inspected['fingerprint'],result['fingerprint'])
        result=await bridge.command(dict(command='inspect_access_approval',approval=approval(pending),pending=pending))
        self.assertEqual(result['fingerprint'],sharing.fingerprint(approval(pending)))

    async def test_accept_requires_independent_authentication_and_does_not_overwrite(self):
        pending=sharing.create_pending('New Mac');bridge=helper.Bridge();bridge.controller=Mock()
        pairing=Mock();pairing.close=AsyncMock();pairing.list_accessories_and_characteristics=AsyncMock(return_value=accessories())
        bridge.controller.load_pairing.return_value=pairing
        request=dict(command='accept_mac_approval',pending=pending,approval=approval(pending))
        result=await bridge.command(request)
        self.assertEqual(result['pairing']['EcobeeLocalAccess'],'user');self.assertTrue(result['snapshot']['thermostats'])
        with self.assertRaises(ValueError):await bridge.command(request)
        bridge.controller.load_pairing.assert_called_once()
        bridge.pairing=None;pairing.list_accessories_and_characteristics.side_effect=TimeoutError()
        with self.assertRaises(TimeoutError):await bridge.command(request)
        self.assertIsNone(bridge.pairing);pairing.close.assert_awaited_once()
        bridge.controller=Mock();bridge.controller.load_pairing.return_value=pairing
        pairing.list_accessories_and_characteristics.side_effect=None;pairing.list_accessories_and_characteristics.return_value=[]
        with self.assertRaises(ValueError):await bridge.command(request)
        self.assertIsNone(bridge.pairing)

    async def test_primary_unpair_is_blocked_when_others_exist(self):
        bridge=helper.Bridge();bridge.controller=Mock();bridge.pairing=Mock()
        bridge.pairing.pairing_data={};bridge.pairing.list_pairings=AsyncMock(return_value=[{},{}])
        with self.assertRaises(ValueError):await bridge.command({'command':'unpair'})
        bridge.pairing.remove_pairing.assert_not_called()
        bridge.pairing.pairing_data={'EcobeeLocalAccess':'user'}
        with self.assertRaises(ValueError):await bridge.command({'command':'unpair'})
        bridge.pairing.remove_pairing.assert_not_called()

    async def test_manage_routes_require_connected_and_expected_accessory(self):
        bridge=helper.Bridge();bridge.controller=Mock()
        for command in ['authorize_mac','revoke_mac']:
            with self.assertRaises(ValueError):await bridge.command(dict(command=command,accessoryID=ACCESSORY))
            bridge.pairing=Mock()
            with self.assertRaises(ValueError):await bridge.command(dict(command=command))
            bridge.pairing=None

    async def test_failed_transport_close_releases_all_resources_and_can_restart(self):
        bridge=helper.Bridge()
        pairing=Mock();pairing.close=AsyncMock(side_effect=ValueError('Synthetic authentication close error'))
        controller=Mock();controller.async_stop=AsyncMock()
        browser=Mock();browser.async_cancel=AsyncMock()
        zc=Mock();zc.async_close=AsyncMock()
        bridge.pairing,bridge.controller,bridge.browser,bridge.zc=pairing,controller,browser,zc
        await bridge.close();await bridge.close()
        pairing.close.assert_awaited_once();controller.async_stop.assert_awaited_once()
        browser.async_cancel.assert_awaited_once();zc.async_close.assert_awaited_once()
        self.assertIsNone(bridge.pairing);self.assertIsNone(bridge.controller)
