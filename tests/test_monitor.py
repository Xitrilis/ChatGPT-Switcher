import sys,os,pathlib,tempfile,unittest,json
from unittest.mock import patch
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parents[1]/"src"))
import browser
class Tests(unittest.TestCase):
 def test_block(self):
    for p in ("profiles/1","profiles/6","profiles/02","x/2"):
        self.assertRaises(ValueError,browser.monitor_home,p)
 def test_separate(self):
    with tempfile.TemporaryDirectory() as d,patch.dict(os.environ,{"OPENAI_API_KEY":"test"}):
        homes={browser.monitor_home(f"{d}/profiles/{i}") for i in range(2,6)}
        self.assertEqual(len(homes),4)
        self.assertNotIn("OPENAI_API_KEY",os.environ)
 def test_limits(self):
    a=browser.snapshot(dict(rateLimitsByLimitId=dict(codex=dict(primary=dict(usedPercent=100,windowDurationMins=300,resetsAt=456),secondary=dict(usedPercent=7,windowDurationMins=10080)))))
    self.assertEqual([w['left'] for w in json.loads(a[5:])['windows']],[0,93])
    self.assertEqual(browser.snapshot({}),'empty')

from unittest.mock import AsyncMock, MagicMock

class MonitorChecks(unittest.IsolatedAsyncioTestCase):
    async def attempt(self,email,linked=True):
        with tempfile.TemporaryDirectory() as d,patch.dict(os.environ),patch.object(browser,'Server') as factory:
            profile=d+'/profiles/2'
            home=browser.monitor_home(profile)
            if linked:
                (home/'verified.sha256').write_text(browser.hashlib.sha256(b'two@example.com').hexdigest())
            server=MagicMock()
            factory.return_value.__aenter__.return_value=server
            server.init=AsyncMock()
            server.call=AsyncMock(side_effect=[
                {'account':{'email':email}},
                {'rateLimits':{'primary':{'usedPercent':11,'windowDurationMins':300}}}
            ])
            with patch.object(browser,'run_switch',new_callable=AsyncMock) as opened:
                result=await browser.limits(profile,None,{'mode':'poll'})
                opened.assert_not_called()
            return result,server.call.await_count

    async def test_no_login_during_poll(self):
        self.assertEqual(await self.attempt('',False),('unlinked',0))

    async def test_expired(self):
        self.assertEqual(await self.attempt(''),('login',1))

    async def test_changed_account_not_credited(self):
        self.assertEqual(await self.attempt('wrong@example.com'),('wrong',1))

    async def test_quota_one_window(self):
        result,n=await self.attempt('TWO@example.com')
        self.assertEqual(n,2)
        self.assertEqual(json.loads(result[5:])['windows'],[dict(left=89,minutes=300,reset=None)])
