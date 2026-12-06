"""Check synthetic iOS restart UI markers against the loopback transport log.

This verifies the recorded actions and ordering, not simulator identity or
the claim that the native storage implementation was actually used.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re


NAMES = (
    'KERN02_UI_PENDING_BEFORE_STOP',
    'KERN02_UI_APP_TERMINATED',
    'KERN02_UI_PENDING_AFTER_RESTART',
    'KERN02_UI_BEFORE_STATUS_TAP',
    'KERN02_UI_EXPLICIT_STATUS_REQUEST',
)
MARKER = re.compile(
    r'^(KERN02_UI_[A-Z_]+) epoch_ms=([0-9]+)'
    r'(?: action=([0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}))?$'
)


class EvidenceError(ValueError):
    """An expected observation was absent or inconsistent."""


def verify(ui_text: str, transport_text: str) -> None:
    markers = []
    for line in ui_text.splitlines():
        if not line.startswith('KERN02_UI_'):
            continue
        match = MARKER.fullmatch(line)
        if not match or match.group(1) not in NAMES:
            raise EvidenceError('invalid UI marker')
        markers.append((match.group(1), int(match.group(2)), match.group(3)))
    if tuple(item[0] for item in markers) != NAMES:
        raise EvidenceError('UI markers missing, repeated or out of order')
    if any(left[1] > right[1] for left, right in zip(markers, markers[1:])):
        raise EvidenceError('UI marker timestamps out of order')
    original = markers[0][2]
    if not original or markers[1][2] is not None or any(
        markers[i][2] != original for i in (2, 3, 4)
    ):
        raise EvidenceError('UI action identity differs or is missing')

    events = []
    try:
        for line in transport_text.splitlines():
            event = json.loads(line)
            if not isinstance(event, dict) or type(event.get('wall_time_ns')) is not int:
                raise EvidenceError('invalid transport event')
            events.append(event)
    except (ValueError, TypeError) as exc:
        raise EvidenceError('invalid transport event') from exc

    posts = [event for event in events if event.get('method') == 'POST'
             and event.get('route') == '/v1/chat/respond']
    checks = [event for event in events if event.get('method') == 'GET'
              and event.get('route') == '/v1/chat/actions/<id>']
    if len(posts) != 1:
        raise EvidenceError('expected exactly one chat POST')
    post = posts[0]
    if (post.get('action_id') != original or post.get('outcome') != 'connection_lost'
            or post.get('chat_post_count') != 1):
        raise EvidenceError('chat POST identity or outcome differs')
    # UI markers are only millisecond-resolution; require a strict gap so
    # an event in the same millisecond cannot be misordered by rounding.
    if post['wall_time_ns'] >= markers[0][1] * 1_000_000:
        raise EvidenceError('chat POST was not observed before termination')
    if len(checks) != 1:
        raise EvidenceError('expected exactly one status GET')
    check = checks[0]
    if check.get('action_id') != original or check.get('outcome') != 'uncertain':
        raise EvidenceError('status GET identity or outcome differs')
    if not (markers[3][1] + 1) * 1_000_000 <= check['wall_time_ns'] < markers[4][1] * 1_000_000:
        raise EvidenceError('status GET outside the explicit check interval')


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ui-log', required=True, type=Path)
    parser.add_argument('--transport-log', required=True, type=Path)
    args = parser.parse_args()
    try:
        verify(args.ui_log.read_text(encoding='utf-8'), args.transport_log.read_text(encoding='utf-8'))
    except (EvidenceError, OSError, UnicodeError) as exc:
        if isinstance(exc, EvidenceError):
            print(f'FAIL: {exc}')
        else:
            print('FAIL: evidence could not be read')
        return 1
    print('PASS: identical action, one prior chat POST, no earlier status GET, one explicit status GET')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
