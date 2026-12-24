"""Cloud saves on a Nextcloud server (dm/host/save_sync_webdav.m) against a small WebDAV server that answers as Nextcloud does: ETags, If-Match / If-None-Match (412),
MKCOL (405 when there, 409 without the folder above). Real save_sync.c, two devices as two save folders. No keychain: the sign-in goes in by DM_SAVE_SYNC_AUTH_FD."""
import base64, hashlib, http.server, json, os, subprocess, tempfile, threading, unittest
from pathlib import Path

HOST = Path(__file__).resolve().parents[1]
TITLE = '0100000000010000'
ROOT = '/remote.php/dav/files/chris/nxnative%20Saves'
SAVE, NOTE = f'{ROOT}/{TITLE}/save.dmsync', f'{ROOT}/{TITLE}/save.txt'


class Server(http.server.ThreadingHTTPServer):
    def __init__(self):
        super().__init__(('127.0.0.1', 0), Handler)
        self.files, self.dirs, self.log, self.mode, self.n = {}, {'/remote.php/dav/files/chris'}, [], '', 0


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass

    def answer(self, code, body=b'', **h):
        self.send_response(code)
        for k, v in h.items(): self.send_header(k, v)
        self.send_header('Content-Length', str(len(body))); self.end_headers()
        if self.command != 'HEAD': self.wfile.write(body)

    def handle_any(self):
        s = self.server; body = self.rfile.read(int(self.headers.get('Content-Length') or 0)); p = self.path.rstrip('/')
        s.log.append((self.command, p))
        if s.mode == 'login page': return self.answer(200, b'<html>sign in</html>')
        if s.mode == 'maintenance': return self.answer(503)
        if s.mode == 'redirect': return self.answer(302, Location=f'http://localhost:{s.server_port}/stolen')
        if self.headers.get('Authorization') != 'Basic ' + base64.b64encode(b'chris:app-pw').decode(): return self.answer(401)
        up = p.rsplit('/', 1)[0]; now = s.files.get(p)
        if self.command == 'MKCOL':
            if p in s.dirs: return self.answer(405)
            if up not in s.dirs: return self.answer(409)
            s.dirs.add(p); return self.answer(201)
        if self.command in ('GET', 'HEAD'):
            return self.answer(200, now[0], ETag=now[1]) if now else self.answer(404)
        if self.command == 'PUT':
            if up not in s.dirs: return self.answer(409)
            want = self.headers.get('If-Match')
            if (want and (not now or now[1] != want)) or (self.headers.get('If-None-Match') == '*' and now): return self.answer(412)
            s.n += 1; tag = f'"{hashlib.md5(body).hexdigest()}{s.n}"'; s.files[p] = (body, tag)
            return self.answer(204 if now else 201, ETag=tag)
        self.answer(405)
    do_GET = do_HEAD = do_PUT = do_MKCOL = handle_any


