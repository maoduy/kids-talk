#!/usr/bin/env python3
"""Gọi điện - Nhắn tin con — the parents' computer program (Linux, runs as the parent, no admin rights).

It lets a child's call ring on Bố's or Mẹ's computer even when the web app is not open:
- long-polls the relay (/api/wait) with an app token "pt_…" (the same token as the parents' phone app)
- a child calls this parent (or both parents): rings in a loop and shows a notification with Nghe / Từ chối;
  Nghe opens a small call window (Chrome --app) on http://127.0.0.1:<port>/call
- a call nobody answered (also one from while this computer was off or asleep) stays on screen as a missed call,
  with Gọi lại
Config: ~/.config/kids-talk/parent.json {"url", "token", "key" (family key, if encryption is on), "who", "port"}.
"""
import base64
import hashlib
import http.server
import json
import math
import os
import random
import re
import shutil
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

HOME = os.path.expanduser('~')
CONF_PATH = os.environ.get('KT_PARENT_CONF', os.path.join(HOME, '.config/kids-talk/parent.json'))
CONF = json.load(open(CONF_PATH))
URL = CONF['url'].rstrip('/')
TOKEN = CONF['token']
PORT = int(CONF.get('port', 8766))
WHO = CONF.get('who', 'bo')
STATE_DIR = os.path.join(HOME, '.local/share/kids-talk')
STATE_PATH = os.path.join(STATE_DIR, 'parent-state.json')
HERE = os.path.dirname(os.path.abspath(__file__))
NAME = {'bo': 'Bố', 'me': 'Mẹ', 'con': 'Con'}
RING_MAX = 62        # the relay gives up at 60 s
WAIT_S = 55         # the relay holds the long-poll up to 55 s
os.makedirs(STATE_DIR, exist_ok=True)


def log(*a):
    print(time.strftime('%H:%M:%S'), *a, flush=True)


# ---------------------------------------------------------------- end-to-end encryption (same as the agents)
FKEY = CONF.get('key') or ''
E2E_AAD = b'kids-talk/1'
_AES = None
if FKEY:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM   # apt install python3-cryptography
    _raw = base64.urlsafe_b64decode(FKEY + '=' * (-len(FKEY) % 4))
    assert len(_raw) == 32, 'family key must be 32 bytes'
    _AES = AESGCM(_raw)


def enc_text(s):
    if not _AES or not s:
        return s
    iv = os.urandom(12)
    return 'e1:' + base64.urlsafe_b64encode(iv + _AES.encrypt(iv, s.encode(), E2E_AAD)).rstrip(b'=').decode()


def open_text(s):
    """Plain text of an "e1:" string. With a key, plaintext SDP is refused: only the relay could have written it."""
    if isinstance(s, str) and s.startswith('e1:'):
        if not _AES:
            return None
        try:
            b = base64.urlsafe_b64decode(s[3:] + '=' * (-len(s[3:]) % 4))
            return _AES.decrypt(b[:12], b[12:], E2E_AAD).decode()
        except Exception:  # noqa: BLE001
            return None
    return None if (_AES and s) else s


# ---------------------------------------------------------------- relay
def relay(method, path, body=None, timeout=15):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(URL + path, data=data, method=method, headers={
        'authorization': f'Bearer {TOKEN}', 'content-type': 'application/json', 'user-agent': 'kids-talk-parent/1'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b'{}')
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b'{}')
        except Exception:  # noqa: BLE001
            return e.code, {'error': str(e.code)}
    except Exception as e:  # noqa: BLE001
        return 0, {'error': f'Mất mạng ({e.__class__.__name__})'}


def load_state():
    try:
        return json.load(open(STATE_PATH))
    except Exception:  # noqa: BLE001
        return {}


def save_state(st):
    tmp = STATE_PATH + '.tmp'
    json.dump(st, open(tmp, 'w'))
    os.replace(tmp, STATE_PATH)


# ---------------------------------------------------------------- sound
def ring_path():
    p = os.path.join(STATE_DIR, 'ring.wav')
    if os.path.exists(p):
        return p
    rate, frames = 22050, bytearray()
    for f, ms in ((988, 400), (0, 120), (784, 400), (0, 1100)):   # ~2 s: two tones then a pause (as on the kids' computers)
        n = int(rate * ms / 1000)
        for i in range(n):
            env = min(1, i / 200, (n - i) / 400)
            v = int(0.6 * 32767 * env * (math.sin(2 * math.pi * f * i / rate) + 0.3 * math.sin(4 * math.pi * f * i / rate)) / 1.3) if f else 0
            frames += struct.pack('<h', v)
    with wave.open(p, 'wb') as w:
        w.setnchannels(1), w.setsampwidth(2), w.setframerate(rate), w.writeframes(bytes(frames))
    return p


