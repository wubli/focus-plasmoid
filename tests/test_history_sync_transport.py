#!/usr/bin/env python3
"""Tests for package/contents/code/history_sync.py, the plasmoid's HTTPS transport.

    python3 -I tests/test_history_sync_transport.py

Everything is local. A throwaway CA and a server certificate for "localhost" are made
with the openssl command line in a temporary directory, and a real TLS server listens on
127.0.0.1 for the duration. The client trusts that CA in one of two ways only: through
history_sync.send()'s context argument (a test seam the script never uses), or, for the
end-to-end runs of the script itself, through SSL_CERT_FILE, which OpenSSL reads for the
default trust store ssl.create_default_context() loads. No real network, account or
Worker is involved.
"""

import importlib.util
import json
import os
import secrets
import shutil
import socket
import string
import ssl
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "package", "contents", "code", "history_sync.py")
SCRIPT = os.path.normpath(SCRIPT)

# Importing the script must not leave a __pycache__ inside package/, which `make package`
# would ship.
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("history_sync", SCRIPT)
hs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hs)

TOKEN = "test-token-" + "k" * 40
HISTORY = '{"revision":3,"history":{"format":"fokus-history","version":1,"entries":[' \
          '{"kind":"focus","day":"2026-11-02","at":1793610000000,"planned":1500,"actual":1500,' \
          '"task":"pisanie — zażółć \U0001F345"}]}}'


def request_hex(method, url, token=TOKEN, body="", upper=False):
    text = (method + "\n" + url + "\n" + token + "\n" + body).encode("utf-8").hex()
    return text.upper() if upper else text


def ini(hex_text):
    return ("[General]\nrequest=" + hex_text + "\n").encode("ascii")


# --- a local CA and TLS server ------------------------------------------------------------

