#!/usr/bin/env python3
"""A stand-in STT server for the Linux smoke: the same multipart POST the
macOS app's Voice.swift sends (`audio.wav` + `model` + optional `language`),
validated and logged, answered with {"text": "open the pod bay doors"}.

    python3 stt_stub.py --port 8799 --log /tmp/stt-stub.log
"""

import argparse
import io
import json
import math
import struct
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TEXT = "open the pod bay doors"


def log(path, line):
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(line + "\n")


def parse_multipart(body, boundary):
    """name -> raw content bytes (the part's trailing CRLF removed)."""
    parts = {}
    delimiter = b"--" + boundary.encode()
    for piece in body.split(delimiter)[1:]:
        if piece.startswith(b"--"):
            break
        if piece.startswith(b"\r\n"):
            piece = piece[2:]
        head, separator, content = piece.partition(b"\r\n\r\n")
        if not separator:
            continue
        name = None
        for line in head.split(b"\r\n"):
            if b'name="' in line:
                name = line.split(b'name="', 1)[1].split(b'"', 1)[0].decode()
        if content.endswith(b"\r\n"):
            content = content[:-2]
        if name:
            parts[name] = content
    return parts


class Handler(BaseHTTPRequestHandler):
    log_path = "/tmp/stt-stub.log"

    def log_message(self, *args):
        pass

    def reply(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        content_type = self.headers.get("Content-Type", "")
        if "multipart/form-data" not in content_type or "boundary=" not in content_type:
            log(self.log_path, "error: not multipart/form-data")
            self.reply(400, {"error": "not multipart"})
            return
        boundary = content_type.split("boundary=", 1)[1].split(";", 1)[0].strip()
        parts = parse_multipart(body, boundary)
        if "file" not in parts:
            log(self.log_path, "error: no file field")
            self.reply(400, {"error": "no file field"})
            return
        try:
            with wave.open(io.BytesIO(parts["file"])) as handle:
                channels = handle.getnchannels()
                width = handle.getsampwidth()
                rate = handle.getframerate()
                raw = handle.readframes(handle.getnframes())
            samples = struct.unpack("<%dh" % (len(raw) // 2), raw)
            level = math.sqrt(sum(s * s for s in samples) / max(1, len(samples))) / 32768.0
        except Exception as error:  # noqa: BLE001 - a bad upload is a 400
            log(self.log_path, f"error: unreadable wav ({error})")
            self.reply(400, {"error": "unreadable wav"})
            return
        log(
            self.log_path,
            f"wav: {rate} Hz {channels}ch {width * 8}-bit {len(samples)} samples rms {level:.4f}",
        )
        if (rate, channels, width) != (16000, 1, 2) or not samples:
            log(self.log_path, f"error: bad wav format ({rate} Hz {channels}ch {width * 8}-bit)")
            self.reply(400, {"error": "bad wav format"})
            return
        model = parts.get("model", b"").decode() or "-"
        language = parts.get("language", b"").decode() or "-"
        log(self.log_path, f"request: {self.path} model={model} language={language}")
        self.reply(200, {"text": TEXT})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8799)
    parser.add_argument("--log", default="/tmp/stt-stub.log")
    args = parser.parse_args()
    Handler.log_path = args.log
    with open(args.log, "w", encoding="utf-8") as handle:
        handle.write("ready\n")
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(f"stt stub on http://127.0.0.1:{args.port}/v1/audio/transcriptions", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
