#!/usr/bin/env python3
"""One visible, isolated browser profile per account. No token export or log of secrets."""
import asyncio
import re
import base64
import hashlib
import hmac
import json
import os
import struct
import sys
import time
from urllib.parse import urlsplit, parse_qs

AUTH_ORIGIN = "https://auth.openai.com"


def emit(message):
    print(json.dumps({"status": message}, ensure_ascii=False), flush=True)


def totp_config(value):
    value = value.strip()
    if value.lower().startswith("otpauth://"):
        url = urlsplit(value)
        if url.netloc.lower() != "totp":
            raise ValueError("not TOTP")
        query = parse_qs(url.query)
        if query.get("algorithm", ["SHA1"])[0].upper() != "SHA1" or query.get("digits", ["6"])[0] != "6" or query.get("period", ["30"])[0] != "30":
            raise ValueError("unsupported TOTP parameters")
        value = query.get("secret", [""])[0]
    seed = "".join(value.split()).upper().rstrip("=")
    if not seed or any(ch not in "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567" for ch in seed):
        raise ValueError("invalid Base32")
    key = base64.b32decode(seed + "=" * ((-len(seed)) % 8))
    if len(key) < 10:
        raise ValueError("seed too short")
    return key


def totp(value, timestamp=None):
    timestamp = time.time() if timestamp is None else timestamp
    key = totp_config(value)
    counter = struct.pack(">Q", int(timestamp) // 30)
    digest = hmac.new(key, counter, hashlib.sha1).digest()
    offset = digest[-1] & 15
    number = struct.unpack(">I", digest[offset:offset+4])[0] & 0x7fffffff
    return f"{number % 1_000_000:06d}"


def trusted(url, auth_only=False):
    try:
        u = urlsplit(url)
        allowed = {"auth.openai.com"} if auth_only else {"auth.openai.com", "chatgpt.com"}
        return u.scheme == "https" and u.hostname in allowed and u.port in (None, 443) and u.username is None and u.password is None
    except (ValueError, TypeError):
        return False


def oauth_url(url):
    if not trusted(url, True):
        return False
    try:
        u = urlsplit(url)
        q = parse_qs(u.query)
        r = urlsplit(q.get("redirect_uri", [""])[0])
        return (u.path == "/oauth/authorize" and q.get("response_type") == ["code"]
                and q.get("client_id") == ["app_EMoamEEZ73f0CkXaXp7hrann"]
                and all(len(q.get(k, [])) == 1 and q[k][0] for k in ("state", "code_challenge"))
                and q.get("code_challenge_method") == ["S256"]
                and r.scheme == "http" and r.hostname in ("localhost", "127.0.0.1", "::1")
                and r.path == "/auth/callback" and r.port is not None
                and r.username is None and r.password is None)
    except (ValueError, TypeError):
        return False


async def unique_visible(page, selector):
    loc = page.locator(selector)
    visible = []
    for i in range(min(await loc.count(), 20)):
        item = loc.nth(i)
        if await item.is_visible() and await item.is_enabled():
            visible.append(item)
    return visible[0] if len(visible) == 1 else None


async def fill_and_submit(page, field, value, auth_only=True):
    # No clipboard, no cross-origin frames, no arbitrary UI keystrokes.
    if not trusted(page.url, auth_only):
        return False
    # The locator must remain in the official top-level page and have a
    # same-origin form action when one is present.
    form_ok = await field.evaluate("""(el, expectedOrigin) => {
      if (window !== window.top || location.origin !== expectedOrigin) return false;
      if (!el.form) return true;
      const dest = new URL(el.form.getAttribute('action') || location.href, location.href);
      return dest.origin === location.origin;
    }""", AUTH_ORIGIN)
    if not form_ok or not trusted(page.url, auth_only):
        return False
    await field.fill(value, timeout=3000)
    if not trusted(page.url, auth_only):
        return False
    # Enter submits the relevant form without selecting a random button.
    await field.press("Enter", timeout=3000)
    return True


async def click_exact(page, names, roles=("button", "link")):
    for name in names:
        for role in roles:
            loc = page.get_by_role(role, name=name, exact=True)
            if await loc.count() == 1 and await loc.is_visible() and await loc.is_enabled() and trusted(page.url):
                await loc.click(timeout=2000)
                return True
    return False


def addresses(text):
    return {s.casefold() for s in re.findall(r"[\w.!#$%&'*+/=?^_{}|~-]+@[\w.-]+\.[\w-]+", text)}


def norm(label):
    return " ".join(label.casefold().replace("’", "'").split()).rstrip(" .!?…")


OTHER = {"продолжить с другим аккаунтом", "продолжить с другой учетной записью",
         "продолжить с другой учётной записью", "использовать другой аккаунт",
         "другой аккаунт", "войти в другой аккаунт", "войти с другой учетной записью",
         "войти с другим аккаунтом", "сменить аккаунт", "сменить учетную запись",
         "use another account", "continue with another account", "log in with another account",
         "use a different account", "continue with a different account", "switch account", "switch accounts"}
YES = {"да, это мой аккаунт", "да, это я", "да, это моя учетная запись", "да, это моя учётная запись",
       "yes, this is my account", "yes, that's me", "yes, it's me", "yes, this is me"}
NEXT = {"продолжить", "continue", "войти", "log in", "sign in"}


def decide(body, labels, target, consent=False):
    target = target.strip().casefold()
    if not target or addresses(target) != {target}: return
    shown = addresses(body)
    buttons = list(map(norm, labels))
    def one(names):
        ids = [i for i, t in enumerate(buttons) if t in names]
        return ids[0] if len(ids) == 1 else None
    other = one(OTHER)
    yes = one(YES)
    if not consent and (other is not None or yes is not None):
        rows = [i for i,t in enumerate(buttons) if addresses(t)=={target} and
                (t==target or t.startswith(("продолжить как ", "continue as ", "войти как ", "войти с помощью ")))]
        if len(rows)==1: return ("match", rows[0])
    if not shown: return
    if target not in shown and other is not None: return ("other", other)
    if shown != {target}: return
    if yes is not None: return ("match", yes)
    if other is not None or (consent and "codex" in body.casefold()):
        nxt=one(NEXT)
        if nxt is not None: return ("match", nxt)


async def choose(page,email,consent):
    if not trusted(page.url,True) or not hasattr(page,"evaluate"): return
    # Compare visible identity and action again in the very same document
    # before dispatch. No selector is carried over to a replacement page.
    script = """expected => {
      if (window !== top || location.origin !== 'https://auth.openai.com' || !document.body) return null;
      const visible = el => el.getClientRects().length && getComputedStyle(el).visibility === 'visible' &&
        !el.disabled && el.getAttribute('aria-disabled') !== 'true';
      if ([...document.querySelectorAll('input[type=password],input[autocomplete=one-time-code],select,[role=combobox],[role=radio],input[type=radio]')].some(visible)) return null;
      const els=[...document.querySelectorAll('button,a,[role=button],input[type=submit]')].filter(visible);
      const data={body:document.body.innerText,labels:els.map(el=>(el.innerText||el.value||el.getAttribute('aria-label')||'').trim())};
      if (!expected) return data;
      if (JSON.stringify(data)!==JSON.stringify(expected.data)) return false;
      const el=els[expected.idx];
      if (!el || (el.href && new URL(el.href,location.href).origin!==location.origin)) return false;
      if (el.form && (new URL(el.form.action || location.href).origin!==location.origin ||
         new URL(el.getAttribute('formaction')||location.href,location.href).origin!==location.origin)) return false;
      el.click(); return true;
    }"""
    data=await page.evaluate(script, None)
    if not data: return
    decision=decide(data["body"],data["labels"],email,consent)
    if decision and await page.evaluate(script,dict(data=data,idx=decision[1])):
        return decision[0]


async def login(page, credentials, mode):
    from playwright.async_api import Error as PlaywrightError
    # Each step is submitted at most once. Errors, MFA enrollment, SMS/email
    # codes, CAPTCHAs, unknown forms and consent remain in the visible browser.
    sent = set()
    choices=set()
    noticed=set()
    attempted = set()
    start = time.monotonic()
    email = credentials.get("email", "")
    password = credentials.get("password", "")
    secret = credentials.get("totp", "")
    while time.monotonic() - start < (270 if mode == "codex" else 100) and not page.is_closed():
        try:
            url = page.url
            if not trusted(url):
                if mode == "codex" and urlsplit(url).hostname in ("localhost", "127.0.0.1", "::1"):
                    emit("Браузер вернулся в локальный callback. Проверьте активный аккаунт в Codex.")
                    return
                if url not in ("about:blank", ""):
                    emit("Открыта другая страница. Автоввод остановлен; продолжите вручную.")
                    return
            elif urlsplit(url).hostname == "chatgpt.com":
                if "web-login" not in sent:
                    if await click_exact(page, ["Log in", "Sign in", "Войти"]):
                        sent.add("web-login")
                        await asyncio.sleep(0.7)
                        continue
                if "web-login" in sent and time.monotonic() - start > 20:
                    emit("Проверьте выбранный аккаунт в браузере.")
                    return
                if "web-login" not in sent and time.monotonic() - start > 8:
                    emit("Профиль браузера открыт. Проверьте активный аккаунт.")
                    return
            else:
                path = urlsplit(url).path.lower()
                if mode == "codex" and hasattr(page, "title") and (await page.title()).lower().startswith(("один момент", "just a moment")):
                    if "security" not in sent:
                        emit("Пройдите проверку безопасности в открытом браузере. Вход продолжится после проверки.")
                        sent.add("security")
                    await asyncio.sleep(1)
                    continue
                if any(term in path for term in ("enroll", "add_phone", "add-phone", "captcha", "challenge-platform")):
                    emit("Требуется дополнительное подтверждение. Продолжите вручную.")
                    return
                if any(term in path for term in ("signup","sign-up","register","reset","change-password","create-account")):
                    emit("Открыта регистрация или сброс пароля. Вход приостановлен.")
                    return
                consent = "consent" in path
                body = await page.locator("body").inner_text(timeout=2000)
                if mode=="codex" and device_block(body):
                    emit("DEVICE_LIMIT")
                    return "DEVICE_LIMIT"
                shown = addresses(body)
                if mode=="codex" and path not in choices and "select-workspace" not in path:
                    action=await choose(page,email,consent)
                    if action:
                        choices.add(path)
                        if action=="other":
                            emit("Предложен другой адрес. Открываю вход для выбранного номера.")
                        else:
                            sent.add("email")
                            emit("Адрес совпал. Продолжаю вход.")
                        await asyncio.sleep(.8)
                        continue
                if consent and not hasattr(page,"evaluate"): return
                if consent or "select-workspace" in path or any(x in path for x in ("choose-account","select-account","account-picker")):
                    if path not in noticed:
                        emit("Ожидаю выбора рабочего пространства или подтверждения аккаунта на странице OpenAI.")
                        noticed.add(path)
                    await asyncio.sleep(.5)
                    continue
                if shown and shown!={email.strip().casefold()} and ("password" in path or "mfa" in path):
                    emit("Адрес отличается от выбранного. Ввод остановлен.")
                    return
                pw = await unique_visible(page, 'input[type="password"]')
                if pw is not None and password and "password" not in attempted:
                    # Do not use a password on an account-creation/reset screen.
                    if any(s in path for s in ("signup", "sign-up", "register", "reset", "change-password", "create-account")):
                        emit("Это не обычный вход. Автоввод остановлен.")
                        return
                    if shown and shown!={email.strip().casefold()}:
                        emit("Другой адрес в форме пароля. Ввод остановлен.")
                        return
                    if "email" not in sent:
                        # A remembered account may already be selected; verify
                        # that the intended email is actually shown on this step.
                        email_text = page.get_by_text(email, exact=True)
                        if await email_text.count() != 1 or not await email_text.is_visible():
                            emit("Проверьте, для какого аккаунта запрашивается пароль. Продолжите вручную.")
                            return
                    attempted.add("password")
                    if await fill_and_submit(page, pw, password):
                        sent.add("password")
                        emit("Пароль отправлен в официальной форме.")
                        await asyncio.sleep(0.8)
                        continue
                mail = await unique_visible(page, 'input[type="email"], input[autocomplete="username"], input[name="email"]')
                if mail is not None and email and "email" not in attempted and "password" not in attempted:
                    attempted.add("email")
                    if await fill_and_submit(page, mail, email):
                        sent.add("email")
                        emit("Email введён.")
                        await asyncio.sleep(0.8)
                        continue
                otp = await unique_visible(page, 'input[autocomplete="one-time-code"], input[name="code"], input[name="otp"], input[inputmode="numeric"][maxlength="6"]')
                if otp is not None and not secret and "missing" not in noticed:
                    emit("OpenAI запросил код. Для выбранного профиля не задан ключ приложения-аутентификатора.")
                    noticed.add("missing")
                if otp is not None and secret and "otp" not in attempted:
                    # Email/SMS OTPs are not TOTP. Only a visibly labelled
                    # authenticator-app step is eligible for automation.
                    text = (await page.locator("body").inner_text(timeout=2000)).lower()
                    good = any(x in text for x in ("authenticator app", "authentication app", "verification app", "приложения-аутентификатора", "приложении-аутентификаторе", "аутентификатор", "приложении для аутентификации", "проверьте приложение для аутентификации"))
                    other = any(x in text for x in ("code sent to", "sent you a code", "text message", "check your email", "email code", "код из sms", "код из письма", "проверьте почту", "отправили код", "код из смс"))
                    if not good or other:
                        emit("Тип проверочного кода не распознан как TOTP. Введите его вручную.")
                        return
                    if (shown and shown!={email.strip().casefold()}) or ("password" not in sent and "email" not in sent):
                        emit("Подтвердите выбранный аккаунт и 2FA вручную.")
                        return
                    if 30 - (time.time() % 30) < 5:
                        await asyncio.sleep(30 - (time.time() % 30) + 0.3)
                    try:
                        code = totp(secret)
                    except ValueError:
                        emit("Ключ TOTP недействителен. Продолжите вручную.")
                        return
                    attempted.add("otp")
                    if await fill_and_submit(page, otp, code):
                        sent.add("otp")
                        emit("Одноразовый код отправлен.")
                        await asyncio.sleep(0.8)
                        continue
                if hasattr(page,"evaluate") and path not in noticed and time.monotonic()-start>9:
                    if await page.locator('[role="alert"]:visible').count():
                        emit("Страница входа сообщает об ошибке. Проверьте выбранный профиль.")
                    elif pw is not None:
                        emit("OpenAI пока не принял пароль. Повторно его не отправляю.")
                    elif "mfa" in path or "verification" in path:
                        emit("Ожидаю дополнительную проверку OpenAI.")
                    else:
                        emit("Ожидаю следующую форму OpenAI.")
                    noticed.add(path)
        except PlaywrightError:
            # Navigations can replace a locator; never log exception details.
            pass
        except Exception:
            emit("Автоввод остановлен. Продолжите вручную.")
            return
        await asyncio.sleep(0.6)
    emit("Автоввод завершён или истекло время ожидания. Проверьте окно браузера.")


CLI = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
YANDEX = "/Applications/Yandex.app/Contents/MacOS/Yandex"

MONITOR_ENV_KEYS = ("OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN", "CHATGPT_ACCOUNT_ID")

class Server:
    def __init__(self, home=None):
        self.home = home

    async def __aenter__(self):
        env = None
        if self.home is not None:
            # Never redirect the main login or its final check to the monitor.
            env = {k:v for k,v in os.environ.items() if k not in MONITOR_ENV_KEYS}
            env["CODEX_HOME"] = str(self.home.absolute())
        self.p = await asyncio.create_subprocess_exec(CLI, "app-server", "--listen", "stdio://",
            stdin=-1, stdout=-1, stderr=-3, limit=2**20, cwd=os.path.expanduser("~"), env=env)
        self.seq = 0
        self.events = asyncio.Queue()
        self.pending = {}
        self.task = asyncio.create_task(self.listen())
        return self

    async def listen(self):
        try:
            async for line in self.p.stdout:
                msg = json.loads(line)
                f = self.pending.get(msg.get("id"))
                if f and not f.done():
                    if "result" in msg: f.set_result(msg["result"])
                    else: f.set_exception(RuntimeError())
                elif msg.get("method") == "account/login/completed":
                    self.events.put_nowait(msg["params"])
        finally:
            for f in self.pending.values():
                if not f.done(): f.set_exception(RuntimeError())
            self.events.put_nowait(None)

    async def call(self, method, **params):
        self.seq += 1
        key = self.seq
        fut = self.pending[key] = asyncio.get_running_loop().create_future()
        try:
            self.p.stdin.write(json.dumps(dict(id=key, method=method, params=params)).encode()+b"\n")
            await self.p.stdin.drain()
            return await asyncio.wait_for(fut, 12)
        finally:
            self.pending.pop(key, None)

    async def init(self):
        await self.call("initialize", clientInfo=dict(name="switcher",version="0.3.12"))
        self.p.stdin.write(b'{"method":"initialized"}\n')

    async def matches(self, email):
        a = (await self.call("account/read", refreshToken=False)).get("account") or {}
        return bool(email) and (a.get("email") or "").casefold() == email.casefold()

    async def __aexit__(self, *args):
        self.p.stdin.close()
        if self.p.returncode is None:
            try: self.p.terminate()
            except ProcessLookupError: pass
        try: await asyncio.wait_for(self.p.wait(), 3)
        except asyncio.TimeoutError:
            self.p.kill()
            await self.p.wait()
        self.task.cancel()
        await asyncio.gather(self.task, return_exceptions=True)

def browser_spec(name):
    if name=="yandex":
        return "Яндекс", {"executable_path":YANDEX}
    if name=="chrome":
        return "Google Chrome", {"channel":"chrome"}
    if name=="testing":
        return "Chrome for Testing", {}
    raise ValueError("Unsupported browser")

def device_block(text):
    text=text.casefold().replace("ё","е")
    return ("достигнут лимит платных учетных записей" in text or
            "лимит учетных записей с платной подпиской" in text or
            "device limit reached" in text or
            ("paid account" in text and "limit" in text and "this device" in text))

async def switch(pw, profile, creds, safari=False, browser="yandex"):
    email = creds["email"].strip()
    if not email: return "Проверьте email в настройках."
    if browser == "safariPrivate":
        if not safari or not private_profile_matches(profile, email):
            return "Проверьте соответствие аккаунта выбранному профилю."
    async with Server() as api:
        await api.init()
        if await api.matches(email):
            return "OK:В Codex уже сохранён этот email. Если окно показывает другой аккаунт, перезапустите ChatGPT."
        ctx = page = request = job = None
        try:
            if not safari:
                name,opts=browser_spec(browser)
                emit(f"Открываю {name} для входа в Codex…")
                ctx = await pw.chromium.launch_persistent_context(profile+"-"+browser, **opts,
                        headless=False, no_viewport=True, chromium_sandbox=True, timeout=18000)
                page = await ctx.new_page()
            request = await api.call("account/login/start",type="chatgpt")
            if not oauth_url(request["authUrl"]): return "Codex вернул неизвестный формат ссылки."
            if safari:
                # Private IPC to the parent app. Never send this URL to a terminal.
                if sys.stdout.isatty(): return "Запустите вход из Switcher."
                route = browser if browser in ("nativeYandex", "safariPrivate") else "safari"
                print(json.dumps({route:request["authUrl"]}),flush=True)
            else:
                emit("Ожидаю вход в браузере…")
                async def visit():
                    try: await page.goto(request["authUrl"],wait_until="domcontentloaded",timeout=30000)
                    except Exception: pass
                    return await login(page,creds,"codex")
                job = asyncio.create_task(visit())
            while True:
                try: event = await asyncio.wait_for(api.events.get(), 1)
                except asyncio.TimeoutError:
                    if job and job.done() and job.result()=="DEVICE_LIMIT":
                        return "Вход не выполнен."
                    if page is not None and page.is_closed(): return "Окно закрыто. Вход не подтверждён."
                    continue
                if event is None: return "Codex закрыл соединение."
                if event.get("loginId") != request["loginId"]: continue
                request = None
                if not event.get("success"): return "Codex отклонил вход. Запустите его заново."
                async with Server() as check:
                    await check.init()
                    if await check.matches(email):
                        return "OK:CHANGED:Email в сохранённой сессии Codex совпал."
                    return "Внимание! Сохранённый email отличается. Проверьте аккаунт в ChatGPT."
        finally:
            if job:
                job.cancel()
                await asyncio.gather(job, return_exceptions=True)
            if request:
                try: await api.call("account/login/cancel", loginId=request["loginId"])
                except Exception: pass
            if ctx is not None:
                try: await ctx.close()
                except Exception: pass

async def run_switch(pw, reader, profile, creds, safari=False,browser="yandex"):
    task = asyncio.create_task(switch(pw,profile,creds,safari,browser))
    cancel = asyncio.create_task(reader.readline())
    try:
        done,_ = await asyncio.wait([task,cancel],timeout=270,return_when=asyncio.FIRST_COMPLETED)
        if task in done: return task.result()
        return "Запрос отменён." if cancel in done else "Время входа истекло."
    except Exception:
        if safari: return "Сбой запроса Codex. Проверьте установку ChatGPT и повторите вход."
        return "Не удалось выполнить вход. Проверьте установку выбранного браузера и закройте отдельное окно входа."
    finally:
        task.cancel()
        cancel.cancel()
        await asyncio.gather(task,cancel,return_exceptions=True)


def monitor_path(profile):
    from pathlib import Path
    p = Path(profile)
    # Match the canonical positive Swift Int used by Slot. №1 is always excluded.
    if (p.parent.name != "profiles" or not re.fullmatch(r"[1-9][0-9]{0,18}", p.name)
            or not 2 <= int(p.name) <= sys.maxsize):
        raise ValueError("slot")
    base=p.parent.parent / "Limits"
    h=base/p.name
    if base.is_symlink() or h.is_symlink(): raise ValueError("path")
    return h

def monitor_home(profile):
    h=monitor_path(profile)
    h.mkdir(mode=0o700, parents=True,exist_ok=True)
    os.environ["CODEX_HOME"]=str(h.absolute())
    for k in MONITOR_ENV_KEYS:
        os.environ.pop(k,None)
    return h

def private_profile_matches(profile, email):
    """A new slot needs no monitor. Keep the identity binding if it already exists."""
    try:
        tag = monitor_path(profile) / "verified.sha256"
        if tag.is_symlink():
            return False
        if not tag.exists():
            return True
        if not tag.is_file() or tag.stat().st_size != 64:
            return False
        expected = hashlib.sha256(email.strip().casefold().encode()).hexdigest()
        return hmac.compare_digest(tag.read_bytes(), expected.encode("ascii"))
    except (OSError, TypeError, ValueError):
        return False

def snapshot(response):
    bucket=(response.get("rateLimitsByLimitId") or {}).get("codex") or response.get("rateLimits") or {}
    windows=[]
    for k in ("primary","secondary"):
        w=bucket.get(k) or {}
        used=w.get("usedPercent")
        if type(used) not in (float,int) or not 0<=used<=100: continue
        windows.append(dict(left=int(100-used),minutes=w.get("windowDurationMins"),reset=w.get("resetsAt")))
    if not windows: return "empty"
    return "data:"+json.dumps(dict(at=int(time.time()),windows=windows),separators=(",",":"))

async def authorize(profile,reader,cmd):
    choice=cmd.get("browser","safari" if cmd["mode"] in ("link","safari") else "yandex")
    if choice=="safariPrivate" and cmd["mode"] not in ("codex", "link"):
        return "Частное окно доступно в режиме Codex."
    if choice in ("nativeYandex", "safariPrivate"):
        return await run_switch(None,reader,profile,cmd["credentials"],True,choice)
    if choice=="safari":
        return await run_switch(None,reader,profile,cmd["credentials"],True)
    browser_spec(choice)
    from playwright.async_api import async_playwright
    async with async_playwright() as pw:
        return await run_switch(pw,reader,profile,cmd["credentials"],False,choice)

async def limits(profile,reader,cmd):
    home=monitor_home(profile)
    tag=home/"verified.sha256"
    if cmd["mode"]=="link":
        c=cmd["credentials"]
        result=await authorize(profile,reader,cmd)
        if not result.startswith("OK:"): return "login:"+result
        tag.write_text(hashlib.sha256(c["email"].strip().casefold().encode()).hexdigest())
    if not tag.is_file():return "unlinked"
    async with Server() as api:
        await api.init()
        a=(await api.call("account/read",refreshToken=False)).get("account") or {}
        email=(a.get("email") or "").strip().casefold()
        if not email: return "login"
        if hashlib.sha256(email.encode()).hexdigest()!=tag.read_text(): return "wrong"
        return snapshot(await api.call("account/rateLimits/read",excludeResetCreditDetails=True))


async def main(profile):
    # The app sends JSON over a private stdin pipe. No listening TCP port.
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    os.umask(0o077)
    first = await reader.readline()
    if not first: return
    command = json.loads(first)
    if command["mode"] in ("link","poll"):
        try: result=await limits(profile,reader,command)
        except Exception: result="offline"
        emit("END:"+result)
        return
    if command["mode"] in ("safari","codex"):
        try: result=await authorize(profile,reader,command)
        except Exception: result="Выбранный браузер недоступен."
        emit("END:"+result)
        return
    from playwright.async_api import async_playwright
    os.makedirs(profile, mode=0o700, exist_ok=True)
    async with async_playwright() as pw:
        del command
        try:
            context = await pw.chromium.launch_persistent_context(
                profile, headless=False, no_viewport=True,
                chromium_sandbox=True, accept_downloads=True,
                args=["--no-first-run"],
            )
        except Exception:
            emit("Не удалось запустить изолированный браузер. Закройте старое окно профиля и попробуйте снова.")
            return
        closed = asyncio.Event()
        context.on("close", lambda: closed.set())
        job = None
        try:
            while not closed.is_set():
                read = asyncio.create_task(asyncio.sleep(0, result=first) if first else reader.readline())
                first = None
                wait = asyncio.create_task(closed.wait())
                done, pending = await asyncio.wait((read, wait), return_when=asyncio.FIRST_COMPLETED)
                for t in pending:
                    t.cancel()
                if wait in done or not read.result():
                    break
                try:
                    cmd = json.loads(read.result())
                    mode, url = cmd["mode"], cmd["url"]
                    if not ((mode == "web" and url == "https://chatgpt.com/")):
                        emit("Неизвестная или недопустимая ссылка входа.")
                        continue
                    if job and not job.done():
                        job.cancel()
                        await asyncio.gather(job, return_exceptions=True)
                    page = next((p for p in context.pages if p.url == "about:blank"), None) or await context.new_page()
                    await page.bring_to_front()
                    try:
                        await page.goto(url, wait_until="domcontentloaded", timeout=30000)
                    except Exception:
                        # A localhost callback or a security challenge can
                        # interrupt navigation. Keep the visible page open.
                        pass
                    job = asyncio.create_task(login(page, cmd["credentials"], mode))
                    del cmd
                except Exception:
                    emit("Не удалось открыть выбранный профиль. Продолжите вручную.")
        finally:
            if job:
                job.cancel()
                await asyncio.gather(job, return_exceptions=True)
            if not closed.is_set():
                await context.close()


if __name__ == "__main__":
    try:
        asyncio.run(main(sys.argv[1]))
    except Exception:
        emit("Ошибка запуска браузера. Проверьте установку приложения.")
        sys.exit(1)
