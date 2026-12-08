#!/usr/bin/env python3
"""One HTTPS exchange with the Fokus history sync Worker, for the plasmoid.

The plasmoid is QML with no HTTP client it can trust with a bearer token, so for each
sync step it runs, through ExecUtil (a Plasma5Support "executable" DataSource):

    python3 -I <package>/contents/code/history_sync.py <dir>

and parses the one line of JSON this prints on stdout. Nothing secret is on the command
line, where any local user could read it in /proc: the request travels in a file.

--- the request ---------------------------------------------------------------------------

<dir> is a fresh directory the plasmoid made for this one call with
`mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/fokus-sync.XXXXXX"`, so it is mode 0700 and owned
by the user. Inside it, request.ini is a QSettings INI file holding exactly:

    [General]
    request=<hex>

<hex> is the UTF-8 bytes of "method\\nurl\\ntoken\\nbody", hex-encoded (either case) so
the INI writer never has to quote or escape anything. The text is split on the first
three newlines, so the body may itself contain newlines. method is GET or PUT; a GET has
an empty body. Blank lines and a CR before each LF are tolerated; anything else in the
file is refused.

Before anything else this script checks the directory (absolute, normalised, directly
inside $XDG_RUNTIME_DIR, or /tmp when that is unset or empty, named fokus-sync.XXXXXX,
a real directory and not a symlink, owned by this user, no group or other access) and
the file (opened without following symlinks, a regular file owned by this user). If the
directory fails, NOTHING is touched: it may not be ours. Otherwise the file is read
(bounded), then unlinked at once, and the directory removed if that left it empty, all
through directory file descriptors so a swapped path cannot redirect the deletes. That
happens whatever the file contained and before any network I/O, so the token does not
sit on disk while the request is in flight. Nothing else in the directory is ever
deleted; if something else is there, the directory stays.

--- the exchange --------------------------------------------------------------------------

The URL must be https://<host>[:port]/v1/history exactly: no user info, query or
fragment, a plain DNS name or IPv4 address as host. The token must be 32 to 1024
printable ASCII characters (the Worker refuses shorter configured tokens). A PUT body
is at most 2 MiB, the Worker's own limit.

http.client.HTTPSConnection does the rest, with ssl.create_default_context(): the
system trust store, certificate and host name verification on. http.client never
follows redirects and never reads proxy settings, so a 3xx is reported as its status and
the Location is not visited, and the request goes straight to the named host. Only the
standard library is used.

Everything, DNS included, runs under one overall deadline of DEADLINE_SECONDS: the
exchange runs in a worker thread and the main thread stops waiting when the deadline
passes (getaddrinfo cannot be interrupted any other way).

--- the answer ----------------------------------------------------------------------------

Exactly one JSON line on stdout, ASCII only (non-ASCII is escaped, so the caller's
decoding of stdout cannot matter), and exit status 0:

    {"status": 200, "body": "<the response body, as text>"}
    {"status": 409}                    any other HTTP status: no body, nothing followed
    {"status": 0, "error": "<code>"}   no HTTP answer to report

Error codes:

    invalid      the directory, the request file or a field in it is not acceptable
    too-large    the request or the response is over its limit
    offline      no connection: DNS, refused, unreachable, reset, or the deadline passed
    unavailable  connected but no usable answer: TLS or certificate failure, a broken
                 HTTP reply, a 200 body that is not UTF-8, or anything unexpected

stderr is pointed at /dev/null before any work, so neither a traceback nor any library
message can carry the token, the URL or history data into a log.
"""

import http.client
import json
import os
import re
import socket
import ssl
import stat
import sys
import threading
import time

PATH = "/v1/history"
REQUEST_FILE = "request.ini"
DIR_NAME = re.compile(r"fokus-sync\.[A-Za-z0-9]{6,32}")

MAX_BODY_BYTES = 2 * 1024 * 1024
MAX_URL_CHARS = 2048
MIN_TOKEN_CHARS = 32
MAX_TOKEN_CHARS = 1024
# The whole request.ini: hex doubles every byte, plus method, URL, token, separators and
# the INI framing.
MAX_REQUEST_FILE_BYTES = 2 * (MAX_BODY_BYTES + 8 + MAX_URL_CHARS + MAX_TOKEN_CHARS) + 256
# A 200 body is the stored history (never larger than an accepted upload) inside a small
# envelope with the revision; the headers are bounded by http.client itself.
MAX_RESPONSE_BYTES = MAX_BODY_BYTES + 64 * 1024

DEADLINE_SECONDS = 25.0

