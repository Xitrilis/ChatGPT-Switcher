import sys,unittest,pathlib
from unittest.mock import patch,AsyncMock
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parents[1]/"src"))
import browser

class Routing(unittest.IsolatedAsyncioTestCase):
    def test_specs(self):
        self.assertEqual(browser.browser_spec("yandex")[1]["executable_path"],browser.YANDEX)
        self.assertEqual(browser.browser_spec("chrome")[1],{"channel":"chrome"})
        self.assertEqual(browser.browser_spec("testing")[1],{})
        self.assertRaises(ValueError,browser.browser_spec,"../invalid")
    def test_block(self):
        self.assertTrue(browser.device_block("На этом устройстве достигнут лимит платных учетных записей"))
        self.assertTrue(browser.device_block("Device limit reached"))
        self.assertFalse(browser.device_block("You reached your weekly limit"))
    async def test_link_and_switch(self):
        for mode in ("link","codex"):
            for selected in ("safari","safariPrivate","nativeYandex","yandex","chrome","testing"):
                with patch.object(browser,'run_switch',new_callable=AsyncMock) as switch, patch('playwright.async_api.async_playwright') as start:
                    await browser.authorize("fake",None,dict(mode=mode,browser=selected,credentials={}))
                    args=switch.await_args.args
                    if selected in ("safari","safariPrivate","nativeYandex"):
                        if selected!="safari": self.assertEqual(args[5],selected)
                        self.assertTrue(args[4])
                        start.assert_not_called()
                    else:
                        self.assertFalse(args[4])
                        self.assertEqual(args[5],selected)
                        start.assert_called_once()
