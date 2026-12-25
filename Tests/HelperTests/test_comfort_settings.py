import copy
import unittest
from unittest.mock import AsyncMock, patch
from test_helper import helper, accessories, characteristic

comfort = helper.comfort_settings

def inventory():
    data = accessories()
    chars = data[0]['services'][1]['characteristics']
    for index, (key, (_, heat, cool)) in enumerate(comfort.PROFILE_TYPES.items()):
        for offset, kind, value, low, high in [(0, heat, 20.0-index, 7.2, 26.1), (1, cool, 24.0+index, 18.3, 33.3)]:
            chars.append(characteristic(30+index*2+offset, kind, value, True, unit='celsius', minValue=low, maxValue=high, minStep=0.1))
    chars.append(characteristic(40, comfort.CURRENT_PROFILE, 0, format='uint8'))
    return data

def home_heat(data): return data[0]['services'][1]['characteristics'][-7]

def state(data=None): return comfort.parse(data or inventory(), '1.10')

class ParsingTests(unittest.TestCase):
    def test_explicit_profile_mapping_and_limits(self):
        parsed = state()
        self.assertEqual([p['id'] for p in parsed['profiles']], ['home','away','sleep'])
        self.assertEqual(parsed['activeProfile'], 'home')
        # Assert fixed UUIDs, not a fixture that could mirror an incorrect mapping.
        self.assertEqual(comfort.PROFILE_TYPES['away'][1:], ('73AAB542-892A-4439-879A-D2A883724B69','5DA985F0-898A-4850-B987-B76C6C78D670'))
        self.assertEqual(comfort.PROFILE_TYPES['sleep'][1:], ('05B97374-6DC0-439B-A0FA-CA33F612D425','A251F6E7-AC46-4190-9C5D-3D06277BDF9F'))
        self.assertEqual(parsed['profiles'][0]['heat']['metadata'], dict(aid=1,iid=30,format='float',minimum=7.2,maximum=26.1,step=0.1))
        self.assertEqual(parsed['profiles'][1]['heat']['value'], 19)
        self.assertEqual(parsed['profiles'][2]['heat']['value'], 18)

    def test_missing_duplicate_unreadable_and_error_fields_cannot_be_written(self):
        for mode in ['missing','duplicate','read-only','write-only','failed','nan','wrong-unit','no-value']:
            data=inventory();char=home_heat(data);chars=data[0]['services'][1]['characteristics']
            if mode=='missing':chars.remove(char)
            elif mode=='duplicate':chars.append(copy.deepcopy(char))
            elif mode=='read-only':char['perms']=['pr']
            elif mode=='write-only':char['perms']=['pw']
            elif mode=='failed':char['status']=-1
            elif mode=='nan':char['value']=float('nan')
            elif mode=='wrong-unit':char['unit']='fahrenheit'
            elif mode=='no-value':char.pop('value')
            with self.subTest(mode=mode):
                field=state(data)['profiles'][0]['heat']
                self.assertNotIn('metadata',field);self.assertIn('reason',field)
                if mode != 'read-only':self.assertNotIn('value',field)

    def test_metadata_must_be_complete_finite_and_usable(self):
        for key,value in [('minValue',None),('maxValue',float('inf')),('minStep',0),('minStep',-1),('minStep',100),('minStep',True),('minValue',30),('format','uint8'),('value',-20)]:
            data=inventory();home_heat(data)[key]=value
            with self.subTest(key=key,value=value):self.assertNotIn('metadata',state(data)['profiles'][0]['heat'])

    def test_selection_cannot_escape_thermostat_and_ambiguous_service_rejected(self):
        for identifier in ['other','1.1',None,{},'1.10;drop']:
            with self.assertRaises(ValueError):comfort.parse(inventory(),identifier)
        data=inventory();data[0]['services'].append(copy.deepcopy(data[0]['services'][1]))
        with self.assertRaises(ValueError):comfort.parse(data,'1.10')

    def test_active_profile_unknown_is_not_guessed(self):
        for code,expected in [(0,'home'),(1,'sleep'),(2,'away'),(3,None),(True,None),(100,None)]:
            data=inventory();data[0]['services'][1]['characteristics'][-1]['value']=code
            self.assertEqual(state(data)['activeProfile'],expected)
            reading = helper.parse_accessories(data)['thermostats'][0]
            self.assertEqual(reading.get('comfortMode'), 'temporary' if code == 3 else expected)
            self.assertNotIn('comfortMode', reading['fields'])

    def test_unreliable_mode_is_never_guessed_from_targets_or_timestamp(self):
        for change in ['duplicate', 'missing', 'write-only', 'error', 'wrong-format']:
            data = inventory()
            chars = data[0]['services'][1]['characteristics']
            mode = chars[-1]
            if change == 'duplicate': chars.append(copy.deepcopy(mode))
            if change == 'missing': chars.pop()
            if change == 'write-only': mode['perms'] = ['pw']
            if change == 'error': mode['status'] = -70402
            if change == 'wrong-format': mode['format'] = 'bool'
            chars.append(characteristic(50, helper.TIMER_INSPECTION_TYPES['holdEnd'],
                                        '2035-01-03T00:00:00+00:00T', format='string'))
            with self.subTest(change=change):
                self.assertNotIn('comfortMode', helper.parse_accessories(data)['thermostats'][0])
                self.assertIsNone(state(data)['activeProfile'])