TOKEN = re.compile(r"[\x21-\x7e]{%d,%d}" % (MIN_TOKEN_CHARS, MAX_TOKEN_CHARS))
URL_CHARS = re.compile(r"[\x21-\x7e]{1,%d}" % MAX_URL_CHARS)
HOST_LABEL = r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
URL = re.compile(r"https://(" + HOST_LABEL + r"(?:\." + HOST_LABEL + r")*)(?::([0-9]{1,5}))?" + re.escape(PATH))
HEX = re.compile(r"(?:[0-9A-Fa-f]{2})+")
REQUEST_LINE = re.compile(r"request[ \t]*=[ \t]*(\S*)")


class Refused(Exception):
    """A request that must not be sent; .code is the error code to report."""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


def failure(code):
    return {"status": 0, "error": code}


# --- reading and removing the request -----------------------------------------------------

def allowed_parent():
    """The one directory the request directory may sit in: ${XDG_RUNTIME_DIR:-/tmp}."""
    return os.environ.get("XDG_RUNTIME_DIR") or "/tmp"


def same_file(a, b):
    return a.st_dev == b.st_dev and a.st_ino == b.st_ino


def take_request_file(path, parent):
    """Reads <path>/request.ini and removes it, and <path> if that left it empty.

    Returns the file's bytes. Raises Refused("invalid") for an unacceptable directory or
    file, Refused("too-large") for an oversized one (which is still removed). parent is
    the only directory <path> may be directly inside.
    """
    if (not isinstance(path, str) or not os.path.isabs(path) or os.path.normpath(path) != path
            or not isinstance(parent, str) or not os.path.isabs(parent)):
        raise Refused("invalid")
    head, name = os.path.split(path)
    if os.path.normpath(parent) != head or not DIR_NAME.fullmatch(name):
        raise Refused("invalid")

    uid = os.geteuid()
    try:
        parent_fd = os.open(head, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    except OSError:
        raise Refused("invalid")
    try:
        try:
            dir_fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                             dir_fd=parent_fd)
        except OSError:
            raise Refused("invalid")
        try:
            dir_st = os.fstat(dir_fd)
            if (not stat.S_ISDIR(dir_st.st_mode) or dir_st.st_uid != uid
                    or stat.S_IMODE(dir_st.st_mode) & 0o077):
                raise Refused("invalid")
            # From here the directory is ours: whatever the file turns out to be, an
            # empty directory is removed on the way out.
            try:
                return take_file(dir_fd, uid)
            finally:
                remove_if_empty(parent_fd, name, dir_fd, dir_st)
        finally:
            os.close(dir_fd)
    finally:
        os.close(parent_fd)


