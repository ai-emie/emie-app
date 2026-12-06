"""One-purpose loopback backend for the KERN-02 iOS relaunch observation.

This process binds only 127.0.0.1:8018, uses a fixed synthetic account and
never calls an external service or opens a database. The one chat POST is
recorded before its connection is closed without a response. Session history
and session-action lists stay empty, so they cannot recreate a pending ID.
Only method, fixed route names, synthetic action/session IDs and outcomes are
written to the caller's private evidence directory; request bodies, tokens,
passwords, prompts and headers are never logged.
"""
from __future__ import annotations

import argparse
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import signal
import socket
import stat
import time
from urllib.parse import urlsplit


HOST = '127.0.0.1'
PORT = 8018
EMAIL = 'kern02@example.invalid'
PASSWORD = 'Kern02SyntheticOnly!'
ACCESS = 'kern02-ios-access'
REFRESH = 'kern02-ios-refresh'
ACCOUNT = 'kern02-ios-owner'
UUID = re.compile(r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z')
MAX_BODY = 16384


def _private_directory(value: str) -> Path:
    root = Path(value)
    if not root.is_absolute() or root.parent != Path('/private/tmp'):
        raise ValueError('evidence directory must be directly under /private/tmp')
    info = root.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) != 0o700 or root.resolve() != root):
        raise ValueError('private owned evidence directory required')
    return root


class FixtureServer(HTTPServer):
    allow_reuse_address = False

    def __init__(self, evidence_dir: Path):
        super().__init__((HOST, PORT), FixtureHandler, bind_and_activate=False)
        self.action_id: str | None = None
        self.session_id: str | None = None
        self.chat_posts = 0
        self._event_fd: int | None = None
        try:
            # Binding an already occupied address fails; no foreign process is
            # contacted, stopped, or replaced.
            self.server_bind()
            self.server_activate()
            self._event_fd = os.open(
                evidence_dir / 'requests.jsonl',
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, 'O_NOFOLLOW', 0),
                0o600,
            )
        except BaseException:
            self.server_close()
            raise

    def verify_request(self, request, client_address):
        return client_address[0] == HOST

    def record(self, method: str, route: str, **fields):
        event = {'monotonic_ns': time.monotonic_ns(), 'wall_time_ns': time.time_ns(), 'method': method,
                 'route': route, **fields}
        raw = (json.dumps(event, sort_keys=True, separators=(',', ':')) + '\n').encode('ascii')
        if self._event_fd is None or os.write(self._event_fd, raw) != len(raw):
            raise OSError('synthetic evidence write failed')
        os.fsync(self._event_fd)

    def server_close(self):
        if getattr(self, '_event_fd', None) is not None:
            os.close(self._event_fd)
            self._event_fd = None
        super().server_close()

    def handle_error(self, request, client_address):
        # Do not print request-derived data or raw exception text.
        return


