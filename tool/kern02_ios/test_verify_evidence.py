"""Offline unit checks for the iOS UI/transport evidence verifier."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import unittest


spec = importlib.util.spec_from_file_location('kern02_verify_evidence', Path(__file__).with_name('verify_evidence.py'))
if spec is None or spec.loader is None:
    raise RuntimeError('evidence verifier unavailable')
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)

ACTION = '12345678-1234-4234-8234-123456789abc'
OTHER = '12345678-1234-4234-8234-123456789abd'


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.ui = [
            f'KERN02_UI_PENDING_BEFORE_STOP epoch_ms=200 action={ACTION}',
            'KERN02_UI_APP_TERMINATED epoch_ms=300',
            f'KERN02_UI_PENDING_AFTER_RESTART epoch_ms=400 action={ACTION}',
            f'KERN02_UI_BEFORE_STATUS_TAP epoch_ms=500 action={ACTION}',
            f'KERN02_UI_EXPLICIT_STATUS_REQUEST epoch_ms=700 action={ACTION}',
        ]
        self.events = [
            {'method': 'POST', 'route': '/v1/chat/respond', 'wall_time_ns': 100_000_000,
             'action_id': ACTION, 'chat_post_count': 1, 'outcome': 'connection_lost'},
            {'method': 'GET', 'route': '/v1/chat/actions/<id>', 'wall_time_ns': 600_000_000,
             'action_id': ACTION, 'outcome': 'uncertain'},
        ]

    def verify(self):
        verifier.verify('\n'.join(self.ui), '\n'.join(json.dumps(e) for e in self.events))

    def test_valid_record(self):
        self.verify()

    def test_mismatched_ui_action_is_rejected(self):
        self.ui[2] = self.ui[2].replace(ACTION, OTHER)
        with self.assertRaisesRegex(verifier.EvidenceError, 'UI action identity'):
            self.verify()

    def test_missing_or_duplicate_marker_is_rejected(self):
        self.ui.append(self.ui[0])
        with self.assertRaisesRegex(verifier.EvidenceError, 'UI markers'):
            self.verify()

    def test_repeat_post_or_post_after_stop_is_rejected(self):
        self.events.append(dict(self.events[0]))
        with self.assertRaisesRegex(verifier.EvidenceError, 'one chat POST'):
            self.verify()
        self.events.pop()
        self.events[0]['wall_time_ns'] = 300_000_000
        with self.assertRaisesRegex(verifier.EvidenceError, 'before termination'):
            self.verify()

    def test_early_extra_or_mismatched_status_is_rejected(self):
        self.events[1]['wall_time_ns'] = 400_000_000
        with self.assertRaisesRegex(verifier.EvidenceError, 'outside'):
            self.verify()
        self.events[1]['wall_time_ns'] = 600_000_000
        self.events.append(dict(self.events[1]))
        with self.assertRaisesRegex(verifier.EvidenceError, 'one status GET'):
            self.verify()
        self.events.pop()
        self.events[1]['action_id'] = OTHER
        with self.assertRaisesRegex(verifier.EvidenceError, 'status GET identity'):
            self.verify()

    def test_marker_precision_fails_closed(self):
        self.events[0]['wall_time_ns'] = 200_000_001
        with self.assertRaisesRegex(verifier.EvidenceError, 'before termination'):
            self.verify()
        self.events[0]['wall_time_ns'] = 100_000_000
        self.events[1]['wall_time_ns'] = 500_000_001
        with self.assertRaisesRegex(verifier.EvidenceError, 'outside'):
            self.verify()

    def test_invalid_json_and_invalid_marker_rejected(self):
        with self.assertRaisesRegex(verifier.EvidenceError, 'invalid transport event'):
            verifier.verify('\n'.join(self.ui), '{')
        self.ui[0] += ' extra'
        with self.assertRaisesRegex(verifier.EvidenceError, 'invalid UI marker'):
            self.verify()


if __name__ == '__main__':
    unittest.main(verbosity=2)
