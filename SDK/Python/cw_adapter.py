"""CW action adapter client. Supports Python 3.9+ on macOS, using only the standard library."""
import base64
import hashlib
import hmac
import json
import os
import socket


class AdapterProtocolError(ValueError):
    """The connection could not be authenticated or a message violated the adapter protocol."""


class ActionConnection:
    """Owns one socket. Use a context manager and release active holds in the caller's finally block."""

    frame_limit = 16_384

    def __init__(self, sock):
        self.socket = sock
        self._stream = sock.makefile("rb")
        self._closed = False

    @classmethod
    def inherited(cls, manifest):
        """Adopt the standard descriptor passed by ServiceAgent when it spawned this process."""
        sock = socket.socket(fileno=int(os.environ["CW_ADAPTER_FD"]))
        os.set_inheritable(sock.fileno(), False)
        connection = cls(sock)
        try:
            connection._ready(manifest)
            return connection
        except BaseException:
            connection.close()
            raise

    @classmethod
    def external(cls, path, pairing_key, manifest):
        """Connect to the endpoint and mutually authenticate with the key from CW's pairing sheet."""
        adapter_id = manifest["id"]
        key = cls._decode32(pairing_key)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        connection = cls(sock)
        try:
            sock.settimeout(5)
            sock.connect(path)
            client = base64.b64encode(os.urandom(32)).decode("ascii")
            connection._send({"type": "connect", "version": "1", "id": adapter_id, "nonce": client})
            challenge = connection._receive()
            if challenge.get("type") != "challenge" or challenge.get("version") != "1":
                raise AdapterProtocolError("Expected a CW challenge")
            server = challenge.get("nonce")
            cls._decode32(server)

            def proof(role):
                transcript = "\n".join(("CW-adapter-v1", role, adapter_id, client, server)).encode("utf-8")
                return hmac.new(key, transcript, hashlib.sha256).digest()

            if not hmac.compare_digest(cls._decode32(challenge.get("proof")), proof("server")):
                raise AdapterProtocolError("CW server authentication failed")
            connection._send({"type": "authenticate",
                              "proof": base64.b64encode(proof("client")).decode("ascii")})
            connection._ready(manifest)
            return connection
        except BaseException:
            connection.close()
            raise

    @staticmethod
    def _decode32(value):
        if not isinstance(value, str):
            raise AdapterProtocolError("Expected a base64 field")
        decoded = base64.b64decode(value, validate=True)
        if len(decoded) != 32 or base64.b64encode(decoded).decode("ascii") != value:
            raise AdapterProtocolError("Expected 32 bytes in canonical base64")
        return decoded

    def _ready(self, manifest):
        self.socket.settimeout(5)
        hello = self._receive()
        if hello.get("type") != "hello" or hello.get("version") != "1":
            raise AdapterProtocolError("Unsupported CW action protocol")
        self._send({"type": "ready", "version": "1", "adapter": manifest})
        self.socket.settimeout(None)

    def _send(self, message):
        frame = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\n"
        if len(frame) > self.frame_limit:
            raise AdapterProtocolError("Outgoing frame exceeds the limit")
        self.socket.sendall(frame)

    def _receive(self):
        frame = self._stream.readline(self.frame_limit + 1)
        if not frame:
            raise EOFError("CW disconnected")
        if len(frame) > self.frame_limit or not frame.endswith(b"\n"):
            raise AdapterProtocolError("Oversized or truncated frame")
        message = json.loads(frame.decode("utf-8"))
        if not isinstance(message, dict):
            raise AdapterProtocolError("Expected an object")
        return message

    def receive(self):
        """Receive invoke/begin/end/cancel. EOFError ends the session."""
        message = self._receive()
        if message.get("type") not in ("invoke", "begin", "end", "cancel"):
            raise AdapterProtocolError("Unexpected action phase")
        if not all(isinstance(message.get(key), str) and message[key] for key in ("action", "invocation", "request")):
            raise AdapterProtocolError("Incomplete action")
        return message

    def result(self, message, error=None, *, not_started=False):
        """Acknowledge one request. not_started applies to a microphone begin rejected before starting."""
        reply = {"type": "result", "request": message["request"]}
        if error is not None:
            reply["error"] = str(error)
            if not_started:
                reply["outcome"] = "notStarted"
        self._send(reply)

    def close(self):
        if not self._closed:
            self._closed = True
            self._stream.close()
            self.socket.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
