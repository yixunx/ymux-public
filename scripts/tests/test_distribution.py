import hashlib
import importlib.util
import json
import os
import sys
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('distribution', Path(__file__).parents[1] / 'distribute.py')
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)


def katex_fixture(root):
    """The vendored KaTeX files `add_katex` copies (#317)."""
    katex = root / 'Resources/KaTeX'
    (katex / 'fonts').mkdir(parents=True)
    for name in ('katex.min.js', 'katex.min.css', 'LICENSE', 'README.md', 'fonts/KaTeX_Main-Regular.woff2', 'fonts/KaTeX_Math-Italic.woff2'):
        (katex / name).write_text(name)
    return katex


class DistributionTests(unittest.TestCase):
    def test_dev_launch_stays_foreground_unless_background_is_requested(self):
        target = Path('/fixture/ymux Dev.app')
        background = ('open', '-g', '--env', 'YMUX_STAY_BEHIND=1')
        for flags, environment, open_args in [
            ([], {}, ('open', target)),
            (['--background'], {}, (*background, target)),
            (['--background'], {'YMUX_DATA_DIR': '/fixture/Dev data'},
             (*background, '--env', 'YMUX_DATA_DIR=/fixture/Dev data', target)),
        ]:
            with self.subTest(flags=flags, environment=environment), patch.dict(os.environ, environment, clear=True), \
                 patch.object(sys, 'argv', ['distribute.py', 'dev', '--launch', *flags]), \
                 patch.object(d, 'install', return_value=target), patch.object(d, 'output', return_value=''), \
                 patch.object(d, 'run') as run:
                d.main()
                run.assert_called_once_with(*open_args)

    def test_dev_background_requires_launch(self):
        with patch.object(sys, 'argv', ['distribute.py', 'dev', '--background']), \
             patch.object(d, 'install') as install, patch('sys.stderr'), self.assertRaises(SystemExit) as caught:
            d.main()
        self.assertEqual(caught.exception.code, 2)
        install.assert_not_called()

    def test_requirement_must_be_present(self):
        result = subprocess.CompletedProcess([], 0, '', 'Executable=/tmp/test.app\n')
        with patch.object(d, 'run', return_value=result), self.assertRaisesRegex(RuntimeError, 'Cannot determine'):
            d.designated_requirement('app')

    def test_requirement_ignores_executable_path(self):
        result = subprocess.CompletedProcess([], 0, 'designated => identifier "dev.test"\n', 'Executable=/tmp/test.app\n')
        with patch.object(d, 'run', return_value=result):
            self.assertEqual(d.designated_requirement('app'), 'designated => identifier "dev.test"')

    def test_dev_builds_use_orange_icon(self):
        with tempfile.TemporaryDirectory() as tmp:
            for dev, source in [(False, 'AppIcon-Paper.icns'), (True, 'AppIcon-Paper-Dev.icns')]:
                app = Path(tmp) / f'{dev}.app'
                d.add_icon(app, dev)
                self.assertEqual((app / 'Contents/Resources/AppIcon.icns').read_bytes(), (d.ROOT / 'Assets' / source).read_bytes())
                for design in ('Paper', 'Monogram'):
                    variant = f'AppIcon-{design}' + ('-Dev' if dev else '') + '.icns'
                    self.assertEqual((app / f'Contents/Resources/AppIcon-{design}.icns').read_bytes(), (d.ROOT / 'Assets' / variant).read_bytes())

    def test_bump_increments_build_and_rejects_downgrade(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(d, 'ROOT', Path(tmp)):
            (d.ROOT / 'VERSION').write_text('0.3.0')
            (d.ROOT / 'BUILD_NUMBER').write_text('6')
            d.bump('minor')
            self.assertEqual(d.versions(), ('0.4.0', '7'))
            with self.assertRaises(RuntimeError):
                d.bump('0.3.9')
            self.assertEqual(d.versions(), ('0.4.0', '7'))

    def test_pending_submission_is_not_resubmitted(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(d, 'notary_args', return_value=[]), patch.object(d, 'output', return_value='{"status":"In Progress"}') as output, patch.object(d, 'run') as run:
            with self.assertRaisesRegex(RuntimeError, 'same release command'):
                d.notarize(Path(tmp)/'app', Path(tmp)/'zip', Path(tmp)/'state', {'submission': 'existing-id'}, 0)
            self.assertEqual(output.call_args.args[1:4], ('notarytool', 'info', 'existing-id'))
            run.assert_not_called()

    def test_accepted_submission_is_stapled_and_verified(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(d, 'notary_args', return_value=[]), patch.object(d, 'output', return_value='{"status":"Accepted"}'), patch.object(d, 'run') as run, patch.object(d, 'verify') as verify:
            app = Path(tmp)/'app'
            d.notarize(app, Path(tmp)/'zip', Path(tmp)/'state', {'submission': 'existing-id'}, 0)
            run.assert_called_once_with('xcrun', 'stapler', 'staple', app)
            verify.assert_called_once_with(app, d.RELEASE_ID, notarized=True)

    def test_rejected_submission_stops_before_stapling(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(d, 'notary_args', return_value=[]), patch.object(d, 'output', return_value='{"status":"Invalid"}'), patch.object(d, 'run') as run:
            with self.assertRaisesRegex(RuntimeError, 'Nothing published'):
                d.notarize(Path(tmp)/'app', Path(tmp)/'zip', Path(tmp)/'state', {'submission': 'id'}, 0)
            run.assert_not_called()

    def test_notary_uses_the_login_keychain_file_when_it_holds_the_profile(self):
        with tempfile.TemporaryDirectory() as tmp:
            keychain = Path(tmp)/'login.keychain-db'; keychain.write_text('')
            with patch.object(d, 'NOTARY_KEYCHAIN', keychain), patch.object(d, 'run', return_value=subprocess.CompletedProcess([], 0)) as run:
                self.assertEqual(d.notary_args(), ['--keychain-profile', d.PROFILE, '--keychain', keychain])
                args = run.call_args.args
                self.assertEqual(args[:2], ('security', 'find-generic-password'))
                self.assertNotIn('-w', args); self.assertNotIn('-g', args)
                self.assertIn(f'com.apple.gke.notary.tool.saved-creds.{d.PROFILE}', args)
            with patch.object(d, 'NOTARY_KEYCHAIN', keychain), patch.object(d, 'run', return_value=subprocess.CompletedProcess([], 44)):
                self.assertEqual(d.notary_args(), ['--keychain-profile', d.PROFILE])
            with patch.object(d, 'NOTARY_KEYCHAIN', Path(tmp)/'missing'), patch.object(d, 'run') as run:
                self.assertEqual(d.notary_args(), ['--keychain-profile', d.PROFILE])
                run.assert_not_called()

    def test_missing_profile_while_locked_says_to_unlock_or_store_it_in_the_keychain_file(self):
        missing = subprocess.CalledProcessError(69, ['xcrun'], output='', stderr='Error: No Keychain password item found for profile: xmux-notary')
        locked = plistlib.dumps({'IOConsoleUsers': [{'CGSSessionScreenIsLocked': True}]}).decode()
        def fake_output(*args, env=None):
            if args[0] == 'ioreg': return locked
            raise missing
        with patch.object(d, 'notary_args', return_value=['--keychain-profile', d.PROFILE]), patch.object(d, 'output', side_effect=fake_output):
            with self.assertRaisesRegex(RuntimeError, 'Unlock the Mac.*store-credentials .* --keychain'):
                d.notarytool('info', 'id')
        unlocked = plistlib.dumps({'IOConsoleUsers': [{'CGSSessionScreenIsLocked': False}]}).decode()
        def fake_unlocked(*args, env=None):
            if args[0] == 'ioreg': return unlocked
            raise missing
        with patch.object(d, 'notary_args', return_value=['--keychain-profile', d.PROFILE]), patch.object(d, 'output', side_effect=fake_unlocked):
            with self.assertRaises(RuntimeError) as caught:
                d.notarytool('info', 'id')
            self.assertNotIn('Unlock the Mac', str(caught.exception))
            self.assertIn('store-credentials', str(caught.exception))
        other = subprocess.CalledProcessError(1, ['xcrun'], output='', stderr='HTTP status code: 500')
        with patch.object(d, 'notary_args', return_value=[]), patch.object(d, 'output', side_effect=other):
            with self.assertRaises(subprocess.CalledProcessError):
                d.notarytool('info', 'id')

    def test_release_lock_is_exclusive_and_released_on_failure(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(d, 'ROOT', Path(tmp)):
            with self.assertRaisesRegex(RuntimeError, 'simulated'):
                with d.release_lock():
                    with self.assertRaisesRegex(RuntimeError, 'lock exists'):
                        with d.release_lock():
                            self.fail('Concurrent release admitted')
                    raise RuntimeError('simulated')
            self.assertFalse((d.ROOT/'dist/.release.lock').exists())

    def make_app(self, path, marker, bundle=d.RELEASE_ID):
        (path/'Contents').mkdir(parents=True)
        (path/'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': bundle}))
        (path/'marker').write_text(marker)

    def test_failed_final_install_restores_previous_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            source, target = Path(tmp)/'source.app', Path(tmp)/'target.app'
            self.make_app(source, 'new'); self.make_app(target, 'old')
            def run(*args, **kwargs):
                if args[0] == 'ditto':
                    shutil.copytree(args[1], args[2])
                return subprocess.CompletedProcess(args, 0, '', 'Signature=adhoc\n')
            def verify(app, *_args, **_kwargs):
                if app == target and (target/'marker').read_text() == 'new':
                    raise RuntimeError('Final verification failed')
            with patch.object(d, 'run', side_effect=run), patch.object(d, 'verify', side_effect=verify):
                with self.assertRaisesRegex(RuntimeError, 'Final verification'):
                    d.replace_app(source, target, d.RELEASE_ID, replaced=Path(tmp)/'replaced')
            self.assertEqual((target/'marker').read_text(), 'old')
            self.assertEqual(list((Path(tmp)/'replaced').iterdir()), [])

    def install(self, tmp, running):
        """Installs over a target whose executable is `running` or not; returns the replaced directory."""
        source, target, replaced = Path(tmp)/'source.app', Path(tmp)/'target.app', Path(tmp)/'replaced'
        self.make_app(source, 'new'); self.make_app(target, 'old')
        def run(*args, **kwargs):
            if args[0] == 'ditto':
                shutil.copytree(args[1], args[2])
            return subprocess.CompletedProcess(args, 0, '', 'Signature=adhoc\n')
        def executables():
            # A renamed bundle's process reports its new path, as proc_pidpath does.
            return {str(p.resolve()) for p in replaced.glob('*/target.app/marker')} if running else set()
        with patch.object(d, 'run', side_effect=run), patch.object(d, 'verify'), patch.object(d, 'running_executables', side_effect=executables):
            d.replace_app(source, target, d.RELEASE_ID, replaced=replaced)
        self.assertEqual((target/'marker').read_text(), 'new')
        return replaced

    def test_running_app_bundle_is_kept_until_its_process_exits(self):
        with tempfile.TemporaryDirectory() as tmp:
            replaced = self.install(tmp, running=True)
            [kept] = replaced.iterdir()
            self.assertEqual((kept/'target.app/marker').read_text(), 'old')
            d.prune_replaced(replaced, {str((kept/'target.app/marker').resolve())})
            self.assertTrue(kept.exists())
            d.prune_replaced(replaced, set())
            self.assertEqual(list(replaced.iterdir()), [])

    def test_idle_app_bundle_is_removed_at_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(list(self.install(tmp, running=False).iterdir()), [])

    def test_running_executables_includes_this_process(self):
        # A framework Python (Xcode's python3) re-executes into Python.app, so
        # sys.executable isn't the running image there; ps names that image.
        image = subprocess.run(["ps", "-o", "comm=", "-p", str(os.getpid())], capture_output=True, text=True, check=True).stdout.strip()
        candidates = {os.path.realpath(sys.executable)} | ({os.path.realpath(image)} if image.startswith("/") else set())
        self.assertTrue(candidates & {os.path.realpath(p) for p in d.running_executables()}, candidates)

    def test_identity_change_rejected_before_replacement(self):
        with tempfile.TemporaryDirectory() as tmp:
            source, target = Path(tmp)/'source.app', Path(tmp)/'target.app'
            self.make_app(source, 'new'); self.make_app(target, 'old')
            with patch.object(d, 'verify'), patch.object(d, 'run', return_value=subprocess.CompletedProcess([], 0, '', '')), patch.object(d, 'designated_requirement', side_effect=['new-identity', 'old-identity']):
                with self.assertRaisesRegex(RuntimeError, 'requirement changed'):
                    d.replace_app(source, target, d.RELEASE_ID)
            self.assertEqual((target/'marker').read_text(), 'old')


COMMIT = 'abc1234def5678abc1234def5678abc1234def56'


class FakeRelease:
    """Answers every command `release` runs, with the GitHub release in memory; no network, Docker or Apple."""

    def __init__(self, root, docker=True, ymuxd_version=f'ymuxd 1.2.3 ({COMMIT[:7]})', corrupt_download=None, phone_in_nophone=False):
        self.root, self.docker, self.version, self.corrupt = root, docker, ymuxd_version, corrupt_download
        self.phone_in_nophone = phone_in_nophone
        self.commands, self.assets, self.draft, self.envs = [], {}, True, []

    def run(self, *args, capture=False, check=True, env=None):
        args = [str(a) for a in args]
        self.commands.append(args)
        self.envs.append(env)
        out, code = '', 0
        name = Path(args[0]).name
        if args[:2] == ['docker', 'info']:
            code = 0 if self.docker else 1
        elif name == 'build-ymuxd-linux.sh':
            (self.root / 'dist').mkdir(exist_ok=True)
            (self.root / 'dist' / d.YMUXD_ASSET).write_bytes(b'\x7fELF ymuxd')
        elif args[:2] == ['docker', 'run']:
            out = self.version
        elif args[:2] == ['git', 'status'] or args[:2] == ['git', 'fetch']:
            pass
        elif args[:2] == ['git', 'branch']:
            out = 'main'
        elif args[:3] == ['git', 'rev-parse', 'HEAD'] or args[:3] == ['git', 'rev-parse', 'origin/main']:
            out = COMMIT
        elif args[:3] == ['git', 'rev-parse', '--verify']:
            code = 1
        elif args[:2] == ['git', 'ls-remote']:
            out = f'{COMMIT}\trefs/tags/v1.2.3^{{}}'
        elif args[:3] == ['gh', 'repo', 'view']:
            out = '{"isPrivate": true, "nameWithOwner": "yixunx/ymux"}'
        elif args[:3] == ['gh', 'release', 'view']:
            if 'assets' in args[-1]:
                out = json.dumps({'url': 'https://example.invalid/v1.2.3', 'isDraft': self.draft, 'assets': [{'name': n} for n in self.assets]})
            elif self.commands.count(args) == 1:
                code = 1  # No release yet.
            else:
                out = json.dumps({'isDraft': self.draft})
        elif args[:3] == ['gh', 'release', 'upload']:
            for path in args[4:args.index('--repo')]:
                self.assets[Path(path).name] = Path(path).read_bytes()
        elif args[:3] == ['gh', 'release', 'download']:
            audit = Path(args[args.index('--dir') + 1])
            for i, arg in enumerate(args):
                if arg == '--pattern':
                    pattern = args[i + 1]
                    data = self.assets[pattern]
                    (audit / pattern).write_bytes(b'tampered' if pattern == self.corrupt else data)
        elif args[:3] == ['gh', 'release', 'edit'] and '--draft=false' in args:
            self.draft = False
        elif name == 'ditto':
            if '-c' in args:
                Path(args[-1]).write_bytes(b'zip of ' + Path(args[-2]).name.encode())
            elif '-x' in args:
                Path(args[-1]).mkdir()
            else:
                shutil.copytree(args[1], args[2])
        return subprocess.CompletedProcess(args, code, out if capture else None, '' if capture else None)

    def build_app(self, phone=True):
        app = self.root / ('dist/ymux.app' if phone else 'dist/nophone/ymux.app')
        (app / 'Contents/MacOS').mkdir(parents=True)
        (app / 'Contents/MacOS/ymux').write_bytes(b'mach-o' + (b' YmuxPhone' if phone or self.phone_in_nophone else b''))
        info = {'CFBundleShortVersionString': '1.2.3', 'CFBundleVersion': '9', 'YmuxCommit': COMMIT[:12]}
        if not phone:
            info['YmuxVariant'] = d.NOPHONE_VARIANT
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        self.commands.append(['build_app'] if phone else ['build_app', '--no-phone'])
        return app

    def submit(self, app, zip_path, state_path, state, key='submission'):
        if key not in state:
            self.commands.append(['submit', key, str(app.relative_to(self.root / 'dist/releases/v1.2.3'))])
            state[key] = key + '-id'
            d.save_state(state_path, state)

    def notarize(self, app, zip_path, state_path, state, timeout, key='submission'):
        self.submit(app, zip_path, state_path, state, key)
        self.commands.append(['notarize'])
        self.notarized = getattr(self, 'notarized', []) + [key]

    def install(self, app):
        self.commands.append(['install'])
        self.installed = getattr(self, 'installed', []) + [app]

    def index(self, prefix):
        return next(i for i, c in enumerate(self.commands) if [Path(c[0]).name] + c[1:len(prefix)] == prefix)

    def release(self, tag='v1.2.3'):
        root = self.root
        (root / 'VERSION').write_text('1.2.3\n')
        (root / 'BUILD_NUMBER').write_text('9\n')
        (root / 'CHANGELOG.md').write_text('## 1.2.3\n\n- Things.\n')
        with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=self.run), patch.object(d, 'verify'), \
                patch.object(d, 'build_app', side_effect=self.build_app), patch.object(d, 'notarize', side_effect=self.notarize), \
                patch.object(d, 'submit', side_effect=self.submit), \
                patch.object(d, 'install', side_effect=self.install), patch.object(d.platform, 'machine', return_value='arm64'):
            d.release(tag, 1)


class ReleaseYmuxdTests(unittest.TestCase):
    def test_release_builds_uploads_and_verifies_ymuxd(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = FakeRelease(Path(tmp))
            fake.release()
            work = Path(tmp) / 'dist/releases/v1.2.3'
            binary = (work / d.YMUXD_ASSET).read_bytes()
            self.assertEqual(binary, b'\x7fELF ymuxd')
            # Built and checked, beside the apps, before anything goes to Apple.
            self.assertLess(fake.index(['docker', 'info']), fake.index(['build_app']))
            self.assertLess(fake.index(['docker', 'run']), min(i for i, c in enumerate(fake.commands) if c[0] == 'submit'))
            sums = (work / 'SHA256SUMS').read_text().splitlines()
            self.assertEqual(sums[1], f'{hashlib.sha256(binary).hexdigest()}  {d.YMUXD_ASSET}')
            self.assertTrue(sums[0].endswith(f'  {d.APP_ASSET}'))
            self.assertEqual(set(fake.assets), {d.APP_ASSET, 'SHA256SUMS', d.YMUXD_ASSET, d.FULL_ASSET})
            self.assertEqual(fake.assets[d.YMUXD_ASSET], binary)
            download = next(c for c in fake.commands if c[:3] == ['gh', 'release', 'download'])
            self.assertIn(d.YMUXD_ASSET, download)
            self.assertFalse(fake.draft)
            state = json.loads((work / 'state.json').read_text())
            self.assertEqual(state['ymuxd_sha256'], hashlib.sha256(binary).hexdigest())
            self.assertEqual(state['published'], 'https://example.invalid/v1.2.3')
            self.assertIn(d.YMUXD_ASSET, (work / 'release-notes.md').read_text())

    def test_release_without_docker_stops_before_building_or_notarizing(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = FakeRelease(Path(tmp), docker=False)
            with self.assertRaisesRegex(RuntimeError, "Docker isn't running"):
                fake.release()
            ran = [c[0] for c in fake.commands]
            self.assertNotIn('build_app', ran)
            self.assertNotIn('submit', ran)
            self.assertNotIn('notarize', ran)
            self.assertNotIn('swift', ran)
            self.assertFalse(any(Path(c).name == 'build-ymuxd-linux.sh' for c in ran))

    def test_failed_ymuxd_build_stops_before_notarizing(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = FakeRelease(Path(tmp))
            original = fake.run
            def run(*args, **kwargs):
                if Path(str(args[0])).name == 'build-ymuxd-linux.sh':
                    raise subprocess.CalledProcessError(1, args)
                return original(*args, **kwargs)
            fake.run = run
            with self.assertRaises(subprocess.CalledProcessError):
                fake.release()
            self.assertNotIn(['notarize'], fake.commands)
            self.assertFalse(any(c[0] == 'submit' for c in fake.commands))
            self.assertFalse((Path(tmp) / 'dist/releases/v1.2.3' / d.YMUXD_ASSET).exists())

    def test_ymuxd_of_another_version_or_uncommitted_changes_is_rejected(self):
        for reported in ['ymuxd 1.2.2 (abc1234)', f'ymuxd 1.2.3 ({COMMIT[:7]}+changes)', 'ymuxd 1.2.3 (0000000)', 'exec format error']:
            with self.subTest(reported), tempfile.TemporaryDirectory() as tmp:
                fake = FakeRelease(Path(tmp), ymuxd_version=reported)
                with self.assertRaisesRegex(RuntimeError, 'Staged ymuxd reports'):
                    fake.release()
                self.assertNotIn(['notarize'], fake.commands)
                self.assertFalse(any(c[0] == 'submit' for c in fake.commands))

    def test_resumed_release_reuses_staged_ymuxd_and_rejects_a_changed_one(self):
        with tempfile.TemporaryDirectory() as tmp:
            work, state = Path(tmp), {}
            with patch.object(d, 'run', side_effect=FakeRelease(work).run), patch.object(d, 'ROOT', work):
                d.stage_ymuxd(work, work / 'state.json', state, '1.2.3', COMMIT)
                (work / 'dist' / d.YMUXD_ASSET).write_bytes(b'a later build')
                with patch.object(d, 'build_ymuxd') as build:
                    self.assertEqual(d.stage_ymuxd(work, work / 'state.json', state, '1.2.3', COMMIT).read_bytes(), b'\x7fELF ymuxd')
                    build.assert_not_called()
                (work / d.YMUXD_ASSET).write_bytes(b'edited')
                with self.assertRaisesRegex(RuntimeError, 'changed after preparation'):
                    d.stage_ymuxd(work, work / 'state.json', state, '1.2.3', COMMIT)

    def test_downloaded_ymuxd_that_differs_blocks_publishing(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = FakeRelease(Path(tmp), corrupt_download=d.YMUXD_ASSET)
            with self.assertRaisesRegex(RuntimeError, 'differ from the verified build'):
                fake.release()
            self.assertTrue(fake.draft)
            self.assertNotIn(['install'], fake.commands)


class ReleaseWithoutPhoneTests(unittest.TestCase):
    """A release publishes ymux without phone access under the old name and the full app as ymux-full (#310)."""

    def test_release_publishes_both_apps_and_submits_both_before_waiting(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = FakeRelease(Path(tmp))
            fake.release()
            work = Path(tmp) / 'dist/releases/v1.2.3'
            self.assertIn(['build_app'], fake.commands)
            self.assertIn(['build_app', '--no-phone'], fake.commands)
            # Both are built and checked before Apple sees either, and both are submitted before
            # the first is waited for, so their processing overlaps.
            submits = [i for i, c in enumerate(fake.commands) if c[0] == 'submit']
            self.assertCountEqual([fake.commands[i][1:] for i in submits], [['submission', 'ymux.app'], ['nophone_submission', 'nophone/ymux.app']])
            self.assertLess(fake.index(['build_app', '--no-phone']), submits[0])
            self.assertLess(submits[1], fake.index(['notarize']))
            self.assertEqual(fake.notarized, ['submission', 'nophone_submission'])
            nophone, full = work / 'nophone/ymux.app', work / 'ymux.app'
            self.assertEqual(plistlib.loads((nophone / 'Contents/Info.plist').read_bytes())['YmuxVariant'], d.NOPHONE_VARIANT)
            self.assertNotIn('YmuxVariant', plistlib.loads((full / 'Contents/Info.plist').read_bytes()))
            sums = (work / 'SHA256SUMS').read_text().splitlines()
            # The name releases always used is the app without phone access; the full app is ymux-full.
            for asset, app in [(d.APP_ASSET, nophone), (d.FULL_ASSET, full)]:
                archive = work / asset
                self.assertIn(f'{hashlib.sha256(archive.read_bytes()).hexdigest()}  {asset}', sums)
                self.assertEqual(fake.assets[asset], archive.read_bytes())
                zipped = next(c for c in fake.commands if c[0] == 'ditto' and c[-1] == str(archive))
                self.assertEqual(zipped[-2], str(app))
            self.assertEqual(d.FULL_ASSET, 'ymux-full-macos-arm64.zip')
            self.assertEqual(d.APP_ASSET, 'ymux-macos-arm64.zip')
            download = next(c for c in fake.commands if c[:3] == ['gh', 'release', 'download'])
            self.assertIn(d.APP_ASSET, download)
            self.assertIn(d.FULL_ASSET, download)
            notes = (work / 'release-notes.md').read_text()
            self.assertIn(d.FULL_ASSET, notes)
            self.assertIn('nophone_submission-id', notes)
            # This Mac installs the full app.
            self.assertEqual(fake.installed, [full])

    def test_a_no_phone_app_with_the_phone_module_stops_before_notarizing(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = FakeRelease(Path(tmp), phone_in_nophone=True)
            with self.assertRaisesRegex(RuntimeError, 'has the phone module'):
                fake.release()
            self.assertFalse(any(c[0] in ('submit', 'notarize') for c in fake.commands))
            self.assertEqual(fake.assets, {})

    def test_a_resumed_release_submits_only_the_missing_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            # Staged before #310: the full app already submitted, no app without phone access yet.
            fake = FakeRelease(Path(tmp))
            work = Path(tmp) / 'dist/releases/v1.2.3'
            work.mkdir(parents=True)
            app = fake.build_app()
            shutil.copytree(app, work / 'ymux.app')
            state = {'commit': COMMIT, 'version': '1.2.3', 'build': '9', 'submission': 'earlier-id',
                     'binary_sha256': hashlib.sha256((work / 'ymux.app/Contents/MacOS/ymux').read_bytes()).hexdigest()}
            (work / 'state.json').write_text(json.dumps(state))
            fake.commands.clear()
            fake.release()
            self.assertEqual([c for c in fake.commands if c[0] == 'build_app'], [['build_app', '--no-phone']])
            self.assertEqual([c[1] for c in fake.commands if c[0] == 'submit'], ['nophone_submission'])
            self.assertIn('earlier-id', (work / 'release-notes.md').read_text())

    def test_check_variant_looks_for_the_phone_module(self):
        with tempfile.TemporaryDirectory() as tmp:
            with_phone, without = Path(tmp) / 'a', Path(tmp) / 'b'
            with_phone.write_bytes(b'\x00$s9YmuxPhone11PhoneAccessC\x00')
            without.write_bytes(b'\x00$s8YmuxCore11CoordinatorC\x00')
            d.check_variant(with_phone, True)
            d.check_variant(without, False)
            with self.assertRaisesRegex(RuntimeError, 'lacks the phone module'):
                d.check_variant(without, True)
            with self.assertRaisesRegex(RuntimeError, 'has the phone module'):
                d.check_variant(with_phone, False)

    def test_the_flag_or_the_environment_leaves_phone_access_out(self):
        for no_phone, env, expected in [(False, {}, True), (True, {}, False), (False, {'YMUX_NO_PHONE': '1'}, False), (False, {'YMUX_NO_PHONE': '0'}, True)]:
            with self.subTest(no_phone=no_phone, env=env), patch.dict(os.environ, env):
                if not env:
                    os.environ.pop('YMUX_NO_PHONE', None)
                self.assertEqual(d.phone_requested(no_phone), expected)

    def test_swift_variant_sets_the_manifest_switch(self):
        with patch.dict(os.environ, {'YMUX_NO_PHONE': '1'}):
            self.assertNotIn('YMUX_NO_PHONE', d.swift_variant(True), 'a build with phone access ignores an exported YMUX_NO_PHONE')
            self.assertEqual(d.swift_variant(False)['YMUX_NO_PHONE'], '1')

    def compile_release(self, binaries):
        with tempfile.TemporaryDirectory() as tmp:
            builds = []
            def run(*args, capture=False, check=True, env=None):
                if '--show-bin-path' not in args:
                    builds.append((list(args), env))
                    if args[-1] == 'ymux':
                        (Path(tmp) / 'ymux').write_bytes(binaries[len(builds) - 1])
                return subprocess.CompletedProcess(args, 0, tmp if capture else None, '')
            with patch.object(d, 'run', side_effect=run):
                d.compile_release()
            return builds

    def test_compiling_ahead_builds_what_the_release_will_and_checks_both_variants(self):
        builds = self.compile_release([b'ymux', b'ymux YmuxPhone'])
        # The full app last: a release builds it first and finds it as it needs it.
        self.assertEqual([env.get('YMUX_NO_PHONE') for _, env in builds], ['1', None])
        for args, _ in builds:
            self.assertEqual(args, ['swift', 'build', '-c', 'release', '--scratch-path', d.RELEASE_SCRATCH, '--product', 'ymux'])
        with self.assertRaisesRegex(RuntimeError, 'has the phone module'):
            self.compile_release([b'ymux YmuxPhone', b'ymux YmuxPhone'])

    @patch.object(d, 'strip_release')
    def test_both_variants_bundle_katex(self, _strip):
        """Math in Markdown pages (#317) reads KaTeX from Contents/Resources/KaTeX in either app."""
        for phone in (True, False):
            with self.subTest(phone=phone), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / 'VERSION').write_text('1.2.3\n'); (root / 'BUILD_NUMBER').write_text('9\n')
                (root / 'Assets').mkdir(); (root / 'ThirdParty').mkdir()
                for design in ('Paper', 'Monogram'):
                    (root / 'Assets' / f'AppIcon-{design}.icns').write_bytes(design.encode())
                for name in ('Ghostty-LICENSE', 'highlight.js-LICENSE', *d.THEME_LICENSES):
                    (root / 'ThirdParty' / name).write_text(name)
                katex_fixture(root)
                bin_dir = root / 'bin'; bin_dir.mkdir()
                (bin_dir / 'ymux').write_bytes(b'mach-o with YmuxPhone' if phone else b'mach-o without it')
                def run(*args, capture=False, check=True, env=None):
                    args = [str(a) for a in args]
                    out = str(bin_dir) if args[:2] == ['swift', 'build'] and '--show-bin-path' in args else COMMIT[:12] if args[:2] == ['git', 'rev-parse'] else ''
                    return subprocess.CompletedProcess(args, 0, out if capture else None, '' if capture else None)
                bundled = []
                def staged(app, target, bundle):
                    resources = app / 'Contents/Resources'
                    bundled.extend(sorted(str(f.relative_to(resources)) for f in resources.rglob('*') if f.is_file() and 'KaTeX' in str(f)))
                with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=run), patch.object(d, 'identity', return_value='ID'), \
                        patch.object(d, 'verify'), patch.object(d, 'replace_app', side_effect=staged):
                    d.build_app(phone=phone)
                self.assertEqual(bundled, ['KaTeX/LICENSE', 'KaTeX/fonts/KaTeX_Main-Regular.woff2', 'KaTeX/fonts/KaTeX_Math-Italic.woff2',
                                           'KaTeX/katex.min.css', 'KaTeX/katex.min.js', 'Licenses/KaTeX-LICENSE'])
                # Without the vendored files there's no app to build.
                (root / 'Resources/KaTeX/katex.min.js').unlink()
                with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=run), patch.object(d, 'identity', return_value='ID'), \
                        patch.object(d, 'verify'), patch.object(d, 'replace_app') as replace:
                    with self.assertRaisesRegex(RuntimeError, 'katex.min.js'):
                        d.build_app(phone=phone)
                    replace.assert_not_called()

    @patch.object(d, 'strip_release')
    def test_both_variants_bundle_theme_licenses(self, _strip):
        """The color schemes built-in themes are adapted from (#379) are under MIT, which goes with the app."""
        for name in d.THEME_LICENSES:
            self.assertIn('Copyright (c)', (Path(__file__).parents[2] / 'ThirdParty' / name).read_text())
        for phone in (True, False):
            with self.subTest(phone=phone), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / 'VERSION').write_text('1.2.3\n'); (root / 'BUILD_NUMBER').write_text('9\n')
                (root / 'Assets').mkdir(); (root / 'ThirdParty').mkdir()
                for design in ('Paper', 'Monogram'):
                    (root / 'Assets' / f'AppIcon-{design}.icns').write_bytes(design.encode())
                names = ('Ghostty-LICENSE', 'highlight.js-LICENSE', *d.THEME_LICENSES)
                for name in names:
                    (root / 'ThirdParty' / name).write_text(name)
                katex_fixture(root)
                bin_dir = root / 'bin'; bin_dir.mkdir()
                (bin_dir / 'ymux').write_bytes(b'mach-o with YmuxPhone' if phone else b'mach-o without it')
                def run(*args, capture=False, check=True, env=None):
                    args = [str(a) for a in args]
                    out = str(bin_dir) if args[:2] == ['swift', 'build'] and '--show-bin-path' in args else COMMIT[:12] if args[:2] == ['git', 'rev-parse'] else ''
                    return subprocess.CompletedProcess(args, 0, out if capture else None, '' if capture else None)
                bundled = []
                def staged(app, target, bundle):
                    bundled.extend(sorted(f.name for f in (app / 'Contents/Resources/Licenses').iterdir()))
                with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=run), patch.object(d, 'identity', return_value='ID'), \
                        patch.object(d, 'verify'), patch.object(d, 'replace_app', side_effect=staged):
                    d.build_app(phone=phone)
                self.assertEqual(bundled, sorted([*names, 'KaTeX-LICENSE']))
                # Without one there's no app to build.
                (root / 'ThirdParty' / d.THEME_LICENSES[0]).unlink()
                with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=run), patch.object(d, 'identity', return_value='ID'), \
                        patch.object(d, 'verify'), patch.object(d, 'replace_app') as replace:
                    with self.assertRaises(FileNotFoundError):
                        d.build_app(phone=phone)
                    replace.assert_not_called()

    @patch.object(d, 'strip_release')
    def test_build_app_without_phone_access(self, _strip):
        with tempfile.TemporaryDirectory() as tmp:
            root, commands = Path(tmp), []
            (root / 'VERSION').write_text('1.2.3\n'); (root / 'BUILD_NUMBER').write_text('9\n')
            (root / 'Assets').mkdir(); (root / 'ThirdParty').mkdir()
            for design in ('Paper', 'Monogram'):
                (root / 'Assets' / f'AppIcon-{design}.icns').write_bytes(design.encode())
            for name in ('Ghostty-LICENSE', 'highlight.js-LICENSE', *d.THEME_LICENSES):
                (root / 'ThirdParty' / name).write_text(name)
            katex_fixture(root)
            bin_dir = root / 'bin'; bin_dir.mkdir()
            (bin_dir / 'ymux').write_bytes(b'mach-o without the phone module')
            def run(*args, capture=False, check=True, env=None):
                args = [str(a) for a in args]
                commands.append((args, env))
                out = ''
                if args[:2] == ['swift', 'build'] and '--show-bin-path' in args:
                    out = str(bin_dir)
                elif args[:2] == ['git', 'rev-parse']:
                    out = COMMIT[:12]
                return subprocess.CompletedProcess(args, 0, out if capture else None, '' if capture else None)
            replaced = []
            with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=run), patch.object(d, 'identity', return_value='ID'), \
                    patch.object(d, 'verify'), patch.object(d, 'replace_app', side_effect=lambda app, target, bundle: replaced.append((plistlib.loads((app / 'Contents/Info.plist').read_bytes()), target))):
                target = d.build_app(phone=False)
            builds = [(a, e) for a, e in commands if a[:2] == ['swift', 'build']]
            self.assertTrue(builds)
            signed = [a[-1] for a, _ in commands if a[0] == 'codesign']
            self.assertTrue(signed[0].endswith('.app'))
            for args, env in builds:
                self.assertEqual(env['YMUX_NO_PHONE'], '1')
                self.assertEqual(args[args.index('--scratch-path') + 1], d.RELEASE_SCRATCH)
            self.assertEqual(target, root / 'dist/nophone/ymux.app')
            info, staged_target = replaced[0]
            self.assertEqual(staged_target, target)
            self.assertEqual(info['YmuxVariant'], d.NOPHONE_VARIANT)
            self.assertEqual(info['CFBundleURLTypes'][0]['CFBundleURLSchemes'], ['ymux'])
            self.assertEqual(info['CFBundleIdentifier'], d.RELEASE_ID, 'the same identity as the full app, so it keeps its data and privacy grants')
            # A binary that has the phone module isn't packaged as one without it.
            (bin_dir / 'ymux').write_bytes(b'mach-o with YmuxPhone')
            with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=run), patch.object(d, 'identity', return_value='ID'), \
                    patch.object(d, 'verify'), patch.object(d, 'replace_app') as replace:
                with self.assertRaisesRegex(RuntimeError, 'has the phone module'):
                    d.build_app(phone=False)
                replace.assert_not_called()

    @patch.object(d, 'strip_release')
    def test_only_release_builds_register_ymux_url_scheme(self, _strip):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'VERSION').write_text('1.2.3\n'); (root / 'BUILD_NUMBER').write_text('9\n')
            (root / 'Assets').mkdir(); (root / 'ThirdParty').mkdir()
            for design in ('Paper', 'Monogram'):
                for suffix in ('', '-Dev'):
                    (root / 'Assets' / f'AppIcon-{design}{suffix}.icns').write_bytes(f'{design}{suffix}'.encode())
            for name in ('Ghostty-LICENSE', 'highlight.js-LICENSE', *d.THEME_LICENSES):
                (root / 'ThirdParty' / name).write_text(name)
            katex_fixture(root)
            bin_dir = root / 'bin'; bin_dir.mkdir()
            (bin_dir / 'ymux').write_bytes(b'mach-o with YmuxPhone')
            def run(*args, capture=False, check=True, env=None):
                args = [str(a) for a in args]
                out = str(bin_dir) if args[:2] == ['swift', 'build'] and '--show-bin-path' in args else COMMIT[:12] if args[:2] == ['git', 'rev-parse'] else ''
                return subprocess.CompletedProcess(args, 0, out if capture else None, '' if capture else None)
            for dev, preview, expected_registered in [(False, False, True), (True, False, False), (False, True, False)]:
                with self.subTest(dev=dev, preview=preview):
                    replaced = []
                    with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=run), patch.object(d, 'identity', return_value='ID'), \
                            patch.object(d, 'verify'), patch.object(d, 'replace_app', side_effect=lambda app, target, bundle: replaced.append(plistlib.loads((app / 'Contents/Info.plist').read_bytes()))):
                        d.build_app(dev=dev, preview=preview, phone=True)
                    info = replaced[0]
                    if expected_registered:
                        self.assertEqual(info['CFBundleURLTypes'], [{'CFBundleURLName': d.RELEASE_ID + '.goal', 'CFBundleURLSchemes': ['ymux'], 'CFBundleTypeRole': 'Viewer'}])
                    else:
                        self.assertNotIn('CFBundleURLTypes', info)