def take_file(dir_fd, uid):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY | os.O_CLOEXEC
    try:
        fd = os.open(REQUEST_FILE, flags, dir_fd=dir_fd)
    except OSError:
        raise Refused("invalid")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
            raise Refused("invalid")
        chunks = []
        total = 0
        while total <= MAX_REQUEST_FILE_BYTES:
            chunk = os.read(fd, min(1024 * 1024, MAX_REQUEST_FILE_BYTES + 1 - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        # Unlinked only if the name still refers to the file that was read.
        try:
            if same_file(os.stat(REQUEST_FILE, dir_fd=dir_fd, follow_symlinks=False), st):
                os.unlink(REQUEST_FILE, dir_fd=dir_fd)
        except OSError:
            pass
    finally:
        os.close(fd)
    if total > MAX_REQUEST_FILE_BYTES:
        raise Refused("too-large")
    return b"".join(chunks)


def remove_if_empty(parent_fd, name, dir_fd, dir_st):
    try:
        if os.listdir(dir_fd):
            return
        # Only the directory that was checked, and rmdir itself refuses a non-empty one.
        if same_file(os.stat(name, dir_fd=parent_fd, follow_symlinks=False), dir_st):
            os.rmdir(name, dir_fd=parent_fd)
    except OSError:
        pass


def parse_request(data):
    """request.ini bytes -> (method, host, port, token, body bytes). Raises Refused."""
    try:
        text = data.decode("ascii")
    except UnicodeDecodeError:
        raise Refused("invalid")
    lines = [line[:-1] if line.endswith("\r") else line for line in text.split("\n")]
    lines = [line for line in lines if line.strip() != ""]
    if len(lines) != 2 or lines[0] != "[General]":
        raise Refused("invalid")
    match = REQUEST_LINE.fullmatch(lines[1])
    if not match or not HEX.fullmatch(match.group(1)):
        raise Refused("invalid")
    try:
        fields = bytes.fromhex(match.group(1)).decode("utf-8")
    except (ValueError, UnicodeDecodeError):
        raise Refused("invalid")
    parts = fields.split("\n", 3)
    if len(parts) != 4:
        raise Refused("invalid")
    method, url, token, body_text = parts

    if method not in ("GET", "PUT"):
        raise Refused("invalid")
    host, port = parse_url(url)
    if not TOKEN.fullmatch(token):
        raise Refused("invalid")
    body = body_text.encode("utf-8")
    if method == "GET" and body:
        raise Refused("invalid")
    if method == "PUT" and not body:
        raise Refused("invalid")
    if len(body) > MAX_BODY_BYTES:
        raise Refused("too-large")
    return method, host, port, token, body


def parse_url(url):
    """https://host[:port]/v1/history -> (host, port). Raises Refused("invalid")."""
    if not URL_CHARS.fullmatch(url):
        raise Refused("invalid")
    match = URL.fullmatch(url)
    if not match:
        raise Refused("invalid")
    host = match.group(1)
    if len(host) > 253:
        raise Refused("invalid")
    port = 443
    if match.group(2) is not None:
        port = int(match.group(2))
        if not 1 <= port <= 65535:
            raise Refused("invalid")
    return host, port


# --- the exchange -------------------------------------------------------------------------

def read_bounded(response):
    """The response body, or None if it is over MAX_RESPONSE_BYTES."""
    declared = response.getheader("Content-Length")
    if declared is not None and declared.strip().isdigit() and int(declared.strip()) > MAX_RESPONSE_BYTES:
        return None
    chunks = []
    total = 0
    while True:
        chunk = response.read(min(64 * 1024, MAX_RESPONSE_BYTES + 1 - total))
        if not chunk:
            break
        chunks.append(chunk)
        total += len(chunk)
        if total > MAX_RESPONSE_BYTES:
            return None
    return b"".join(chunks)


def exchange(method, host, port, token, body, context, timeout):
    connection = http.client.HTTPSConnection(host, port, timeout=timeout, context=context)
    try:
        headers = {
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "User-Agent": "fokus-history-sync",
        }
        if method == "PUT":
            headers["Content-Type"] = "application/json"
        connection.request(method, PATH, body=body if method == "PUT" else None, headers=headers)
        response = connection.getresponse()
        if response.status != 200:
            return {"status": response.status}
        data = read_bounded(response)
        if data is None:
            return failure("too-large")
        try:
            return {"status": 200, "body": data.decode("utf-8")}
        except UnicodeDecodeError:
            return failure("unavailable")
    except ssl.SSLError:
        return failure("unavailable")
    except ConnectionError:
        return failure("offline")
    except http.client.HTTPException:
        return failure("unavailable")
    except OSError:  # DNS (socket.gaierror), timeouts, unreachable networks
        return failure("offline")
    except Exception:
        return failure("unavailable")
    finally:
        connection.close()


def send(request, context=None, deadline=DEADLINE_SECONDS):
    """Performs a parsed request within deadline seconds and returns the answer dict.

    context is a test seam: None (always, in the script) means
    ssl.create_default_context(), the system trust store with verification on.
    """
    method, host, port, token, body = request
    if context is None:
        context = ssl.create_default_context()
    result = [failure("offline")]

    def work():
        result[0] = exchange(method, host, port, token, body, context, deadline)

    worker = threading.Thread(target=work, name="fokus-history-sync", daemon=True)
    started = time.monotonic()
    worker.start()
    worker.join(deadline)
    if worker.is_alive() or time.monotonic() - started > deadline:
        return failure("offline")
    return result[0]


def run(argv, parent=None, context=None, deadline=DEADLINE_SECONDS):
    """The script without the process around it: argv -> answer dict."""
    if len(argv) != 2:
        return failure("invalid")
    try:
        data = take_request_file(argv[1], allowed_parent() if parent is None else parent)
        request = parse_request(data)
    except Refused as refused:
        return failure(refused.code)
    except Exception:
        return failure("invalid")
    return send(request, context=context, deadline=deadline)


def main():
    devnull = os.open(os.devnull, os.O_WRONLY)
    os.dup2(devnull, 2)
    os.close(devnull)
    sys.stderr = open(os.devnull, "w")
    try:
        answer = run(sys.argv)
    except BaseException:
        answer = failure("unavailable")
    sys.stdout.write(json.dumps(answer, ensure_ascii=True, separators=(",", ":")) + "\n")
    sys.stdout.flush()
    # Not sys.exit: a worker thread still stuck in DNS or a read past the deadline must
    # not keep the process alive.
    os._exit(0)


if __name__ == "__main__":
    main()
