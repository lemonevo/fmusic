"""Run isolated macOS playback tests with ffmpeg and a read-only loopback DAV fixture."""
import base64
import http.server
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import quote, unquote

root = Path(tempfile.mkdtemp(prefix="fmusic-silence-"))
print("Silent fixtures:", root, flush=True)
special = "中文 # % & 🎵 e\u0301.wav"
types = {"wav": "audio/wav", "mp3": "audio/mpeg", "flac": "audio/flac", "aac": "audio/aac"}
for suffix in types:
    subprocess.run(["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i",
                    "anullsrc=r=44100:cl=stereo", "-t", "8", str(root / ("sample." + suffix))], check=True)
(root / special).write_bytes((root / "sample.wav").read_bytes())
(root / "broken.flac").write_bytes((root / "sample.flac").read_bytes()[:80])
(root / "broken.mp3").write_bytes(b"not audio")
secret = secrets.token_hex(16)
auth = "Basic " + base64.b64encode(("fixture:" + secret).encode()).decode()


class DAV(http.server.BaseHTTPRequestHandler):
    def authorized(self):
        if self.headers.get("Authorization") == auth:
            return True
        self.send_error(401)
        return False

    def do_PROPFIND(self):
        if not self.authorized():
            return
        if self.path == "/dav/retry":
            if not getattr(self.server, "retried", False):
                self.server.retried = True
                return self.send_error(503)
            body = ('<D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/retry/</D:href>'
                    '<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>'
                    '<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>'
                    '<D:response><D:href>/dav/retry/'
                    + quote(special) + '</D:href><D:propstat><D:prop><D:resourcetype/>'
                    '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
                    '</D:response></D:multistatus>').encode()
            self.send_response(207)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path != "/dav/":
            return self.send_error(404)
        rows = ['<D:response><D:href>/dav/</D:href><D:propstat><D:prop>'
                '<D:resourcetype><D:collection/></D:resourcetype></D:prop>'
                '<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>']
        for item in root.glob("sample.*"):
            rows.append(f"<D:response><D:href>/dav/{item.name}</D:href><D:propstat><D:prop>"
                        f"<D:resourcetype/><D:getcontentlength>{item.stat().st_size}</D:getcontentlength>"
                        "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>")
        body = ('<D:multistatus xmlns:D="DAV:">' + ''.join(rows) + '</D:multistatus>').encode()
        self.send_response(207)
        self.send_header("Content-Type", "application/xml")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self.authorized():
            return
        if self.path == "/dav/stats":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(f"{self.server.requests},{self.server.sent}".encode())
            return
        if unquote(self.path) == "/dav/retry/" + special:
            self.path = "/dav/sample.wav"
        match = re.fullmatch(r"/dav/(sample|slow)[.](wav|mp3|flac|aac)", self.path)
        if not match:
            return self.send_error(404)
        if match[1] == "slow":
            time.sleep(0.35)
        data = (root / ("sample." + match[2])).read_bytes()
        part = re.fullmatch(r"bytes=([0-9]+)-([0-9]*)", self.headers.get("Range", ""))
        start = int(part[1]) if part else 0
        end = min(len(data), int(part[2]) + 1) if part and part[2] else len(data)
        if start >= end:
            return self.send_error(416)
        self.server.requests += 1
        self.server.sent += end-start
        self.send_response(206 if part else 200)
        if part:
            self.send_header("Content-Range", f"bytes {start}-{end-1}/{len(data)}")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", types[match[2]])
        self.send_header("Content-Length", str(end-start))
        self.end_headers()
        try:
            self.wfile.write(data[start:end])
        except (BrokenPipeError, ConnectionResetError):
            pass  # A seek cancels the old request.


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), DAV) as server:
    server.requests = server.sent = 0
    threading.Thread(target=server.serve_forever, daemon=True).start()
    env = dict(os.environ, FM_SILENT_FIXTURES=str(root), FM_TEST_DAV_SECRET=secret,
               FM_TEST_DAV_URL=f"http://127.0.0.1:{server.server_port}/dav/")
    env.pop("FM_LOOPBACK_AUDIO", None)
    sys.exit(subprocess.call(["swift", "test", "--package-path", "Packages/FmusicKit",
                              "--disable-automatic-resolution", *sys.argv[1:]],
                             cwd=Path(__file__).resolve().parents[1], env=env))