PLAYER = next(([p] for p in ('pw-play', 'paplay', 'aplay') if shutil.which(p)), None)


def ring_until(stop):
    """Play the ring tone again and again until stop() is true (checked every 0.2 s, so it stops at once)."""
    if not PLAYER:
        return
    ring = ring_path()
    while not stop():
        pr = subprocess.Popen(PLAYER + [ring], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        while pr.poll() is None:
            if stop():
                pr.kill()
                return
            time.sleep(0.2)


# ---------------------------------------------------------------- notifications (notify-send, libnotify 0.8)
def notify(title, body, actions=(), urgency='critical', replace=None, on_action=None):
    """Show a notification; returns its id. on_action(name) runs in a thread when the parent clicks
    (name 'default' = the notification itself, '' = dismissed)."""
    cmd = ['notify-send', '-a', 'Gọi điện - Nhắn tin con', '-u', urgency, '-i', os.path.join(HERE, 'icon.png'), '-p']
    if replace:
        cmd += ['-r', str(replace)]
    if on_action:
        cmd += ['--wait', '-A', 'default=Mở']
        for k, v in actions:
            cmd += ['-A', f'{k}={v}']
    try:
        pr = subprocess.Popen(cmd + [title, body], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    except FileNotFoundError:
        log('notify-send is missing (apt install libnotify-bin)')
        return None
    nid = (pr.stdout.readline() or '').strip()

    def wait():
        out = (pr.stdout.read() or '').strip()
        pr.wait()
        if on_action:
            try:
                on_action(out.splitlines()[-1] if out else '')
            except Exception:  # noqa: BLE001
                traceback.print_exc()
    threading.Thread(target=wait, daemon=True).start()
    return int(nid) if nid.isdigit() else None


def close_note(nid):
    if nid:
        subprocess.run(['gdbus', 'call', '--session', '--dest', 'org.freedesktop.Notifications',
                        '--object-path', '/org/freedesktop/Notifications',
                        '--method', 'org.freedesktop.Notifications.CloseNotification', str(nid)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


# ---------------------------------------------------------------- call window
BROWSER = next((b for b in ('google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser') if shutil.which(b)), None)


def app_window(url, size):
    if not BROWSER:
        subprocess.Popen(['xdg-open', url])   # a tab in the default browser (asks for the mic once)
        return
    # Its own profile, only for these windows (the call window and the parents' web app): the mic and camera
    # are allowed without a prompt (the camera still only starts from a button), the login stays here.
    prof = os.path.join(STATE_DIR, 'chrome')
    subprocess.Popen([BROWSER, f'--user-data-dir={prof}', '--no-first-run', '--no-default-browser-check',
                      '--ozone-platform-hint=auto', '--use-fake-ui-for-media-stream', '--autoplay-policy=no-user-gesture-required',
                      f'--window-size={size}', f'--app={url}'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def open_window(query):
    app_window(f'http://127.0.0.1:{PORT}/call?{query}', '440,620')


def open_app():
    """The parents' web app (messages, tasks, computers) in its own window: the dock icon, at login, a notification.
    The first time, the family key goes along in the #fragment (never sent to the relay) so only the passkey
    login is left to do."""
    flag = os.path.join(STATE_DIR, 'app-key-given')
    url = URL + '/'
    if FKEY and not os.path.exists(flag):
        url += '#k=' + FKEY
        open(flag, 'w').close()
    app_window(url, '1100,800')


# ---------------------------------------------------------------- calls
LOCK = threading.Lock()
RINGING = {}      # call id -> {'note': nid, 'stop': bool}
DEVICES = {}      # device id -> child's name
MISSED = {}       # device id -> {'n': count, 'note': nid, 'at': ms}
WINDOW = {'id': None}   # the call open in the window (stops the ring here)


def kid_name(dev):
    return DEVICES.get(dev) or 'Con'


def start_ring(c):
    cid, name = c['id'], kid_name(c.get('device'))
    who = ' (gọi cả Bố và Mẹ)' if not c.get('target') else ''
    R = {'stop': False, 'note': None}
    RINGING[cid] = R
    end = time.time() + RING_MAX

    def act(a):
        if a in ('answer', 'answer_cam'):
            answer(cid, a == 'answer_cam')
        elif a == 'decline':
            R['stop'] = True
            relay('POST', f'/api/call/{cid}/end', {})
        elif a == 'default':
            R['stop'] = True
            WINDOW['id'] = cid
            open_window(urllib.parse.urlencode({'id': cid, 'name': name}))
    R['note'] = notify(f'📞 {name} đang gọi{who}', 'Bấm Nghe để nói chuyện',
                       actions=(('answer', '📞 Nghe'), ('answer_cam', '📹 Nghe có hình'), ('decline', 'Từ chối')),
                       on_action=act)
    log('ringing', cid, name)
    threading.Thread(target=ring_until, args=(lambda: R['stop'] or time.time() > end or WINDOW['id'] == cid,), daemon=True).start()

    def watch():
        # Poll this call while it rings: it stops ringing at once when the child hangs up or the other parent answers
        # (and the poll makes the relay notice a child who went away).
        while not R['stop'] and time.time() < end:
            time.sleep(2)
            s, j = relay('GET', f'/api/call/{cid}', timeout=8)
            if s == 404 or (s == 200 and j.get('state') != 'ringing'):
                with LOCK:
                    stop_ring(cid)
                return
    threading.Thread(target=watch, daemon=True).start()
    if CONF.get('popup'):
        act('default')


def answer(cid, cam=False):
    R = RINGING.get(cid)
    if R:
        R['stop'] = True
        close_note(R['note'])
    WINDOW['id'] = cid
    c = CALLS.get(cid) or {}
    q = {'id': cid, 'name': kid_name(c.get('device')), 'answer': 1}
    if cam:
        q['cam'] = 1
    open_window(urllib.parse.urlencode(q))


def stop_ring(cid):
    R = RINGING.pop(cid, None)
    if R:
        R['stop'] = True
        close_note(R['note'])


def show_missed(c):
    dev = c.get('device')
    name = kid_name(dev)
    m = MISSED.setdefault(dev, {'n': 0, 'note': None, 'at': 0})
    m['n'] += 1
    m['at'] = c.get('ended_at') or c.get('created_at') or 0
    when = time.strftime('%H:%M', time.localtime(c.get('created_at', 0) / 1000))
    day = time.strftime('%d/%m', time.localtime(c.get('created_at', 0) / 1000))
    if day != time.strftime('%d/%m'):
        when += f' ngày {day}'
    title = f'📞 Cuộc gọi nhỡ từ {name}' if m['n'] == 1 else f'📞 {m["n"]} cuộc gọi nhỡ từ {name}'
    to = '' if not c.get('target') else f' (gọi {NAME.get(c["target"], "")})'
    body = f'Lúc {when}{to}' if c.get('reason') != 'cancelled' else f'Lúc {when}{to}, con gọi rồi tắt máy'

    gen = m['gen'] = m.get('gen', 0) + 1

    def act(a):
        if MISSED.get(dev) is not m or m.get('gen') != gen:
            return   # an older notification, replaced by this newer one
        if a in ('back', 'default'):
            MISSED.pop(dev, None)
            if a == 'back':
                open_window(urllib.parse.urlencode({'out': 1, 'device': dev, 'name': name}))
            else:
                open_app()
        elif a == '':
            MISSED.pop(dev, None)   # dismissed
    old = m['note']
    m['note'] = notify(title, body, actions=(('back', '📞 Gọi lại'),), on_action=act)
    close_note(old)
    log('missed', c.get('id'), name)


CALLS = {}


def on_state(j, st):
    for d in j.get('devices') or []:
        DEVICES[d['id']] = d.get('name') or d['id']
    open_ids = set()
    for c in j.get('calls') or []:
        CALLS[c['id']] = c
        if c.get('dir') == 'up' and c.get('state') == 'ringing':
            open_ids.add(c['id'])
            if c['id'] not in RINGING and c['id'] not in st.setdefault('rang', []):
                st['rang'] = (st['rang'] + [c['id']])[-50:]
                start_ring(c)
    for cid in list(RINGING):
        if cid not in open_ids:
            stop_ring(cid)
    for c in j.get('missed') or []:
        st['missed_since'] = max(st.get('missed_since', 0), c.get('ended_at') or 0)
        if c['id'] in st.setdefault('shown', []):
            continue
        st['shown'] = (st['shown'] + [c['id']])[-100:]
        if WINDOW['id'] != c['id']:
            show_missed(c)


def revoked():
    log('the app token was revoked (Cài đặt → Ứng dụng của bố mẹ): pair this computer again')
    notify('Gọi điện - Nhắn tin con', 'Máy tính này đã bị gỡ khỏi gia đình, cần ghép lại', urgency='normal')
    time.sleep(3600)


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


def main_loop():
    st = load_state()
    # First start: only calls missed from now on (no flood of old ones).
    st.setdefault('missed_since', int(time.time() * 1000))
    changed = threading.Event()
    changed.set()
    w = Waiter(URL, '/api', {'Authorization': f'Bearer {TOKEN}', 'user-agent': 'kids-talk-parent/1'},
               lambda _v: changed.set(), log, CONF.get('transport', 'auto'), WAIT_S, on_auth=revoked)
    threading.Thread(target=w.run, daemon=True, name='waiter').start()
    while True:
        changed.wait(300)   # a safety refresh every 5 min
        changed.clear()
        s, j = relay('GET', f'/api/state?since=999999999999&missed_since={st["missed_since"]}')
        if s != 200:
            log('state failed', s)
            time.sleep(600 if s == 401 else 5)
            changed.set()
            continue
        with LOCK:
            on_state(j, st)
        save_state(st)


# ---------------------------------------------------------------- local page for the call window
def call_ui(path, b):
    if path == '/api/call/ice':
        return relay('GET', '/api/ice')
    if path.startswith('/api/call/info'):
        cid = urllib.parse.parse_qs(urllib.parse.urlparse(path).query).get('id', [''])[0]
        if not re.fullmatch(r'[\w-]{4,40}', cid):
            return 400, {'error': 'id'}
        s, j = relay('GET', f'/api/call/{cid}')
        if s == 200:
            for k in ('offer', 'answer'):
                if j.get(k):
                    j[k] = open_text(j[k])
                    if j[k] is None:
                        return 409, {'error': 'Không giải mã được cuộc gọi (khóa gia đình khác?)'}
            if j.get('state') != 'ringing':
                stop_ring(cid)
            j['me'] = WHO
        return s, j
    if path == '/api/call/start':
        dev = str(b.get('device') or '')
        s, j = relay('POST', '/api/call', {'offer': enc_text(b.get('offer')), 'device': dev, 'auto': False,
                                           'trickle': b.get('trickle') is True})
        if s == 200:
            WINDOW['id'] = j.get('id')
            MISSED.pop(dev, None)
        return s, j
    cid = str(b.get('id', ''))
    if not re.fullmatch(r'[\w-]{4,40}', cid):
        return 400, {'error': 'id'}
    if path == '/api/call/answer':
        stop_ring(cid)
        return relay('POST', f'/api/call/{cid}/answer', {'answer': enc_text(b.get('answer')), 'from': b.get('from')})
    if path == '/api/call/sdp':   # trickle ICE: our SDP again with more candidates
        return relay('POST', f'/api/call/{cid}/sdp', {'sdp': enc_text(b.get('sdp')), 'from': b.get('from')})
    if path == '/api/call/end':
        stop_ring(cid)
        if WINDOW['id'] == cid:
            WINDOW['id'] = None
        return relay('POST', f'/api/call/{cid}/end', {'via': b.get('via'), 'from': b.get('from')})
    return 404, {'error': 'not found'}


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _ok_host(self):
        return self.headers.get('host') in (f'127.0.0.1:{PORT}', f'localhost:{PORT}')

    def _send(self, code, body, ctype='application/json; charset=utf-8'):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header('content-type', ctype)
        self.send_header('cache-control', 'no-store')
        self.send_header('content-length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if not self._ok_host():
            return self._send(403, {'error': 'host'})
        p = self.path
        if p.startswith('/call'):
            return self._send(200, open(os.path.join(HERE, 'call.html'), 'rb').read(), 'text/html; charset=utf-8')
        if p == '/icon.png':
            return self._send(200, open(os.path.join(HERE, 'icon.png'), 'rb').read(), 'image/png')
        if p.startswith('/api/call/'):
            return self._send(*call_ui(p, {}))
        self._send(404, {'error': 'not found'})

    def do_POST(self):
        # x-bo: a custom header, so another web page cannot post here (it would need a CORS preflight).
        if not self._ok_host() or self.headers.get('x-bo') != '1':
            return self._send(403, {'error': 'forbidden'})
        n = int(self.headers.get('content-length') or 0)
        try:
            b = json.loads(self.rfile.read(n) or b'{}')
        except Exception:  # noqa: BLE001
            b = {}
        if self.path.startswith('/api/call/'):
            return self._send(*call_ui(self.path, b))
        self._send(404, {'error': 'not found'})


def main():
    if '--window' in sys.argv:   # the app's launcher (dock, app grid, login)
        return open_app()
    if '--test-ring' in sys.argv:
        t = time.time() + 6
        notify('📞 Thử chuông', 'Gọi điện - Nhắn tin con trên máy tính này', urgency='normal')
        return ring_until(lambda: time.time() > t)
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', PORT), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    log(f'kids-talk parent ({NAME.get(WHO, WHO)}) → {URL}, call window on :{PORT}')
    while True:
        try:
            main_loop()
        except Exception:  # noqa: BLE001
            traceback.print_exc()
            time.sleep(5)


if __name__ == '__main__':
    main()
