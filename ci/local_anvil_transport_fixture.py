#!/usr/bin/env python3
"""Serve a WebSocket upgrade redirect and record any contact with its destination."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread


class Destination(BaseHTTPRequestHandler):
    def reject(self):
        print("destination contacted", flush=True)
        self.send_error(403)

    do_GET = do_POST = do_CONNECT = reject


class Redirect(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def redirect(self):
        print(f"redirect sent (upgrade={self.headers.get('Upgrade')})", flush=True)
        self.send_response(307)
        self.send_header("Location", f"ws://127.0.0.1:{destination.server_port}")
        self.send_header("Content-Length", "0")
        self.end_headers()

    do_GET = do_POST = redirect


if __name__ == "__main__":
    with (
        ThreadingHTTPServer(("127.0.0.1", 0), Destination) as destination,
        ThreadingHTTPServer(("127.0.0.1", 0), Redirect) as redirector,
    ):
        Thread(target=destination.serve_forever, daemon=True).start()
        print(f"ports {redirector.server_port} {destination.server_port}", flush=True)
        redirector.serve_forever()
