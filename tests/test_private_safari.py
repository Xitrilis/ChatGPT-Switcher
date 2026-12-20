"""Offline authorization checks. All servers, events and user data are synthetic."""
import asyncio
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, MagicMock, call, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
import browser


class PrivateSafariChecks(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.profile = Path(temp.name) / "profiles" / "3"
        self.home = Path(temp.name) / "Limits" / "3"
        self.tag = self.home / "verified.sha256"
        self.email = "Test@account.invalid"
        self.credentials = {"email": self.email}
        self.digest = hashlib.sha256(self.email.casefold().encode()).hexdigest()

    def verified(self):
        self.home.mkdir(parents=True)
        self.tag.write_text(self.digest)

    @staticmethod
    def server(matches):
        api = MagicMock()
        api.__aenter__.return_value = api
        api.init = AsyncMock()
        api.matches = AsyncMock(return_value=matches)
        api.call = AsyncMock()
        return api

    async def run_private(self):
        return await browser.switch(None, self.profile, self.credentials, True, "safariPrivate")

    async def test_background_and_legacy_modes_disallowed(self):
        with patch.object(browser, "run_switch") as opened:
            for mode in ("safari", "poll"):
                message = await browser.authorize(self.profile, None, {
                    "mode": mode, "browser": "safariPrivate", "credentials": self.credentials})
                self.assertIn("Codex", message)
            opened.assert_not_called()

    async def test_invalid_mismatched_or_symlinked_profile_never_starts_login(self):
        with patch.object(browser, "Server") as server, patch("builtins.print") as output:
            self.assertTrue(browser.private_profile_matches(self.profile, self.email))
            self.assertFalse(self.home.exists())
            self.verified()
            for name in ("1", "03", "0", "3-private"):
                self.assertFalse(browser.private_profile_matches(self.profile.with_name(name), self.email))
            self.tag.write_text("0" * 64)
            self.assertFalse((await self.run_private()).startswith("OK:"))
            self.tag.write_text(self.digest)
            target = self.tag.rename(self.home / "other")
            self.tag.symlink_to(target)
            self.assertFalse((await self.run_private()).startswith("OK:"))
            server.assert_not_called()
            output.assert_not_called()

    async def test_unlinked_slot_six_can_start_private_login_without_monitor(self):
        main = self.server(False)
        main.call.return_value = {"loginId": "fresh", "authUrl": "test-url"}
        main.events = asyncio.Queue()
        main.events.put_nowait({"loginId": "fresh", "success": False})
        with patch.object(browser, "Server", return_value=main) as server, \
                patch.object(browser, "oauth_url", return_value=True), \
                patch.object(browser.sys.stdout, "isatty", return_value=False), \
                patch("builtins.print") as output:
            result = await browser.switch(None, self.profile.with_name("6"), self.credentials, True, "safariPrivate")
            self.assertFalse(result.startswith("OK:"))
            server.assert_called_once_with()
            main.call.assert_awaited_once_with("account/login/start", type="chatgpt")
            output.assert_called_once_with('{"safariPrivate": "test-url"}', flush=True)

    async def test_private_login_has_own_route_and_requires_final_match(self):
        self.verified()
        for success, final_match in ((True, True), (True, False), (False, True)):
            main, check = self.server(False), self.server(final_match)
            main.call.return_value = {"loginId": "fresh", "authUrl": "test-url"}
            main.events = asyncio.Queue()
            main.events.put_nowait({"loginId": "other", "success": True})
            main.events.put_nowait({"loginId": "fresh", "success": success})
            with patch.object(browser, "Server", side_effect=[main, check]) as server, \
                    patch.object(browser, "oauth_url", return_value=True), \
                    patch.object(browser.sys.stdout, "isatty", return_value=False), \
                    patch("builtins.print") as output:
                result = await self.run_private()
                self.assertEqual(result.startswith("OK:CHANGED:"), success and final_match)
                self.assertEqual(server.call_args_list, [call()] + ([call()] if success else []))
                main.call.assert_awaited_once_with("account/login/start", type="chatgpt")
                output.assert_called_once_with('{"safariPrivate": "test-url"}', flush=True)
                self.assertEqual(check.matches.await_count, int(success))

    async def test_bad_link_is_cancelled_before_opening_safari(self):
        self.verified()
        main = self.server(False)
        main.call.return_value = {"loginId": "bad", "authUrl": "https://invalid.test/"}
        with patch.object(browser, "Server", return_value=main), patch("builtins.print") as output:
            result = await self.run_private()
            self.assertFalse(result.startswith("OK:"))
            main.call.assert_awaited_with("account/login/cancel", loginId="bad")
            output.assert_not_called()

    async def test_only_monitor_process_uses_monitor_home(self):
        async def fake_process(*args, **kwargs):
            environment = kwargs["env"]
            self.assertEqual(environment["CODEX_HOME"], str(self.home))
            for name in browser.MONITOR_ENV_KEYS:
                self.assertNotIn(name, environment)
            raise RuntimeError("synthetic stop")
        values = dict.fromkeys(browser.MONITOR_ENV_KEYS, "test")
        values["CODEX_HOME"] = "main"
        with patch.dict(os.environ, values, clear=True), \
                patch.object(browser.asyncio, "create_subprocess_exec", fake_process):
            with self.assertRaisesRegex(RuntimeError, "synthetic stop"):
                async with browser.Server(self.home):
                    self.fail("real server started")
            self.assertEqual(dict(os.environ), values)
