"""Gọi điện - Nhắn tin con agent for Windows.

Two processes, one file:
  kids_talk_win.py service   SYSTEM (scheduled task at startup): syncs with the relay, keeps the local state,
                      makes the Vietnamese speech (Piper), serves the child's page on http://127.0.0.1:8765
                      and hands work to the helper.
  kids_talk_win.py helper    the child's own session (scheduled task at his logon, pythonw): popups, sound,
                      Edge windows for calls, which app is in front, screenshots. It long-polls the service.
If the child kills the helper, the service starts it again (schtasks /run).
"""
import base64
import ctypes
import ctypes.wintypes as W
import datetime as dt
import hashlib
import http.server
import json
import mimetypes
import math
import os
import queue
import random
import re
import secrets
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
import wave

VERSION = 'w8'
APP = os.path.dirname(os.path.abspath(__file__))
DATA = os.environ.get('KT_DATA', r'C:\ProgramData\KidsTalk')
AUDIO = os.path.join(DATA, 'audio')          # readable by the child (helper plays these)
SHOTS = os.path.join(DATA, 'shots')          # writable by the child (helper saves screenshots)
try:   # the helper (child) cannot read agent.json: it holds the relay token
    CONF = json.load(open(os.path.join(DATA, 'agent.json'), encoding='utf-8-sig'))
except OSError:
    CONF = {}
