"""Isolated macOS Flutter widget tests using existing cached SDK artifacts.

The fixture copies Flutter Tools into an owned temporary directory, replaces its
random test-server port with one checked free TCP port, and runs under a kernel
profile that denies other network traffic, DNS service lookups, and writes outside
the fixture and this workspace. It never runs pub or modifies the installed SDK.
"""
import argparse
import errno
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
SDK = Path('/Users/emiso/flutter')
TOOLS = SDK / 'packages/flutter_tools'
DART = SDK / 'bin/cache/dart-sdk/bin/dart'
CASES = [
    'test/api/kern05_response_test.dart',
    'test/api/kern06_capabilities_test.dart',
    'test/api/kern02_pending_actions_test.dart',
    'test/api/kern04_memory_status_test.dart',
    'test/api/durable_chat_test.dart',
    'test/product_b2/product_widgets_test.dart',
    'test/security/chat_account_isolation_test.dart',
]


class OwnedProcessCleanupUnconfirmed(RuntimeError):
    pass


class OwnedProcessInterrupted(KeyboardInterrupt):
    def __init__(self, signum):
        super().__init__(f'Owned Flutter process interrupted: {signum}')
        self.signum = signum


_INTERRUPTS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def group_absent(pid):
    try:
        os.killpg(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def run_owned(cmd, *, env, cwd, timeout=180):
    if threading.current_thread() is not threading.main_thread():
        raise RuntimeError('Owned Flutter process requires the main thread')
    if signal.getsignal(signal.SIGCHLD) is not signal.SIG_DFL:
        raise RuntimeError('Owned Flutter process requires exclusive child waiting')
    if any(sig in signal.pthread_sigmask(signal.SIG_BLOCK, set()) for sig in _INTERRUPTS):
        raise RuntimeError('Owned Flutter process cannot start with blocked interrupts')
    previous = {}
    pending = []
    spawning = False
    cleaning = False

    def interrupted(signum, _frame):
        nonlocal cleaning
        if spawning or cleaning:
            pending.append(signum)
            return
        cleaning = True
        raise OwnedProcessInterrupted(signum)

    try:
        # Do not let a signal arrive between installing a handler and saving
        # its predecessor. Restore the mask before Popen so the child inherits
        # its normal, unblocked abort signals.
        setup_mask = signal.pthread_sigmask(signal.SIG_BLOCK, set(_INTERRUPTS))
        try:
            for sig in _INTERRUPTS:
                previous[sig] = signal.signal(sig, interrupted)
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, setup_mask)
        process = None
        try:
            spawning = True
            try:
                process = subprocess.Popen(cmd, env=env, cwd=cwd, start_new_session=True)
            finally:
                spawning = False
            if pending:
                cleaning = True
                raise OwnedProcessInterrupted(pending[0])
            result = process.wait(timeout=timeout)
            if not group_absent(process.pid):
                raise OwnedProcessCleanupUnconfirmed('Owned Flutter process group not confirmed absent')
            return result
        except BaseException as exc:
            cleaning = True
            if process is None:
                raise OwnedProcessCleanupUnconfirmed('Owned Flutter process handle unavailable') from exc
            try:
                if process.returncode is None:
                    try:
                        os.killpg(process.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        if process.returncode is None:
                            try:
                                os.killpg(process.pid, signal.SIGKILL)
                            except ProcessLookupError:
                                pass
                        process.wait(timeout=10)
                if process.returncode is None or not group_absent(process.pid):
                    raise OwnedProcessCleanupUnconfirmed('Owned Flutter process group not confirmed absent')
            except BaseException as cleanup_error:
                raise OwnedProcessCleanupUnconfirmed('Owned Flutter process cleanup unconfirmed') from cleanup_error
            if isinstance(exc, subprocess.TimeoutExpired):
                raise RuntimeError('Owned Flutter test process timed out') from None
            raise
    finally:
        # The child is either collected or has not been assigned; never mask
        # its abort signals during Popen. Only restoration is temporarily masked.
        failure_in_flight = sys.exc_info()[1]
        cleaning = True
        try:
            old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, set(_INTERRUPTS))
            try:
                for sig, old_handler in previous.items():
                    signal.signal(sig, old_handler)
            finally:
                signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
        except (Exception, KeyboardInterrupt) as restore_error:
            if failure_in_flight is None:
                raise
            try:
                print('owned-widget-signal-handler-restore-failed', file=sys.stderr, flush=True)
            except Exception:
                pass
        if failure_in_flight is None and pending:
            raise OwnedProcessInterrupted(pending[0])


