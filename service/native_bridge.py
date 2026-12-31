"""Synchronous C ABI for the Swift library loaded in the Python process."""

import ctypes as c
from concurrent.futures import ThreadPoolExecutor
from threading import Event

_TIMEOUT = 30
_Cancelled = c.CFUNCTYPE(c.c_bool)
_FIELDS = ("path", "role", "title", "description", "value", "enabled")
_NodeSink = c.CFUNCTYPE(c.c_bool, *([c.c_char_p] * len(_FIELDS)))
_ErrorSink = c.CFUNCTYPE(None, c.c_char_p)


class NativeBridge:
    def __init__(self, library):
        self.command = c.CDLL(str(library)).ktx_command
        self.command.argtypes = [
            c.c_int32, c.c_char_p, c.c_char_p, c.c_char_p, c.c_char_p,
            c.c_char_p, c.c_ssize_t, _Cancelled, _NodeSink, _ErrorSink,
        ]
        self.command.restype = c.c_int32
        self.worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="ktx-native")

    def __call__(self, pid, action, path="", role="", title="", *, input_text=None):
        cancelled = Event()
        future = self.worker.submit(self._invoke, pid, action, path, role, title, input_text, cancelled)
        try:
            return future.result(timeout=_TIMEOUT)
        except TimeoutError:
            cancelled.set()
            future.cancel()
            raise

    def _invoke(self, pid, action, path, role, title, input_text, cancelled):
        nodes = []
        errors = []
        failures = []

        # Swift borrows both callbacks only for the duration of this call.
        @_NodeSink
        def receive(*fields):
            try:
                nodes.append(dict(zip(_FIELDS, map(bytes.decode, fields))))
                return True
            except BaseException as exc:
                # ctypes cannot propagate exceptions across a C callback.
                failures.append(exc)
                return False

        data = (input_text or "").encode()
        status = self.command(
            pid, action.encode(), path.encode(), role.encode(), title.encode(),
            data, len(data), _Cancelled(cancelled.is_set), receive, _ErrorSink(errors.append),
        )
        if failures:
            raise failures[0]
        return status, errors[0].decode() if errors else "", nodes
