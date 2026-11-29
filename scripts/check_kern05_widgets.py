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
import shutil
import signal
import socket
import subprocess
import sys
import tempfile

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


def run_owned(cmd, *, env, cwd, timeout=180):
    process = subprocess.Popen(cmd, env=env, cwd=cwd, start_new_session=True)
    try:
        return process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=10)
        raise RuntimeError('Owned Flutter test process timed out')


def main():
    if sys.platform != 'darwin' or ROOT != Path('/Users/emiso/Documents/ChatGPT/Emie Flutter'):
        raise SystemExit('Use the specified local macOS Flutter workspace')
    if not DART.is_file() or not (TOOLS / '.dart_tool/package_config.json').is_file():
        raise SystemExit('Existing SDK/tool cache required; no installation is performed')
    parser = argparse.ArgumentParser()
    parser.add_argument('--public', action='store_true', help='Run focused public-target capability widgets')
    parser.add_argument('--refresh-only', action='store_true', help='Run only the public chat refresh regression')
    args = parser.parse_args()
    if args.refresh_only and not args.public:
        raise SystemExit('--refresh-only requires --public')
    cases = (['test/api/kern06_public_widgets_test.dart'] if args.refresh_only else
             ['test/api/kern06_capabilities_test.dart', 'test/api/kern06_public_widgets_test.dart'] if args.public else CASES)
    if any(not (ROOT / case).is_file() for case in cases):
        raise SystemExit('A requested test file is missing')
    root = Path(tempfile.mkdtemp(prefix='emie-kern05-flutter-', dir='/private/tmp'))
    root.chmod(0o700)
    marker = root / 'owner.json'
    port = None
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
        cmd = [str(DART), f'--packages={package_config}', str(copied / 'bin/flutter_tools.dart'),
               '--no-version-check', '--suppress-analytics', 'test', '--no-pub',
               '--concurrency=1', '--reporter', 'expanded',
               *(['--dart-define=EMIE_PUBLIC=true', '--dart-define=EMIE_API_ORIGIN=https://example.test',
                  '--dart-define=EMIE_RECOVERY_ORIGIN=https://example.test'] if args.public else []),
               *(['--plain-name', 'expired availability preserves draft and refresh controls exactly one send'] if args.refresh_only else []), *cases]
        result = run_owned(sandbox + cmd, env=env, cwd=ROOT, timeout=240)
        print(f'widget-tests: exit={result}', flush=True)
        if result:
            raise SystemExit(result)
    finally:
        if marker.exists():
            expected = {'root': str(root), 'port': port, 'task': 'kern05-widget'}
            if json.loads(marker.read_text()) != expected or root.resolve().parent != Path('/private/tmp').resolve():
                raise RuntimeError('Temporary fixture identity changed; not deleting')
        shutil.rmtree(root)
        print('owned-widget-fixture-cleanup: complete', flush=True)


if __name__ == '__main__':
    main()