def main():
    if sys.platform != 'darwin' or ROOT != Path('/Users/emiso/Documents/ChatGPT/Emie Flutter'):
        raise SystemExit('Use the specified local macOS Flutter workspace')
    if not DART.is_file() or not (TOOLS / '.dart_tool/package_config.json').is_file():
        raise SystemExit('Existing SDK/tool cache required; no installation is performed')
    parser = argparse.ArgumentParser()
    parser.add_argument('--public', action='store_true', help='Run focused public-target capability widgets')
    parser.add_argument('--refresh-only', action='store_true', help='Run only the public chat refresh regression')
    kern02 = parser.add_mutually_exclusive_group()
    kern02.add_argument('--kern02-target-relaunch', action='store_true',
                        help='Run the synthetic A/B/A target lifecycle in separate test processes')
    kern02.add_argument('--kern02-pending-regression', action='store_true',
                        help='Run the adjacent pending-action and account-isolation tests')
    args = parser.parse_args()
    if args.refresh_only and not args.public:
        raise SystemExit('--refresh-only requires --public')
    if (args.kern02_target_relaunch or args.kern02_pending_regression) and (args.public or args.refresh_only):
        raise SystemExit('KERN-02 modes cannot be combined with public/refresh modes')
    cases = (['test/api/kern02_target_relaunch_test.dart'] if args.kern02_target_relaunch else
             ['test/api/kern02_pending_actions_test.dart', 'test/api/durable_chat_test.dart',
              'test/security/chat_account_isolation_test.dart'] if args.kern02_pending_regression else
             ['test/api/kern06_public_widgets_test.dart'] if args.refresh_only else
             ['test/api/kern06_capabilities_test.dart', 'test/api/kern06_public_widgets_test.dart'] if args.public else CASES)
    if any(not (ROOT / case).is_file() for case in cases):
        raise SystemExit('A requested test file is missing')
    root = Path(tempfile.mkdtemp(prefix='emie-kern05-flutter-', dir='/private/tmp'))
    root.chmod(0o700)
    marker = root / 'owner.json'
    port = None
    cleanup_confirmed = True
    try:
        shadow = root / 'flutter'
        shadow.mkdir()
        for item in SDK.iterdir():
            if item.name != 'bin':
                (shadow / item.name).symlink_to(item, target_is_directory=item.is_dir())
        (shadow / 'bin').mkdir()
        for item in (SDK / 'bin').iterdir():
            if item.name != 'cache':
                (shadow / 'bin' / item.name).symlink_to(item, target_is_directory=item.is_dir())
        cache = shadow / 'bin/cache'
        cache.mkdir()
        for item in (SDK / 'bin/cache').iterdir():
            dest = cache / item.name
            if item.is_dir():
                dest.symlink_to(item, target_is_directory=True)
            elif item.name != 'flutter_tools.snapshot':
                shutil.copy2(item, dest)
        copied = root / 'flutter_tools'
        shutil.copytree(TOOLS / 'lib', copied / 'lib')
        (copied / 'bin').mkdir()
        shutil.copy2(TOOLS / 'bin/flutter_tools.dart', copied / 'bin/flutter_tools.dart')
        device = copied / 'lib/src/test/flutter_tester_device.dart'
        source = device.read_text()
        original = '_server = await bind(host, /*port*/ 0);'
        replacement = "_server = await bind(host, int.parse(platform.environment['KERN05_TEST_PORT']!));"
        if source.count(original) != 1:
            raise RuntimeError('Unexpected Flutter Tools source; no patch applied')
        device.write_text(source.replace(original, replacement))
        config = json.loads((TOOLS / '.dart_tool/package_config.json').read_text())
        tools_entries = [item for item in config['packages'] if item['name'] == 'flutter_tools']
        if len(tools_entries) != 1 or any(
            not item['rootUri'].startswith('file:') for item in config['packages'] if item['name'] != 'flutter_tools'
        ):
            raise RuntimeError('Unexpected cached package configuration')
        tools_entries[0]['rootUri'] = copied.as_uri() + '/'
        package_config = root / 'package_config.json'
        package_config.write_text(json.dumps(config))
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            port = probe.getsockname()[1]
        marker.write_text(json.dumps({'root': str(root), 'port': port, 'task': 'kern05-widget'}))
        taken = subprocess.run(['/usr/sbin/lsof', '-nP', f'-iTCP:{port}'], capture_output=True)
        if taken.returncode != 1 or taken.stdout:
            raise RuntimeError('Test port is not demonstrably free')
        policy = (f'(version 1)(allow default)(deny network*)'
                  f'(allow network-inbound (local ip "localhost:{port}"))'
                  f'(allow network-outbound (remote ip "localhost:{port}"))'
                  '(deny mach-lookup (global-name "com.apple.mDNSResponder"))'
                  '(deny mach-lookup (global-name "com.apple.mDNSResponder.dnsproxy"))'
                  f'(deny file-write*)(allow file-write* (subpath "{root}") (subpath "{ROOT}"))')
        env = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(root), 'TMPDIR': str(root),
               'PUB_CACHE': '/Users/emiso/.pub-cache', 'FLUTTER_ROOT': str(shadow),
               'FLUTTER_ALREADY_LOCKED': 'true', 'FLUTTER_SUPPRESS_ANALYTICS': 'true',
               'CI': 'true', 'KERN05_TEST_PORT': str(port)}
        verify = '''import errno,signal,socket,uuid
signal.alarm(8)
for address in [('127.0.0.1',1),('192.0.2.1',443)]:
 with socket.socket() as s:
  assert s.connect_ex(address) in (errno.EPERM,errno.EACCES), 'unowned network permitted'
with socket.socket() as s:
 try: s.bind(('127.0.0.1',0))
 except PermissionError: pass
 else: raise AssertionError('unowned bind permitted')
try: socket.getaddrinfo('kern05-'+uuid.uuid4().hex+'.example.com',443)
except socket.gaierror: pass
else: raise AssertionError('external DNS resolved')
print('widget-sandbox-self-test: exit=0',flush=True)
'''
        sandbox = ['/usr/bin/sandbox-exec', '-p', policy]
        result = run_owned(sandbox + [sys.executable, '-I', '-B', '-c', verify], env=env, cwd=ROOT, timeout=15)
        if result:
            raise RuntimeError(f'Widget sandbox self-test failed: {result}')
        base = [str(DART), f'--packages={package_config}', str(copied / 'bin/flutter_tools.dart'),
                '--no-version-check', '--suppress-analytics', 'test', '--no-pub',
                '--concurrency=1', '--reporter', 'expanded']
        if args.kern02_target_relaunch:
            lifecycle_root = root / ('kern02-target-test.' + secrets.token_hex(4))
            lifecycle_root.mkdir(mode=0o700)
            shared = lifecycle_root / 'shared.json'
            if os.path.lexists(shared):
                raise RuntimeError('Synthetic shared store unexpectedly exists')
            stages = (('create', 'https://a.example.test'),
                      ('foreign', 'https://b.example.test'),
                      ('return', 'https://a.example.test'))
            for stage, origin in stages:
                if stage != 'create' and (shared.is_symlink() or not shared.is_file()):
                    raise RuntimeError('Previous synthetic lifecycle store unavailable')
                print(f'kern02-lifecycle: {stage} origin={origin}', flush=True)
                cmd = base + ['--dart-define=EMIE_PUBLIC=true',
                              f'--dart-define=EMIE_API_ORIGIN={origin}',
                              f'--dart-define=EMIE_RECOVERY_ORIGIN={origin}',
                              '--dart-define=KERN02_LIFECYCLE_TEST=true',
                              f'--dart-define=KERN02_STAGE={stage}',
                              f'--dart-define=KERN02_SHARED_FILE={shared}', *cases]
                result = run_owned(sandbox + cmd, env=env, cwd=ROOT, timeout=240)
                print(f'kern02-lifecycle-{stage}: exit={result}', flush=True)
                if result:
                    raise SystemExit(result)
        else:
            cmd = base + [*(['--dart-define=EMIE_PUBLIC=true', '--dart-define=EMIE_API_ORIGIN=https://example.test',
                             '--dart-define=EMIE_RECOVERY_ORIGIN=https://example.test'] if args.public else []),
                          *(['--plain-name', 'expired availability preserves draft and refresh controls exactly one send'] if args.refresh_only else []), *cases]
            result = run_owned(sandbox + cmd, env=env, cwd=ROOT, timeout=240)
            print(f'widget-tests: exit={result}', flush=True)
            if result:
                raise SystemExit(result)
    except OwnedProcessCleanupUnconfirmed:
        cleanup_confirmed = False
        raise
    finally:
        if not cleanup_confirmed:
            print(f'owned-widget-fixture-cleanup: unconfirmed; preserved={root}', flush=True)
        else:
            if marker.exists():
                expected = {'root': str(root), 'port': port, 'task': 'kern05-widget'}
                if json.loads(marker.read_text()) != expected or root.resolve().parent != Path('/private/tmp').resolve():
                    raise RuntimeError('Temporary fixture identity changed; not deleting')
            shutil.rmtree(root)
            print('owned-widget-fixture-cleanup: complete', flush=True)


if __name__ == '__main__':
    main()
