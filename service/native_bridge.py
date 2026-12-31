"""Synchronous C ABI for the Swift library loaded in the Python process."""

import ctypes as c

_FIELDS = ("path", "role", "title", "description", "value", "enabled")
_NodeSink = c.CFUNCTYPE(c.c_bool, *([c.c_char_p] * len(_FIELDS)))
_ErrorSink = c.CFUNCTYPE(None, c.c_char_p)


class NativeBridge:
    def __init__(self, library):
        self.command = c.CDLL(str(library)).ktx_command
        self.command.argtypes = [
            c.c_int32, c.c_char_p, c.c_char_p, c.c_char_p, c.c_char_p,
            c.c_char_p, c.c_ssize_t, _NodeSink, _ErrorSink,
        ]
        self.command.restype = c.c_int32

    def __call__(self, pid, action, path="", role="", title="", *, input_text=None):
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
            data, len(data), receive, _ErrorSink(errors.append),
        )
        if failures:
            raise failures[0]
        return status, errors[0].decode() if errors else "", nodes
