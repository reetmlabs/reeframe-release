#!/usr/bin/env python3
"""Serves the web app's static build for setup W of the local stack.

Traefik terminates TLS for https://app.localhost and forwards here. Files
come from --root (the SvelteKit static build). /config.json comes from
--config instead, so the stack never writes into the web app's checkout.
A path that is not a file falls back to the build's SPA page (200.html or
index.html), so client side routes load. Without a build, every page is a
placeholder that says where the build is expected.

Usage: static_server.py --listen 127.0.0.1:8446 --root ../ReeframeWeb/build \
         --config run/web/config.json
"""

import argparse
import html
import mimetypes
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlsplit

FALLBACKS = ("200.html", "index.html")

PLACEHOLDER = """<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>Reeframe web app (not built)</title></head>
<body>
<h1>Reeframe web app</h1>
<p>There is no build in <code>{root}</code> yet. Build the web app
(<code>npm run build</code> in reeframe-web) or set REEFRAME_WEB_DIR, then
reload. The local stack serves the files from there.</p>
<p><a href="/config.json">/config.json</a> is served already.</p>
</body>
</html>
"""


def host_port(value):
    host, _, port = value.rpartition(":")
    return host, int(port)


class Handler(BaseHTTPRequestHandler):
    server_version = "reeframe-stack-static"
    root = ""
    config = ""

    def log_message(self, fmt, *args):
        sys.stdout.write("%s %s\n" % (self.address_string(), fmt % args))
        sys.stdout.flush()

    def do_HEAD(self):
        self.respond(head=True)

    def do_GET(self):
        self.respond(head=False)

    def send_bytes(self, status, body, content_type, head):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if not head:
            self.wfile.write(body)

    def send_file(self, path, head):
        with open(path, "rb") as f:
            body = f.read()
        content_type = mimetypes.guess_type(path)[0] or "application/octet-stream"
        if content_type.startswith("text/") or content_type in ("application/javascript", "application/json"):
            content_type += "; charset=utf-8"
        self.send_bytes(200, body, content_type, head)

    def resolve(self, url_path):
        """Maps a URL path to a file under root, or None. Never leaves root."""
        root = os.path.realpath(self.root)
        candidate = os.path.realpath(os.path.join(root, url_path.lstrip("/")))
        if candidate != root and not candidate.startswith(root + os.sep):
            return None
        if os.path.isdir(candidate):
            candidate = os.path.join(candidate, "index.html")
        elif not os.path.isfile(candidate) and os.path.isfile(candidate + ".html"):
            candidate += ".html"
        return candidate if os.path.isfile(candidate) else None

    def respond(self, head):
        path = unquote(urlsplit(self.path).path)
        if path == "/config.json":
            self.send_file(self.config, head)
            return
        if not os.path.isdir(self.root):
            body = PLACEHOLDER.format(root=html.escape(self.root)).encode()
            self.send_bytes(200, body, "text/html; charset=utf-8", head)
            return
        found = self.resolve(path)
        if found is None and not os.path.splitext(path)[1]:
            found = next((p for p in (self.resolve(f) for f in FALLBACKS) if p), None)
        if found is None:
            self.send_bytes(404, b"not found\n", "text/plain; charset=utf-8", head)
            return
        self.send_file(found, head)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--listen", required=True, type=host_port)
    parser.add_argument("--root", required=True)
    parser.add_argument("--config", required=True)
    args = parser.parse_args()
    Handler.root = os.path.abspath(args.root)
    Handler.config = os.path.abspath(args.config)
    server = ThreadingHTTPServer(args.listen, Handler)
    print("listening on %s:%d, serving %s" % (*args.listen, Handler.root), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