class WebDAV(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.TemporaryDirectory(); cls.exe = Path(cls.dir.name) / 't'
        r = subprocess.run(['xcrun', '-sdk', 'macosx', 'clang', '-O1', '-fobjc-arc', '-Wall', '-Werror', '-Wno-unused-function', '-I', HOST, '-o', cls.exe, Path(__file__).with_name('t_save_sync_webdav.m'),
                            *(HOST / f for f in ('save_sync.c', 'save_sync_apple.m', 'save_sync_webdav.m')), '-framework', 'Foundation', '-framework', 'Security'], capture_output=True, text=True)
        assert r.returncode == 0, r.stderr

    @classmethod
    def tearDownClass(cls): cls.dir.cleanup()

    def setUp(self):
        self.s = Server(); threading.Thread(target=self.s.serve_forever, daemon=True).start()
        self.tmp = Path(tempfile.mkdtemp(dir=self.dir.name)); self.url = f'http://127.0.0.1:{self.s.server_port}{ROOT}'
        self.addCleanup(self.s.server_close); self.addCleanup(self.s.shutdown)

    def run_as(self, device, cmd, *more, password='app-pw', url=None, auth_for=None, **env):
        d = self.tmp / device; d.mkdir(exist_ok=True)
        with tempfile.TemporaryFile() as f:
            f.write(json.dumps({'folder': auth_for or self.url, 'user': 'chris', 'password': password}).encode()); f.flush()
            r = subprocess.run([self.exe, cmd, d / 'save', TITLE, *map(str, more)], capture_output=True, text=True, timeout=90, pass_fds=[f.fileno()],
                               env={'PATH': '/usr/bin:/bin', 'HOME': str(d), 'TMPDIR': str(d), 'DM_SAVE_SYNC': url or self.url, 'DM_SAVE_SYNC_AUTH_FD': str(f.fileno()), **env})
        self.assertNotIn('app-pw', r.stderr + r.stdout)
        self.err = r.stderr
        return r.stdout.strip()

    def write(self, device, text, t):
        p = self.tmp / device / 'save'; p.mkdir(parents=True, exist_ok=True); (p / 'slot.bin').write_text(text); os.utime(p / 'slot.bin', (t, t))

    def read(self, device): return (self.tmp / device / 'save/slot.bin').read_text()

    def test_two_devices(self):
        self.write('mac', 'one', 1000)
        self.assertEqual(self.run_as('mac', 'send'), '1', self.err)   # makes both folders
        self.assertIn(f'{ROOT}/{TITLE}', self.s.dirs)
        self.assertEqual(self.run_as('phone', 'play'), '0 1', self.err)
        self.assertEqual(self.read('phone'), 'one')
        self.write('phone', 'two', 2000)
        self.assertEqual(self.run_as('phone', 'play'), '0 1', self.err)
        self.assertEqual(self.run_as('mac', 'play'), '0 1', self.err)
        self.assertEqual(self.read('mac'), 'two')

    def test_note_describes_the_save_and_is_not_read(self):
        self.write('mac', 'one', 1000); self.run_as('mac', 'send')
        report = dict(kv.split('=', 1) for kv in self.run_as('mac', 'report').split())
        note = self.s.files[NOTE][0].decode()
        self.assertIn(report['chash'], note); self.assertIn('1970-01-01T00:16:40Z', note); self.assertIn(TITLE, note)
        self.s.files[NOTE] = (b'nonsense', '"x"'); self.s.log.clear()
        self.assertEqual(self.run_as('phone', 'play'), '0 1'); self.assertEqual(self.read('phone'), 'one')
        self.assertNotIn(('GET', NOTE), self.s.log)

    def test_both_changed_is_asked_and_neither_replaced(self):
        self.write('mac', 'one', 1000); self.run_as('mac', 'send'); self.run_as('phone', 'play')
        self.write('mac', 'mac', 3000); self.write('phone', 'phone', 2000); self.run_as('mac', 'send'); cloud = self.s.files[SAVE]
        report = self.run_as('phone', 'report')
        self.assertIn('conflict=1', report)
        self.assertEqual(self.run_as('phone', 'send'), '0'); self.assertEqual(self.s.files[SAVE], cloud)
        self.run_as('phone', 'play', DM_SAVE_SYNC_CHOICE='ask')
        self.assertEqual((self.read('phone'), self.s.files[SAVE]), ('phone', cloud))
        chash = dict(kv.split('=', 1) for kv in report.split())['chash']
        self.assertEqual(self.run_as('phone', 'play', DM_SAVE_SYNC_CHOICE=f'local:{chash}'), '0 1', self.err)
        self.assertNotEqual(self.s.files[SAVE], cloud)

    def test_a_save_that_changed_since_the_fetch_is_not_replaced(self):
        f = self.tmp / 'x'; f.write_bytes(b'data'); url = f'{self.url}/{TITLE}/save.dmsync'
        self.assertEqual(self.run_as('mac', 'race', f, url), '0 1 0', self.err)   # none there: the second If-None-Match fails
        self.assertEqual(self.run_as('mac', 'race', f, url), '1 1 0', self.err)   # one there: the second If-Match fails

    def test_answers_that_are_no_save_leave_everything(self):
        self.write('mac', 'one', 1000); self.run_as('mac', 'send'); self.write('mac', 'two', 2000); cloud = self.s.files[SAVE]
        for mode in ('login page', 'maintenance', 'redirect'):
            with self.subTest(mode):
                self.s.mode = mode; self.s.log.clear()
                self.assertIn('cloud=-1', self.run_as('mac', 'report')); self.assertEqual(self.run_as('mac', 'send'), '0')
                self.assertFalse([p for m, p in self.s.log if m == 'PUT' or p == '/stolen'])
        self.s.mode = ''; self.assertEqual(self.s.files[SAVE], cloud); self.assertEqual(self.read('mac'), 'two')

    def test_sign_in_refused_is_sent_once(self):
        self.write('mac', 'one', 1000)
        self.run_as('mac', 'play', password='wrong')
        self.assertEqual(len(self.s.log), 1); self.assertIn('sign in again', self.err); self.assertEqual(self.read('mac'), 'one')

    def test_password_goes_only_to_its_server_over_https(self):
        self.write('mac', 'one', 1000)
        self.assertEqual(self.run_as('mac', 'send', auth_for='https://cloud.example.com/x'), '0'); self.assertIn('another server', self.err)
        self.assertEqual(self.run_as('mac', 'send', url='http://nas.invalid/x', auth_for='http://nas.invalid/x'), '0'); self.assertIn('not an https address', self.err)
        self.assertEqual(self.s.log, [])

    def test_the_sign_in_all_games_share(self):
        exe = self.tmp / 'account'
        r = subprocess.run(['xcrun', '-sdk', 'macosx', 'clang', '-O1', '-fobjc-arc', '-Wall', '-Werror', '-Wno-unused-function', '-I', HOST, '-o', exe, Path(__file__).with_name('t_webdav_account.m'),
                            '-framework', 'Foundation', '-framework', 'Security'], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        r = subprocess.run([exe], capture_output=True, text=True, timeout=60); self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_the_account_goes_before_the_folder_and_after_the_environment(self):
        d = self.tmp / 'mac'; d.mkdir(); f = tempfile.TemporaryFile(); self.addCleanup(f.close)
        f.write(json.dumps({'folder': self.url, 'user': 'chris', 'password': 'app-pw'}).encode()); f.flush(); fd = str(f.fileno())
        def env(*pref, **e):
            return subprocess.run([self.exe, 'env', d / 'save', TITLE, fd, *pref], capture_output=True, text=True, timeout=30, pass_fds=[f.fileno()],
                                  env={'HOME': str(d), 'TMPDIR': str(d), 'DM_SAVE_SYNC_AUTH_FD': fd, **e}).stdout.strip()
        self.assertEqual(env('-cloudSaves.nextcloud', self.url), f'1 {self.url} 1')
        self.assertEqual(env('-cloudSaves.nextcloud', self.url, DM_SAVE_SYNC='0'), '0 0 0')
        self.assertEqual(env(), '0 - 0')
        self.assertEqual(sorted(x.name for x in d.iterdir() if x.name.startswith('nxnative.')), [])   # the sign-in is in no folder


if __name__ == '__main__': unittest.main()