class ReleaseSymbolTests(unittest.TestCase):
    uuid = '12345678-1234-1234-1234-123456789ABC'

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name in ('VERSION', 'BUILD_NUMBER', 'ThirdParty', 'Assets', 'Resources'):
            (self.root / name).symlink_to(d.ROOT / name)
        self.binary = self.root / 'ymux'
        self.steps = []

    def build(self, phone=True, dev=False, preview=False, failure=None):
        raw = b'local symbols ' + (b'YmuxPhone' if phone else b'YmuxCore')
        self.binary.write_bytes(raw)
        self.steps.clear()
        archive = self.root / 'dist' / ('' if phone else 'nophone') / 'ymux-debug'
        saved = archive / f'{self.uuid}.dwarf'

        def run(*args, **kwargs):
            out = ''
            if args[0] == 'xcrun':
                tool = args[1]
                self.steps.append(tool)
                if tool == failure:
                    raise subprocess.CalledProcessError(1, args)
                if tool == 'dsymutil':
                    self.assertEqual(args[2], '--flat')
                    self.assertEqual(args[3].read_bytes(), raw)
                    args[-1].write_bytes(raw)
                elif tool == 'dwarfdump':
                    uuid = self.uuid
                    if ((failure == 'mismatch' and args[-1].suffix == '.dwarf') or
                            (failure == 'changed' and 'strip' in self.steps)):
                        uuid = '00000000-0000-0000-0000-000000000000'
                    out = f'UUID: {uuid} (arm64) {args[-1]}'
                elif tool == 'strip':
                    self.assertEqual(args[2:-1], ('-x',))
                    self.assertEqual(saved.read_bytes(), raw)
                    args[-1].write_bytes(b'YmuxCore' if failure == 'variant' else raw.split()[-1])
                elif tool == 'nm' and failure != 'export':
                    out = '000000010164448c (__TEXT,__text) external _catch_exception_raise'
            elif args[0] == 'codesign':
                self.steps.append('codesign')
                app = args[-1]
                self.assertEqual(list(app.rglob('*.dwarf')), [])
                self.assertEqual((app / 'Contents/MacOS/ymux').read_bytes(), raw if dev or preview else raw.split()[-1])
            return subprocess.CompletedProcess(args, 0, out, '')

        with patch.object(d, 'ROOT', self.root), patch.object(d, 'identity', return_value='ID'), \
                patch.object(d, 'swift_build', return_value=self.binary), patch.object(d, 'run', side_effect=run), \
                patch.object(d, 'verify'), patch.object(d, 'replace_app'):
            d.build_app(phone=phone, dev=dev, preview=preview)
        self.assertEqual(self.binary.read_bytes(), raw)
        return saved

    def test_both_releases_save_symbols_and_strip_the_app_copy_before_signing(self):
        for phone in (True, False):
            with self.subTest(phone=phone):
                saved = self.build(phone=phone)
                self.assertEqual(saved.read_bytes(), self.binary.read_bytes())
                self.assertEqual([step for step in self.steps if step != 'dwarfdump'],
                                 ['dsymutil', 'strip', 'nm', 'codesign'])

    def test_dev_and_preview_keep_local_symbols(self):
        for options in (dict(dev=True), dict(dev=True, phone=False), dict(preview=True)):
            with self.subTest(**options):
                self.assertFalse(self.build(**options).exists())
                self.assertEqual(self.steps, ['codesign'])

    def test_failures_stop_before_signing(self):
        for failure, error, message in [('dsymutil', subprocess.CalledProcessError, 'dsymutil'),
                                        ('mismatch', RuntimeError, 'do not match'),
                                        ('strip', subprocess.CalledProcessError, 'strip'),
                                        ('changed', RuntimeError, 'changed the Mach-O UUID'),
                                        ('export', RuntimeError, '_catch_exception_raise'),
                                        ('variant', RuntimeError, 'lacks the phone module')]:
            with self.subTest(failure=failure):
                with self.assertRaisesRegex(error, message):
                    self.build(failure=failure)
                self.assertNotIn('codesign', self.steps)
                if failure in ('dsymutil', 'mismatch'):
                    self.assertNotIn('strip', self.steps)

    def test_rebuilding_replaces_the_same_uuid_and_retains_ten_per_variant(self):
        saved = self.build()
        saved.write_bytes(b'outdated')
        unrelated = saved.parent / 'other.dwarf'
        unrelated.touch()
        os.utime(unrelated, (0, 0))
        for i in range(10):
            older = saved.parent / f'00000000-0000-0000-0000-{i:012d}.dwarf'
            older.touch()
            os.utime(older, (i, i))
        self.build()
        self.assertEqual(saved.read_bytes(), self.binary.read_bytes())
        self.assertTrue(unrelated.exists())
        self.assertEqual(len(list(saved.parent.glob('????????-*.dwarf'))), 10)
        self.assertFalse((saved.parent / '00000000-0000-0000-0000-000000000000.dwarf').exists())