class FixtureHandler(BaseHTTPRequestHandler):
    server: FixtureServer
    protocol_version = 'HTTP/1.0'

    def log_message(self, _format, *_args):
        return

    def _reply(self, status: int, value: dict):
        raw = json.dumps(value, separators=(',', ':')).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(raw)))
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(raw)
        self.close_connection = True

    def _body(self):
        try:
            length = int(self.headers.get('Content-Length', '0'))
            if not 0 < length <= MAX_BODY:
                return None
            value = json.loads(self.rfile.read(length))
            return value if isinstance(value, dict) else None
        except (ValueError, UnicodeError, json.JSONDecodeError):
            return None

    def _authorized(self):
        return hmac.compare_digest(self.headers.get('Authorization', ''), 'Bearer ' + ACCESS)

    def _denied(self, method: str):
        self.server.record(method, 'unrecognized_or_unauthorized', outcome='denied')
        self._reply(404, {'detail': 'synthetic route unavailable'})

    def do_POST(self):
        path = urlsplit(self.path).path
        if path == '/v1/auth/login':
            body = self._body()
            valid = (body is not None and body.get('email') == EMAIL
                     and body.get('password') == PASSWORD)
            self.server.record('POST', path, outcome='accepted' if valid else 'denied')
            if not valid:
                self._reply(401, {'detail': 'synthetic login rejected'})
                return
            self._reply(200, {'access_token': ACCESS, 'refresh_token': REFRESH,
                              'token_type': 'bearer'})
            return
        if path == '/v1/chat/respond' and self._authorized():
            body = self._body()
            action = body.get('action_id') if body is not None else None
            session = body.get('chat_session_id') if body is not None else None
            if (not isinstance(action, str) or UUID.fullmatch(action) is None
                    or not isinstance(session, str) or UUID.fullmatch(session) is None):
                self.server.record('POST', path, outcome='invalid_synthetic_identity')
                self._reply(422, {'detail': 'synthetic identity required'})
                return
            self.server.chat_posts += 1
            count = self.server.chat_posts
            self.server.record('POST', path, action_id=action, session_id=session,
                               chat_post_count=count,
                               outcome='connection_lost' if count == 1 else 'unexpected_repeat')
            if count != 1:
                self._reply(409, {'detail': 'unexpected synthetic repeat'})
                return
            self.server.action_id, self.server.session_id = action, session
            self.close_connection = True
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self.connection.close()
            return
        self._denied('POST')

    def do_GET(self):
        path = urlsplit(self.path).path
        if not self._authorized():
            self._denied('GET')
            return
        if path == '/v1/me':
            self.server.record('GET', path)
            self._reply(200, {'id': ACCOUNT, 'email': EMAIL, 'name': 'KERN02'})
            return
        if path == '/v1/profile':
            self.server.record('GET', path)
            self._reply(200, {'id': ACCOUNT, 'email': EMAIL, 'username': 'KERN02',
                              'bio': '', 'daily_goal': ''})
            return
        if path == '/v1/chat/sessions':
            self.server.record('GET', path)
            self._reply(200, {'items': []})
            return
        prefix = '/v1/chat/sessions/'
        if path.startswith(prefix):
            parts = path[len(prefix):].split('/')
            if len(parts) in (1, 2) and UUID.fullmatch(parts[0]) is not None:
                if len(parts) == 1:
                    self.server.record('GET', '/v1/chat/sessions/<id>', session_id=parts[0])
                    self._reply(200, {'messages': []})
                    return
                if parts[1] == 'actions':
                    self.server.record('GET', '/v1/chat/sessions/<id>/actions', session_id=parts[0])
                    self._reply(200, {'items': []})
                    return
        prefix = '/v1/chat/actions/'
        if path.startswith(prefix):
            action = path[len(prefix):]
            if UUID.fullmatch(action) is not None:
                matches = action == self.server.action_id and self.server.session_id is not None
                self.server.record('GET', '/v1/chat/actions/<id>', action_id=action,
                                   outcome='uncertain' if matches else 'not_found')
                if matches:
                    self._reply(200, {'state': 'uncertain', 'session_id': self.server.session_id})
                else:
                    self._reply(404, {'detail': 'synthetic action not found'})
                return
        if path == '/v1/get-daily-welcome':
            self.server.record('GET', path)
            self._reply(200, {'message': 'Willkommen'})
            return
        if path == '/v1/home/summary':
            self.server.record('GET', path)
            self._reply(200, {'user_stats': {'total_memories': 0, 'memories_today': 0,
                                            'total_projects': 0},
                              'generated_at': '2026-01-01T00:00:00Z',
                              'recent_project': None, 'recent_memory': None})
            return
        if path in ('/v1/memory/list', '/v1/projects'):
            self.server.record('GET', path)
            self._reply(200, {'items': [], 'total_items': 0, 'offset': 0, 'limit': 20})
            return
        self._denied('GET')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--evidence-dir', required=True)
    args = parser.parse_args()
    root = _private_directory(args.evidence_dir)
    server = FixtureServer(root)
    print(json.dumps({'event': 'synthetic_backend_ready', 'host': HOST,
                      'port': PORT, 'pid': os.getpid()}), flush=True)
    previous = signal.getsignal(signal.SIGTERM)
    def stop(_signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    try:
        server.serve_forever(poll_interval=0.1)
    except KeyboardInterrupt:
        pass
    finally:
        signal.signal(signal.SIGTERM, previous)
        server.server_close()
    print(json.dumps({'event': 'synthetic_backend_stopped',
                      'chat_posts': server.chat_posts}), flush=True)


if __name__ == '__main__':
    main()
