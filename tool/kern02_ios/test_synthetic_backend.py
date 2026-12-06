"""Offline handler checks; no sockets, server, simulator or provider starts."""
from __future__ import annotations

import importlib.util
import io
import json
from pathlib import Path
import socket
import unittest
from unittest.mock import patch


SOURCE = Path(__file__).with_name('synthetic_backend.py')
SPEC = importlib.util.spec_from_file_location('kern02_ios_synthetic_backend_test', SOURCE)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError('synthetic backend test source unavailable')
backend = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(backend)

ACTION = '12345678-1234-4234-8234-123456789abc'
OTHER_ACTION = '12345678-1234-4234-8234-123456789abd'
SESSION = 'abcdefab-abcd-4abc-8abc-abcdefabcdef'
PROMPT = 'synthetic prompt must never appear in evidence'


class _ServerDouble:
    def __init__(self):
        self.action_id = None
        self.session_id = None
        self.chat_posts = 0
        self.events = []

    def record(self, method, route, **fields):
        self.events.append({'method': method, 'route': route, **fields})


class _ConnectionDouble:
    def __init__(self):
        self.shutdowns = []
        self.closed = False

    def shutdown(self, value):
        self.shutdowns.append(value)

    def close(self):
        self.closed = True


class SyntheticBackendHandlerTests(unittest.TestCase):
    def setUp(self):
        self.server = _ServerDouble()
        self.socket_patch = patch.object(socket, 'socket', side_effect=AssertionError('unexpected socket'))
        self.socket_patch.start()
        self.addCleanup(self.socket_patch.stop)

    def request(self, method, path, body=None, *, authorized=True):
        handler = object.__new__(backend.FixtureHandler)
        handler.server = self.server
        handler.path = path
        raw = json.dumps(body).encode() if body is not None else b''
        handler.headers = {'Content-Length': str(len(raw))}
        if authorized:
            handler.headers['Authorization'] = 'Bearer ' + backend.ACCESS
        handler.rfile = io.BytesIO(raw)
        handler.connection = _ConnectionDouble()
        handler.close_connection = False
        replies = []
        handler._reply = lambda status, value: replies.append((status, value))
        getattr(handler, 'do_' + method)()
        return handler, replies

    def post_chat(self, action=ACTION):
        return self.request('POST', '/v1/chat/respond', {
            'action_id': action, 'chat_session_id': SESSION, 'message': PROMPT,
        })

    def test_synthetic_login_accepts_only_fixture_and_never_logs_credentials(self):
        _, accepted = self.request('POST', '/v1/auth/login', {
            'email': backend.EMAIL, 'password': backend.PASSWORD,
        }, authorized=False)
        _, denied = self.request('POST', '/v1/auth/login', {
            'email': backend.EMAIL, 'password': 'synthetic wrong password',
        }, authorized=False)
        self.assertEqual(accepted[0][0], 200)
        self.assertEqual(denied[0][0], 401)
        evidence = json.dumps(self.server.events)
        for secret in (backend.EMAIL, backend.PASSWORD, backend.ACCESS, backend.REFRESH,
                       'synthetic wrong password'):
            self.assertNotIn(secret, evidence)

    def test_first_chat_loses_connection_and_repeat_is_counted(self):
        first, replies = self.post_chat()
        self.assertEqual(replies, [])
        self.assertTrue(first.close_connection)
        self.assertEqual(first.connection.shutdowns, [socket.SHUT_RDWR])
        self.assertTrue(first.connection.closed)
        self.assertEqual((self.server.action_id, self.server.session_id), (ACTION, SESSION))
        _, repeated = self.post_chat(OTHER_ACTION)
        self.assertEqual(repeated[0][0], 409)
        self.assertEqual(self.server.chat_posts, 2)
        self.assertEqual([e['outcome'] for e in self.server.events],
                         ['connection_lost', 'unexpected_repeat'])
        self.assertNotIn(PROMPT, json.dumps(self.server.events))

    def test_session_lists_never_reinject_pending_identity(self):
        self.post_chat()
        _, sessions = self.request('GET', '/v1/chat/sessions')
        _, actions = self.request('GET', '/v1/chat/sessions/' + SESSION + '/actions')
        self.assertEqual(sessions, [(200, {'items': []})])
        self.assertEqual(actions, [(200, {'items': []})])
        self.assertFalse(any(e['route'] == '/v1/chat/actions/<id>' for e in self.server.events))

    def test_status_is_only_answered_after_explicit_matching_get(self):
        self.post_chat()
        self.assertFalse(any(e['route'] == '/v1/chat/actions/<id>' for e in self.server.events))
        _, other = self.request('GET', '/v1/chat/actions/' + OTHER_ACTION)
        _, matching = self.request('GET', '/v1/chat/actions/' + ACTION)
        self.assertEqual(other[0][0], 404)
        self.assertEqual(matching, [(200, {'state': 'uncertain', 'session_id': SESSION})])
        checks = [e for e in self.server.events if e['route'] == '/v1/chat/actions/<id>']
        self.assertEqual([(e['action_id'], e['outcome']) for e in checks],
                         [(OTHER_ACTION, 'not_found'), (ACTION, 'uncertain')])

    def test_unknown_or_unauthorized_requests_do_not_log_raw_path(self):
        sensitive_path = '/v1/unknown/synthetic-private-detail'
        _, reply = self.request('GET', sensitive_path, authorized=False)
        self.assertEqual(reply[0][0], 404)
        self.assertNotIn(sensitive_path, json.dumps(self.server.events))

    def test_real_record_serializes_only_explicit_safe_fields(self):
        server = object.__new__(backend.FixtureServer)
        server._event_fd = 88
        writes = []
        def capture(fd, raw):
            self.assertEqual(fd, 88)
            writes.append(raw)
            return len(raw)
        with patch.object(backend.os, 'write', side_effect=capture), \
             patch.object(backend.os, 'fsync') as sync, \
             patch.object(backend.time, 'monotonic_ns', return_value=12345), \
             patch.object(backend.time, 'time_ns', return_value=67890):
            server.record('POST', '/v1/chat/respond', action_id=ACTION,
                          session_id=SESSION, chat_post_count=1, outcome='connection_lost')
        sync.assert_called_once_with(88)
        event = json.loads(writes[0])
        self.assertEqual(event['monotonic_ns'], 12345)
        self.assertEqual(event['wall_time_ns'], 67890)
        self.assertEqual(event['action_id'], ACTION)
        self.assertEqual(event['session_id'], SESSION)
        for secret in (PROMPT, backend.EMAIL, backend.PASSWORD, backend.ACCESS, backend.REFRESH):
            self.assertNotIn(secret, writes[0].decode('ascii'))


if __name__ == '__main__':
    unittest.main(verbosity=2)
