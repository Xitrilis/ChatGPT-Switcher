"""Offline state-machine tests with fake page objects, no browser or network."""
import asyncio
import base64
import pathlib
import sys
import unittest
from unittest.mock import patch
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / 'src'))
import browser

EMAIL = 'fake@example.test'
PASSWORD = 'fake-password-123'
SEED = base64.b32encode(b'12345678901234567890').decode()
AUTH = 'https://auth.openai.com'

class Empty:
    async def count(self): return 0

class Field:
    def __init__(self, page, name): self.page, self.name, self.value = page, name, ''
    async def count(self): return 1
    def nth(self, n): return self
    async def is_visible(self): return True
    async def is_enabled(self): return True
    async def evaluate(self, script, origin): return self.page.same_origin and origin == AUTH
    async def fill(self, value, **kw): self.value = value
    async def press(self, key, **kw):
        assert key == 'Enter'
        self.page.seen.append((self.name, self.value))
        self.page.step = {'email':'password', 'password':'mfa', 'otp':'consent'}[self.name]

class Body:
    def __init__(self,page): self.page=page
    async def inner_text(self,**kw): return self.page.body

class Page:
    def __init__(self,step='email',body='Enter the code from your authenticator app',same_origin=True):
        self.step, self.body, self.same_origin, self.seen = step, body, same_origin, []
    @property
    def url(self): return AUTH + '/' + self.step
    def is_closed(self): return False
    def locator(self, selector):
        if selector == 'body': return Body(self)
        if self.step == 'email' and 'type="email"' in selector: return Field(self,'email')
        if self.step == 'password' and 'type="password"' in selector: return Field(self,'password')
        if self.step in ('mfa','email-code') and 'one-time-code' in selector: return Field(self,'otp')
        return Empty()
    def get_by_text(self, text, exact=True): return Empty()

class Tests(unittest.IsolatedAsyncioTestCase):
    async def test_password_totp_and_consent(self):
        page = Page()
        with patch.object(browser.time,'time',return_value=65):
            await asyncio.wait_for(browser.login(page,dict(email=EMAIL,password=PASSWORD,totp=SEED),'codex'),10)
        self.assertEqual(page.seen,[('email',EMAIL),('password',PASSWORD),('otp',browser.totp(SEED,65))])
        self.assertEqual(page.step,'consent')
    async def test_russian_totp(self):
        page = Page(body="Введите текущий 6-значный код, который отображается для вашей учетной записи в приложении для аутентификации.")
        with patch.object(browser.time,'time',return_value=65):
            await asyncio.wait_for(browser.login(page,dict(email=EMAIL,password=PASSWORD,totp=SEED),'codex'),10)
        self.assertEqual(page.seen,[('email',EMAIL),('password',PASSWORD),('otp',browser.totp(SEED,65))])
        self.assertEqual(page.step,'consent')
    async def test_email_code_not_filled(self):
        page=Page('email-code','Check your email. We sent you a code.')
        await asyncio.wait_for(browser.login(page,dict(email=EMAIL,password=PASSWORD,totp=SEED),'codex'),4)
        self.assertEqual(page.seen,[])
    async def test_cross_origin_not_filled(self):
        page=Page(same_origin=False)
        field=Field(page,'email')
        self.assertFalse(await browser.fill_and_submit(page,field,EMAIL))
        self.assertEqual(field.value,'')
        self.assertEqual(page.seen,[])

if __name__ == '__main__': unittest.main()
