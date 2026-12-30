"""Loopback-only, read-only view of one session. No path or command API."""
import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import time


def owner(path):
    # The last holder's text stays in the file after release. Trust only a
    # currently locked descriptor, including for abandoned queue tickets.
    try:
        with path.open() as f:
            try:
                fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                try:
                    return json.load(f)
                except ValueError:
                    return {"agent": "unknown"}
    except FileNotFoundError:
        pass
    return None


def snapshot(path, root):
    data = json.loads(path.read_text())
    lock = root / ".spektralab-tests.lock"
    waiting = [owner(t) for t in sorted(root.glob(lock.name + ".wait-*"))]
    held = owner(lock)
    data["hostQueue"] = dict(name=lock.name, holder=held,
                             waiting=[v for v in waiting if v and v != held])
    data["capturedAt"] = int(time.time())
    data["session"] = path.stem
    return data


def report(path):
    data = json.loads(path.read_text())
    if data.get("format") != "spektralab-swarm-1":
        raise ValueError("expected a session JSON or downloaded snapshot")
    # Treat every note as data, including literal closing script tags.
    encoded = json.dumps(data, ensure_ascii=False).replace("<", r"\u003c")
    html = Path(__file__).with_name("swarm.html").read_text()
    print(html.replace("<!-- session -->", f'<script type="application/json" id="snapshot">{encoded}</script>'))


def serve(path, port, root, tick):
    html = Path(__file__).with_name("swarm.html").read_bytes()
    updated = 0
    warning = ""

    class View(BaseHTTPRequestHandler):
        def do_GET(self):
            nonlocal updated, warning
            if self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}":
                return self.send_error(403)
            if self.path == "/":
                payload, mime = html, "text/html"
            elif self.path == "/session.json":
                data = snapshot(path, root)
                # One monitor even when several browser tabs are open. A fresh
                # sample from an executing job is already sufficient.
                now = data["capturedAt"]
                last = max(updated, data.get("sampledAt", 0))
                if now < data["delivery"] and now - last >= data["config"]["monitor"]["sampleSeconds"]:
                    updated = now
                    try:
                        tick(path)
                        warning = ""
                        data = snapshot(path, root)
                    except Exception as e:
                        warning = str(e)
                data["warning"] = warning
                payload, mime = json.dumps(data, ensure_ascii=False).encode(), "application/json"
            else:
                return self.send_error(404)
            self.send_response(200)
            self.send_header("Content-Type", mime + "; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Security-Policy", "default-src 'none'; connect-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; frame-ancestors 'none'")
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(("127.0.0.1", port), View) as server:
        print(f"http://127.0.0.1:{server.server_port}/", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
