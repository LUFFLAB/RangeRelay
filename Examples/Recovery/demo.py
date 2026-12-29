"""Exercise RangeRelay over loopback, or serve a slow file for the iOS example."""

import argparse
import hashlib
import http.server
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parent
MIB = 1 << 20
BACKGROUND = [(0, 8), (8, 16), (16, 17)]
PARTIAL = {"stall": 2, "return": 2, "pause": 3}
SAVED = {"resume": (MIB, 2 * MIB), "relaunch": (8 * MIB, 16 * MIB)}
RETRIES = {
    "normal": [],
    "backlog": [],
    "stall": [(2, 5), (5, 8)],
    "return": [(i, i + 1) for i in range(2, 8)],
    "pause": [(i, i + 1) for i in range(3, 17)],
}
FIRST_ATTEMPT = {"pause": "hold", "resume": "cancel", "relaunch": "crash"}


class Server(http.server.ThreadingHTTPServer):
    def __init__(self, mode):
        slow = mode == "slow"
        super().__init__(("127.0.0.1", 8765 if slow else 0), Handler)
        self.mode = mode
        self.payload = os.urandom((32 if slow else 17) * MIB)
        self.etag = '"' + hashlib.sha256(self.payload).hexdigest() + '"'
        self.requests = []
        self.release = threading.Event()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        if self.server.mode == "slow":
            super().log_message(*args)

    def do_GET(self):
        try:
            self.send_range()
        except (BrokenPipeError, ConnectionResetError):
            # A cancelled task may close its socket before the response ends.
            pass

    def send_range(self):
        server = self.server
        if self.path != "/" + server.mode:
            return self.send_error(404)
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if not match:
            return self.send_error(400)
        start, last = map(int, match.groups())
        stop = last + 1
        if not 0 <= start < stop <= len(server.payload):
            return self.send_error(416)
        probe = (start, stop) == (0, 1)
        if not probe and self.headers.get("If-Match") != server.etag:
            return self.send_error(412)

        if server.mode != "slow":
            server.requests.append((start, stop))
        changed = server.mode == "changed" and not probe
        self.send_response(206)
        self.send_header("Content-Length", str(stop - start))
        self.send_header("Content-Range", f"bytes {start}-{last}/{len(server.payload)}")
        self.send_header("ETag", '"changed"' if changed else server.etag)
        self.end_headers()

        body = memoryview(server.payload)[start:stop]
        if server.mode == "slow" and not probe:
            block = 64 * 1024
            for offset in range(0, len(body), block):
                time.sleep(0.15)
                self.wfile.write(body[offset:offset + block])
        elif server.mode in PARTIAL and (start, stop) == (0, 8 * MIB):
            self.wfile.write(body[:PARTIAL[server.mode] * MIB])
            server.release.wait(timeout=40)
        elif server.mode == "pause" and not probe and not server.release.is_set():
            server.release.wait(timeout=40)
        elif server.mode in SAVED and not probe and (start, stop) != SAVED[server.mode]:
            # Only one non-leading range can reach disk before the first process exits.
            server.release.wait(timeout=40)
            self.wfile.write(body)
        else:
            self.wfile.write(body)


def check(binary, folder, mode):
    print(f"Running {mode}", flush=True)
    destination = folder / f"{mode}.bin"
    with Server(mode) as server:
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()

        def run(attempt):
            subprocess.run([binary, str(server.server_port), attempt, destination],
                           check=True, timeout=35)
            if attempt in ("hold", "cancel", "crash", "changed") and destination.exists():
                raise RuntimeError(f"{attempt} published an incomplete file")

        try:
            if mode in FIRST_ATTEMPT:
                run(FIRST_ATTEMPT[mode])
                server.release.set()
            run(mode)
        finally:
            server.release.set()
            server.shutdown()
            thread.join()

    requests = server.requests
    if mode in RETRIES:
        background = BACKGROUND
        if mode in FIRST_ATTEMPT:
            # The first process may exit before the system opens every background request.
            first = requests[1:requests.index((0, 1), 1)]
            background = [(a, b) for a, b in BACKGROUND if a == 0 or (a * MIB, b * MIB) in first]
        probes = [(0, 1)] * (2 if mode in FIRST_ATTEMPT else 1)
        expected = probes + [(a * MIB, b * MIB) for a, b in background + RETRIES[mode]]
        if sorted(requests) != sorted(expected):
            raise RuntimeError(f"Unexpected ranges in bytes: {requests}")
        ranges = " ".join(f"[{a // MIB},{b // MIB})" for a, b in requests if b > 1)
        print(f"  Requested MiB after probe: {ranges}")
    elif mode in SAVED:
        start, stop = SAVED[mode]
        overlaps = [(a, b) for a, b in requests if a < stop and b > start]
        if requests.count((0, 1)) != 2 or overlaps != [(start, stop)]:
            raise RuntimeError(f"Expected two probes and no refetch of {SAVED[mode]}: {requests}")
        print(f"  The second process skipped [{start // MIB},{stop // MIB}) MiB.")
    elif mode == "changed":
        if (0, 1) not in requests or len(requests) < 2:
            raise RuntimeError("The client never received a changed ETag.")
        print("  PASS. Rejected the changed ETag and left the destination absent.")
        return

    if destination.read_bytes() != server.payload:
        raise RuntimeError("Downloaded bytes differ from the server payload.")
    print("  PASS. All 17 MiB matched.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serve", action="store_true", help="serve /slow until interrupted")
    if parser.parse_args().serve:
        with Server("slow") as server:
            print("Serving http://127.0.0.1:8765/slow · Press Control-C to stop.", flush=True)
            try:
                server.serve_forever()
            except KeyboardInterrupt:
                pass
        return

    with tempfile.TemporaryDirectory() as directory:
        folder = Path(directory)
        build = ["swift", "build", "--package-path", ROOT, "--scratch-path", folder / "build"]
        subprocess.run(build, check=True)
        output = subprocess.check_output(build + ["--show-bin-path"], text=True).strip()
        for mode in (*RETRIES, *SAVED, "changed"):
            check(Path(output) / "Recovery", folder, mode)


if __name__ == "__main__":
    main()
