"""Test the private replay daemon lifecycle without a GPU."""
from pathlib import Path
from types import SimpleNamespace
from unittest import TestCase, mock
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import arm64_parity as parity


class ResidentTest(TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.driver = Path(tmp.name) / 'driver'
        self.driver.write_text('''#!/usr/bin/env python3
import socket, sys
sock = socket.socket(socket.AF_UNIX)
if sys.argv[1] == '--daemon':
    sock.bind(sys.argv[-1])
    sock.listen(1)
    client, _ = sock.accept()
    assert client.recv(4) == b'stop'
elif sys.argv[1] == '--daemon-stop':
    sock.connect(sys.argv[-1])
    sock.sendall(b'stop')
else:
    sys.exit(2)
''')
        self.driver.chmod(0o700)
        self.options = SimpleNamespace(gpucc=self.driver, resident=True, socket=None)

    def test_owned_daemon(self):
        def replay(client):
            self.assertFalse(client.resident)
            self.assertTrue(client.socket.is_socket())
            self.path = client.socket
            return 1
        with mock.patch.object(parity, 'check', side_effect=replay):
            self.assertEqual(parity.resident_check(self.options), 1)
        self.assertFalse(self.path.exists())
        self.assertIsNone(self.options.socket)

    def test_abort(self):
        def fail(client):
            self.path = client.socket
            raise RuntimeError('test failure')
        with mock.patch.object(parity, 'check', side_effect=fail):
            with self.assertRaisesRegex(RuntimeError, 'test failure'):
                parity.resident_check(self.options)
        self.assertFalse(self.path.exists())

    def test_startup_failure(self):
        self.driver.write_text('#!/bin/sh\nexit 1\n')
        with self.assertRaisesRegex(RuntimeError, 'did not start'):
            parity.resident_check(self.options)

    def test_pin_rejects_external_socket(self):
        self.options.resident = False
        self.options.pin_resident = True
        self.options.socket = Path('/unused')
        with self.assertRaisesRegex(ValueError, 'requires --resident'):
            parity.check(self.options)

    def test_pin_rejects_script_wrapper(self):
        self.options.pin_resident = True
        self.options.report = self.driver.with_name('report.jsonl')
        with self.assertRaisesRegex(RuntimeError, 'executable differs'):
            parity.resident_check(self.options)
        self.assertFalse(self.driver.with_name('report.jsonl.resident.json').exists())
