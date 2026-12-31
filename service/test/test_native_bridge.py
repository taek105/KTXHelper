import unittest
from threading import Event
from unittest.mock import patch

from service.native_bridge import NativeBridge


class NativeBridgeTests(unittest.TestCase):
    @patch("service.native_bridge.c.CDLL")
    def test_direct_call_keeps_input_and_snapshot_in_memory(self, load):
        def command(pid, action, path, role, title, data, size, cancelled, emit, report):
            if action == b"type":
                self.assertEqual((pid, path, role, title), (42, b"root", b"AXTextField", b"ID"))
                self.assertEqual(data[:size].decode(), "한글\0input")
            else:
                self.assertTrue(emit(b"root", b"AXButton", "예매".encode(), b"", b"0", b"1"))
            return 0

        load.return_value.ktx_command.side_effect = command
        bridge = NativeBridge("test.dylib")
        self.assertEqual(bridge(42, "snapshot"), (0, "", [{
            "path": "root", "role": "AXButton", "title": "예매",
            "description": "", "value": "0", "enabled": "1",
        }]))
        self.assertEqual(bridge(42, "type", "root", "AXTextField", "ID",
                                input_text="한글\0input"), (0, "", []))
        load.assert_called_once()

    @patch("service.native_bridge.c.CDLL")
    def test_native_error_returns_to_caller(self, load):
        def command(*args):
            args[-1](b"Chrome window closed")
            return 1

        load.return_value.ktx_command.side_effect = command
        self.assertEqual(NativeBridge("test.dylib")(42, "snapshot"),
                         (1, "Chrome window closed", []))

    @patch("service.native_bridge.c.CDLL")
    def test_timeout_signals_native_call_and_worker_recovers(self, load):
        release = Event()
        stopped = Event()

        def blocked(*args):
            release.wait(2)
            if args[-3]():
                stopped.set()
            return 0

        load.return_value.ktx_command.side_effect = blocked
        bridge = NativeBridge("test.dylib")
        try:
            with patch("service.native_bridge._TIMEOUT", 0.1), self.assertRaises(TimeoutError):
                bridge(42, "click")
        finally:
            release.set()
        self.assertTrue(stopped.wait(1))
        load.return_value.ktx_command.side_effect = lambda *args: 0
        self.assertEqual(bridge(42, "snapshot"), (0, "", []))
