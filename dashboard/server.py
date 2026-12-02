#!/usr/bin/env python3

import os
import json
import time
import threading
from http.server import HTTPServer, SimpleHTTPRequestHandler

from monitor import collect

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
WWW_DIR = os.path.join(BASE_DIR, "www")
CONFIG_FILE = os.path.join(BASE_DIR, "config.json")

with open(CONFIG_FILE, "r") as f:
    CONFIG = json.load(f)

PORT = CONFIG.get("port", 80)

DATA = {}
DATA_LOCK = threading.Lock()


def monitor_worker():
    global DATA

    while True:
        try:
            result = collect()

            with DATA_LOCK:
                DATA = result

        except Exception as e:
            print("Monitor error:", e, flush=True)

        time.sleep(1)


class Handler(SimpleHTTPRequestHandler):

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=WWW_DIR, **kwargs)

    def do_GET(self):

        if self.path == "/api/status":
            with DATA_LOCK:
                result = dict(DATA)

            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()

            self.wfile.write(
                json.dumps(result, ensure_ascii=False).encode("utf-8")
            )
            return

        if self.path == "/api/apps":
            result = CONFIG.get("apps", [])

            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.end_headers()

            self.wfile.write(
                json.dumps(result, ensure_ascii=False).encode("utf-8")
            )
            return

        if self.path == "/":
            self.path = "/index.html"

        return super().do_GET()

    def log_message(self, fmt, *args):
        print("[Dashboard]", fmt % args, flush=True)


def main():

    threading.Thread(
        target=monitor_worker,
        daemon=True
    ).start()

    server = HTTPServer(("0.0.0.0", PORT), Handler)

    print(f"OneCloud Dashboard started: http://0.0.0.0:{PORT}", flush=True)

    server.serve_forever()


if __name__ == "__main__":
    main()
