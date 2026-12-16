"""Serves the bench page on 127.0.0.1 and saves the result it posts to the file named on the command line."""
import http.server
import sys
from pathlib import Path

PORT, OUT = int(sys.argv[1]), Path(sys.argv[2])
ROOT = Path(__file__).resolve().parent


class Bench(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def end_headers(self):
        self.send_header("cache-control", "no-store")
        super().end_headers()

    def do_POST(self):
        if self.path != "/result":
            self.send_error(404)
            return
        OUT.write_bytes(self.rfile.read(int(self.headers.get("content-length", 0))))
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Bench).serve_forever()