def make_certificates(directory):
    def openssl(*args):
        subprocess.run(["openssl", *args], cwd=directory, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    curve = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes"]
    openssl("req", "-x509", *curve, "-keyout", "ca.key", "-out", "ca.pem", "-days", "2",
            "-subj", "/CN=Fokus sync test CA",
            "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    openssl("req", *curve, "-keyout", "server.key", "-out", "server.csr", "-subj", "/CN=localhost")
    with open(os.path.join(directory, "server.ext"), "w") as ext:
        ext.write("subjectAltName=DNS:localhost\n"
                  "basicConstraints=critical,CA:FALSE\n"
                  "keyUsage=critical,digitalSignature\n"
                  "extendedKeyUsage=serverAuth\n"
                  "subjectKeyIdentifier=hash\n"
                  "authorityKeyIdentifier=keyid:always\n")
    openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-out", "server.pem", "-days", "2", "-extfile", "server.ext")
    return os.path.join(directory, "ca.pem"), os.path.join(directory, "server.pem"), \
        os.path.join(directory, "server.key")


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.mode = "ok"
        self.requests = []
        self.trap_hits = 0


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", headers=None, length=True):
        self.send_response(status)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        if length:
            self.send_header("Content-Length", str(len(body)))
        else:
            self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        state = self.server.state
        if self.path == "/trap":
            with state.lock:
                state.trap_hits += 1
            self.reply(200, b'{"trap":true}')
            return
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        with state.lock:
            state.requests.append({"method": self.command, "path": self.path,
                                   "headers": dict(self.headers.items()), "body": body})
            mode = state.mode
        if mode == "ok":
            self.reply(200, body if self.command == "PUT" else HISTORY.encode("utf-8"),
                       {"Content-Type": "application/json; charset=utf-8"})
        elif mode == "redirect":
            port = self.server.server_address[1]
            self.reply(307, b"moved", {"Location": "https://localhost:%d/trap" % port})
        elif mode == "conflict":
            self.reply(409, b'{"error":"stale-revision","revision":4}')
        elif mode == "huge-declared":
            self.send_response(200)
            self.send_header("Content-Length", str(hs.MAX_RESPONSE_BYTES + 1))
            self.end_headers()
            self.wfile.write(b" " * 1024)
        elif mode == "huge-streamed":
            self.reply(200, b" " * (hs.MAX_RESPONSE_BYTES + 10), length=False)
        elif mode == "not-utf8":
            self.reply(200, b'{"x":"\xff\xfe"}')
        elif mode == "slow":
            time.sleep(3)
            self.reply(200, b"{}")

    do_GET = handle_any
    do_PUT = handle_any
    do_POST = handle_any


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # failed handshakes are part of the tests


def start_server(cert, key):
    server = Server(("127.0.0.1", 0), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    server.state = State()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


def mktemp_dir(parent):
    """Like `mktemp -d <parent>/fokus-sync.XXXXXX`: tempfile.mkdtemp() names can hold
    "_", which mktemp's never do and the script refuses."""
    while True:
        path = os.path.join(parent, "fokus-sync." + "".join(
            secrets.choice(string.ascii_letters + string.digits) for _ in range(6)))
        try:
            os.mkdir(path, 0o700)
            return path
        except FileExistsError:
            continue


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class Base(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if shutil.which("openssl") is None:
            raise unittest.SkipTest("openssl command not available")
        cls.certs = tempfile.mkdtemp(prefix="fokus-sync-test-certs.")
        cls.ca, cert, key = make_certificates(cls.certs)
        cls.server = start_server(cert, key)
        cls.port = cls.server.server_address[1]
        cls.url = "https://localhost:%d/v1/history" % cls.port

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        shutil.rmtree(cls.certs, ignore_errors=True)

    def setUp(self):
        state = self.server.state
        with state.lock:
            state.mode = "ok"
            state.requests.clear()
            state.trap_hits = 0
        # The parent the request directories go in, standing in for $XDG_RUNTIME_DIR.
        self.parent = tempfile.mkdtemp(prefix="fokus-sync-test-parent.")
        os.chmod(self.parent, 0o700)

    def tearDown(self):
        shutil.rmtree(self.parent, ignore_errors=True)

    def trusting(self):
        return ssl.create_default_context(cafile=self.ca)

    def set_mode(self, mode):
        with self.server.state.lock:
            self.server.state.mode = mode

    def make_dir(self, content=None, mode=0o700, name=None):
        if name is None:
            path = mktemp_dir(self.parent)
        else:
            path = os.path.join(self.parent, name)
            os.mkdir(path)
        if content is not None:
            with open(os.path.join(path, hs.REQUEST_FILE), "wb") as handle:
                handle.write(content)
        os.chmod(path, mode)
        return path

    def send(self, method="GET", body="", url=None, context=None, deadline=10.0):
        request = hs.parse_request(ini(request_hex(method, url or self.url, body=body)))
        return hs.send(request, context=context or self.trusting(), deadline=deadline)


# --- the exchange -------------------------------------------------------------------------

class ExchangeTest(Base):
    def test_get_returns_the_body_as_text(self):
        answer = self.send()
        self.assertEqual(answer, {"status": 200, "body": HISTORY})
        [seen] = self.server.state.requests
        self.assertEqual(seen["method"], "GET")
        self.assertEqual(seen["path"], "/v1/history")
        self.assertEqual(seen["headers"]["Authorization"], "Bearer " + TOKEN)
        self.assertNotIn("Content-Length", seen["headers"])

    def test_put_sends_the_exact_bytes(self):
        body = HISTORY.replace('"revision":3,', '"revision":2,')
        answer = self.send("PUT", body)
        self.assertEqual(answer, {"status": 200, "body": body})
        [seen] = self.server.state.requests
        self.assertEqual(seen["method"], "PUT")
        self.assertEqual(seen["body"], body.encode("utf-8"))
        self.assertEqual(seen["headers"]["Content-Type"], "application/json")

    def test_other_statuses_come_back_without_a_body(self):
        self.set_mode("conflict")
        self.assertEqual(self.send("PUT", "{}"), {"status": 409})

    def test_a_redirect_is_reported_and_never_followed(self):
        self.set_mode("redirect")
        self.assertEqual(self.send(), {"status": 307})
        self.assertEqual(self.server.state.trap_hits, 0)
        self.assertEqual(len(self.server.state.requests), 1)

    def test_an_untrusted_certificate_is_refused(self):
        # The system trust store does not know the test CA.
        self.assertEqual(self.send(context=ssl.create_default_context()), {"status": 0, "error": "unavailable"})
        self.assertEqual(self.server.state.requests, [])

    def test_a_certificate_for_another_name_is_refused(self):
        # Trusted CA, but the certificate names localhost, not 127.0.0.1.
        url = "https://127.0.0.1:%d/v1/history" % self.port
        self.assertEqual(self.send(url=url), {"status": 0, "error": "unavailable"})
        self.assertEqual(self.server.state.requests, [])

    def test_a_refused_connection_is_offline(self):
        url = "https://localhost:%d/v1/history" % free_port()
        self.assertEqual(self.send(url=url), {"status": 0, "error": "offline"})

    def test_the_deadline_covers_a_slow_server(self):
        self.set_mode("slow")
        started = time.monotonic()
        self.assertEqual(self.send(deadline=0.5), {"status": 0, "error": "offline"})
        self.assertLess(time.monotonic() - started, 2.0)

    def test_oversized_responses_are_cut_off(self):
        for mode in ("huge-declared", "huge-streamed"):
            with self.subTest(mode=mode):
                self.set_mode(mode)
                self.assertEqual(self.send(), {"status": 0, "error": "too-large"})

    def test_a_body_that_is_not_utf8_is_unavailable(self):
        self.set_mode("not-utf8")
        self.assertEqual(self.send(), {"status": 0, "error": "unavailable"})


# --- the request directory and file -------------------------------------------------------

class RequestFileTest(Base):
    def take(self, path):
        return hs.take_request_file(path, self.parent)

    def test_reads_then_removes_the_file_and_the_directory(self):
        content = ini(request_hex("GET", self.url, upper=True))
        path = self.make_dir(content)
        self.assertEqual(self.take(path), content)
        self.assertFalse(os.path.exists(path))
        self.assertEqual(hs.parse_request(content)[0], "GET")

    def test_keeps_the_directory_and_anything_else_in_it(self):
        path = self.make_dir(ini(request_hex("GET", self.url)))
        other = os.path.join(path, "request.ini.lock")
        open(other, "w").close()
        self.take(path)
        self.assertFalse(os.path.exists(os.path.join(path, hs.REQUEST_FILE)))
        self.assertTrue(os.path.exists(other))

    def test_removes_the_file_even_when_its_content_is_invalid(self):
        path = self.make_dir(b"[General]\nrequest=zz\n")
        data = self.take(path)
        self.assertFalse(os.path.exists(path))
        with self.assertRaises(hs.Refused):
            hs.parse_request(data)

    def test_an_empty_directory_without_a_request_is_removed(self):
        path = self.make_dir()
        with self.assertRaises(hs.Refused) as caught:
            self.take(path)
        self.assertEqual(caught.exception.code, "invalid")
        self.assertFalse(os.path.exists(path))

    def test_touches_nothing_in_a_directory_others_can_reach(self):
        for mode in (0o755, 0o750, 0o701, 0o770):
            with self.subTest(mode=oct(mode)):
                path = self.make_dir(ini(request_hex("GET", self.url)), mode=mode)
                with self.assertRaises(hs.Refused):
                    self.take(path)
                self.assertTrue(os.path.exists(os.path.join(path, hs.REQUEST_FILE)))

    def test_touches_nothing_outside_the_expected_name_and_place(self):
        wrong_name = self.make_dir(ini(request_hex("GET", self.url)), name="fokus-other.abcdef")
        nested = mktemp_dir(mktemp_dir(self.parent))
        with open(os.path.join(nested, hs.REQUEST_FILE), "wb") as handle:
            handle.write(ini(request_hex("GET", self.url)))
        right = self.make_dir(ini(request_hex("GET", self.url)))
        for path in (wrong_name, nested, right + "/", right + "/.", os.path.relpath(right),
                     os.path.join(self.parent, "x", "..", os.path.basename(right)), "", None):
            with self.subTest(path=path):
                with self.assertRaises(hs.Refused):
                    self.take(path)
        self.assertTrue(os.path.exists(os.path.join(wrong_name, hs.REQUEST_FILE)))
        self.assertTrue(os.path.exists(os.path.join(nested, hs.REQUEST_FILE)))
        self.assertTrue(os.path.exists(os.path.join(right, hs.REQUEST_FILE)))

    def test_does_not_follow_a_symlinked_directory(self):
        target = self.make_dir(ini(request_hex("GET", self.url)))
        link = os.path.join(self.parent, "fokus-sync.linked")
        os.symlink(target, link)
        with self.assertRaises(hs.Refused):
            self.take(link)
        self.assertTrue(os.path.exists(os.path.join(target, hs.REQUEST_FILE)))
        self.assertTrue(os.path.islink(link))

    def test_does_not_follow_or_delete_a_symlinked_request_file(self):
        outside = os.path.join(self.parent, "outside.ini")
        with open(outside, "wb") as handle:
            handle.write(ini(request_hex("GET", self.url)))
        path = self.make_dir()
        os.symlink(outside, os.path.join(path, hs.REQUEST_FILE))
        with self.assertRaises(hs.Refused):
            self.take(path)
        self.assertTrue(os.path.islink(os.path.join(path, hs.REQUEST_FILE)))
        self.assertTrue(os.path.exists(outside))

    def test_refuses_a_request_that_is_not_a_regular_file(self):
        path = self.make_dir()
        os.mkfifo(os.path.join(path, hs.REQUEST_FILE))
        with self.assertRaises(hs.Refused):
            self.take(path)  # must not block on the FIFO either
        self.assertTrue(stat.S_ISFIFO(os.lstat(os.path.join(path, hs.REQUEST_FILE)).st_mode))

    def test_an_oversized_file_is_refused_and_still_removed(self):
        path = self.make_dir(b"[General]\nrequest=" + b"00" * (hs.MAX_REQUEST_FILE_BYTES // 2) + b"\n")
        with self.assertRaises(hs.Refused) as caught:
            self.take(path)
        self.assertEqual(caught.exception.code, "too-large")
        self.assertFalse(os.path.exists(path))


# --- the request fields -------------------------------------------------------------------

class ParseTest(Base):
    def refused(self, content):
        with self.assertRaises(hs.Refused) as caught:
            hs.parse_request(content)
        return caught.exception.code

    def test_accepts_both_hex_cases_crlf_and_blank_lines(self):
        for content in (ini(request_hex("GET", self.url, upper=True)),
                        ("\r\n[General]\r\n\r\nrequest = " + request_hex("PUT", self.url, body="{}\n{}") + "\r\n").encode()):
            with self.subTest(content=content[:30]):
                method, host, port, token, body = hs.parse_request(content)
                self.assertEqual((host, port, token), ("localhost", self.port, TOKEN))

    def test_the_body_may_contain_newlines(self):
        self.assertEqual(hs.parse_request(ini(request_hex("PUT", self.url, body="a\nb\nc")))[4], b"a\nb\nc")

    def test_refuses_a_malformed_file(self):
        good = request_hex("GET", self.url)
        for content in (b"", b"[General]\n", b"request=" + good.encode(), b"[Other]\nrequest=" + good.encode(),
                        ini(good) + b"extra=1\n", ini(good[:-1]), ini(good + "g0"), ini(good + " 00"),
                        "[General]\nrequest=é\n".encode("utf-8"),
                        ini("ff" + good), ini("GET\nonly-three\nparts".encode().hex())):
            with self.subTest(content=content[:40]):
                self.assertEqual(self.refused(content), "invalid")

    def test_refuses_other_methods_and_bodies_in_the_wrong_place(self):
        for method, body in (("POST", "{}"), ("get", ""), ("DELETE", ""), ("GET", "{}"), ("PUT", "")):
            with self.subTest(method=method, body=body):
                self.assertEqual(self.refused(ini(request_hex(method, self.url, body=body))), "invalid")

    def test_refuses_urls_other_than_the_history_endpoint(self):
        for url in ("http://localhost/v1/history", "HTTPS://localhost/v1/history",
                    "https://user:pw@localhost/v1/history", "https://localhost/v1/history?x=1",
                    "https://localhost/v1/history?", "https://localhost/v1/history#f",
                    "https://localhost/v1/history/", "https://localhost/v1/History",
                    "https://localhost/v1/../v1/history", "https://localhost:/v1/history",
                    "https://localhost:0/v1/history", "https://localhost:65536/v1/history",
                    "https://[::1]/v1/history", "https://-bad.example/v1/history",
                    "https://exa mple.com/v1/history", "https://localhost/v1/history ",
                    "https://localhost\\@evil/v1/history", "https:///v1/history", ""):
            with self.subTest(url=url):
                self.assertEqual(self.refused(ini(request_hex("GET", url))), "invalid")

    def test_accepts_a_default_port_host(self):
        self.assertEqual(hs.parse_url("https://fokus-sync.someone.workers.dev/v1/history"),
                         ("fokus-sync.someone.workers.dev", 443))

    def test_refuses_tokens_out_of_range(self):
        for token in ("", "x" * 31, "x" * 1025, "x" * 31 + " ", "x" * 32 + "é", "x" * 32 + "\t"):
            with self.subTest(length=len(token)):
                self.assertEqual(self.refused(ini(request_hex("GET", self.url, token=token))), "invalid")
        self.assertEqual(hs.parse_request(ini(request_hex("GET", self.url, token="x" * 1024)))[3], "x" * 1024)

    def test_refuses_a_body_over_two_mebibytes(self):
        at_limit = "x" * hs.MAX_BODY_BYTES
        self.assertEqual(len(hs.parse_request(ini(request_hex("PUT", self.url, body=at_limit)))[4]), hs.MAX_BODY_BYTES)
        self.assertEqual(self.refused(ini(request_hex("PUT", self.url, body=at_limit + "x"))), "too-large")


# --- the script, end to end ---------------------------------------------------------------

class ScriptTest(Base):
    def run_script(self, *args, extra_env=None):
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "XDG_RUNTIME_DIR": self.parent,
            "SSL_CERT_FILE": self.ca,
            # http.client must ignore these; a proxy on a dead port would fail the call.
            "HTTPS_PROXY": "http://127.0.0.1:%d" % free_port(),
            "https_proxy": "http://127.0.0.1:%d" % free_port(),
            "ALL_PROXY": "http://127.0.0.1:%d" % free_port(),
        }
        env.update(extra_env or {})
        done = subprocess.run([sys.executable, "-I", SCRIPT, *args], env=env,
                              capture_output=True, timeout=60)
        self.assertEqual(done.returncode, 0)
        self.assertEqual(done.stderr, b"")
        lines = done.stdout.decode("ascii").splitlines()
        self.assertEqual(len(lines), 1)
        self.assertNotIn(TOKEN, lines[0])
        return json.loads(lines[0])

    def test_get_through_the_script(self):
        path = self.make_dir(ini(request_hex("GET", self.url)))
        self.assertEqual(self.run_script(path), {"status": 200, "body": HISTORY})
        self.assertFalse(os.path.exists(path))
        self.assertEqual(self.server.state.requests[0]["headers"]["Authorization"], "Bearer " + TOKEN)

    def test_put_through_the_script(self):
        body = '{"revision":0,"history":{"format":"fokus-history","version":1,"entries":[]}}'
        path = self.make_dir(ini(request_hex("PUT", self.url, body=body)))
        self.assertEqual(self.run_script(path), {"status": 200, "body": body})

    def test_redirect_through_the_script(self):
        self.set_mode("redirect")
        path = self.make_dir(ini(request_hex("GET", self.url)))
        self.assertEqual(self.run_script(path), {"status": 307})
        self.assertEqual(self.server.state.trap_hits, 0)

    def test_untrusted_certificate_through_the_script(self):
        path = self.make_dir(ini(request_hex("GET", self.url)))
        empty_ca = os.path.join(self.parent, "no-such-ca.pem")
        self.assertEqual(self.run_script(path, extra_env={"SSL_CERT_FILE": empty_ca, "SSL_CERT_DIR": self.parent}),
                         {"status": 0, "error": "unavailable"})
        self.assertFalse(os.path.exists(path))

    def test_invalid_arguments_and_requests(self):
        self.assertEqual(self.run_script(), {"status": 0, "error": "invalid"})
        self.assertEqual(self.run_script("a", "b"), {"status": 0, "error": "invalid"})
        self.assertEqual(self.run_script(os.path.join(self.parent, "fokus-sync.absent")),
                         {"status": 0, "error": "invalid"})
        bad = self.make_dir(ini(request_hex("GET", "https://localhost:%d/v1/history?x" % self.port)))
        self.assertEqual(self.run_script(bad), {"status": 0, "error": "invalid"})
        self.assertFalse(os.path.exists(bad))
        self.assertEqual(self.server.state.requests, [])

    def test_a_directory_outside_xdg_runtime_dir_is_left_alone(self):
        elsewhere = tempfile.mkdtemp(prefix="fokus-sync-test-other.")
        try:
            os.chmod(elsewhere, 0o700)
            path = mktemp_dir(elsewhere)
            with open(os.path.join(path, hs.REQUEST_FILE), "wb") as handle:
                handle.write(ini(request_hex("GET", self.url)))
            self.assertEqual(self.run_script(path), {"status": 0, "error": "invalid"})
            self.assertTrue(os.path.exists(os.path.join(path, hs.REQUEST_FILE)))
        finally:
            shutil.rmtree(elsewhere, ignore_errors=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
