"""Serial bridge for hall_test.html, so the page works in Safari (no Web Serial there).

Holds the board's USB serial port and serves the page:
  GET  /            hall_test.html
  GET  /bridge      {"port": ...}   (the page uses this to know it's behind the bridge)
  GET  /events      every serial line, as Server-Sent Events
  POST /send        body = one command line, written to the board

Run:  tools/hall_test/run.sh   (or: .venv/bin/python bridge.py [--port /dev/cu.usbserial-XXXX] [--http 8000])
"""
import argparse
import glob
import json
import queue
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import serial

HERE = Path(__file__).resolve().parent
subscribers = set()
sub_lock = threading.Lock()
ser = None
ser_lock = threading.Lock()


def broadcast(line):
    with sub_lock:
        for q in list(subscribers):
            try:
                q.put_nowait(line)
            except queue.Full:
                pass  # a slow page skips lines rather than blocking the reader


def reader():
    buf = b""
    while True:
        try:
            chunk = ser.read(4096)
        except serial.SerialException as e:
            broadcast(f"! serial error: {e}")
            time.sleep(1)
            continue
        if not chunk:
            continue
        buf += chunk
        *lines, buf = buf.split(b"\n")
        for raw in lines:
            line = raw.decode(errors="replace").rstrip("\r")
            if line:
                broadcast(line)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, body, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path in ("/", "/hall_test.html"):
            self._send(200, (HERE / "hall_test.html").read_bytes(), "text/html; charset=utf-8")
        elif self.path == "/bridge":
            self._send(200, json.dumps({"port": ser.port}).encode(), "application/json")
        elif self.path == "/events":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            q = queue.Queue(maxsize=5000)
            with sub_lock:
                subscribers.add(q)
            try:
                while True:
                    try:
                        lines = [q.get(timeout=5)]
                        while not q.empty() and len(lines) < 200:
                            lines.append(q.get_nowait())
                        out = "".join(f"data: {l}\n\n" for l in lines)
                    except queue.Empty:
                        out = ": keepalive\n\n"
                    self.wfile.write(out.encode())
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                with sub_lock:
                    subscribers.discard(q)
        else:
            self._send(404, b"not found", "text/plain")

    def do_POST(self):
        if self.path != "/send":
            self._send(404, b"not found", "text/plain")
            return
        n = int(self.headers.get("Content-Length", 0))
        cmd = self.rfile.read(n).decode(errors="replace").strip()
        if cmd:
            with ser_lock:
                ser.write((cmd + "\n").encode())
        self._send(200, b"ok", "text/plain")


def main():
    global ser
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", help="serial port (default: first /dev/cu.usbserial-*)")
    ap.add_argument("--http", type=int, default=8000)
    a = ap.parse_args()
    port = a.port or next(iter(sorted(glob.glob("/dev/cu.usbserial-*"))), None)
    if not port:
        raise SystemExit("No /dev/cu.usbserial-* found: is the board plugged in?")
    ser = serial.Serial()
    ser.port, ser.baudrate, ser.timeout = port, 115200, 0.1
    ser.dtr = ser.rts = False  # don't reset the board when opening (keeps it homed)
    try:
        ser.open()
    except serial.SerialException as e:
        raise SystemExit(f"Can't open {port}: {e}\n(Close the Arduino serial monitor or anything else using it.)")
    threading.Thread(target=reader, daemon=True).start()
    srv = ThreadingHTTPServer(("127.0.0.1", a.http), Handler)
    srv.daemon_threads = True
    print(f"Board on {port}.  Open http://localhost:{a.http}/  (Ctrl-C to quit)")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        ser.close()


if __name__ == "__main__":
    main()