class ValidationTests(unittest.TestCase):
    def setUp(self):self.state=state();self.baseline={'heat':20.0,'cool':24.0}
    def test_only_allowlisted_profiles_fields_and_numeric_values(self):
        for profile in ['settling',None,[],1]:
            with self.assertRaises(ValueError):comfort.validate(self.state,profile,self.baseline,{'heat':21})
        for changes in [{},{'mode':0},{'resume':True},{'heat':True},{'cool':float('nan')},{'heat':'21'},[],None]:
            with self.assertRaises(ValueError):comfort.validate(self.state,'home',self.baseline,changes)

    def test_limits_steps_and_threshold_order(self):
        for changes in [{'heat':30},{'cool':5},{'heat':20.05},{'heat':24},{'cool':19}]:
            with self.assertRaises(ValueError):comfort.validate(self.state,'home',self.baseline,changes)
        writes,expected=comfort.validate(self.state,'home',self.baseline,{'heat':20.1,'cool':24.2})
        self.assertEqual(writes,[('heat',20.1),('cool',24.2)])
        self.assertEqual(expected,{'heat':20.1,'cool':24.2})

    def test_stale_or_incomplete_baseline_is_rejected(self):
        for baseline in [{},{'heat':20},{'heat':20,'cool':23},{'heat':float('nan'),'cool':24},{'heat':True,'cool':24},None]:
            with self.assertRaises(ValueError):comfort.validate(self.state,'home',baseline,{'heat':21})

    def test_crossing_old_targets_uses_safe_intermediate_order(self):
        self.assertEqual(comfort.validate(self.state,'home',self.baseline,{'heat':25,'cool':28})[0],[('cool',28),('heat',25)])
        self.assertEqual(comfort.validate(self.state,'home',self.baseline,{'heat':17,'cool':19})[0],[('heat',17),('cool',19)])

    def test_readonly_partner_is_preserved_and_noops_send_nothing(self):
        self.state['profiles'][0]['cool'].pop('metadata')
        writes,_=comfort.validate(self.state,'home',self.baseline,{'heat':21})
        self.assertEqual(writes,[('heat',21)])
        with self.assertRaises(ValueError):comfort.validate(self.state,'home',self.baseline,{'cool':25})
        self.assertEqual(comfort.validate(self.state,'home',self.baseline,{'heat':20})[0],[])

class SaveTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.data=inventory();self.baseline={'heat':20,'cool':24}
        self.pairing=type('FakePairing',(),{})()
        self.pairing.list_accessories_and_characteristics=AsyncMock(side_effect=lambda:copy.deepcopy(self.data))
        async def put(writes):
            for aid,iid,value in writes:
                self.assertEqual(aid,1)
                self.assertIn(iid,range(30,36)) # No HVAC, hold, schedule, fan or mode command.
                char=next(c for c in self.data[0]['services'][1]['characteristics'] if c['iid']==iid)
                char['value']=value
            return {}
        self.put=put
        self.pairing.put_characteristics=AsyncMock(side_effect=put)
        self.sleep=patch.object(comfort.asyncio,'sleep',new=AsyncMock());self.sleep.start();self.addCleanup(self.sleep.stop)

    async def save(self,changes,baseline=None):
        return await comfort.write(self.pairing,'1.10','home',baseline or self.baseline,changes)

    async def test_success_safe_order_fresh_readback_and_other_profiles_unchanged(self):
        others=copy.deepcopy(state(self.data)['profiles'][1:])
        result=await self.save({'heat':25,'cool':28})
        self.assertTrue(result['confirmed']);self.assertEqual(result['comfort']['profiles'][1:],others)
        self.assertEqual([call.args[0] for call in self.pairing.put_characteristics.await_args_list],[[(1,31,28)],[(1,30,25)]])
        self.assertGreaterEqual(self.pairing.list_accessories_and_characteristics.await_count,4)

    async def test_stale_or_invalid_edits_return_fresh_readings_without_writes(self):
        result=await self.save({'heat':21},{'heat':19,'cool':24})
        self.assertFalse(result['confirmed']);self.assertIn('changed elsewhere',result['warning'])
        self.pairing.put_characteristics.assert_not_called()
        self.assertIn('comfort',result)

    async def test_noop_does_not_write(self):
        self.assertTrue((await self.save({'heat':20}))['confirmed'])
        self.pairing.put_characteristics.assert_not_called()

    async def test_rejection_stops_without_retry_and_returns_partial_readings(self):
        async def reject_second(writes):
            if writes[0][1]==30:return {(1,30):{'status':-1}}
            return await self.put(writes)
        self.pairing.put_characteristics.side_effect=reject_second
        result=await self.save({'heat':25,'cool':28})
        self.assertFalse(result['confirmed']);self.assertEqual(self.pairing.put_characteristics.await_count,2)
        self.assertEqual(result['comfort']['profiles'][0]['cool']['value'],28)
        self.assertEqual(result['comfort']['profiles'][0]['heat']['value'],20)

    async def test_uncertain_write_never_retries_or_rolls_back(self):
        async def uncertain(writes):await self.put(writes);raise TimeoutError()
        self.pairing.put_characteristics.side_effect=uncertain
        result=await self.save({'heat':25,'cool':28})
        self.assertFalse(result['confirmed']);self.pairing.put_characteristics.assert_awaited_once()
        self.assertEqual(result['comfort']['profiles'][0]['cool']['value'],28)

    async def test_concurrent_change_after_first_write_stops_second(self):
        async def conflicting(writes):
            await self.put(writes);home_heat(self.data)['value']=19;return {}
        self.pairing.put_characteristics.side_effect=conflicting
        result=await self.save({'heat':25,'cool':28})
        self.assertFalse(result['confirmed']);self.pairing.put_characteristics.assert_awaited_once()

    async def test_missing_postwrite_readback_is_explicit_and_not_stale_success(self):
        self.pairing.list_accessories_and_characteristics.side_effect=[copy.deepcopy(self.data),TimeoutError(),TimeoutError()]
        result=await self.save({'heat':21})
        self.assertFalse(result['confirmed']);self.assertNotIn('comfort',result)
        self.assertIn('Reconnect',result['warning']);self.pairing.put_characteristics.assert_awaited_once()

    async def test_delayed_readback_mismatch_is_not_success(self):
        count=0
        async def read():
            nonlocal count
            count+=1
            data=copy.deepcopy(self.data)
            if count>=3:home_heat(data)['value']=20
            return data
        self.pairing.list_accessories_and_characteristics.side_effect=read
        result=await self.save({'heat':21})
        self.assertFalse(result['confirmed']);self.assertIn('retain',result['warning'])
        self.pairing.put_characteristics.assert_awaited_once()

    async def test_fresh_characteristic_address_is_used(self):
        home_heat(self.data)['iid']=35
        result=await self.save({'heat':21})
        self.pairing.put_characteristics.assert_awaited_once_with([(1,35,21)])
        self.assertTrue(result['confirmed'])

    async def test_helper_routes_and_disconnected_guards(self):
        bridge=helper.Bridge();bridge.start=AsyncMock();bridge.pairing=None
        for command in ['read_comfort_settings','write_comfort_settings']:
            with self.assertRaises(ValueError):await bridge.command({'command':command})
        bridge.pairing=self.pairing
        self.assertIn('comfort',await bridge.command({'command':'read_comfort_settings','thermostatID':'1.10'}))
        result=await bridge.command({'command':'write_comfort_settings','thermostatID':'1.10','profileID':'home','baseline':self.baseline,'changes':{'heat':21}})
        self.assertTrue(result['confirmed'])
