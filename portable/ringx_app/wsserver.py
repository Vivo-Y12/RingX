"""Phone controller link: a tiny HTTP + WebSocket (RFC 6455) server plus
the UDP fast-input channel.

Serves the touch-controller page on http://<pc-ip>:<port>, accepts one
WebSocket client (the phone's browser) at /ws, and receives controller
state over the WebSocket or — for APK clients that understand the `net`
handshake — over UDP on the same port number for the lowest latency.
Phone events land in .events as (kind, payload) tuples — the same queue
pattern as the keyboard hook, so the UI loop can drain them in one place.
Standard library only.
"""

import base64
import hashlib
import json
import os
import queue
import secrets
import socket
import socketserver
import struct
import threading
from urllib.parse import parse_qs

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_PAYLOAD = 4096
MAX_DATAGRAM = 4096

# "Find PC" discovery (same protocol as the receiver app): the phone
# broadcasts RINGX_DISCOVER on this port and every RingX receiver on the
# LAN answers with "RINGX ws://<ip>:<port>".
DISCOVERY_PORT = 5556
DISCOVERY_QUERY = "RINGX_DISCOVER"
DISCOVERY_REPLY = "RINGX "
_PAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                     "phone.html")


def _send_frame(sock, data, opcode=0x1):
    """One unmasked server frame (text by default)."""
    header = bytearray([0x80 | opcode])
    n = len(data)
    if n < 126:
        header.append(n)
    elif n < 65536:
        header.append(126)
        header += struct.pack(">H", n)
    else:
        header.append(127)
        header += struct.pack(">Q", n)
    sock.sendall(bytes(header) + bytes(data))


def _send_close(sock, code=1000):
    _send_frame(sock, struct.pack(">H", code), opcode=0x8)


def _ws_accept(key):
    digest = hashlib.sha1((key + WS_GUID).encode("ascii")).digest()
    return base64.b64encode(digest).decode("ascii")


