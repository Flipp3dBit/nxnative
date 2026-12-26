"""Cloud saves on a Nextcloud server (dm/host/save_sync_webdav.m) against a small WebDAV server that answers as Nextcloud does: ETags, If-Match / If-None-Match (412),
MKCOL (405 when there, 409 without the folder above). Real save_sync.c, two devices as two save folders. No keychain: the sign-in goes in by DM_SAVE_SYNC_AUTH_FD."""
import base64, hashlib, http.server, json, os, subprocess, tempfile, threading, unittest
from pathlib import Path

HOST = Path(__file__).resolve().parents[1]
TITLE = '0100000000010000'
HOME = '/remote.php/dav/files/chris'
ROOT = f'{HOME}/nxnative%20Saves'          # what a sign-in names: the folder of earlier versions
EARLIER = f'{HOME}/as-earlier-version'     # the same folder under a name the host does not move from: a device with an earlier version
NEW = f'{HOME}/EmuMadeNative/Switch'
SAVE, NOTE, RECORD, STEPS = (f'{NEW}/{TITLE}/save.{x}' for x in ('dmsync', 'txt', 'old-folder.json', 'steps.json'))
OLD = f'{ROOT}/{TITLE}/save.dmsync'


class Server(http.server.ThreadingHTTPServer):
    def __init__(self):
        super().__init__(('127.0.0.1', 0), Handler)
        self.files, self.dirs, self.log, self.mode, self.n, self.fail, self.hook, self.wrote_old = {}, {HOME}, [], '', 0, None, None, []


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass

    def answer(self, code, body=b'', **h):
        self.send_response(code)
        for k, v in h.items(): self.send_header(k, v)
        self.send_header('Content-Length', str(len(body))); self.end_headers()
        if self.command != 'HEAD': self.wfile.write(body)

    def handle_any(self):
        s = self.server; body = self.rfile.read(int(self.headers.get('Content-Length') or 0)); p = self.path.rstrip('/').replace(EARLIER, ROOT)
        if self.command not in ('GET', 'HEAD') and self.path.startswith(ROOT): s.wrote_old.append((self.command, p))
        if s.hook: s.hook(self.command, p)
        s.log.append((self.command, p))
        if s.fail and s.fail(self.command, p): return self.answer(500)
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
        self.assertIn(f'{NEW}/{TITLE}', self.s.dirs); self.assertNotIn(ROOT, self.s.dirs)
        self.assertEqual(self.run_as('phone', 'play'), '0 1', self.err)
        self.assertEqual(self.read('phone'), 'one'); self.assertEqual(self.report('phone')['saved'], '1000')   # when it was saved, not when it came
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

    def test_an_older_save_picked_elsewhere_is_asked_about_where_the_newer_one_is(self):
        self.write('phone', 'newer', 5000); self.run_as('phone', 'play'); self.write('pad', 'older', 1000)
        self.choose('pad', 'local'); self.assertEqual(self.newest(), 'older')
        self.assertEqual(self.report('phone')['conflict'], '1')
        self.run_as('phone', 'play', DM_SAVE_SYNC_CHOICE='ask'); self.assertEqual((self.read('phone'), self.newest()), ('newer', 'older'))
        self.choose('phone', 'local'); self.assertEqual(self.newest(), 'newer', self.err)
        self.assertEqual(self.report('pad')['conflict'], '1'); self.choose('pad', 'cloud'); self.assertEqual(self.read('pad'), 'newer')   # it was picked over the pad's
        self.write('pad', 'on', 6000); self.assertEqual(self.run_as('pad', 'play'), '0 1'); self.assertEqual(self.report('phone')['conflict'], '0')

    def test_an_older_save_can_be_taken_everywhere(self):
        self.write('phone', 'newer', 5000); self.run_as('phone', 'play'); self.write('pad', 'older', 1000); self.choose('pad', 'local')
        self.choose('phone', 'cloud'); self.assertEqual(self.read('phone'), 'older'); self.assertIn('newer', self.backups('phone'))
        self.assertEqual((self.report('phone')['conflict'], self.report('pad')['conflict']), ('0', '0'))

    def test_the_older_save_picked_during_the_move(self):   # the old folder has the phone's newer save, and the pad's older one is picked
        self.write('pad', 'one', 1000); self.early('pad'); self.early('phone'); self.write('phone', 'newer', 5000); self.early('phone'); self.write('pad', 'older', 2000)
        self.choose('pad', 'local'); self.assertEqual(self.newest(), 'older')
        self.assertEqual(self.report('phone')['conflict'], '1'); self.choose('phone', 'local'); self.assertEqual(self.newest(), 'newer', self.err)

    def test_a_newer_save_still_comes_in_without_a_question(self):
        self.write('mac', 'one', 1000); self.run_as('mac', 'play'); self.run_as('phone', 'play'); self.write('phone', 'two', 2000); self.run_as('phone', 'play')
        self.assertEqual(self.report('mac')['conflict'], '0'); self.run_as('mac', 'play', DM_SAVE_SYNC_CHOICE='ask'); self.assertEqual(self.read('mac'), 'two')

    # ---- steps: which save was played on from which ----
    def chain(self):   # the phone is at 'one', and the mac has played on twice
        self.write('mac', 'one', 1000); self.run_as('mac', 'play'); self.run_as('phone', 'play')
        for n, t in (('two', 2000), ('three', 3000)): self.write('mac', n, t); self.assertEqual(self.run_as('mac', 'play'), '0 1', self.err)

    def test_steps_lead_over_several_saves_whatever_the_dates(self):
        self.chain(); self.write('mac', 'clock was wrong', 500); self.run_as('mac', 'play')
        self.assertEqual(len(json.loads(self.s.files[STEPS][0])['steps']), 3); self.assertEqual(self.report('phone')['conflict'], '0')
        self.run_as('phone', 'play', DM_SAVE_SYNC_CHOICE='ask'); self.assertEqual(self.read('phone'), 'clock was wrong')

    def test_a_newer_save_that_does_not_come_from_here_is_asked_about(self):
        self.write('phone', 'long played', 1000); self.run_as('phone', 'play'); self.write('pad', 'new game', 9000); self.choose('pad', 'local')
        self.assertEqual(self.report('phone')['conflict'], '1'); self.run_as('phone', 'play', DM_SAVE_SYNC_CHOICE='ask'); self.assertEqual(self.read('phone'), 'long played')

    def test_a_choice_not_sent_yet_leaves_no_false_step(self):
        self.chain(); self.write('phone', 'phone', 9000); self.s.fail = lambda c, p: c == 'PUT'
        self.choose('phone', 'local'); self.s.fail = None; self.assertEqual(self.run_as('phone', 'send'), '1', self.err)
        ids = {n: self.id_of(n) for n in ('one', 'three', 'phone')}; steps = json.loads(self.s.files[STEPS][0])['steps']
        self.assertIn([ids['phone'], ids['one']], steps); self.assertNotIn([ids['phone'], ids['three']], steps); self.assertEqual(self.report('mac')['conflict'], '1')

    def id_of(self, text):
        self.write(f'h {text}', text, 1); return self.report(f'h {text}')['local'][:16]

    def test_steps_that_are_missing_or_damaged_mean_a_question(self):
        self.chain(); good = self.s.files[STEPS]
        for bad in (None, (b'{', '"b"'), (b'[]', '"c"'), (b'{"steps": [1, ["a"], [2, 3]]}', '"d"')):
            with self.subTest(bad):
                self.s.files.pop(STEPS, None)
                if bad: self.s.files[STEPS] = bad
                self.assertEqual(self.report('phone')['conflict'], '1')
        self.s.files[STEPS] = good; self.assertEqual(self.report('phone')['conflict'], '0')

    def test_steps_that_cannot_be_read_now_take_nothing(self):
        self.chain(); self.s.fail = lambda c, p: p == STEPS
        self.assertEqual(self.report('phone')['cloud'], '-1'); self.run_as('phone', 'play'); self.assertEqual(self.read('phone'), 'one')

    def test_a_save_is_not_sent_before_its_step(self):
        self.chain(); before = self.s.files[SAVE]; self.s.fail = lambda c, p: c == 'PUT' and p == STEPS; self.write('mac', 'four', 4000)
        self.assertEqual(self.run_as('mac', 'send'), '0'); self.assertEqual(self.s.files[SAVE], before)
        self.s.fail = None; self.assertEqual(self.run_as('mac', 'send'), '1', self.err); self.assertEqual(self.report('phone')['conflict'], '0')

    def test_a_step_added_meanwhile_stays(self):
        self.chain(); other = ['a' * 16, 'b' * 16]
        def add(command, path):
            if command == 'PUT' and path == STEPS:
                self.s.hook = None; d = json.loads(self.s.files[STEPS][0]); d['steps'].append(other); self.s.files[STEPS] = (json.dumps(d).encode(), '"other"')
        self.s.hook = add; self.write('mac', 'four', 4000); self.assertEqual(self.run_as('mac', 'send'), '1', self.err)
        self.assertIn(other, json.loads(self.s.files[STEPS][0])['steps']); self.assertEqual(self.report('phone')['conflict'], '0')

    def test_steps_in_a_circle_end(self):
        self.chain(); a, b = self.id_of('three'), 'b' * 16
        self.s.files[STEPS] = (json.dumps({'steps': [[a, b], [b, a]]}).encode(), '"c"'); self.assertEqual(self.report('phone')['conflict'], '1')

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

    # ---- the move from "nxnative Saves" to "EmuMadeNative/Switch" ----
    def early(self, device, cmd='play', **env): return self.run_as(device, cmd, url=self.url.replace(ROOT, EARLIER), **env)
    def report(self, device): return dict(kv.split('=', 1) for kv in self.run_as(device, 'report').split())
    def choose(self, device, side): return self.run_as(device, 'play', DM_SAVE_SYNC_CHOICE=f"{side}:{self.report(device)['chash']}")
    def backups(self, device): return {p.read_text() for p in (self.tmp / device / 'save-backups').glob('*/**/slot.bin')}
    def newest(self):   # what a device that never played gets
        d = self.tmp / f'w{len(list(self.tmp.iterdir()))}'
        self.run_as(d.name, 'play'); return self.read(d.name)

    def moved(self):   # mac and phone synced by the earlier version; mac then has this one
        self.write('mac', 'one', 1000); self.early('mac'); self.early('phone'); old = self.s.files[OLD]
        self.assertEqual(self.report('mac')['conflict'], '0'); self.assertEqual(self.run_as('mac', 'play'), '0 1', self.err)
        self.assertEqual((self.s.files[OLD], self.s.files[SAVE][0]), (old, old[0])); self.assertIn(RECORD, self.s.files)

    def forked(self):   # both went on, each in its folder
        self.moved()
        self.write('mac', 'mac', 3000); self.assertEqual(self.run_as('mac', 'play'), '0 1', self.err)
        self.write('phone', 'phone', 2000); self.assertEqual(self.early('phone'), '0 1', self.err)

    def tearDown(self): self.assertEqual(self.s.wrote_old, [])   # in every test: only a device with the earlier version writes to the old folder

    def test_move_takes_the_save_along_and_leaves_the_old_folder(self):
        self.moved()
        self.write('mac', 'two', 2000); self.assertEqual(self.run_as('mac', 'play'), '0 1', self.err)
        self.assertEqual(self.run_as('phone', 'play'), '0 1', self.err); self.assertEqual(self.read('phone'), 'two')   # the phone updated too

    def test_move_with_an_unsent_save_here_loses_neither(self):
        self.write('mac', 'one', 1000); self.early('mac'); self.early('phone')
        self.write('mac', 'mac', 2000); self.write('phone', 'phone', 3000); self.early('mac')
        self.assertEqual(self.report('phone')['conflict'], '1')
        self.run_as('phone', 'play', DM_SAVE_SYNC_CHOICE='ask'); self.assertEqual((self.read('phone'), self.newest()), ('phone', 'mac'))

    def test_an_earlier_version_that_goes_on_is_followed(self):
        self.moved()
        for n in ('two', 'three'):
            self.write('phone', n, 2000 + len(n)); self.assertEqual(self.early('phone'), '0 1', self.err)
            self.assertEqual(self.report('mac')['conflict'], '1'); self.choose('mac', 'cloud')   # where it comes from is not known
            self.assertEqual(self.report('mac')['conflict'], '0'); self.assertEqual(self.read('mac'), n); self.assertEqual(self.newest(), n)
        self.assertIn('one', self.backups('mac'))

    def test_both_folders_went_on_is_asked(self):
        for side, wins in (('local', 'mac'), ('cloud', 'phone')):
            with self.subTest(side):
                self.tearDown(); self.setUp(); self.forked(); before = self.s.files[SAVE]
                self.assertEqual(self.report('mac')['conflict'], '1')
                self.run_as('mac', 'play', DM_SAVE_SYNC_CHOICE='ask')
                self.assertEqual((self.read('mac'), self.s.files[SAVE]), ('mac', before))   # no choice: nothing replaced
                self.write('mac', 'mac', 3000); self.choose('mac', side)
                self.assertEqual((self.read('mac'), self.newest()), (wins, wins), self.err)
                self.assertTrue({'mac', 'phone'} <= self.backups('mac') | {self.read('mac')})
                self.assertEqual(self.report('mac')['conflict'], '0')   # asked once
                self.run_as('phone', 'report'); self.write('phone', 'later', 5000); self.early('phone')   # and again for what comes after
                self.run_as('mac', 'play', DM_SAVE_SYNC_CHOICE='ask'); self.assertIn(self.read('mac'), (wins, 'later'))
                if side == 'local': self.assertEqual(self.report('mac')['conflict'], '1')

    def test_unsent_progress_and_a_newer_save_in_the_old_folder(self):
        self.forked(); self.write('mac', 'mac more', 4000)
        self.assertEqual(self.run_as('mac', 'send'), '0'); self.assertEqual(self.report('mac')['conflict'], '1')
        self.choose('mac', 'local'); self.assertEqual((self.read('mac'), self.newest()), ('mac more', 'mac more'), self.err)
        self.assertIn('phone', self.backups('mac'))

    def test_the_device_with_the_old_folders_save_updates(self):
        for side, wins in (('local', 'phone'), ('cloud', 'mac')):
            with self.subTest(side):
                self.setUp(); self.forked()
                self.assertEqual(self.report('phone')['conflict'], '1')
                self.choose('phone', side); self.assertEqual((self.read('phone'), self.newest()), (wins, wins), self.err)
                self.assertIn('mac' if side == 'local' else 'phone', self.backups('phone'))
                self.assertEqual(self.report('phone')['conflict'], '0')
                self.run_as('mac', 'play'); self.assertEqual(self.read('mac'), wins)

    def test_a_third_device_takes_the_new_folder_first_and_is_then_asked(self):
        self.moved(); self.early('pad'); self.write('mac', 'mac', 3000); self.run_as('mac', 'play'); self.write('phone', 'phone', 2000); self.early('phone')
        self.assertEqual(self.run_as('pad', 'play', DM_SAVE_SYNC_CHOICE='ask'), '0 1', self.err); self.assertEqual(self.read('pad'), 'mac')
        self.assertEqual(self.report('pad')['conflict'], '1'); self.choose('pad', 'cloud')
        self.assertEqual(self.report('mac')['conflict'], '1'); self.choose('mac', 'cloud')   # the phone's is older than the mac's: asked there too
        self.assertEqual((self.read('pad'), self.read('mac'), self.newest()), ('phone',) * 3)

    def test_two_devices_moving_at_once(self):
        self.write('mac', 'one', 1000); self.early('mac'); self.early('phone'); self.write('phone', 'phone', 2000); self.early('phone', 'report')
        def other(command, path):   # the phone moves, and plays on, between the mac's look at the new folder and its copy to it
            if command == 'PUT' and path == SAVE: self.s.hook = None; self.run_as('phone', 'play')
        self.s.hook = other
        self.assertEqual(self.run_as('mac', 'play'), '0 1', self.err)
        self.assertEqual((self.read('mac'), self.newest()), ('phone', 'phone'))

    def test_a_move_cut_off_anywhere_is_finished_by_the_next_start(self):
        steps = {'old folder': lambda c, p: p == OLD, 'reading it': lambda c, p: c == 'GET' and p == OLD, 'folder': lambda c, p: c == 'MKCOL', 'copy': lambda c, p: c == 'PUT' and p == SAVE,
                 'record': lambda c, p: c == 'PUT' and p == RECORD, 'reading back': lambda c, p: c == 'GET' and p == SAVE and SAVE in self.s.files}
        for name, fail in steps.items():
            with self.subTest(name):
                self.setUp(); self.write('mac', 'one', 1000); self.early('mac'); old = self.s.files[OLD]
                self.s.fail = fail; self.assertEqual(self.run_as('mac', 'play').split()[0], '0'); self.assertEqual(self.read('mac'), 'one')
                self.s.fail = None; self.write('mac', 'two', 2000); self.assertEqual(self.run_as('mac', 'play'), '0 1', self.err)
                self.assertEqual((self.s.files[OLD], self.newest()), (old, 'two')); self.assertIn(RECORD, self.s.files)

    def test_a_choice_that_does_not_arrive_is_asked_again(self):
        for side in ('local', 'cloud'):
            for what in (SAVE, RECORD):
                with self.subTest(side=side, what=what):
                    self.setUp(); self.forked(); self.s.fail = lambda c, p: c == 'PUT' and p == what
                    self.choose('mac', side); self.s.fail = None
                    have = {'mac', 'phone'}; self.assertTrue(have <= self.backups('mac') | {self.read('mac')})
                    for _ in range(3):
                        if self.report('mac')['conflict'] == '1': self.choose('mac', 'local')
                        else: self.run_as('mac', 'play', DM_SAVE_SYNC_CHOICE='ask')
                    self.assertEqual(self.report('mac')['conflict'], '0'); self.assertEqual(self.newest(), 'mac' if side == 'local' else 'phone')

    def test_a_new_folder_that_is_gone_does_not_bring_an_old_save_back(self):
        for keep in (False, True):   # with its record or without
            with self.subTest(keep):
                self.setUp(); self.moved(); self.write('mac', 'two', 2000); self.run_as('mac', 'play')
                for p in [p for p in self.s.files if p.startswith(NEW) and not (keep and p == RECORD)]: del self.s.files[p]
                self.run_as('mac', 'play', DM_SAVE_SYNC_CHOICE='ask'); self.assertEqual(self.read('mac'), 'two')
                r = self.report('mac'); self.assertEqual(r['conflict'], '1')
                self.run_as('mac', 'play', DM_SAVE_SYNC_CHOICE='local:' + (r['chash'] if r['cloud'] == '1' else 'none')); self.assertEqual((self.read('mac'), self.newest()), ('two', 'two'), self.err)

    def test_a_device_behind_the_old_folder_is_asked_when_it_moves_first(self):
        self.write('mac', 'one', 1000); self.early('mac'); self.early('phone'); self.write('phone', 'two', 2000); self.early('phone')
        self.assertEqual(self.report('mac')['conflict'], '1'); self.choose('mac', 'cloud')
        self.assertEqual((self.read('mac'), self.newest()), ('two', 'two'), self.err); self.assertEqual(self.report('mac')['conflict'], '0')

    def test_a_record_another_device_wrote_meanwhile_stays(self):
        self.forked(); c = self.report('mac')['chash']; later = (b'{"about": "", "etag": "x", "hash": "y"}', '"later"')
        def other(command, path):
            if command == 'PUT' and path == RECORD: self.s.hook = None; self.s.files[RECORD] = later
        self.s.hook = other; self.run_as('mac', 'play', DM_SAVE_SYNC_CHOICE=f'cloud:{c}'); self.assertEqual(self.s.files[RECORD], later); self.assertEqual(self.read('mac'), 'phone')

    def test_a_damaged_save_in_the_old_folder_is_left_there(self):
        self.s.dirs |= {ROOT, f'{ROOT}/{TITLE}'}; self.s.files[OLD] = (b'junk', '"j"'); self.write('mac', 'one', 1000)
        self.assertEqual(self.run_as('mac', 'play'), '0 1', self.err); self.assertEqual((self.s.files[OLD][0], self.newest()), (b'junk', 'one'))


if __name__ == '__main__': unittest.main()
