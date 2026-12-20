import sys,os,pathlib,tempfile,unittest,json
from unittest.mock import patch
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parents[1]/"src"))
import browser
class Tests(unittest.TestCase):
 def test_block(self):
    for p in ("profiles/1","profiles/0","profiles/-6","profiles/02","x/2",
              "profiles/06","profiles/6.0","profiles/٦","profiles/6-yandex",
              "profiles/6/other","profiles/..","profiles/"+str(sys.maxsize+1)):
        self.assertRaises(ValueError,browser.monitor_home,p)
 def test_separate(self):
    with tempfile.TemporaryDirectory() as d,patch.dict(os.environ,{"OPENAI_API_KEY":"test"}):
        ids=(2,3,4,5,6,9,17,108,sys.maxsize)
        homes={browser.monitor_home(f"{d}/profiles/{i}") for i in ids}
        self.assertEqual(homes,{pathlib.Path(d)/"Limits"/str(i) for i in ids})
        self.assertNotIn("OPENAI_API_KEY",os.environ)
 def test_disallow_linked_folders(self):
    with tempfile.TemporaryDirectory() as d,patch.dict(os.environ):
        root=pathlib.Path(d)
        base=root/"Limits"
        base.symlink_to(root)
        self.assertRaises(ValueError,browser.monitor_home,root/"profiles/6")
        base.unlink()
        base.mkdir()
        (base/"6").symlink_to(root)
        self.assertRaises(ValueError,browser.monitor_home,root/"profiles/6")
 def test_limits(self):
    a=browser.snapshot(dict(rateLimitsByLimitId=dict(codex=dict(primary=dict(usedPercent=100,windowDurationMins=300,resetsAt=456),secondary=dict(usedPercent=7,windowDurationMins=10080)))))
    self.assertEqual([w['left'] for w in json.loads(a[5:])['windows']],[0,93])
    self.assertEqual(browser.snapshot({}),'empty')

from unittest.mock import AsyncMock, MagicMock

class MonitorChecks(unittest.IsolatedAsyncioTestCase):
    async def attempt(self,email,linked=True,slot=2):
        with tempfile.TemporaryDirectory() as d,patch.dict(os.environ),patch.object(browser,'Server') as factory:
            profile=f'{d}/profiles/{slot}'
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

    async def test_new_rows_require_their_own_verified_link(self):
        for slot in (6, 7, 27):
            with self.subTest(slot=slot):
                self.assertEqual(await self.attempt('',False,slot),('unlinked',0))
                self.assertEqual(await self.attempt('other@example.com',True,slot),('wrong',1))
                data,count=await self.attempt('two@example.com',True,slot)
                self.assertEqual(count,2)
                self.assertEqual(json.loads(data[5:])['windows'][0]['left'],89)

    async def test_expired(self):
        self.assertEqual(await self.attempt(''),('login',1))

    async def test_changed_account_not_credited(self):
        self.assertEqual(await self.attempt('wrong@example.com'),('wrong',1))

    async def test_quota_one_window(self):
        result,n=await self.attempt('TWO@example.com')
        self.assertEqual(n,2)
        self.assertEqual(json.loads(result[5:])['windows'],[dict(left=89,minutes=300,reset=None)])
