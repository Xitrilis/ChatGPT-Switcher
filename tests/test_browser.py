"""Offline unit tests. No real account or Internet is needed."""
import base64
import pathlib
import sys
import unittest
from urllib.parse import urlencode
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / 'src'))
import browser

class Tests(unittest.TestCase):
    def test_totp(self):
        # RFC 6238 SHA-1 test values, reduced to the last six digits.
        key = base64.b32encode(b'12345678901234567890').decode()
        for stamp, code in [(59,'287082'),(1111111109,'081804'),(1111111111,'050471'),(1234567890,'005924'),(2000000000,'279037'),(20000000000,'353130')]:
            self.assertEqual(browser.totp(key, stamp), code)
        self.assertEqual(browser.totp('otpauth://totp/Test?secret='+key, 59), '287082')
    def test_invalid_key(self):
        for key in ('123456','abc!','otpauth://hotp/Test?secret=ABCD','otpauth://totp/Test?secret=JBSWY3DPEHPK3PXP&digits=8'):
            with self.assertRaises((ValueError,TypeError)):
                browser.totp(key, 59)
    def test_trust(self):
        self.assertTrue(browser.trusted('https://auth.openai.com/log-in', True))
        self.assertTrue(browser.trusted('https://chatgpt.com/'))
        for url in ['https://auth.openai.com.evil.test/','http://auth.openai.com/','https://auth.openai.com:444/','https://auth.openai.com@evil.test/','https://evil@auth.openai.com/','https://chatgpt.com/']:
            self.assertFalse(browser.trusted(url, True))
    def test_oauth(self):
        q = dict(client_id='app_EMoamEEZ73f0CkXaXp7hrann', state='test', code_challenge='test', code_challenge_method='S256', response_type='code', redirect_uri='http://localhost:1455/auth/callback')
        u = 'https://auth.openai.com/oauth/authorize?'
        self.assertTrue(browser.oauth_url(u+urlencode(q)))
        for k,v in [('redirect_uri','https://external.test/auth/callback'),('client_id','other'),('redirect_uri','http://localhost:1455/other'),('code_challenge_method','plain'),('state','')]:
            self.assertFalse(browser.oauth_url(u+urlencode(dict(q,**{k:v}))))
        self.assertFalse(browser.oauth_url(u+urlencode(q)+'&state=duplicate'))

if __name__ == '__main__': unittest.main()
