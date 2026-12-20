import asyncio
import pathlib
import sys
import unittest
from unittest.mock import patch, AsyncMock, MagicMock

sys.path.insert(0,str(pathlib.Path(__file__).resolve().parents[1]/'src'))
import browser

class SwitchTests(unittest.IsolatedAsyncioTestCase):
    async def attempt(self, matches, success=True, safari=False, browser_name="yandex"):
        api = MagicMock()
        api.__aenter__.return_value = api
        api.init = AsyncMock()
        api.matches = AsyncMock(side_effect=matches)
        api.call = AsyncMock(return_value={'loginId':'new','authUrl':'mock'})
        api.events = asyncio.Queue()
        for key in ('old','new'):
            api.events.put_nowait(dict(loginId=key,success=True if key=='old' else success))
        pw = MagicMock()
        pw.chromium.launch_persistent_context = AsyncMock()
        with patch.object(browser,'Server',return_value=api), patch.object(browser,'oauth_url',return_value=True), patch.object(browser,'emit'), patch.object(browser,'login',new_callable=AsyncMock):
            with patch('builtins.print') as output:
                result = await browser.switch(pw,'fake',dict(email='user@example.test'),safari,browser_name)
                if safari:
                    pw.chromium.launch_persistent_context.assert_not_called()
                    browser.login.assert_not_called()
                    key = "nativeYandex" if browser_name=="nativeYandex" else "safari"
                    output.assert_called_once_with(browser.json.dumps({key:"mock"}),flush=True)
        self.assertEqual(result.startswith("OK:CHANGED:"), matches==[False,True] and success)
        return result.startswith('OK:'), api.matches.await_count

    async def test_same(self):
        self.assertEqual(await self.attempt([True]),(True,1))

    async def test_mismatch(self):
        self.assertEqual(await self.attempt([False,False]),(False,2))

    async def test_confirmed(self):
        self.assertEqual(await self.attempt([False,True]),(True,2))

    async def test_ignore_unrelated_success(self):
        self.assertEqual(await self.attempt([False],False),(False,1))

    async def test_native_safari(self):
        self.assertEqual(await self.attempt([False,True],safari=True),(True,2))

    async def test_safari_wrong_email(self):
        self.assertEqual(await self.attempt([False,False],safari=True),(False,2))

    async def test_yandex_confirmed(self):
        self.assertEqual(await self.attempt([False,True],True,True,"nativeYandex"),(True,2))

    async def test_yandex_wrong_account(self):
        self.assertEqual(await self.attempt([False,False],True,True,"nativeYandex"),(False,2))

    async def test_yandex_denied(self):
        self.assertEqual(await self.attempt([False],False,True,"nativeYandex"),(False,1))

    async def test_yandex_timeout_and_cancel(self):
        for cancel in (False,True):
            reader=asyncio.StreamReader()
            if cancel: reader.feed_eof()
            wait=asyncio.wait
            async def short(tasks,timeout,return_when):
                self.assertEqual(timeout,270)
                return await wait(tasks,timeout=.05,return_when=return_when)
            with patch.object(browser,"switch",lambda *args: asyncio.sleep(10)), patch.object(asyncio,"wait",short):
                result=await browser.run_switch(None,reader,"fake",{},True,"nativeYandex")
                self.assertIn("отменён" if cancel else "истекло",result)