class VerifiedTestsTests(unittest.TestCase):
    """A commit tested by `verify` isn't tested again by its release (#299)."""

    def git(self, root, *args):
        return subprocess.run(['git', *args], cwd=root, check=True, text=True, capture_output=True).stdout.strip()

    def repo(self, tmp):
        root = Path(tmp)
        self.git(root, 'init', '-q', '-b', 'main')
        self.git(root, 'config', 'user.email', 'test@example.invalid')
        self.git(root, 'config', 'user.name', 'Test')
        (root / '.gitignore').write_text('dist/\n')
        (root / 'VERSION').write_text('1.2.2\n')
        (root / 'Package.swift').write_text('// one\n')
        self.git(root, 'add', '-A')
        self.git(root, 'commit', '-qm', 'base')
        return root

    def verify(self, root, jobs=(), alone=(), **options):
        runs = []
        def run(*args, capture=False, check=True, env=None):
            args = [str(a) for a in args]
            if args[0] == 'swift' or args[1:3] == ['-m', 'unittest'] or args[0].startswith(str(root / 'scripts')) or args[1].startswith(str(root / 'scripts')):
                runs.append((args, env))
                if '--record' in args:
                    Path(args[args.index('--record') + 1]).write_text(json.dumps({'alone': list(alone)}))
                return subprocess.CompletedProcess(args, 0, '', '')
            return subprocess.run(args, cwd=root, check=check, text=True, capture_output=capture)
        with patch.object(d, 'ROOT', root), patch.object(d, 'run', side_effect=run), patch.object(d, 'docker_running', return_value=True), \
                patch.object(d, 'release_compiles', side_effect=lambda: [d.Background(*job) for job in jobs]):
            d.verify_tests(**options)
        return runs

    def covers(self, root, commit):
        with patch.object(d, 'ROOT', root):
            return d.verified_record(commit)

    def test_verify_records_the_commit_and_a_version_only_commit_after_it_is_covered(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.repo(tmp)
            tested = self.git(root, 'rev-parse', 'HEAD')
            runs = self.verify(root)
            runs = runs[1:]  # After prepare-ghostty.sh.
            self.assertEqual([r[:2] for r, _ in runs], [[sys.executable, str(root / 'scripts/run-tests.py')], ['swift', 'build'], [sys.executable, '-m']])
            # The app without phone access must build too (#310).
            self.assertEqual(runs[1][1]['YMUX_NO_PHONE'], '1')
            self.assertNotIn('YMUX_NO_PHONE', runs[0][1])
            self.assertEqual(self.covers(root, tested)['commit'], tested)
            (root / 'VERSION').write_text('1.2.3\n')
            (root / 'CHANGELOG.md').write_text('## 1.2.3\n')
            self.git(root, 'add', '-A')
            self.git(root, 'commit', '-qm', 'Prepare release')
            prepared = self.git(root, 'rev-parse', 'HEAD')
            self.assertEqual(self.covers(root, prepared)['commit'], tested)

    def record(self, root):
        return json.loads((root / 'dist/verified' / (self.git(root, 'rev-parse', 'HEAD') + '.json')).read_text())

    def test_the_record_says_how_it_ran_and_names_tests_that_passed_only_alone(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.repo(tmp)
            runs = self.verify(root, alone=['A.B/c'], linux=True)
            self.assertIn([str(root / 'scripts/linux-test.sh'), '--parallel'], [args for args, _ in runs])
            self.assertEqual({k: self.record(root)[k] for k in ('parallel', 'linux', 'alone')}, {'parallel': True, 'linux': True, 'alone': ['A.B/c']})
            runs = self.verify(root, serial=True)
            self.assertIn(['swift', 'test'], [args for args, _ in runs])
            self.assertEqual({k: self.record(root)[k] for k in ('parallel', 'linux', 'alone')}, {'parallel': False, 'linux': False, 'alone': []})

    def test_a_release_that_does_not_compile_records_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.repo(tmp)
            with self.assertRaisesRegex(RuntimeError, 'compile-apps failed'), patch('sys.stderr'):
                self.verify(root, jobs=[('compile-apps', '/bin/sh', '-c', 'echo broken; exit 1')])
            self.assertFalse((root / 'dist/verified').exists())
            self.verify(root, jobs=[('compile-apps', '/usr/bin/true')])
            self.assertTrue(self.record(root))

    def test_a_failed_test_run_stops_the_background_compile_with_its_children(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.repo(tmp)
            started = []
            def suites(*args):
                # The job's child has started before the tests fail.
                while not (root / 'dist/child').exists():
                    time.sleep(0.01)
                started.append(int((root / 'dist/child').read_text()))
                raise RuntimeError('tests failed')
            with patch.object(d, 'test_suites', side_effect=suites), self.assertRaisesRegex(RuntimeError, 'tests failed'):
                self.verify(root, jobs=[('compile-apps', '/bin/sh', '-c', 'sleep 60 & echo $! > dist/new; mv dist/new dist/child; wait')])
            self.assertFalse((root / 'dist/verified').exists())
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and subprocess.run(['kill', '-0', str(started[0])], capture_output=True).returncode == 0:
                time.sleep(0.02)
            self.assertNotEqual(subprocess.run(['kill', '-0', str(started[0])], capture_output=True).returncode, 0)

    def test_a_source_change_after_the_tested_commit_is_not_covered(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.repo(tmp)
            self.verify(root)
            (root / 'Package.swift').write_text('// two\n')
            (root / 'VERSION').write_text('1.2.3\n')
            self.git(root, 'commit', '-qam', 'change')
            self.assertIsNone(self.covers(root, self.git(root, 'rev-parse', 'HEAD')))

    def test_a_commit_not_after_the_tested_one_is_not_covered(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.repo(tmp)
            base = self.git(root, 'rev-parse', 'HEAD')
            (root / 'VERSION').write_text('1.2.3\n')
            self.git(root, 'commit', '-qam', 'later')
            self.verify(root)
            # The tested commit is after `base`, not before it.
            self.assertIsNone(self.covers(root, base))

    def test_verify_refuses_a_dirty_checkout_and_records_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.repo(tmp)
            (root / 'Package.swift').write_text('// dirty\n')
            with self.assertRaises(RuntimeError):
                self.verify(root)
            self.assertFalse((root / 'dist/verified').exists())

    def test_a_malformed_or_misnamed_record_is_ignored(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.repo(tmp)
            commit = self.git(root, 'rev-parse', 'HEAD')
            folder = root / 'dist/verified'
            folder.mkdir(parents=True)
            (folder / f'{commit}.json').write_text('not json')
            (folder / ('0' * 40 + '.json')).write_text(json.dumps({'commit': commit}))
            self.assertIsNone(self.covers(root, commit))

    def test_release_skips_the_suites_for_a_verified_commit(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = FakeRelease(Path(tmp))
            with patch.object(d, 'verified_record', return_value={'commit': COMMIT}):
                fake.release()
            self.assertFalse(any('run-tests.py' in part for c in fake.commands for part in c))
            self.assertIn(['build_app'], fake.commands)

    def test_release_runs_the_suites_without_a_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = FakeRelease(Path(tmp))
            fake.release()
            self.assertTrue(any('run-tests.py' in part for c in fake.commands for part in c))


if __name__ == '__main__':
    unittest.main()
