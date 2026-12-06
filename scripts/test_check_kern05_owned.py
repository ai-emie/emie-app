"""Offline unit checks for the widget runner's owned-process cleanup.

Every process, signal-handler and group operation is a double. The tests
exercise the runner's actual deferred-interruption and cleanup logic.
"""

import importlib.util
from pathlib import Path
import signal
import subprocess
import unittest
from unittest.mock import Mock, call, patch


source = Path(__file__).with_name('check_kern05_widgets.py')
spec = importlib.util.spec_from_file_location('kern05_widget_runner_test', source)
if spec is None or spec.loader is None:
    raise RuntimeError('WIDGET_RUNNER_SOURCE_UNAVAILABLE')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class OwnedProcessTests(unittest.TestCase):
    def setUp(self):
        self.process = Mock(pid=12345, returncode=None)
        self.handlers = {}

        def set_handler(signum, handler):
            previous = self.handlers.get(signum, signal.SIG_DFL)
            self.handlers[signum] = handler
            return previous

        for attribute, kwargs in (
            ('signal', {'side_effect': set_handler}),
            ('getsignal', {'return_value': signal.SIG_DFL}),
            ('pthread_sigmask', {'return_value': set()}),
        ):
            patcher = patch.object(runner.signal, attribute, **kwargs)
            patcher.start()
            self.addCleanup(patcher.stop)

    def assert_handlers_restored(self):
        for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            self.assertEqual(self.handlers[signum], signal.SIG_DFL)

    @staticmethod
    def absent_group(_pid, sig):
        if sig == 0:
            raise ProcessLookupError

    def test_normal_exit_requires_group_absence(self):
        self.process.wait.return_value = 0
        with patch.object(runner.subprocess, 'Popen', return_value=self.process) as popen, \
             patch.object(runner.os, 'killpg', side_effect=self.absent_group) as killpg:
            self.assertEqual(runner.run_owned(['synthetic'], env={}, cwd='synthetic'), 0)
        popen.assert_called_once_with(['synthetic'], env={}, cwd='synthetic', start_new_session=True)
        self.process.wait.assert_called_once_with(timeout=180)
        killpg.assert_called_once_with(12345, 0)

    def test_interrupt_after_handle_stops_and_reaps_owned_group(self):
        waits = iter((KeyboardInterrupt(), -15))

        def wait(*, timeout):
            result = next(waits)
            if isinstance(result, BaseException):
                raise result
            self.process.returncode = result
            return result

        self.process.wait.side_effect = wait
        with patch.object(runner.subprocess, 'Popen', return_value=self.process), \
             patch.object(runner.os, 'killpg', side_effect=self.absent_group) as killpg:
            with self.assertRaises(KeyboardInterrupt):
                runner.run_owned(['synthetic'], env={}, cwd='synthetic')
        self.assertEqual(self.process.wait.call_args_list, [call(timeout=180), call(timeout=10)])
        self.assertEqual(killpg.call_args_list, [call(12345, signal.SIGTERM), call(12345, 0)])
        self.assertEqual(self.process.returncode, -15)

    def test_unconfirmed_cleanup_group_is_reported(self):
        waits = iter((KeyboardInterrupt(), -15))

        def wait(*, timeout):
            result = next(waits)
            if isinstance(result, BaseException):
                raise result
            self.process.returncode = result
            return result

        self.process.wait.side_effect = wait

        def inaccessible_group(_pid, sig):
            if sig == 0:
                raise PermissionError

        with patch.object(runner.subprocess, 'Popen', return_value=self.process), \
             patch.object(runner.os, 'killpg', side_effect=inaccessible_group) as killpg:
            with self.assertRaises(runner.OwnedProcessCleanupUnconfirmed):
                runner.run_owned(['synthetic'], env={}, cwd='synthetic')
        self.assertEqual(killpg.call_args_list, [call(12345, signal.SIGTERM), call(12345, 0)])

    def test_timeout_escalates_to_kill_and_reaps(self):
        waits = iter((subprocess.TimeoutExpired('synthetic', 180),
                      subprocess.TimeoutExpired('synthetic', 10), -9))

        def wait(*, timeout):
            result = next(waits)
            if isinstance(result, BaseException):
                raise result
            self.process.returncode = result
            return result

        self.process.wait.side_effect = wait
        with patch.object(runner.subprocess, 'Popen', return_value=self.process), \
             patch.object(runner.os, 'killpg', side_effect=self.absent_group) as killpg:
            with self.assertRaisesRegex(RuntimeError, 'Owned Flutter test process timed out'):
                runner.run_owned(['synthetic'], env={}, cwd='synthetic')
        self.assertEqual(killpg.call_args_list,
                         [call(12345, signal.SIGTERM), call(12345, signal.SIGKILL), call(12345, 0)])
        self.assertEqual(self.process.returncode, -9)

    def test_signal_during_popen_is_deferred_until_handle_owned_and_reaped(self):
        def popen(*_args, **_kwargs):
            self.handlers[signal.SIGTERM](signal.SIGTERM, None)
            return self.process

        def wait(*, timeout):
            self.process.returncode = -15
            return -15

        self.process.wait.side_effect = wait
        with patch.object(runner.subprocess, 'Popen', side_effect=popen) as create, \
             patch.object(runner.os, 'killpg', side_effect=self.absent_group) as killpg:
            with self.assertRaises(runner.OwnedProcessInterrupted) as interrupted:
                runner.run_owned(['synthetic'], env={}, cwd='synthetic')
        create.assert_called_once()
        self.assertEqual(interrupted.exception.signum, signal.SIGTERM)
        self.process.wait.assert_called_once_with(timeout=10)
        self.assertEqual(killpg.call_args_list, [call(12345, signal.SIGTERM), call(12345, 0)])
        self.assertEqual(self.process.returncode, -15)
        self.assert_handlers_restored()

    def test_signal_after_handle_ownership_stops_and_reaps_group(self):
        waits = 0

        def wait(*, timeout):
            nonlocal waits
            waits += 1
            if waits == 1:
                self.handlers[signal.SIGINT](signal.SIGINT, None)
                self.fail('signal must interrupt the normal wait')
            self.process.returncode = -15
            return -15

        self.process.wait.side_effect = wait
        with patch.object(runner.subprocess, 'Popen', return_value=self.process) as create, \
             patch.object(runner.os, 'killpg', side_effect=self.absent_group) as killpg:
            with self.assertRaises(runner.OwnedProcessInterrupted) as interrupted:
                runner.run_owned(['synthetic'], env={}, cwd='synthetic')
        create.assert_called_once()
        self.assertEqual(interrupted.exception.signum, signal.SIGINT)
        self.assertEqual(self.process.wait.call_args_list, [call(timeout=180), call(timeout=10)])
        self.assertEqual(killpg.call_args_list, [call(12345, signal.SIGTERM), call(12345, 0)])
        self.assertEqual(self.process.returncode, -15)
        self.assert_handlers_restored()

    def test_first_signal_during_handler_restoration_prevents_success(self):
        self.process.wait.return_value = 0
        self.process.returncode = 0
        delivered = []
        full_blocks = 0

        def mask(how, signals):
            nonlocal full_blocks
            # The normal initial mask checks use an empty set. Deliver just as
            # restoration begins, before the blocking mask takes effect.
            if how == signal.SIG_BLOCK and set(signals) == set(runner._INTERRUPTS):
                full_blocks += 1
                if full_blocks == 2:
                    delivered.append(signal.SIGTERM)
                    self.handlers[signal.SIGTERM](signal.SIGTERM, None)
            return set()

        with patch.object(runner.signal, 'pthread_sigmask', side_effect=mask), \
             patch.object(runner.subprocess, 'Popen', return_value=self.process) as create, \
             patch.object(runner.os, 'killpg', side_effect=self.absent_group) as killpg:
            with self.assertRaises(runner.OwnedProcessInterrupted) as interrupted:
                runner.run_owned(['synthetic'], env={}, cwd='synthetic')
        create.assert_called_once()
        self.process.wait.assert_called_once_with(timeout=180)
        killpg.assert_called_once_with(12345, 0)
        self.assertEqual(delivered, [signal.SIGTERM])
        self.assertEqual(interrupted.exception.signum, signal.SIGTERM)
        self.assert_handlers_restored()


if __name__ == '__main__':
    unittest.main(verbosity=2)