URL = CONF.get('url', '').rstrip('/')
TOKEN = CONF.get('token', '')
KID = CONF.get('kid_user', '')   # the child's local Windows account (required, set by install.ps1)
PORT = int(CONF.get('port', 8765))
VOICE = CONF.get('voice', os.path.join(DATA, 'voices', 'vi_VN-vais1000-medium.onnx'))
EDGE = CONF.get('edge', r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe')
HELPER_TASK = 'KidsTalk Helper'
SYNC_EVERY = 1800   # safety sync: changes arrive at once (WebSocket / long-poll); a parent looking asks for a fresh status
WAIT_S = 55         # the relay holds the long-poll up to 55 s
SAMPLE_EVERY = 10
IDLE_AWAY = 120
RING_MAX = 58
PARENT = {'bo': 'Bố', 'me': 'Mẹ'}
PARENTS_SQL = "('bo','me')"
CALL_GAIN = float(CONF.get('call_gain', 1.5))
VOLUME = float(CONF.get('volume', 0.85))   # speakers are raised to at least this while we talk
LISTEN_WAIT = float(CONF.get('listen_wait', 10))      # s to start talking, else nothing is sent
LISTEN_SILENCE = float(CONF.get('listen_silence', 2))  # s of silence that ends the answer
LISTEN_MAX = float(CONF.get('listen_max', 60))
MIC_GAIN = float(CONF.get('mic_gain', 2.0))
SPEECH_P = float(CONF.get('speech_p', 0.7))
REPEAT_GAP = 10
REPEAT_MAX = 3600
VAD_MODEL = os.path.join(DATA, 'voices', 'silero_vad.onnx')
BASE = f'http://127.0.0.1:{PORT}'

# ---------------------------------------------------------------- end-to-end encryption
# One family key (AES-256-GCM, 32 bytes, base64url in the config as "key") is shared by the parents'
# phones and the children's computers. It never goes to the relay: the relay stores only "e1:…" text and
# "KT1…" blobs. With a key set, content a parent "sent" in plaintext is refused (only the relay could
# have written it). Same format as worker/public/crypto.js.
FKEY = CONF.get('key') or ''
E2E_AAD = b'kids-talk/1'
E2E_MAGIC = b'KT1'
_AES = None
if FKEY:
    import base64 as _b64
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM   # pip install cryptography
    _AES = AESGCM(_b64.urlsafe_b64decode(FKEY + '=' * (-len(FKEY) % 4)))
    assert len(_b64.urlsafe_b64decode(FKEY + '=' * (-len(FKEY) % 4))) == 32, 'family key must be 32 bytes'


def is_enc(s):
    return isinstance(s, str) and s.startswith('e1:')


def enc_text(s):
    if not _AES or not s:
        return s
    iv = os.urandom(12)
    return 'e1:' + _b64.urlsafe_b64encode(iv + _AES.encrypt(iv, s.encode(), E2E_AAD)).rstrip(b'=').decode()


def dec_text(s):
    """Plain text of an "e1:" string; None when it cannot be read (no key, wrong key, tampered)."""
    if not is_enc(s):
        return s
    if not _AES:
        return None
    try:
        b = _b64.urlsafe_b64decode(s[3:] + '=' * (-len(s[3:]) % 4))
        return _AES.decrypt(b[:12], b[12:], E2E_AAD).decode()
    except Exception:  # noqa: BLE001
        return None


def open_text(s, from_parent=True):
    """Decrypt; with a family key, plaintext that claims to come from a parent is refused (None)."""
    if is_enc(s):
        return dec_text(s)
    if _AES and from_parent and s:
        return None
    return s


def enc_blob(b):
    if not _AES or not b:
        return b
    iv = os.urandom(12)
    return E2E_MAGIC + iv + _AES.encrypt(iv, b, E2E_AAD)


def dec_blob(b, from_parent=True):
    """Plain bytes of a "KT1" blob; None if unreadable, or plaintext from a parent while a key is set."""
    if not b or b[:3] != E2E_MAGIC:
        return None if (_AES and from_parent) else b
    if not _AES:
        return None
    try:
        return _AES.decrypt(b[3:15], b[15:], E2E_AAD)
    except Exception:  # noqa: BLE001
        return None


def seal_op(op):
    op = dict(op)
    if op.get('op') == 'msg' and op.get('text'):
        op['text'] = enc_text(op['text'])
    elif op.get('op') == 'task_add' and op.get('title'):
        op['title'] = enc_text(op['title'])
    return op


def seal_status(st):
    """Everything but the agent version and the lock state goes inside the encrypted "e" field."""
    if not _AES:
        return st
    plain = {k: st[k] for k in ('agent', 'lock') if k in st}
    plain['e'] = enc_text(json.dumps({k: v for k, v in st.items() if k not in plain}))
    return plain


UNSEALED = '🔓 Tin không mã hoá hoặc không đọc được: đã bỏ qua'


def open_message(m):
    m = dict(m)
    parent = m.get('sender') in ('bo', 'me')
    body = open_text(m.get('body') or '', parent)
    if body is None:
        m.update(body=UNSEALED, speak=0, repeat_play=0, audio=None, file=None)
    else:
        m['body'] = body
    if m.get('file'):
        name = open_text(m.get('file_name') or '', parent)
        if name is None:
            m.update(body=UNSEALED, speak=0, file=None)
        else:
            m['file_name'] = safe_name(name)
    return m


def safe_name(name):
    """A file name to show and to save under: no folders, no control or reserved characters."""
    name = re.sub(r'[\x00-\x1f/\\:*?"<>|]', '_', str(name or '')).strip().lstrip('.')[:120]
    return name or 'tep'


def open_task(t):
    t = dict(t)
    title = open_text(t.get('title') or '', t.get('created_by') != 'con')
    t['title'] = '🔓 (việc không mã hoá)' if title is None else title
    return t


def open_lock(L):
    L = dict(L or {})
    if L.get('msg'):
        L['msg'] = open_text(L['msg']) or ''
    return L


def open_call(j):
    """SDP from the relay: decrypt; a plaintext offer/answer is refused while a key is set (no MITM)."""
    if isinstance(j, dict):
        j = dict(j)
        for k in ('offer', 'answer'):
            if j.get(k):
                j[k] = open_text(j[k])
    return j



def log(*a):
    line = time.strftime('%Y-%m-%d %H:%M:%S ') + ' '.join(str(x) for x in a)
    try:
        print(line, flush=True)
    except Exception:  # noqa: BLE001  (pythonw has no console)
        pass
    try:
        d = os.path.join(os.environ.get('LOCALAPPDATA', DATA), 'KidsTalk') if MODE == 'helper' else os.path.join(DATA, 'logs')
        with open(os.path.join(d, f'{MODE}.log'), 'a', encoding='utf-8') as f:
            f.write(line + '\n')
    except OSError:
        pass


def now_ms():
    return int(time.time() * 1000)


MODE = sys.argv[1] if len(sys.argv) > 1 else 'service'


# ==================================================================================== SERVICE
# ------------------------------------------------------------ speakers + media (Windows Core Audio, media keys API)
def _endpoint():
    """The default speakers' volume control (pycaw). Works from the child's session and from SYSTEM."""
    import comtypes
    from pycaw.pycaw import AudioUtilities, IAudioEndpointVolume
    try:
        comtypes.CoInitialize()
    except OSError:
        pass
    d = AudioUtilities.GetSpeakers()
    ev = getattr(d, 'EndpointVolume', None)
    if ev is not None:
        return ev
    return ctypes.cast(d.Activate(IAudioEndpointVolume._iid_, comtypes.CLSCTX_ALL, None), ctypes.POINTER(IAudioEndpointVolume))


def loud():
    """Unmute and raise the speakers to VOLUME at least. Returns what to put back (or None)."""
    try:
        ev = _endpoint()
        saved = (float(ev.GetMasterVolumeLevelScalar()), int(ev.GetMute()))
        ev.SetMute(0, None)
        if saved[0] < VOLUME:
            ev.SetMasterVolumeLevelScalar(VOLUME, None)
        return saved
    except Exception as e:  # noqa: BLE001
        log('volume failed', repr(e))
        return None


def unloud(saved):
    if not saved:
        return
    try:
        ev = _endpoint()
        ev.SetMasterVolumeLevelScalar(saved[0], None)
        ev.SetMute(saved[1], None)
    except Exception as e:  # noqa: BLE001
        log('volume restore failed', repr(e))


def _media(fn):
    import asyncio
    from winrt.windows.media.control import GlobalSystemMediaTransportControlsSessionManager as M

    async def go():
        return await fn(await M.request_async())
    return asyncio.run(go())


def media_pause():
    """Pause every player that is playing (YouTube in Edge/Chrome, Spotify…). Returns the apps to resume."""
    async def f(m):
        out = []
        for x in m.get_sessions():
            if int(x.get_playback_info().playback_status) == 4 and await x.try_pause_async():   # 4 = Playing
                out.append(x.source_app_user_model_id)
        return out
    try:
        r = _media(f) or []
        if r:
            log('paused', r)
        return r
    except Exception as e:  # noqa: BLE001
        log('media pause failed', repr(e))
        return []


def media_resume(apps):
    if not apps:
        return

    async def f(m):
        for x in m.get_sessions():
            if x.source_app_user_model_id in apps and int(x.get_playback_info().playback_status) == 5:   # 5 = Paused
                await x.try_play_async()
    try:
        _media(f)
    except Exception as e:  # noqa: BLE001
        log('media resume failed', repr(e))


class Hold:
    """While anyone holds it, the speakers are loud and the child's media is paused. The last release puts
    things back after `linger` s, so a repeated message or play-then-listen does not toggle the music."""

    def __init__(self, pause=True, linger=12):
        self.n, self.saved, self.apps, self.pause, self.linger = 0, None, [], pause, linger
        self.mx, self.gen = threading.Lock(), 0

    def hold(self):
        with self.mx:
            self.n += 1
            self.gen += 1
            if self.n == 1 and self.saved is None and not self.apps:
                self.apps = media_pause() if self.pause else []
                self.saved = loud()

    def release(self, now=False):
        with self.mx:
            self.n = max(0, self.n - 1)
            gen = self.gen

        def back():
            with self.mx:
                if self.n or self.gen != gen:
                    return
                saved, apps, self.saved, self.apps = self.saved, self.apps, None, []
            unloud(saved)
            media_resume(apps)
        if now:
            back()
        else:
            threading.Timer(self.linger, back).start()


def console_spawn(argv):
    """CreateProcessAsUser with our SYSTEM token moved to the console session. Returns the process handle."""
    k32, adv = ctypes.windll.kernel32, ctypes.windll.advapi32
    k32.GetCurrentProcess.restype = W.HANDLE
    tok, dup = W.HANDLE(), W.HANDLE()
    if not adv.OpenProcessToken(W.HANDLE(k32.GetCurrentProcess()), 0xF01FF, ctypes.byref(tok)):   # TOKEN_ALL_ACCESS
        raise ctypes.WinError()
    try:
        if not adv.DuplicateTokenEx(tok, 0x02000000, None, 2, 1, ctypes.byref(dup)):   # MAXIMUM_ALLOWED, impersonation, primary
            raise ctypes.WinError()
    finally:
        k32.CloseHandle(tok)
    try:
        sid = W.DWORD(k32.WTSGetActiveConsoleSessionId())
        if not adv.SetTokenInformation(dup, 12, ctypes.byref(sid), 4):   # TokenSessionId (needs SeTcbPrivilege)
            raise ctypes.WinError()

        class SI(ctypes.Structure):
            _fields_ = [('cb', W.DWORD), ('lpReserved', W.LPWSTR), ('lpDesktop', W.LPWSTR), ('lpTitle', W.LPWSTR),
                        ('dwX', W.DWORD), ('dwY', W.DWORD), ('dwXSize', W.DWORD), ('dwYSize', W.DWORD),
                        ('dwXCountChars', W.DWORD), ('dwYCountChars', W.DWORD), ('dwFillAttribute', W.DWORD),
                        ('dwFlags', W.DWORD), ('wShowWindow', W.WORD), ('cbReserved2', W.WORD),
                        ('lpReserved2', ctypes.c_void_p), ('hStdInput', W.HANDLE), ('hStdOutput', W.HANDLE),
                        ('hStdError', W.HANDLE)]

        class PI(ctypes.Structure):
            _fields_ = [('hProcess', W.HANDLE), ('hThread', W.HANDLE), ('dwProcessId', W.DWORD), ('dwThreadId', W.DWORD)]
        si, pi = SI(), PI()
        si.cb = ctypes.sizeof(SI)
        si.lpDesktop = 'winsta0\\winlogon'
        cmd = ctypes.create_unicode_buffer(subprocess.list2cmdline(argv))
        if not adv.CreateProcessAsUserW(dup, None, cmd, None, None, False, 0x08000000, None, APP,   # CREATE_NO_WINDOW
                                        ctypes.byref(si), ctypes.byref(pi)):
            raise ctypes.WinError()
        k32.CloseHandle(pi.hThread)
        return pi.hProcess
    finally:
        k32.CloseHandle(dup)


def play_main(paths):
    """`kids_talk_win.py play a.wav b.wav`: started in the console session by the service (login screen)."""
    import winsound
    saved = loud()
    try:
        for p in paths:
            winsound.PlaySound(p, winsound.SND_FILENAME)
    finally:
        unloud(saved)


# ---------------------------------------------------------------- relay wake-ups: WebSocket, long-poll fallback
class Waiter:
    """Calls on_ver(ver) when the relay's version for us moves (then the caller syncs).

    WebSocket first (GET <base>/ws: one quiet connection, the relay pushes at once). Long-poll (<base>/wait)
    by itself where WebSocket does not work: the relay answers 404 (no WebSocket there), the network blocks it
    (but a long-poll gets through), or the connection keeps dropping (3 times in 5 min). WebSocket is tried
    again later (15 min, then longer). Both carry the same version, so a switch never misses a change.
    mode 'auto' (default), 'ws' (never long-poll) or 'poll' (never WebSocket). Standard library only."""
    PING_S, DEAD_S, HELLO_S = 30, 70, 10

    def __init__(self, url, base, headers, on_ver, log, mode='auto', wait_s=55, on_auth=None):
        self.url, self.base, self.headers, self.on_ver, self.log = url.rstrip('/'), base, headers, on_ver, log
        self.mode = mode if mode in ('auto', 'ws', 'poll') else 'auto'
        self.wait_s, self.on_auth, self.ver, self.via = wait_s, on_auth, 0, ''

    def _seen(self, ver, via):
        self.via = via
        if isinstance(ver, (int, float)) and ver != self.ver:
            self.ver = ver
            self.on_ver(ver)

    def _auth(self):
        if self.on_auth:
            self.on_auth()
        time.sleep(60)

    def run(self):
        until, gap, back, drops = 0.0, 900, 2, []
        while True:
            if self.mode != 'poll' and time.time() >= until:
                t0 = time.time()
                r = self._ws()
                if r == 'auth':
                    self._auth()
                    continue
                if r == 'hello':   # worked, then closed: reconnect soon unless it keeps dropping
                    gap, back = 900, 2
                    drops = [t for t in drops if time.time() - t < 300] + ([time.time()] if time.time() - t0 < 120 else [])
                    if len(drops) >= 3 and self.mode == 'auto':
                        self.log('WebSocket keeps dropping: long-poll for 30 min')
                        until, drops = time.time() + 1800, []
                    else:
                        time.sleep(1 + random.random() * 4)
                    continue
                if r == 'nows' and self.mode == 'auto':
                    until = time.time() + 6 * 3600
                    continue
                # No WebSocket: the network, or only WebSocket? A long-poll that works means it is blocked here.
                if self.mode == 'auto' and self._poll():
                    self.log(f'WebSocket does not work here: long-poll, trying again in {gap // 60} min')
                    until, gap = time.time() + gap, min(gap * 2, 3600)
                else:
                    time.sleep(back + random.random() * 2)
                    back = min(back * 2, 60)
                continue
            if self._poll():
                back = 2
            else:
                time.sleep(back + random.random() * 2)   # spread reconnects after a relay restart
                back = min(back * 2, 60)

    def _poll(self):
        """One long-poll round; True if the relay answered."""
        req = urllib.request.Request(f'{self.url}{self.base}/wait?ver={self.ver}&t={self.wait_s}', headers=self.headers)
        try:
            with urllib.request.urlopen(req, timeout=self.wait_s + 15) as r:
                self._seen(json.loads(r.read()).get('ver') or 0, 'poll')
            return True
        except urllib.error.HTTPError as e:
            if e.code == 401:
                self._auth()
            self.log('wait failed', e.code)
        except Exception as e:  # noqa: BLE001
            self.log('wait failed', repr(e))
        return False

    def _ws(self):
        """One WebSocket session: 'hello' (was connected), 'nows' (the relay has none), 'auth', 'fail'."""
        u = urllib.parse.urlsplit(self.url + self.base + '/ws')
        tls = u.scheme == 'https'
        hello, s = False, None
        try:
            s = socket.create_connection((u.hostname, u.port or (443 if tls else 80)), timeout=self.HELLO_S)
            if tls:
                s = ssl.create_default_context().wrap_socket(s, server_hostname=u.hostname)
            key = base64.b64encode(os.urandom(16)).decode()
            extra = ''.join(f'{k}: {v}\r\n' for k, v in self.headers.items())
            s.sendall((f'GET {u.path} HTTP/1.1\r\nHost: {u.netloc}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
                       f'Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n{extra}\r\n').encode())
            buf = b''
            while b'\r\n\r\n' not in buf:
                c = s.recv(4096)
                if not c or len(buf) > 65536:
                    raise ConnectionError('handshake')
                buf += c
            head, buf = buf.split(b'\r\n\r\n', 1)
            code = int(head.split(b' ', 2)[1])
            if code == 401:
                return 'auth'
            if code == 404:
                return 'nows'
            want = base64.b64encode(hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest())
            if code != 101 or want not in head:
                raise ConnectionError(f'handshake {code}')
            s.settimeout(1)
            t0 = last_rx = last_ping = time.time()
            while True:
                while True:
                    f = self._frame(buf)
                    if not f:
                        break
                    op, data, buf = f
                    last_rx = time.time()
                    if op == 8:
                        raise ConnectionError('closed by the relay')
                    if op == 9:
                        self._send(s, 10, data)
                    elif op == 1 and data != b'pong':
                        j = json.loads(data)
                        if j.get('t') == 'hello':
                            if not hello:
                                self.log('WebSocket connected')
                            hello = True
                        if 'ver' in j:
                            self._seen(j['ver'], 'ws')
                now = time.time()
                if not hello and now - t0 > self.HELLO_S:
                    raise ConnectionError('no hello')
                if now - last_rx > self.DEAD_S:
                    raise ConnectionError('no pong: dead connection')
                if now - last_ping >= self.PING_S:
                    self._send(s, 1, b'ping')
                    last_ping = now
                try:
                    c = s.recv(65536)
                except (socket.timeout, TimeoutError):
                    continue
                if not c:
                    raise ConnectionError('closed')
                buf += c
        except Exception as e:  # noqa: BLE001
            self.log('WebSocket', repr(e))
            return 'hello' if hello else 'fail'
        finally:
            if s:
                try:
                    s.close()
                except OSError:
                    pass

    @staticmethod
    def _frame(b):
        if len(b) < 2:
            return None
        op, n, i = b[0] & 15, b[1] & 127, 2
        if n == 126:
            if len(b) < 4:
                return None
            n, i = struct.unpack('>H', b[2:4])[0], 4
        elif n == 127:
            if len(b) < 10:
                return None
            n, i = struct.unpack('>Q', b[2:10])[0], 10
        m = None
        if b[1] & 128:
            m, i = b[i:i + 4], i + 4
        if len(b) < i + n:
            return None
        data = b[i:i + n]
        if m:
            data = bytes(c ^ m[k % 4] for k, c in enumerate(data))
        return op, data, b[i + n:]

    @staticmethod
    def _send(s, op, data):
        m, n = os.urandom(4), len(data)
        head = bytes([0x80 | op]) + (bytes([0x80 | n]) if n < 126 else bytes([0xFE]) + struct.pack('>H', n))
        s.sendall(head + m + bytes(c ^ m[k % 4] for k, c in enumerate(data)))


def service_main():
    import sqlite3
    os.makedirs(os.path.join(DATA, 'logs'), exist_ok=True)
    os.makedirs(os.path.join(AUDIO, 'voice'), exist_ok=True)
    os.makedirs(SHOTS, exist_ok=True)
    db = sqlite3.connect(os.path.join(DATA, 'state.db'), check_same_thread=False, isolation_level=None)
    db.row_factory = sqlite3.Row
    dblock = threading.RLock()

    def q(sql, *args):
        with dblock:
            return db.execute(sql, args).fetchall()

    def q1(sql, *args):
        r = q(sql, *args)
        return r[0] if r else None

    with dblock:
        db.executescript('''
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS messages(id INTEGER PRIMARY KEY, sender TEXT, body TEXT, speak INTEGER,
          created_at INTEGER, delivered_at INTEGER, read_at INTEGER, audio TEXT, audio_ms INTEGER, repeat_play INTEGER);
        CREATE TABLE IF NOT EXISTS tasks(id TEXT PRIMARY KEY, data TEXT);
        CREATE TABLE IF NOT EXISTS outbox(cid TEXT PRIMARY KEY, op TEXT, at INTEGER);
        CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT);
        CREATE TABLE IF NOT EXISTS activity(day TEXT, app TEXT, title TEXT, sec INTEGER, PRIMARY KEY(day, app, title));
        CREATE TABLE IF NOT EXISTS recent(at INTEGER, app TEXT, title TEXT);
        CREATE TABLE IF NOT EXISTS reminded(task_id TEXT, due_at INTEGER, PRIMARY KEY(task_id, due_at));
        CREATE TABLE IF NOT EXISTS voice_out(cid TEXT PRIMARY KEY, path TEXT, ms INTEGER, at INTEGER);
        CREATE TABLE IF NOT EXISTS file_out(cid TEXT PRIMARY KEY, name TEXT, kind TEXT, size INTEGER, at INTEGER);
        ''')
        _cols = {r[1] for r in db.execute('PRAGMA table_info(messages)')}
        for _c, _t in (('file', 'TEXT'), ('file_name', 'TEXT'), ('file_kind', 'TEXT'), ('file_size', 'INTEGER')):
            if _c not in _cols:
                db.execute(f'ALTER TABLE messages ADD COLUMN {_c} {_t}')
    os.makedirs(os.path.join(DATA, 'voice-out'), exist_ok=True)
    FILE_DIR = os.path.join(DATA, 'files')   # photos and files, both ways; only this service reads them (local UI)
    FILE_MAX = 10_000_000
    os.makedirs(FILE_DIR, exist_ok=True)

    def meta(k, default=None):
        r = q1('SELECT v FROM meta WHERE k=?', k)
        return json.loads(r['v']) if r else default

    def set_meta(k, v):
        q('INSERT INTO meta(k,v) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v', k, json.dumps(v))

    WAKE = threading.Event()

    def enqueue(op):
        cid = op.get('cid') or secrets.token_urlsafe(9)
        op['cid'] = cid
        op.setdefault('at', now_ms())
        q('INSERT OR REPLACE INTO outbox(cid, op, at) VALUES(?,?,?)', cid, json.dumps(op), op['at'])
        WAKE.set()
        return cid

    # ------------------------------------------------------------ relay
    def relay(method, path, body=None, timeout=15, raw=None, ctype='application/json', headers=None, binary=False):
        data = raw if raw is not None else (None if body is None else json.dumps(body).encode())
        req = urllib.request.Request(URL + path, data=data, method=method,
                                     headers={'Authorization': f'Bearer {TOKEN}', 'content-type': ctype,
                                              'user-agent': 'kids-talk-win/' + VERSION, **(headers or {})})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                b = r.read()
                return r.status, (b if binary else json.loads(b) if b[:1] in (b'{', b'[') else b)
        except urllib.error.HTTPError as e:
            try:
                return e.code, json.loads(e.read())
            except ValueError:
                return e.code, {'error': str(e.code)}

    # ------------------------------------------------------------ helper channel
    H = {'q': [], 'cv': threading.Condition(), 'seen': 0.0, 'status': {}, 'events': queue.Queue(), 'started': 0.0}

    def to_helper(**action):
        with H['cv']:
            H['q'].append(action)
            H['cv'].notify_all()

    def helper_alive():
        return time.time() - H['seen'] < 25

    RESP = {}

    def ask_helper(timeout, stop=None, **action):
        """Give the helper a job and wait for its answer (None on timeout, stop, or no helper)."""
        rid = secrets.token_urlsafe(6)
        ev = threading.Event()
        RESP[rid] = {'ev': ev}
        to_helper(rid=rid, **action)
        end = time.time() + timeout
        while not ev.wait(0.2):
            if time.time() > end or (stop is not None and stop.is_set()) or not helper_alive():
                to_helper(kind='stop', target=rid)
                break
        return RESP.pop(rid, {}).get('result')

    # ------------------------------------------------------------ the child's session (WTS)
    wts = ctypes.WinDLL('wtsapi32')

    class WTS_SESSION_INFO(ctypes.Structure):
        _fields_ = [('SessionId', W.DWORD), ('pWinStationName', W.LPWSTR), ('State', ctypes.c_int)]

    def kid_sessions():
        """[(session id, state)] of the child's logons; state 0 = on the screen, 4 = disconnected."""
        out = []
        p, n = ctypes.POINTER(WTS_SESSION_INFO)(), W.DWORD()
        if not wts.WTSEnumerateSessionsW(None, 0, 1, ctypes.byref(p), ctypes.byref(n)):
            return out
        try:
            for i in range(n.value):
                s = p[i]
                buf, ln = W.LPWSTR(), W.DWORD()
                if wts.WTSQuerySessionInformationW(None, s.SessionId, 5, ctypes.byref(buf), ctypes.byref(ln)):  # WTSUserName
                    user = buf.value or ''
                    wts.WTSFreeMemory(buf)
                    if user.lower() == KID.lower():
                        out.append((s.SessionId, s.State))
        finally:
            wts.WTSFreeMemory(p)
        return out

    def kid_session():
        ss = kid_sessions()
        return ss[0][0] if ss else None

    # ------------------------------------------------------------ hard lock
    # The relay holds the wanted state {on, until, msg, by}; we make the PC match it on every sync and sample
    # tick, from the last state we saw, so `until` unlocks him even offline or after a reboot.
    # Locking = his account is disabled (Windows refuses his password at login) + his session is sent back to
    # the login screen (disconnected: his apps keep running, he cannot get back in until it is enabled).
    # The admin account is never touched; as admin: `Get-LocalUser bot | Enable-LocalUser` is the manual way out.
    LOCKMX = threading.Lock()

    def lock_wanted(L):
        return bool(L and L.get('on') and (not L.get('until') or now_ms() < L['until']))

    def hhmm(ms):
        return time.strftime('%H:%M', time.localtime(ms / 1000))

    def set_account(enabled):
        cmd = f"Get-LocalUser -Name '{KID}' | {'Enable' if enabled else 'Disable'}-LocalUser -ErrorAction Stop"
        r = subprocess.run(['powershell', '-NoProfile', '-NonInteractive', '-Command', cmd], capture_output=True,
                           text=True, timeout=90, creationflags=0x08000000)
        if r.returncode:
            log('account', 'enable' if enabled else 'disable', 'failed', (r.stderr or r.stdout).strip()[:300])
        return r.returncode == 0

    def kick():
        """Send his on-screen session back to the login screen."""
        for sid, state in kid_sessions():
            if state == 0:
                ok = wts.WTSDisconnectSession(None, sid, False)
                log('session', sid, 'disconnected' if ok else f'disconnect failed {ctypes.GetLastError()}')

    # ---------------------------------------------------------------- allowed hours ("giờ dùng máy")
    # The schedule from the relay: {on, days: {"0".."6" (0 = Sunday): [["07:00", "21:00"], …]}, extra_until, by}.
    # Outside the allowed hours the PC locks itself, by its own clock (so also offline). "Cho thêm giờ"
    # (extra_until) allows it until then whatever the schedule. A manual lock from a parent comes first.
    def _mins(s):
        h, m = s.split(':')
        return int(h) * 60 + int(m)


    def open_today(S, t=None):
        """"Mở cả hôm nay": a parent opened it for today (open_day = this computer's local date)."""
        return bool(S and S.get('open_day')) and S['open_day'] == time.strftime('%Y-%m-%d', time.localtime((t or now_ms()) / 1000))


    def sched_state(S, t=None):
        """(locked, open_at_ms): locked by the schedule now, and when it opens again (None: not within a week)."""
        if not S or not S.get('on'):
            return False, None
        t = t or now_ms()
        if S.get('extra_until') and t < S['extra_until']:
            return False, None
        if open_today(S, t):
            return False, None
        lt = time.localtime(t / 1000)
        day, cur = (lt.tm_wday + 1) % 7, lt.tm_hour * 60 + lt.tm_min
        days = S.get('days') or {}
        if any(_mins(a) <= cur < _mins(b) for a, b in days.get(str(day)) or []):
            return False, None
        midnight = t - ((cur * 60 + lt.tm_sec) * 1000 + t % 1000)
        for k in range(8):
            for a, _ in sorted(days.get(str((day + k) % 7)) or []):
                at = midnight + k * 86400_000 + _mins(a) * 60_000
                if at > t:
                    return True, at
        return True, None


    def lock_target():
        """What the lock should be now: (want, until, why 'manual'|'sched', by, msg)."""
        L = meta('lock_want', {}) or {}
        if lock_wanted(L):
            return True, L.get('until'), 'manual', L.get('by'), L.get('msg') or ''
        S = meta('sched', {}) or {}
        locked, at = sched_state(S)
        if locked:
            return True, at, 'sched', S.get('by'), ''
        return False, None, None, None, ''


    def lock_texts(want, until, why, by):
        """(notification title, body, chat note) for a lock that starts now."""
        name = PARENT.get(by, 'Bố')
        if why == 'sched':
            u = f'đến {hhmm(until)}' if until else 'đến khi bố mẹ cho thêm giờ'
            return '🔒 Hết giờ dùng máy', f'Máy khóa {u}.', f'🔒 Hết giờ dùng máy, máy khóa {u}'
        u = f'đến {hhmm(until)}' if until else f'đến khi {name.lower()} mở'
        return f'🔒 {name} đã khóa máy', u, f'🔒 Máy của con đã khóa {u}'


    def unlock_note(prev_why):
        if prev_why == 'sched':
            S = meta('sched', {}) or {}
            if open_today(S):
                return f"🔓 {PARENT.get(S.get('open_by'), 'Bố')} mở máy cả hôm nay"
            if S.get('extra_until') and now_ms() < S['extra_until']:
                return f"🔓 {PARENT.get(S.get('extra_by'), 'Bố')} cho thêm giờ đến {hhmm(S['extra_until'])}"
            return '🔓 Đến giờ dùng máy, máy đã mở'
        L = meta('lock_want', {}) or {}
        return '🔓 Hết giờ khóa, máy đã mở' if L.get('on') and L.get('until') else '🔓 Máy của con đã mở khóa'


    # A parent's call while locked: the lock steps aside (quietly) so he can log in or unlock and answer;
    # it comes back as soon as the call is over. PASS = {'id': call id}.
    PASS = {}

    def reconcile_lock(L=None, S=None):
        """Make the PC match the wanted lock (manual lock or outside the allowed hours), from the last state seen."""
        with LOCKMX:
            if L is not None:
                set_meta('lock_want', L)
            if S is not None:
                set_meta('sched', S)
            want, until, why, by, msg = lock_target()
            if PASS.get('id'):
                want = False   # a parent's call: step aside until it is over
            applied = meta('lock_applied', False)
            if want and not applied:
                if not set_account(False):
                    return
                set_meta('lock_applied', True)
                set_meta('lock_why', why)
                quiet = meta('lock_quiet', False)   # locking again after a call
                set_meta('lock_quiet', False)
                title, body, note = lock_texts(want, until, why, by)
                log('locked', why, until, 'after call' if quiet else '')
                stop_repeat('locked')
                if helper_alive() and not quiet:
                    to_helper(kind='notify', title=title, body=f'{msg} — {body}' if msg else body, buttons=[])
                    to_helper(kind='play', paths=[chime()])
                    time.sleep(4)
                kick()
                if not quiet:
                    enqueue({'op': 'msg', 'sender': 'he', 'text': note})
            elif not want and applied:
                if not set_account(True):
                    return
                set_meta('lock_applied', False)
                if PASS.get('id'):
                    set_meta('lock_quiet', True)
                    log('lock steps aside for a call', PASS['id'])
                    return
                note = unlock_note(meta('lock_why', 'manual'))
                log('unlocked', note)
                enqueue({'op': 'msg', 'sender': 'he', 'text': note})
            elif not want and not applied and not PASS.get('id') and meta('lock_quiet', False):
                set_meta('lock_quiet', False)   # the lock ended during the call: nothing to put back
                enqueue({'op': 'msg', 'sender': 'he', 'text': unlock_note(meta('lock_why', 'manual'))})
            elif want and applied and any(st == 0 for _, st in kid_sessions()):
                kick()   # he got back in somehow (or the disconnect failed): out again

    def keep_helper():
        """Start the helper in his session if it is not talking to us."""
        if kid_session() is not None and not helper_alive() and time.time() - H['started'] > 30:
            H['started'] = time.time()
            r = subprocess.run(['schtasks', '/run', '/tn', HELPER_TASK], capture_output=True, text=True)
            log('helper (re)start', r.returncode, (r.stdout + r.stderr).strip()[:200])

    # ------------------------------------------------------------ speech
    tts_lock = threading.Lock()
    voice_holder = {}

    def tts(text, fname='say.wav'):
        try:
            with tts_lock:
                if 'v' not in voice_holder:
                    from piper import PiperVoice
                    voice_holder['v'] = PiperVoice.load(VOICE)
                p = os.path.join(AUDIO, fname)
                with wave.open(p, 'wb') as w:
                    voice_holder['v'].synthesize_wav(text, w)
                return p
        except Exception as e:  # noqa: BLE001
            log('tts failed', repr(e))
            return None

    def tone(name, parts):
        p = os.path.join(AUDIO, name)
        if os.path.exists(p):
            return p
        rate, frames = 22050, bytearray()
        for f, ms in parts:
            n = int(rate * ms / 1000)
            for i in range(n):
                env = min(1, i / 200, (n - i) / 400)
                v = int(0.55 * 32767 * env * math.sin(2 * math.pi * f * i / rate)) if f else 0
                frames += struct.pack('<h', v)
        with wave.open(p, 'wb') as w:
            w.setnchannels(1), w.setsampwidth(2), w.setframerate(rate), w.writeframes(bytes(frames))
        return p

    chime = lambda: tone('chime.wav', ((880, 180), (0, 40), (1175, 260)))
    ring = lambda: tone('ring.wav', ((988, 400), (0, 120), (784, 400), (0, 1100)))
    beep = lambda: tone('beep.wav', ((1046, 220),))

    def voice_file(key):
        if not re.fullmatch(r'[\w-]{4,64}', key or ''):
            return None
        p = os.path.join(AUDIO, 'voice', key + '.wav')
        if os.path.exists(p):
            return p
        st, data = relay('GET', f'/agent/voice/{key}', timeout=60)
        if st != 200 or not isinstance(data, bytes):
            log('voice get failed', key, st)
            return None
        data = dec_blob(data, from_parent=not key.startswith('c-'))
        if data is None:
            log('voice refused (not encrypted with the family key)', key)
            return None
        with open(p + '.tmp', 'wb') as f:
            f.write(data)
        os.replace(p + '.tmp', p)
        return p

    # ------------------------------------------------------------ photos and files
    def file_local(key):
        """Local copy of a message's photo or file (downloaded once and decrypted). None on failure."""
        if not re.fullmatch(r'[\w-]{4,64}', key or ''):
            return None
        p = os.path.join(FILE_DIR, key)
        if os.path.exists(p):
            return p
        try:
            st, data = relay('GET', f'/agent/file/{key}', timeout=120, binary=True)
        except Exception as e:  # noqa: BLE001
            log('file get failed', key, repr(e))
            return None
        if st != 200:
            log('file get failed', key, st)
            return None
        data = dec_blob(data, from_parent=not key.startswith('c-'))
        if data is None:
            log('file refused (not encrypted with the family key)', key)
            return None
        with open(p + '.tmp', 'wb') as f:
            f.write(data)
        os.replace(p + '.tmp', p)
        return p

    def file_name_of(key):
        r = q1('SELECT file_name n FROM messages WHERE file=?', key)
        if not r and key.startswith('c-'):
            r = q1('SELECT name n FROM file_out WHERE cid=?', key[2:])
        return safe_name(r['n'] if r else key)

    def add_kid_file(data, name, kind):
        """The child sends a photo or a file: kept here, uploaded by the syncer (retried while offline)."""
        cid = 'f' + secrets.token_urlsafe(10)
        with open(os.path.join(FILE_DIR, 'c-' + cid), 'wb') as f:
            f.write(data)
        q('INSERT INTO file_out(cid,name,kind,size,at) VALUES(?,?,?,?,?)', cid, safe_name(name),
          'img' if kind == 'img' else 'file', len(data), now_ms())
        stop_repeat('answered')
        WAKE.set()

    def upload_files():
        for r in q('SELECT * FROM file_out ORDER BY at LIMIT 3'):
            try:
                data = open(os.path.join(FILE_DIR, 'c-' + r['cid']), 'rb').read()
            except OSError:
                q('DELETE FROM file_out WHERE cid=?', r['cid'])
                continue
            qs = urllib.parse.urlencode({'cid': r['cid'], 'kind': r['kind'], 'size': r['size'], 'at': r['at']})
            try:
                st, j = relay('PUT', f'/agent/file?{qs}', raw=enc_blob(data), ctype='application/octet-stream', timeout=180,
                              headers={'x-name': urllib.parse.quote(enc_text(r['name']), safe='')})
            except Exception as e:  # noqa: BLE001
                log('file upload failed', repr(e))
                return
            if st != 200:
                log('file upload http', st)
                if 400 <= st < 500 and st not in (401, 408, 429):
                    q('DELETE FROM file_out WHERE cid=?', r['cid'])   # rejected for good
                    enqueue({'op': 'msg', 'sender': 'he', 'text': f"Máy con không gửi được tệp {r['name']} (lỗi {st})"})
                continue
            # The local copy stays: the chat shows it under the relay's key c-<cid> once the message syncs back.
            q('DELETE FROM file_out WHERE cid=?', r['cid'])
            log('file sent', r['kind'], r['size'])

    def prune_files():
        old = time.time() - 30 * 86400
        pending = {'c-' + r['cid'] for r in q('SELECT cid FROM file_out')}
        for f in os.listdir(FILE_DIR):
            p = os.path.join(FILE_DIR, f)
            if f not in pending and os.path.getmtime(p) < old:
                try:
                    os.unlink(p)
                except OSError:
                    pass

    # ------------------------------------------------------------ messages read aloud
    SAY = queue.Queue()
    QUICK = {'ok': 'Dạ, con nghe rồi ạ', 'later': 'Con xin 5 phút nữa ạ'}

    def mark_read_local(upto):
        q(f"UPDATE messages SET read_at=COALESCE(read_at, ?) WHERE sender IN {PARENTS_SQL} AND id<=?", now_ms(), upto)

    REPEAT = {}

    def add_kid_message(text):
        text = text.strip()[:1000]
        if text:
            enqueue({'op': 'msg', 'text': text})
            stop_repeat('answered')

    def stop_repeat(why='stopped'):
        if REPEAT.get('stop') and not REPEAT['stop'].is_set():
            REPEAT['why'] = why
            REPEAT['stop'].set()

    def screen_locked():
        return bool(H['status'].get('locked'))

    def play_wait(paths, repeat=1, stop=None):
        paths = [x for x in paths if x]
        ask_helper(30 + 120 * repeat, stop=stop, kind='play', paths=paths, repeat=repeat)

    def listen_and_send(stop=None):
        """Beep, record his spoken answer (in his session) and queue it for the parent. True when sent."""
        r = ask_helper(LISTEN_WAIT + LISTEN_MAX + 20, stop=stop, kind='listen', beep=beep(), wait=LISTEN_WAIT,
                       silence=LISTEN_SILENCE, max=LISTEN_MAX, gain=MIC_GAIN, speech_p=SPEECH_P)
        return bool(r)

    def save_answer(data, ms):
        cid = 'v' + secrets.token_urlsafe(9)
        path = os.path.join(DATA, 'voice-out', cid + '.wav')
        with open(path, 'wb') as f:
            f.write(data)
        with open(os.path.join(AUDIO, 'voice', f'c-{cid}.wav'), 'wb') as f:   # same key the relay uses
            f.write(data)
        q('INSERT INTO voice_out(cid,path,ms,at) VALUES(?,?,?,?)', cid, path, ms, now_ms())
        log('listen: answer', ms, 'ms')
        WAKE.set()

    def upload_voices():
        for r in q('SELECT * FROM voice_out ORDER BY at LIMIT 3'):
            try:
                data = open(r['path'], 'rb').read()
            except OSError:
                q('DELETE FROM voice_out WHERE cid=?', r['cid'])
                continue
            qs = urllib.parse.urlencode({'cid': r['cid'], 'ms': r['ms'], 'at': r['at']})
            try:
                st, j = relay('PUT', f'/agent/voice?{qs}', raw=enc_blob(data), ctype='audio/wav', timeout=90)
            except Exception as e:  # noqa: BLE001
                log('voice upload failed', repr(e))
                return
            if st != 200:
                log('voice upload http', st)
                if 400 <= st < 500 and st not in (401, 408, 429):
                    q('DELETE FROM voice_out WHERE cid=?', r['cid'])
                continue
            q('DELETE FROM voice_out WHERE cid=?', r['cid'])
            os.unlink(r['path'])

    def repeat_loop(speech, stop):
        end = time.time() + REPEAT_MAX
        reason = 'timeout'
        while True:
            play_wait([chime(), speech], stop=stop)
            REPEAT['n'] += 1
            if stop.is_set():
                reason = REPEAT.get('why', 'stopped')
                break
            if screen_locked():
                stop.wait(REPEAT_GAP)
            elif listen_and_send(stop):
                reason = 'answered'
                break
            if stop.is_set():
                reason = REPEAT.get('why', 'stopped')
            elif not SAY.empty():
                reason = 'new'
            elif not helper_alive():
                reason = 'logout'
            elif time.time() > end:
                reason = 'timeout'
            else:
                continue
            break
        n = REPEAT['n']
        log('repeat ended', reason, n)
        note = {
            'stopped': f'Con đã bấm dừng phát lặp lại (nghe {n} lần)',
            'answered': f'Con đã trả lời, dừng phát lặp lại (nghe {n} lần)',
            'new': f'Dừng phát lặp lại vì có tin mới (đã phát {n} lần)',
            'logout': f'Con đã đăng xuất, dừng phát lặp lại (đã phát {n} lần)',
            'locked': f'Máy đã khóa, dừng phát lặp lại (đã phát {n} lần)',
            'timeout': f'Đã phát lặp lại 1 giờ ({n} lần), con chưa dừng',
        }.get(reason, f'Dừng phát lặp lại (đã phát {n} lần)')
        enqueue({'op': 'msg', 'text': note, 'sender': 'he'})

    LOGON_SAID = set()   # message ids already read aloud at the login screen

    def announcer():
        while True:
            kind, text, msg_id, audio, repeat, sender, *more = SAY.get()
            fkind = more[0] if more else None
            name = PARENT.get(sender, 'Bố')
            try:
                if fkind:   # a photo or a file: tell him, he looks at it in the chat window
                    what = 'một tấm ảnh' if fkind == 'img' else 'một tệp'
                    speech = tts(f'{name} gửi {what}' + (f': {text}' if text else ', con mở chương trình nhắn tin để xem'),
                                 'say-file.wav')
                    if kind == 'logon':
                        sys_play([chime(), speech])
                        continue
                    if not helper_alive():
                        continue
                    if kind in ('msg', 'quiet'):
                        to_helper(kind='notify', title=f'{name} gửi ' + ('📷 ảnh' if fkind == 'img' else '📎 tệp'),
                                  body=text or 'Mở chương trình nhắn tin để xem', msg_id=msg_id,
                                  buttons=[['open', 'Mở xem'], ['ok', QUICK['ok']]])
                    if kind == 'msg':
                        play_wait([chime(), speech])
                    continue
                if kind == 'logon':
                    clip = voice_file(audio) if audio else None
                    speech = clip or tts(f'{name} nhắn: ' + (text or f'{name.lower()} gửi tin nhắn thoại'), 'say-logon.wav')
                    log('message read at the login screen', msg_id)
                    for i in range(3 if repeat else 1):
                        if i:
                            time.sleep(10)
                        if helper_alive():
                            break   # he logged in meanwhile
                        sys_play([chime(), speech])
                    continue
                if not helper_alive():
                    continue
                if kind in ('msg', 'quiet'):
                    buttons = ([['stop', '⏸ Dừng phát'], ['ok', QUICK['ok']], ['open', 'Mở trả lời']] if repeat and kind == 'msg'
                               else [['ok', QUICK['ok']], ['later', QUICK['later']], ['open', 'Mở trả lời']])
                    to_helper(kind='notify', title=f'{name} nhắn' + (' 🔁' if repeat and kind == 'msg' else ''),
                              body=text or f'🎤 {name} gửi tin nhắn thoại', msg_id=msg_id, buttons=buttons)
                if kind == 'msg':
                    clip = voice_file(audio) if audio else None
                    speech = clip or tts(f'{name} nhắn: ' + (text or f'{name.lower()} gửi tin nhắn thoại, con mở chương trình nhắn tin để nghe'))
                    if repeat:
                        stop = threading.Event()
                        REPEAT.update(id=msg_id, body=text or '🎤 tin nhắn thoại', n=0, stop=stop, name=name)
                        try:
                            repeat_loop(speech, stop)
                        finally:
                            REPEAT.clear()
                    else:
                        away = (H['status'].get('idle_s') or 0) > 60 or screen_locked()
                        play_wait([chime(), speech], repeat=2 if away else 1)
                        if not screen_locked() and helper_alive():
                            listen_and_send()
                elif kind == 'remind':
                    to_helper(kind='notify', title='Đến giờ rồi con', body=text, buttons=[['open', 'Mở']])
                    play_wait([chime(), tts('Đến giờ rồi con ơi: ' + text)], repeat=2)
            except Exception:  # noqa: BLE001
                log('announce failed', traceback.format_exc())

    # ------------------------------------------------------------ calls
    CALL = {}
    RANG = set()

    def call_end_local(cid):
        if CALL.get('id') == cid:
            log('call over', cid, CALL.get('state'))
            CALL.clear()
            to_helper(kind='call_end', id=cid)

    def sys_play(paths):
        """Nobody logged in: session 0 (the service) has no audible sound, so play from a small process
        started as SYSTEM in the console session (the login screen). Waits until it is done."""
        paths = [p for p in paths if p and os.path.exists(p)]
        if not paths:
            return True
        try:
            proc = console_spawn([sys.executable, os.path.abspath(__file__), 'play'] + paths)
        except OSError as e:
            log('login-screen sound failed', repr(e))
            return False
        k32 = ctypes.windll.kernel32
        try:
            k32.WaitForSingleObject(proc, 60000)
        finally:
            k32.CloseHandle(proc)
        return True

    def ring_logon(cid, name):
        """Nobody logged in: ring and say who calls at the login screen; when he logs in, the call window opens."""
        CALL.clear()
        CALL.update(id=cid, state='ringing', at=time.time())
        say = tts(f'{name} đang gọi. Con đăng nhập để nghe máy.', 'call-logon.wav')
        log('call ringing at the login screen', cid, name)
        end = time.time() + RING_MAX
        try:
            while time.time() < end and CALL.get('id') == cid and CALL.get('state') == 'ringing':
                if helper_alive():
                    log('he logged in: call window', cid)
                    to_helper(kind='ring', id=cid, name=name, url=f'{BASE}/call?id={urllib.parse.quote(cid)}', ring=ring(),
                              max=max(5, int(end - time.time())))
                    return
                if not sys_play([ring(), ring()] + ([say] if say else [])):
                    time.sleep(2)
                keep_helper()
            if CALL.get('id') == cid and CALL.get('state') == 'ringing':
                relay('POST', f'/agent/call/{cid}/end', {'reason': 'nologin'})
                call_end_local(cid)
        except Exception:  # noqa: BLE001
            log('ring at the login screen failed', traceback.format_exc())

    def ringer(c):
        cid, name = c['id'], PARENT.get(c.get('caller'), 'Bố')
        # Locked: the lock steps aside (his account is enabled) so he can log in and answer; back after the call.
        # Edge refuses to run as SYSTEM (exit 1002), so auto-answer needs his session: at the login screen
        # an auto call rings like a normal one.
        if meta('lock_applied', False) or lock_target()[0]:
            PASS['id'] = cid
            reconcile_lock()
        if not helper_alive():
            return ring_logon(cid, name)
        CALL.clear()
        CALL.update(id=cid, state='ringing', at=time.time())
        if c.get('auto'):
            log('call auto-answer', cid, name)
            say = tts(f'{name} gọi, máy tự nghe máy.', 'call-say.wav')
            to_helper(kind='call_auto', id=cid, name=name, url=f'{BASE}/call?id={urllib.parse.quote(cid)}&auto=1',
                      paths=[chime()] + ([say] if say else []))
            time.sleep(30)
            if CALL.get('id') == cid and CALL.get('state') == 'ringing':
                log('call auto-answer did not connect', cid)
                call_ui('/api/call/end', {'id': cid})
            return
        log('call ringing', cid, name)
        to_helper(kind='ring', id=cid, name=name, url=f'{BASE}/call?id={urllib.parse.quote(cid)}', ring=ring(), max=RING_MAX)

    def on_call_sync(c):
        if PASS.get('id') and (not c or c['id'] != PASS['id']):
            log('call pass over', PASS['id'])
            PASS.clear()
            reconcile_lock()   # the call is over: lock again if it should be
        if c and c.get('dir') == 'down' and c.get('state') == 'ringing' and c['id'] not in RANG:
            RANG.add(c['id'])
            threading.Thread(target=ringer, args=(c,), daemon=True).start()
        cur = CALL.get('id')
        if cur and (not c or c['id'] != cur) and time.time() - CALL.get('at', 0) > 8:
            call_end_local(cur)

    def ice_with_ips(servers):
        """Add each TURN/STUN url again with the server's IP address: the call window must not depend on DNS (a laptop
        just woken or a flaky Wi-Fi fails to resolve the name, and the call gets no path at all). The last IP that
        resolved is remembered for when DNS fails. turns: (TLS) keeps only its name, it needs it for the certificate."""
        import socket
        ips = meta('turn_ips', {}) or {}
        out = []
        for s in servers or []:
            urls = list(s.get('urls') or [])
            extra = []
            for u in urls:
                m = re.match(r'^(turn|stun):([A-Za-z0-9.-]+[A-Za-z])(:\d+)?(\?.*)?$', u)
                if not m:
                    continue
                host = m.group(2)
                try:
                    ips[host] = socket.getaddrinfo(host, None, socket.AF_INET)[0][4][0]
                except OSError:
                    pass
                if ips.get(host):
                    extra.append(f'{m.group(1)}:{ips[host]}{m.group(3) or ""}{m.group(4) or ""}')
            out.append(dict(s, urls=urls + [x for x in extra if x not in urls]))
        set_meta('turn_ips', ips)
        return out

    def call_ui(path, b):
        if path == '/api/call/ice':
            st, j = relay('GET', '/agent/ice')
            if st != 200:
                return st, j
            return 200, {'iceServers': ice_with_ips(j.get('iceServers')), 'gain': CALL_GAIN, 'relay': False}
        if path.startswith('/api/call/info'):
            cid = urllib.parse.parse_qs(urllib.parse.urlparse(path).query).get('id', [''])[0]
            if not re.fullmatch(r'[\w-]{4,40}', cid):
                return 400, {'error': 'id'}
            st, j = relay('GET', f'/agent/call/{cid}')
            if st == 200 and j.get('state') == 'ended':
                call_end_local(cid)
            return st, open_call(j)
        if path == '/api/call/start':
            if meta('lock_applied', False) and not PASS.get('id'):
                return 409, {'error': 'Máy đang khóa'}
            st, j = relay('POST', '/agent/call', {'offer': enc_text(b.get('offer')),
                                               'to': b.get('to') if b.get('to') in ('bo', 'me') else 'both',
                                               'trickle': b.get('trickle') is True})
            if st == 200:
                CALL.clear()
                CALL.update(id=j['id'], state='ringing', at=time.time(), dir='up')
                log('call out', j['id'])
            return st, j
        cid = str(b.get('id', ''))
        if not re.fullmatch(r'[\w-]{4,40}', cid):
            return 400, {'error': 'id'}
        if path == '/api/call/answer':
            st, j = relay('POST', f'/agent/call/{cid}/answer', {'answer': enc_text(b.get('answer'))})
            if st == 200 and CALL.get('id') == cid:
                CALL['state'] = 'active'
                to_helper(kind='ring_stop', id=cid)
            return st, j
        if path == '/api/call/sdp':   # trickle ICE: our SDP again with more candidates
            return relay('POST', f'/agent/call/{cid}/sdp', {'sdp': enc_text(b.get('sdp'))})
        if path == '/api/call/end':
            st, j = relay('POST', f'/agent/call/{cid}/end', {'via': b.get('via')})
            call_end_local(cid)
            return st, j
        return 404, {'error': 'not found'}

    # ------------------------------------------------------------ activity
    CUR = {'key': None}

    def sample():
        st = H['status'] if helper_alive() else {}
        if not st:
            return
        if st.get('locked') or (st.get('idle_s') or 0) > IDLE_AWAY:
            CUR['key'] = None
            return
        app, title = st.get('app') or '?', (st.get('title') or '')[:160]
        day = dt.date.today().isoformat()
        q('INSERT INTO activity(day,app,title,sec) VALUES(?,?,?,?) ON CONFLICT(day,app,title) DO UPDATE SET sec=sec+excluded.sec',
          day, app, title, SAMPLE_EVERY)
        if (app, title) != CUR['key']:
            CUR['key'] = (app, title)
            q('INSERT INTO recent(at,app,title) VALUES(?,?,?)', now_ms(), app, title)

    def summary():
        day = dt.date.today().isoformat()
        apps = []
        for r in q('SELECT app, SUM(sec) s FROM activity WHERE day=? GROUP BY app ORDER BY s DESC LIMIT 12', day):
            titles = [{'title': t['title'], 'sec': t['sec']} for t in
                      q('SELECT title, sec FROM activity WHERE day=? AND app=? ORDER BY sec DESC LIMIT 3', day, r['app'])]
            apps.append({'app': r['app'], 'sec': r['s'], 'titles': titles})
        total = q1('SELECT COALESCE(SUM(sec),0) s FROM activity WHERE day=?', day)['s']
        recent = [dict(r) for r in q('SELECT * FROM recent ORDER BY at DESC LIMIT 15')]
        return apps, total, recent

    def cur_status():
        if not helper_alive():
            return {'session': 'active' if kid_session() is not None else 'off', 'helper': False}
        st = H['status']
        return {'session': 'locked' if st.get('locked') else 'active', 'idle_s': st.get('idle_s', 0),
                'focus': {'app': st.get('app') or '?', 'title': st.get('title') or ''}, 'volume': st.get('volume')}

    def sampler():
        last_prune = 0
        while True:
            try:
                reconcile_lock()
                keep_helper()
                sample()
                if time.time() - last_prune > 3600:
                    last_prune = time.time()
                    q('DELETE FROM activity WHERE day<?', (dt.date.today() - dt.timedelta(days=30)).isoformat())
                    q('DELETE FROM recent WHERE at<?', now_ms() - 2 * 86400_000)
                    prune_files()
            except Exception:  # noqa: BLE001
                log('sample failed', traceback.format_exc())
            time.sleep(SAMPLE_EVERY)

    # ------------------------------------------------------------ screenshot
    def take_shot(cmd_id):
        err, data = None, b''
        try:
            if not helper_alive():
                raise RuntimeError('con chưa đăng nhập')
            path = os.path.join(SHOTS, f'{cmd_id}.jpg')
            to_helper(kind='shot', path=path)
            for _ in range(40):
                if os.path.exists(path) and os.path.getsize(path) > 0:
                    time.sleep(0.5)
                    data = open(path, 'rb').read()
                    os.unlink(path)
                    break
                time.sleep(0.5)
            else:
                raise RuntimeError('không chụp được màn hình')
        except Exception as e:  # noqa: BLE001
            err = str(e)
        req = urllib.request.Request(f'{URL}/agent/shot/{cmd_id}', data=enc_blob(data), method='PUT', headers={
            'Authorization': f'Bearer {TOKEN}', 'content-type': 'image/jpeg', 'user-agent': 'kids-talk-win/' + VERSION,
            **({'x-error': urllib.parse.quote(err[:300])} if err else {})})
        try:
            urllib.request.urlopen(req, timeout=60).read()
        except Exception as e:  # noqa: BLE001
            log('shot upload failed', repr(e))

    # ------------------------------------------------------------ sync
    DONE_CMDS = set()

    # The status goes up only when it changed (idle seconds aside) or when the relay woke us (a parent looking asks
    # for a fresh one: relay sreq). An idle computer then writes nothing on the relay between syncs.
    LAST_STATUS = {'s': None}


    def status_body(status, force):
        plain = json.dumps({k: v for k, v in status.items() if k != 'idle_s'}, sort_keys=True, ensure_ascii=False)
        if not force and plain == LAST_STATUS['s']:
            return None, None
        return seal_status(status), plain


    def next_due_in():
        """Seconds until the next task reminder (the sync that follows it says it), or None."""
        now, best = now_ms(), None
        for r in q('SELECT data FROM tasks'):
            t = json.loads(r['data'])
            due = t.get('due_at')
            if due and not t.get('done_at') and due > now and (best is None or due < best):
                best = due
        return None if best is None else (best - now) / 1000 + 2

    def sync_once(force=True):
        upload_voices()
        upload_files()
        ops = [seal_op(json.loads(r['op'])) for r in q('SELECT op FROM outbox ORDER BY at LIMIT 100')]
        apps, total, recent = summary()
        want, until, why, _, _ = lock_target()
        status = dict(cur_status(), today=apps, screen_s=total, recent=recent, agent=VERSION,
                      lock={'on': bool(meta('lock_applied', False)), 'until': until if want else None, 'why': why,
                            'pass': bool(PASS.get('id'))})
        msg_since = meta('msg_since', 0)
        sealed, plain = status_body(status, force)
        body = {'outbox': ops, 'msg_since': msg_since}
        if sealed:
            body['status'] = sealed
        st, res = relay('POST', '/agent/sync', body, timeout=20)
        if st != 200:
            raise RuntimeError(f'sync http {st} {res}')
        if plain:
            LAST_STATUS['s'] = plain
        set_meta('last_ok', time.time())
        res['messages'] = [open_message(m) for m in res.get('messages', [])]
        res['tasks'] = [open_task(t) for t in res.get('tasks', [])]
        if 'lock' in res:
            res['lock'] = open_lock(res['lock'])
        for cid in res.get('applied', []):
            q('DELETE FROM outbox WHERE cid=?', cid)
        if 'lock' in res:
            reconcile_lock(res['lock'] or {}, res.get('sched'))
        if 'call' in res:
            on_call_sync(res['call'])
        present = helper_alive()
        fresh = []
        for m in res.get('messages', []):
            old = q1('SELECT read_at FROM messages WHERE id=?', m['id'])
            q('INSERT OR REPLACE INTO messages(id,sender,body,speak,created_at,delivered_at,read_at,audio,audio_ms,repeat_play,'
              'file,file_name,file_kind,file_size) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
              m['id'], m['sender'], m['body'], m['speak'], m['created_at'], m['delivered_at'],
              (old['read_at'] if old and old['read_at'] else m['read_at']), m.get('audio'), m.get('audio_ms'),
              m.get('repeat_play') or 0, m.get('file'), m.get('file_name'), m.get('file_kind'), m.get('file_size'))
            msg_since = max(msg_since, m['id'])
            if m['sender'] in PARENT and not m['delivered_at']:
                fresh.append(m)
        if fresh and not present:
            # Nobody logged in: read the "Đọc to" messages aloud at the login screen (like a call rings there) and
            # count them as delivered; a quiet message (and anything after it) waits until he logs in.
            fresh.sort(key=lambda m: m['id'])
            loud = []
            for m in fresh:
                if not m['speak']:
                    break
                loud.append(m)
            for m in loud:
                if m['id'] not in LOGON_SAID:
                    LOGON_SAID.add(m['id'])
                    SAY.put(('logon', m['body'], m['id'], m.get('audio'), bool(m.get('repeat_play')), m['sender'],
                             m.get('file_kind') if m.get('file') else None))
            if loud:
                enqueue({'op': 'delivered', 'upto': loud[-1]['id']})
            if len(loud) < len(fresh):
                msg_since = fresh[len(loud)]['id'] - 1   # keep the rest for when he logs in
        elif fresh:
            for m in fresh[-3:]:
                SAY.put(('msg' if m['speak'] else 'quiet', m['body'], m['id'], m.get('audio'), bool(m.get('repeat_play')),
                         m['sender'], m.get('file_kind') if m.get('file') else None))
            enqueue({'op': 'delivered', 'upto': fresh[-1]['id']})
        set_meta('msg_since', msg_since)
        q('DELETE FROM tasks')
        for t in res.get('tasks', []):
            q('INSERT INTO tasks(id,data) VALUES(?,?)', t['id'], json.dumps(t))
        if present:
            now = now_ms()
            for t in res.get('tasks', []):
                due = t.get('due_at')
                if due and not t.get('done_at') and now - 6 * 3600_000 < due <= now \
                        and not q1('SELECT 1 FROM reminded WHERE task_id=? AND due_at=?', t['id'], due):
                    q('INSERT INTO reminded(task_id,due_at) VALUES(?,?)', t['id'], due)
                    SAY.put(('remind', t['title'], None, None, False, t.get('created_by')))
        for c in res.get('commands', []):
            if c['kind'] == 'shot' and c['id'] not in DONE_CMDS:
                DONE_CMDS.add(c['id'])
                threading.Thread(target=take_shot, args=(c['id'],), daemon=True).start()


    def syncer():
        backoff, woke = 4, True
        while True:
            WAKE.clear()
            try:
                sync_once(force=woke)
                backoff, pause = 4, SYNC_EVERY
                due = next_due_in()
                if due is not None:
                    pause = max(5, min(pause, due))   # the reminder is said by the sync after it is due
            except Exception as e:  # noqa: BLE001
                log('sync failed', repr(e))
                backoff = pause = min(backoff * 2, 60)
            woke = WAKE.wait(pause)

    # Wakes the syncer when something for this computer changes (WebSocket, or long-poll; see Waiter).
    def waiter():
        def on_ver(_v):
            WAKE.set()
        Waiter(URL, '/agent', {'Authorization': f'Bearer {TOKEN}', 'user-agent': 'kids-talk-win/' + VERSION},
               on_ver, log, CONF.get('transport', 'auto'), WAIT_S).run()

    def helper_events():
        while True:
            ev = H['events'].get()
            try:
                act, msg_id = ev.get('act'), ev.get('msg_id')
                if act == 'done':
                    r = RESP.get(ev.get('rid'))
                    if r:
                        r['result'] = ev.get('result')
                        r['ev'].set()
                    continue
                if msg_id and REPEAT.get('id') == msg_id and act:
                    stop_repeat('stopped')
                if msg_id:
                    enqueue({'op': 'read', 'upto': msg_id})
                    mark_read_local(msg_id)
                if act in QUICK:
                    add_kid_message(QUICK[act])
                if act == 'end_call' and ev.get('id'):
                    call_ui('/api/call/end', {'id': ev['id']})
            except Exception:  # noqa: BLE001
                log('event failed', traceback.format_exc())

    # ------------------------------------------------------------ child's page
    def local_tasks():
        tasks = {r['id']: json.loads(r['data']) for r in q('SELECT * FROM tasks')}
        for r in q('SELECT op FROM outbox ORDER BY at'):
            op = json.loads(r['op'])
            if op['op'] == 'task_add':
                tasks[op['id']] = {'id': op['id'], 'title': op['title'], 'due_at': op.get('due_at'), 'created_by': 'con',
                                   'done_at': None, 'pending': True}
            elif op['op'] == 'task_done' and op['id'] in tasks:
                tasks[op['id']]['done_at'] = op['at'] if op['done'] else None
            elif op['op'] == 'task_del':
                tasks.pop(op['id'], None)
        return sorted(tasks.values(), key=lambda t: (bool(t.get('done_at')), t.get('due_at') or 9e15, t['title']))

    def ui_state():
        msgs = [dict(r) for r in q('SELECT * FROM (SELECT * FROM messages ORDER BY id DESC LIMIT 200) ORDER BY id')]
        for r in q("SELECT op FROM outbox WHERE op LIKE '%\"op\": \"msg\"%' ORDER BY at"):
            op = json.loads(r['op'])
            msgs.append({'id': None, 'sender': op.get('sender', 'con'), 'body': op['text'], 'created_at': op['at'],
                         'pending': True})
        for r in q('SELECT * FROM voice_out ORDER BY at'):
            msgs.append({'id': None, 'sender': 'con', 'body': '', 'audio': 'c-' + r['cid'], 'audio_ms': r['ms'],
                         'created_at': r['at'], 'pending': True})
        for r in q('SELECT * FROM file_out ORDER BY at'):
            msgs.append({'id': None, 'sender': 'con', 'body': '', 'file': 'c-' + r['cid'], 'file_name': r['name'],
                         'file_kind': r['kind'], 'file_size': r['size'], 'created_at': r['at'], 'pending': True})
        rp = ({'id': REPEAT['id'], 'body': REPEAT['body'], 'n': REPEAT['n'], 'name': REPEAT.get('name', 'Bố')}
              if REPEAT.get('stop') else None)
        return {'messages': msgs, 'repeat': rp, 'tasks': local_tasks(), 'online': time.time() - meta('last_ok', 0) < 30,
                'now': now_ms()}

    class UI(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def send(self, code, body, ctype='application/json; charset=utf-8'):
            if not isinstance(body, bytes):
                body = json.dumps(body, ensure_ascii=False).encode()
            self.send_response(code)
            self.send_header('content-type', ctype)
            self.send_header('cache-control', 'no-store')
            self.send_header('content-length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def host_ok(self):
            return self.headers.get('host', '') in (f'127.0.0.1:{PORT}', f'localhost:{PORT}')

        def body(self):
            n = int(self.headers.get('content-length') or 0)
            return json.loads(self.rfile.read(min(n, 65536)) or b'{}')

        def do_GET(self):
            if not self.host_ok():
                return self.send(403, {'error': 'host'})
            p = self.path
            if p in ('/', '/index.html'):
                return self.send(200, open(os.path.join(APP, 'kid.html'), 'rb').read(), 'text/html; charset=utf-8')
            if p.split('?')[0] == '/call':
                return self.send(200, open(os.path.join(APP, 'call.html'), 'rb').read(), 'text/html; charset=utf-8')
            if p == '/icon.png':
                return self.send(200, open(os.path.join(APP, 'icon.png'), 'rb').read(), 'image/png')
            m = re.fullmatch(r'/voice/([\w-]{4,64})', p)
            if m:
                f = voice_file(m.group(1))
                return self.send(200, open(f, 'rb').read(), 'audio/wav') if f else self.send(404, {'error': 'voice'})
            m = re.fullmatch(r'/file/([\w-]{4,64})', p)
            if m:
                f = file_local(m.group(1))
                if not f:
                    return self.send(404, {'error': 'Không tải được tệp'})
                ctype = mimetypes.guess_type(file_name_of(m.group(1)))[0] or 'application/octet-stream'
                # Only photos show inside the page; anything else is a download (never rendered as a page here).
                return self.send(200, open(f, 'rb').read(), ctype if ctype.startswith('image/') and ctype != 'image/svg+xml'
                                 else 'application/octet-stream')
            if p.startswith('/api/call/'):
                return self.send(*call_ui(p, {}))
            if p == '/api/state':
                return self.send(200, ui_state())
            self.send(404, {'error': 'not found'})

        def do_POST(self):
            if not self.host_ok():
                return self.send(403, {'error': 'forbidden'})
            p = self.path
            if p == '/helper/voice':
                if self.headers.get('x-key') != HELPER_KEY:
                    return self.send(403, {'error': 'key'})
                n = int(self.headers.get('content-length') or 0)
                if not 0 < n <= 8 * 1024 * 1024:
                    return self.send(400, {'error': 'size'})
                save_answer(self.rfile.read(n), int(self.headers.get('x-ms') or 0))
                return self.send(200, {'ok': True})
            if p == '/api/file':
                if self.headers.get('x-bo') != '1':
                    return self.send(403, {'error': 'forbidden'})
                n = int(self.headers.get('content-length') or 0)
                if not 0 < n <= FILE_MAX:
                    return self.send(413, {'error': 'Tệp quá lớn (tối đa 10 MB)' if n else 'Tệp trống'})
                add_kid_file(self.rfile.read(n), urllib.parse.unquote(self.headers.get('x-name') or '') or 'tep',
                             self.headers.get('x-kind'))
                return self.send(200, ui_state())
            try:
                b = self.body()
            except ValueError:
                return self.send(400, {'error': 'json'})
            if p.startswith('/helper/'):
                return self.helper(p, b)
            if self.headers.get('x-bo') != '1':
                return self.send(403, {'error': 'forbidden'})
            if p.startswith('/api/call/'):
                return self.send(*call_ui(p, b))
            if p == '/api/send':
                add_kid_message(str(b.get('text', '')))
            elif p == '/api/read':
                last = q1(f"SELECT MAX(id) m FROM messages WHERE sender IN {PARENTS_SQL} AND read_at IS NULL")
                if last and last['m']:
                    mark_read_local(last['m'])
                    enqueue({'op': 'read', 'upto': last['m']})
            elif p == '/api/task':
                title = str(b.get('title', '')).strip()[:200]
                if not title:
                    return self.send(400, {'error': 'Chưa nhập việc'})
                due = b.get('due_at')
                enqueue({'op': 'task_add', 'id': 'c' + secrets.token_urlsafe(8), 'title': title,
                         'due_at': int(due) if due else None})
            elif p == '/api/task/done':
                enqueue({'op': 'task_done', 'id': str(b.get('id')), 'done': bool(b.get('done'))})
            elif p == '/api/task/del':
                enqueue({'op': 'task_del', 'id': str(b.get('id'))})
            elif p == '/api/repeat/stop':
                stop_repeat('stopped')
            else:
                return self.send(404, {'error': 'not found'})
            self.send(200, ui_state())

        def helper(self, p, b):
            # Only the helper (the child's own process) knows this secret file's content.
            if b.get('key') != HELPER_KEY:
                return self.send(403, {'error': 'key'})
            if p == '/helper/sync':
                H['seen'] = time.time()
                if isinstance(b.get('status'), dict):
                    H['status'] = b['status']
                for ev in b.get('events') or []:
                    H['events'].put(ev)
                with H['cv']:
                    if not H['q']:
                        H['cv'].wait(timeout=min(20, float(b.get('wait', 10))))
                    acts, H['q'] = H['q'], []
                H['seen'] = time.time()
                return self.send(200, {'actions': acts})
            if p == '/helper/event':
                H['seen'] = time.time()
                for ev in b.get('events') or []:
                    H['events'].put(ev)
                return self.send(200, {'ok': True})
            return self.send(404, {'error': 'not found'})

    # The helper proves it runs on this machine by reading a key file only the child + SYSTEM can read.
    keyfile = os.path.join(DATA, 'helper.key')
    if not os.path.exists(keyfile):
        open(keyfile, 'w').write(secrets.token_urlsafe(24))
    HELPER_KEY = open(keyfile).read().strip()

    log('Gọi điện - Nhắn tin con (Windows) service', VERSION, 'kid', KID, 'relay', URL)
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', PORT), UI)
    srv.daemon_threads = True
    for fn in (announcer, sampler, syncer, waiter, helper_events):
        threading.Thread(target=fn, daemon=True, name=fn.__name__).start()
    srv.serve_forever()


# ===================================================================================== HELPER
def helper_main():
    import tkinter as tk
    import winsound
    user32, kernel32 = ctypes.windll.user32, ctypes.windll.kernel32
    os.makedirs(os.path.join(os.environ.get('LOCALAPPDATA', DATA), 'KidsTalk'), exist_ok=True)
    key = open(os.path.join(DATA, 'helper.key')).read().strip()
    EV = []            # events for the service
    ACT = queue.Queue()  # actions for the Tk thread
    play_lock = threading.Lock()
    AUD = Hold()       # loud speakers + his media paused while we talk to him
    calls = {}         # call id -> {'proc', 'ringing'}
    STOP = set()       # job ids the service asked to stop
    UIQ = queue.Queue()  # callables to run on the Tk thread
    popups = []

    def send_event(ev):
        """Tell the service at once (the long poll may be waiting); keep it for the next poll on failure."""
        def go():
            try:
                req = urllib.request.Request(BASE + '/helper/event', method='POST',
                                             data=json.dumps({'key': key, 'events': [ev]}).encode(),
                                             headers={'content-type': 'application/json'})
                urllib.request.urlopen(req, timeout=10).read()
            except Exception:  # noqa: BLE001
                EV.append(ev)
        threading.Thread(target=go, daemon=True).start()

    def done(rid, result=None):
        STOP.discard(rid)
        if rid:
            send_event({'act': 'done', 'rid': rid, 'result': result})

    # ---------------- what is in front
    class LASTINPUTINFO(ctypes.Structure):
        _fields_ = [('cbSize', W.UINT), ('dwTime', W.DWORD)]

    def proc_name(pid):
        h = kernel32.OpenProcess(0x1000, False, pid)   # PROCESS_QUERY_LIMITED_INFORMATION
        if not h:
            return ''
        try:
            buf, n = ctypes.create_unicode_buffer(520), W.DWORD(520)
            return os.path.basename(buf.value) if kernel32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(n)) else ''
        finally:
            kernel32.CloseHandle(h)

    FRIENDLY = {'msedge.exe': 'Microsoft Edge', 'chrome.exe': 'Google Chrome', 'firefox.exe': 'Firefox',
                'explorer.exe': 'File Explorer', 'winword.exe': 'Word', 'excel.exe': 'Excel', 'powerpnt.exe': 'PowerPoint',
                'code.exe': 'VS Code', 'robloxplayerbeta.exe': 'Roblox', 'minecraft.windows.exe': 'Minecraft',
                'applicationframehost.exe': 'Ứng dụng Windows'}
    STRIP = re.compile(r'\s+[-–—]\s+(?:[^-–—]*\s[-–—]\s)?(Microsoft\u200b? Edge|Google Chrome|Mozilla Firefox)$')

    def status():
        lii = LASTINPUTINFO(ctypes.sizeof(LASTINPUTINFO), 0)
        user32.GetLastInputInfo(ctypes.byref(lii))
        idle = max(0, (kernel32.GetTickCount() - lii.dwTime) // 1000)
        hwnd = user32.GetForegroundWindow()
        pid = W.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        exe = proc_name(pid.value).lower() if hwnd else ''
        n = user32.GetWindowTextLengthW(hwnd)
        buf = ctypes.create_unicode_buffer(n + 1)
        user32.GetWindowTextW(hwnd, buf, n + 1)
        locked = exe in ('lockapp.exe', 'logonui.exe') or not hwnd
        return {'idle_s': idle, 'locked': locked, 'app': FRIENDLY.get(exe, exe[:-4] if exe.endswith('.exe') else exe or '?'),
                'title': STRIP.sub('', buf.value)[:160]}

    # ---------------- sound
    def play(paths, repeat=1, rid=None):
        """Play WAVs one after another; stops at once when the service stops job `rid`."""
        stopped = lambda: rid is not None and rid in STOP
        with play_lock:
            for i in range(repeat):
                if i:
                    t = time.time() + 1.5
                    while time.time() < t:
                        if stopped():
                            return
                        time.sleep(0.1)
                for p in paths:
                    if stopped():
                        return
                    if not (p and os.path.exists(p)):
                        continue
                    try:
                        with wave.open(p) as w:
                            dur = w.getnframes() / w.getframerate()
                    except Exception:  # noqa: BLE001
                        dur = 5
                    winsound.PlaySound(p, winsound.SND_FILENAME | winsound.SND_ASYNC)
                    end = time.time() + dur + 0.15
                    while time.time() < end:
                        if stopped():
                            winsound.PlaySound(None, 0)
                            return
                        time.sleep(0.05)

    # ---------------- his spoken answer (Silero VAD, like the Ubuntu agent)
    class Vad:
        FRAME = 512

        def __init__(self):
            import numpy as np
            self.np = np
            self.sess = None
            try:
                import onnxruntime as ort
                o = ort.SessionOptions()
                o.inter_op_num_threads = o.intra_op_num_threads = 1
                self.sess = ort.InferenceSession(VAD_MODEL, o, providers=['CPUExecutionProvider'])
            except Exception as e:  # noqa: BLE001
                log('silero vad unavailable, using loudness', repr(e))
            self.reset()

        def reset(self):
            np = self.np
            self.state = np.zeros((2, 1, 128), dtype=np.float32)
            self.ctx = np.zeros((1, 64), dtype=np.float32)
            self.floor = None

        def prob(self, x):
            np = self.np
            if self.sess is None:
                rms = float(np.sqrt(np.mean(x * x)) + 1e-9)
                self.floor = rms if self.floor is None else min(self.floor * 1.002, rms) if rms < self.floor * 3 else self.floor
                return 1.0 if rms > max(0.01, self.floor * 4) else 0.0
            inp = np.concatenate([self.ctx, x[None, :]], axis=1)
            out, self.state = self.sess.run(None, {'input': inp, 'state': self.state, 'sr': np.array(16000, dtype=np.int64)})
            self.ctx = inp[:, -64:]
            return float(out[0][0])

    VAD = {}

    def record(a, rid):
        """Record until `silence` s of quiet. Returns (wav bytes, ms) or (None, 0)."""
        import io
        import numpy as np
        import sounddevice as sd
        vad = VAD.get('v') or VAD.setdefault('v', Vad())
        vad.reset()
        fps = 16000 / Vad.FRAME
        gain, sp = float(a.get('gain', 2)), float(a.get('speech_p', 0.7))
        pre, frames = [], []
        started, run, quiet, n, speech = False, 0, 0, 0, 0
        with sd.InputStream(samplerate=16000, channels=1, dtype='int16', blocksize=Vad.FRAME) as st:
            while True:
                if rid in STOP:
                    return None, 0
                data, _ = st.read(Vad.FRAME)
                x = np.clip(data[:, 0].astype(np.float32) * gain, -32767, 32767)
                n += 1
                p = vad.prob(x / 32768.0)
                if not started:
                    pre = (pre + [x])[-10:]
                    run = run + 1 if p > sp else 0
                    if run >= 5:
                        started, frames, pre, speech = True, pre, [], run
                    elif n > float(a.get('wait', 10)) * fps:
                        break
                    continue
                frames.append(x)
                quiet = 0 if p > 0.35 else quiet + 1
                if p > sp:
                    speech += 1
                if quiet > float(a.get('silence', 2)) * fps or len(frames) > float(a.get('max', 60)) * fps:
                    break
        if not started or speech < 0.5 * fps:
            return None, 0
        keep = len(frames) - max(0, quiet - int(0.4 * fps))
        y = np.concatenate(frames[:keep])
        peak = float(np.percentile(np.abs(y), 99.9)) or 1.0
        g = min(4.0, 0.85 * 32767 / peak)
        if g > 1.05:
            y = np.clip(y * g, -32767, 32767)
        pcm = y.astype(np.int16).tobytes()
        buf = io.BytesIO()
        with wave.open(buf, 'wb') as w:
            w.setnchannels(1), w.setsampwidth(2), w.setframerate(16000), w.writeframes(pcm)
        return buf.getvalue(), int(len(pcm) / 2 / 16)

    LISTENING = {}

    def listen(a, note):
        rid, sent = a.get('rid'), False
        LISTENING['rid'] = rid
        AUD.hold()
        try:
            play([a.get('beep')], rid=rid)
            data, ms = record(a, rid)
            if data:
                req = urllib.request.Request(BASE + '/helper/voice', data=data, method='POST',
                                             headers={'content-type': 'audio/wav', 'x-key': key, 'x-ms': str(ms)})
                urllib.request.urlopen(req, timeout=30).read()
                sent = True
                UIQ.put(lambda: popup('Đã gửi cho bố ✓', f'Ghi âm {round(ms / 1000)} giây', [], close_after=4000))
        except Exception:  # noqa: BLE001
            log('listen failed', traceback.format_exc())
        finally:
            AUD.release()
            UIQ.put(lambda: close(note))
            done(rid, sent)

    def close(w):
        try:
            w.destroy()
        except Exception:  # noqa: BLE001
            pass

    def edge(args):
        return subprocess.Popen([EDGE] + args, creationflags=0x08000000)   # CREATE_NO_WINDOW

    # ---------------- popups (Tk main thread)
    root = tk.Tk()
    root.withdraw()

    def popup(title, body, buttons, msg_id=None, call_id=None, close_after=None):
        w = tk.Toplevel(root)
        w.overrideredirect(True)
        w.attributes('-topmost', True)
        w.configure(bg='#1f6feb', padx=2, pady=2)
        f = tk.Frame(w, bg='white', padx=14, pady=12)
        f.pack(fill='both', expand=True)
        tk.Label(f, text=title, font=('Segoe UI', 13, 'bold'), bg='white', fg='#1b1f24', anchor='w').pack(fill='x')
        tk.Label(f, text=body, font=('Segoe UI', 12), bg='white', fg='#1b1f24', wraplength=360, justify='left',
                 anchor='w').pack(fill='x', pady=(4, 10))
        row = tk.Frame(f, bg='white')
        row.pack(fill='x')

        def press(act):
            close(w)
            if act == 'stop_listen':
                STOP.add(LISTENING.get('rid'))
                return
            send_event({'act': act, 'msg_id': msg_id, 'id': call_id})
            if act == 'open':
                edge([f'--app={BASE}/'])

        for act, label in buttons:
            tk.Button(row, text=label, font=('Segoe UI', 10), relief='flat', bg='#e9ecef', activebackground='#d0d7de',
                      padx=8, pady=4, command=lambda a=act: press(a)).pack(side='left', padx=(0, 6))
        if not buttons and not call_id:
            tk.Button(row, text='Đóng', font=('Segoe UI', 10), relief='flat', bg='#e9ecef', padx=8, pady=4,
                      command=lambda: close(w)).pack(side='left')
        w.update_idletasks()
        # stack above the popups still open
        popups[:] = [x for x in popups if x.winfo_exists()]
        y = w.winfo_screenheight() - 72
        for x in popups:
            y -= x.winfo_height() + 10
        w.geometry(f'+{w.winfo_screenwidth() - w.winfo_reqwidth() - 24}+{max(10, y - w.winfo_reqheight())}')
        popups.append(w)
        w.lift()
        if close_after:
            w.after(close_after, lambda: close(w))
        return w

    # ---------------- actions
    def ring_loop(cid, path, maxs):
        c = calls[cid]
        end = time.time() + maxs
        winsound.PlaySound(path, winsound.SND_FILENAME | winsound.SND_ASYNC | winsound.SND_LOOP)
        while time.time() < end and c.get('ringing'):
            time.sleep(0.2)
        if c.get('ringing') or calls.get(cid) is not c:
            pass
        winsound.PlaySound(None, 0)
        c['ringing'] = False

    def do(a):
        k = a.get('kind')
        if k == 'notify':
            popup(a['title'], a['body'], a.get('buttons') or [], a.get('msg_id'))
        elif k == 'play':
            def go():
                AUD.hold()
                try:
                    play(a['paths'], a.get('repeat', 1), a.get('rid'))
                finally:
                    AUD.release()
                done(a.get('rid'))
            threading.Thread(target=go, daemon=True).start()
        elif k == 'stop':
            STOP.add(a.get('target'))
            winsound.PlaySound(None, 0)
        elif k == 'listen':
            note = popup('🎤 Bố đang nghe con nói…', 'Con nói đi. Im 2 giây là tự gửi cho bố.', [['stop_listen', 'Thôi']])
            threading.Thread(target=listen, args=(a, note), daemon=True).start()
        elif k == 'ring':
            cid = a['id']
            calls[cid] = {'ringing': True}
            threading.Thread(target=AUD.hold, daemon=True).start()
            threading.Thread(target=ring_loop, args=(cid, a['ring'], a.get('max', 58)), daemon=True).start()   # ring at once
            edge([f'--app={a["url"]}'])
            calls[cid]['note'] = popup(f'📞 {a["name"]} đang gọi', 'Bấm Nghe trên cửa sổ cuộc gọi', [], call_id=cid)
        elif k == 'ring_stop' and a['id'] in calls:
            calls[a['id']]['ringing'] = False
            winsound.PlaySound(None, 0)
            n = calls[a['id']].pop('note', None)
            if n:
                n.destroy()
        elif k == 'call_auto':
            cid = a['id']

            def go():
                play(a.get('paths') or [])
                d = os.path.join(os.environ['LOCALAPPDATA'], 'KidsTalk', 'edgecall')
                calls[cid]['proc'] = edge(['--headless=new', f'--user-data-dir={d}', '--no-first-run',
                                           '--use-fake-ui-for-media-stream', '--autoplay-policy=no-user-gesture-required',
                                           a['url']])
            calls[cid] = {}
            threading.Thread(target=AUD.hold, daemon=True).start()
            calls[cid]['note'] = popup(f'📞 {a["name"]} đang nói chuyện với con', 'Máy tự nghe máy. Bấm Kết thúc để dừng.',
                                       [['end_call', 'Kết thúc']], call_id=cid)
            threading.Thread(target=go, daemon=True).start()
        elif k == 'call_end' and a['id'] in calls:
            c = calls.pop(a['id'])
            c['ringing'] = False
            threading.Thread(target=AUD.release, kwargs={'now': True}, daemon=True).start()
            winsound.PlaySound(None, 0)
            if c.get('note'):
                try:
                    c['note'].destroy()
                except tk.TclError:
                    pass
            p = c.get('proc')
            if p and p.poll() is None:
                subprocess.run(['taskkill', '/T', '/F', '/PID', str(p.pid)], capture_output=True,
                               creationflags=0x08000000)
        elif k == 'shot':
            def grab():
                try:
                    from PIL import ImageGrab
                    im = ImageGrab.grab(all_screens=True).convert('RGB')
                    im.thumbnail((1600, 1600))
                    im.save(a['path'] + '.tmp', 'JPEG', quality=72)
                    os.replace(a['path'] + '.tmp', a['path'])
                except Exception:  # noqa: BLE001
                    log('shot failed', traceback.format_exc())
            threading.Thread(target=grab, daemon=True).start()

    def pump():
        try:
            while True:
                UIQ.get_nowait()()
        except queue.Empty:
            pass
        except Exception:  # noqa: BLE001
            log('ui failed', traceback.format_exc())
        try:
            while True:
                a = ACT.get_nowait()
                try:
                    do(a)
                except Exception:  # noqa: BLE001
                    log('action failed', a.get('kind'), traceback.format_exc())
        except queue.Empty:
            pass
        root.after(200, pump)

    def net():
        while True:
            try:
                evs = EV[:]
                del EV[:len(evs)]
                body = json.dumps({'key': key, 'status': status(), 'events': evs, 'wait': 10}).encode()
                req = urllib.request.Request(BASE + '/helper/sync', data=body, method='POST',
                                             headers={'content-type': 'application/json', 'host': f'127.0.0.1:{PORT}'})
                with urllib.request.urlopen(req, timeout=30) as r:
                    for a in json.loads(r.read()).get('actions', []):
                        ACT.put(a)
            except Exception as e:  # noqa: BLE001
                log('helper sync failed', repr(e))
                time.sleep(3)

    log('helper start', os.environ.get('USERNAME'))
    threading.Thread(target=net, daemon=True).start()
    root.after(200, pump)
    root.mainloop()


if __name__ == '__main__':
    if MODE == 'helper':
        helper_main()
    elif MODE == 'play':
        play_main(sys.argv[2:])
    else:
        service_main()
