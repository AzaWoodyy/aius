"""Serves a 3 MB file for tests/model.m. Prints its port and SHA-256."""
import hashlib, http.server, re, time

DATA = bytes(i * 7 % 251 for i in range(3_000_000))


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    moves = 0

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == "/missing":
            self.send_error(404)
            return
        if self.path == "/moved":  # like huggingface.co: the file is on another address, which can die
            Handler.moves += 1
            self.send_response(302)
            self.send_header("Location", "/cut" if Handler.moves == 1 else "/good")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/cut" and Handler.moves and self.headers.get("Range"):
            self.close_connection = True
            return
        data = DATA[:-1] + b"x" if self.path == "/altered" else DATA
        start = re.match(r"bytes=(\d+)-", self.headers.get("Range", ""))
        at = int(start[1]) if start else 0
        self.send_response(206 if start else 200)
        self.send_header("ETag", '"1"')
        self.send_header("Last-Modified", "Tue, 29 Dec 2026 10:00:00 GMT")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(len(data) - at))
        if start:
            self.send_header("Content-Range", f"bytes {at}-{len(data) - 1}/{len(data)}")
        self.end_headers()
        try:
            if self.path == "/cut" and not start:
                self.wfile.write(data[:2_000_000])
                self.wfile.flush()
                time.sleep(0.3)
                self.close_connection = True
            elif self.path == "/stall":
                time.sleep(2)
            elif self.path == "/slow":
                for i in range(30):
                    self.wfile.write(data[i * 100_000 : (i + 1) * 100_000])
                    time.sleep(0.1)
            else:
                self.wfile.write(data[at:])
        except OSError:
            pass


http.server.ThreadingHTTPServer.handle_error = lambda *args: None  # a cancelled download
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, hashlib.sha256(DATA).hexdigest(), flush=True)
server.serve_forever()