class _Handler(socketserver.StreamRequestHandler):
    """One connection: plain HTTP request or a WebSocket session."""

    disable_nagle_algorithm = True

    def setup(self):
        super().setup()
        self.request.settimeout(30)

    def handle(self):
        try:
            request_line = self.rfile.readline(2048).decode(
                "iso-8859-1").strip()
            headers = {}
            while True:
                line = self.rfile.readline(2048).decode("iso-8859-1")
                if line in ("\r\n", "\n", ""):
                    break
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip().lower()] = v.strip()
        except (OSError, ValueError):
            return
        parts = request_line.split()
        if len(parts) < 2:
            self._http(400, b"bad request")
            return
        method, raw_path = parts[0], parts[1]
        path = raw_path.split("?")[0]
        link = self.server.link
        if method == "GET" and path in ("/", "/index.html"):
            # The live pairing token rides the page only to callers that
            # already present it (?tk=…, the QR audience). Anyone else on
            # the LAN gets the tokenless page — the form with the
            # pairing-code field — so a plain GET cannot read the code the
            # WebSocket gate enforces (issue #3 round 3 (ii)1). Parsed as a
            # real query parameter, not a substring: "ftk=<code>" must not
            # authenticate (issue #3 round 4 (ii)5) — the receiver app's
            # queryParameters are exact too.
            query = raw_path.split("?", 1)[1] if "?" in raw_path else ""
            tk = parse_qs(query).get("tk", [""])[0]
            authed = bool(link._token) and tk == link._token
            self._http(200, link._load_page(authed),
                       "text/html; charset=utf-8")
        elif method == "GET" and path == "/favicon.ico":
            self._http(204, b"")
        elif method == "GET" and path == "/ws" and \
                headers.get("upgrade", "").lower() == "websocket":
            self._ws_session(headers)
        else:
            self._http(404, b"not found")

    # ---- plain HTTP --------------------------------------------------------

    def _http(self, code, body, ctype="text/plain; charset=utf-8"):
        reason = {200: "OK", 204: "No Content", 400: "Bad Request",
                  404: "Not Found"}.get(code, "OK")
        head = (f"HTTP/1.1 {code} {reason}\r\n"
                f"Content-Type: {ctype}\r\n"
                f"Content-Length: {len(body)}\r\n"
                f"Cache-Control: no-store\r\n"
                f"Connection: close\r\n\r\n")
        try:
            self.request.sendall(head.encode("ascii") + body)
        except OSError:
            pass

    # ---- websocket ---------------------------------------------------------

    def _ws_session(self, headers):
        key = headers.get("sec-websocket-key")
        if not key or headers.get("sec-websocket-version") != "13":
            self._http(400, b"bad websocket request")
            return
        link = self.server.link
        try:
            self.request.sendall(
                ("HTTP/1.1 101 Switching Protocols\r\n"
                 "Upgrade: websocket\r\n"
                 "Connection: Upgrade\r\n"
                 f"Sec-WebSocket-Accept: {_ws_accept(key)}\r\n\r\n"
                 ).encode("ascii"))
        except OSError:
            return

        # Pairing: the first frame must be a hello carrying the current
        # token (it rides the QR / discovery URL). Anything else is closed
        # with 4001 — the same rule the UDP channel applies to datagrams.
        # The socket claims only the PENDING slot until that proof lands:
        # an unauthed connection must not occupy the one client slot for
        # the whole 5 s window, and its death is not a disconnect event
        # (issue #3 round 4 (ii)3, receiver-app parity).
        with link._client_lock:
            if link._client_sock is not None:
                try:  # one phone at a time
                    _send_close(self.request, 1008)
                except OSError:
                    pass
                return
            stale = link._pending_sock
            link._pending_sock = self.request
        if stale is not None:
            # An unauthed squatter never proved a pairing code — replace
            # it so it cannot lock the real phone out of the auth window.
            try:
                _send_close(stale, 1008)
            except OSError:
                pass
        self.request.settimeout(5)
        try:
            self._await_hello()
        except (OSError, ConnectionError):
            self._drop_pending()
            return
        with link._client_lock:
            if link._pending_sock is self.request:
                link._pending_sock = None
            link._client_sock = self.request
        self.request.settimeout(180)
        link.connected = True
        link.events.put(("connect", None))
        # Tell UDP-capable phones about the fast input channel; every other
        # client (the browser page, old builds) ignores the frame and keeps
        # sending state over this WebSocket.
        link.rotate_udp_token()
        link._send_udp_net_frame(self.request)
        try:
            self._ws_loop()
        finally:
            self._ws_cleanup()

    def _await_hello(self):
        """Blocks until a hello frame with the right pairing token lands
        (or the 5 s deadline closes the session)."""
        link = self.server.link
        while True:
            b1, b2 = self._read_exact(2)
            fin, opcode = b1 & 0x80, b1 & 0x0F
            masked, ln = b2 & 0x80, b2 & 0x7F
            if ln == 126:
                ln = struct.unpack(">H", self._read_exact(2))[0]
            elif ln == 127:
                ln = struct.unpack(">Q", self._read_exact(8))[0]
            if ln > MAX_PAYLOAD:
                _send_close(self.request, 1009)
                raise ConnectionError("oversized hello")
            if not masked:
                _send_close(self.request, 1002)
                raise ConnectionError("unmasked hello")
            mask = self._read_exact(4)
            payload = bytearray(self._read_exact(ln)) if ln else bytearray()
            for i in range(ln):
                payload[i] ^= mask[i & 3]
            if opcode == 0x8:
                try:
                    _send_close(self.request, 1000)
                except OSError:
                    pass
                raise ConnectionError("closed before hello")
            if opcode in (0x9, 0xA, 0x0, 0x2):
                continue  # ping/pong/continuation/binary before hello: skip
            try:
                msg = json.loads(bytes(payload).decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                continue
            if (isinstance(msg, dict) and msg.get("t") == "hello"
                    and msg.get("tk") == link._token):
                self._hello_name = str(msg.get("name", "Phone"))[:40]
                return
            try:
                _send_close(self.request, 4001)
            except OSError:
                pass
            raise ConnectionError("wrong pairing code")

    def _drop_pending(self):
        """Quietly forget an unauthed pending socket — it never was a
        phone, so no disconnect event (issue #3 round 4 (ii)3)."""
        link = self.server.link
        with link._client_lock:
            if link._pending_sock is self.request:
                link._pending_sock = None
        try:
            self.request.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def _ws_cleanup(self):
        link = self.server.link
        with link._client_lock:
            if link._pending_sock is self.request:
                # Defensive: a pending socket reaching this path never was
                # a phone — quiet cleanup, no disconnect event.
                link._pending_sock = None
            elif link._client_sock is self.request:
                link._client_sock = None
                link.connected = False
                link.events.put(("disconnect", None))
        # Stale UDP frames from this session must stop counting too (parity
        # with the receiver app's detach).
        with link._udp_token_lock:
            link._udp_token = ""
        try:
            self.request.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def _read_exact(self, n):
        data = bytearray()
        while len(data) < n:
            chunk = self.rfile.read(n - len(data))
            if not chunk:
                raise ConnectionError("socket closed mid-frame")
            data += chunk
        return bytes(data)

    def _ws_loop(self):
        self.request.settimeout(180)
        link = self.server.link
        frag = b""
        frag_text = False
        while link.running:
            try:
                b1, b2 = self._read_exact(2)
            except (OSError, ConnectionError):
                return
            fin, opcode = b1 & 0x80, b1 & 0x0F
            masked, ln = b2 & 0x80, b2 & 0x7F
            if ln == 126:
                ln = struct.unpack(">H", self._read_exact(2))[0]
            elif ln == 127:
                ln = struct.unpack(">Q", self._read_exact(8))[0]
            if ln > MAX_PAYLOAD:
                _send_close(self.request, 1009)
                return
            if not masked:  # client frames MUST be masked (RFC 6455 5.1)
                _send_close(self.request, 1002)
                return
            mask = self._read_exact(4)
            payload = bytearray(self._read_exact(ln)) if ln else bytearray()
            for i in range(ln):
                payload[i] ^= mask[i & 3]

            if opcode == 0x8:  # close
                try:
                    _send_close(self.request, 1000)
                except OSError:
                    pass
                return
            if opcode == 0x9:  # ping -> pong
                try:
                    _send_frame(self.request, payload, opcode=0xA)
                except OSError:
                    return
                continue
            if opcode == 0xA:  # pong
                continue
            if opcode in (0x1, 0x2):  # text / binary, maybe fragmented
                frag = bytes(payload)
                frag_text = opcode == 0x1
                if fin:
                    self._ws_message(frag, frag_text)
                    frag = b""
                continue
            if opcode == 0x0:  # continuation
                frag += bytes(payload)
                if len(frag) > MAX_PAYLOAD:
                    _send_close(self.request, 1009)
                    return
                if fin:
                    self._ws_message(frag, frag_text)
                    frag = b""
                continue
            # unknown opcode: ignore the payload, keep the session

    def _ws_message(self, data, is_text):
        if not is_text:
            return
        try:
            msg = json.loads(data.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return
        if not isinstance(msg, dict):
            return
        kind = msg.get("t")
        if kind == "state":
            self.server.link.events.put(("state", msg))
        elif kind == "toggle":
            self.server.link.events.put(("toggle", None))


class _Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


class PhoneLink:
    """Owns the server threads; engine/UI talk to this object only."""

    def __init__(self):
        self.events = queue.Queue()
        self.port = None
        self.udp_port = None
        self.running = False
        self.connected = False
        self._server = None
        self._client_sock = None
        self._pending_sock = None
        self._client_lock = threading.Lock()
        self._send_lock = threading.Lock()
        self._page = None
        self._page_checked = False
        # UDP fast-input channel state.
        self._udp_sock = None
        self._udp_thread = None
        self._udp_stop = threading.Event()
        self._udp_token = ""
        self._udp_token_lock = threading.Lock()
        # Pairing token for this server run: rides the QR/discovery URL and
        # the served controller page; phones must echo it in hello.
        self._token = ""
        # "Find PC" discovery responder state.
        self._disc_sock = None
        self._disc_thread = None
        self._disc_stop = threading.Event()
        self.discovery_running = False

    # ---- lifecycle ---------------------------------------------------------

    def start(self, port=9870):
        """Bind port (falls back to +1..+20) plus a UDP input socket on the
        same port number. Returns (ok, error_or_None)."""
        if self.running:
            return True, None
        server = None
        for candidate in range(port, port + 21):
            try:
                server = _Server(("0.0.0.0", candidate), _Handler)
                break
            except OSError:
                continue
        if server is None:
            return False, f"no free port in {port}-{port + 20}"
        server.link = self
        self._server = server
        self.port = server.server_address[1]
        self._token = secrets.token_hex(8)
        self.running = True
        threading.Thread(target=server.serve_forever, daemon=True,
                         name="ringx-phone-link").start()
        self._start_udp(self.port)
        self._start_discovery()
        return True, None

    def _start_udp(self, port):
        """Best-effort UDP fast-input channel on the same port number. When
        the socket cannot be bound the phone simply stays on the WebSocket."""
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(("0.0.0.0", port))
            sock.settimeout(0.25)
        except OSError:
            return
        self._udp_sock = sock
        self.udp_port = port
        self._udp_stop.clear()
        self._udp_thread = threading.Thread(
            target=self._udp_loop, daemon=True,
            name="ringx-phone-udp")
        self._udp_thread.start()

    def _udp_loop(self):
        """Receives UDP state frames; only frames carrying the current
        session token are routed into the event queue."""
        while self.running and not self._udp_stop.is_set():
            try:
                data, _addr = self._udp_sock.recvfrom(MAX_DATAGRAM)
            except socket.timeout:
                continue
            except OSError:
                return
            if len(data) > MAX_DATAGRAM:
                continue
            try:
                msg = json.loads(data.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(msg, dict) or msg.get("t") != "state":
                continue
            with self._udp_token_lock:
                token = self._udp_token
            if not token or msg.get("tk") != token:
                continue  # stale session or spoofed frame: dropped
            self.events.put(("state", msg))

    def rotate_udp_token(self):
        """New random session token (called on every fresh pairing)."""
        with self._udp_token_lock:
            self._udp_token = secrets.token_hex(8)

    def _send_udp_net_frame(self, sock):
        """Tells the just-paired phone the UDP port + session token."""
        with self._udp_token_lock:
            token = self._udp_token
        if not token or self.udp_port is None:
            return
        try:
            _send_frame(sock, json.dumps(
                {"t": "net", "udp": self.udp_port, "tk": token}
            ).encode("utf-8"))
        except OSError:
            pass

    def _stop_udp(self):
        self._udp_stop.set()
        thread = self._udp_thread
        self._udp_thread = None
        sock = self._udp_sock
        self._udp_sock = None
        self.udp_port = None
        with self._udp_token_lock:
            self._udp_token = ""
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
        if thread is not None:
            thread.join(timeout=1.0)

    # ---- discovery ("Find PC") --------------------------------------------

    def _start_discovery(self):
        """Best-effort responder for the phone's RINGX_DISCOVER broadcasts.

        When port 5556 is unavailable discovery simply stays off; QR and
        manual pairing keep working either way.
        """
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(("0.0.0.0", DISCOVERY_PORT))
            sock.settimeout(0.25)
        except OSError:
            return
        self._disc_sock = sock
        self._disc_stop.clear()
        self.discovery_running = True
        self._disc_thread = threading.Thread(
            target=self._discovery_loop, daemon=True,
            name="ringx-discovery")
        self._disc_thread.start()

    def _discovery_loop(self):
        while self.running and not self._disc_stop.is_set():
            try:
                data, addr = self._disc_sock.recvfrom(64)
            except socket.timeout:
                continue
            except OSError:
                return
            try:
                query = data.decode("utf-8", "replace").strip()
            except ValueError:
                continue
            if query != DISCOVERY_QUERY or not self.port:
                continue
            # Answer with the address only, never the live pairing token
            # (the old reply built from urls() leaked ?tk=… to every LAN
            # device; the phone presents its saved/typed code itself —
            # parity with the receiver app's DiscoveryResponder, issue #3
            # round 3 (i)3 / (iii)1).
            for ip in self._lan_ips():
                try:
                    self._disc_sock.sendto(
                        (DISCOVERY_REPLY + f"ws://{ip}:{self.port}").encode(
                            "utf-8"), addr)
                except OSError:
                    continue  # one interface down; the others still answer

    def _stop_discovery(self):
        self._disc_stop.set()
        thread, self._disc_thread = self._disc_thread, None
        sock, self._disc_sock = self._disc_sock, None
        self.discovery_running = False
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
        if thread is not None:
            thread.join(timeout=1.0)

    def stop(self):
        if not self.running:
            return
        self.running = False
        self.connected = False
        self._close_client()
        self._stop_udp()
        self._stop_discovery()
        server = self._server
        self._server = None
        if server is not None:
            server.shutdown()
            server.server_close()
        while not self.events.empty():
            try:
                self.events.get_nowait()
            except queue.Empty:
                break

    def _close_client(self):
        with self._client_lock:
            sock, self._client_sock = self._client_sock, None
            pending, self._pending_sock = self._pending_sock, None
        for s in (sock, pending):
            if s is None:
                continue
            try:
                _send_close(s, 1001)
            except OSError:
                pass
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    # ---- info ---------------------------------------------------------------

    def _load_page(self, authed=False):
        if not self._page_checked:
            self._page_checked = True
            try:
                with open(_PAGE, "rb") as f:
                    self._page = f.read()
            except OSError:
                self._page = (b"<!doctype html><meta charset=utf-8>"
                              b"<body>phone page (phone.html) missing")
        page = self._page
        if page:
            # Swap the placeholder for the live pairing token only when the
            # caller presented it; tokenless serves get '' and the page
            # opens its pairing-code form (issue #3 round 3 (ii)1).
            token = self._token if (authed and self._token) else ""
            page = page.replace(b"__RINGX_TOKEN__",
                                token.encode("ascii"))
        return page

    def _lan_ips(self):
        """Every local IPv4 candidate (loopback only when nothing else
        resolves) — the shared source for the QR/status URLs and the
        tokenless discovery replies."""
        ips = set()
        try:
            for info in socket.getaddrinfo(socket.gethostname(), None,
                                           socket.AF_INET):
                ips.add(info[4][0])
        except OSError:
            pass
        ips.discard("127.0.0.1")
        if not ips:
            return ["127.0.0.1"] if self.port else []
        return sorted(ips)

    def urls(self):
        """http://ip:port/?tk=… candidates for every local IPv4 address
        (these are the QR/status-panel URLs the USER sees — they carry the
        token by design; discovery replies never do)."""
        if not self.port:
            return []
        return [f"http://{ip}:{self.port}/?tk={self._token}"
                for ip in self._lan_ips()]

    def status_text(self):
        if not self.running:
            return "phone link off"
        if self.connected:
            via = " + UDP" if self.udp_port else ""
            return f"phone connected  (port {self.port}{via})"
        urls = self.urls()
        if len(urls) == 1:
            return f"waiting — open {urls[0]} in the phone browser"
        return f"waiting for phone  (try {', '.join(urls)})"

    # ---- outbound -----------------------------------------------------------

    def send_json(self, obj):
        """Thread-safe send to the current phone; silently ignores failures."""
        with self._client_lock:
            sock = self._client_sock
        if sock is None:
            return
        data = json.dumps(obj).encode("utf-8")
        with self._send_lock:
            try:
                _send_frame(sock, data)
            except OSError:
                pass

    def send_stat(self, enabled):
        # Same wire shape as the receiver app's StatMsg — the x360 flag
        # tells the page to dim the buttons that become the pad's d-pad.
        # The portable edition has no X360 output, so it is always False
        # (issue #3 round 4 (iii)1).
        self.send_json({"t": "stat", "enabled": bool(enabled),
                        "x360": False})
