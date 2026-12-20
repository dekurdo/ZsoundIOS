"""Serves a generated m4a with HTTP Range support. The first large response is cut halfway to exercise the silent resume."""
import http.server, os, random, re, subprocess, tempfile, wave

tmp = tempfile.mkdtemp()
wav, m4a = os.path.join(tmp, "a.wav"), os.path.join(tmp, "a.m4a")
with wave.open(wav, "wb") as w:
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(44100)
    w.writeframes(random.Random(1).randbytes(44100 * 4 * 60))
subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", "-b", "128000", wav, m4a], check=True)
AUDIO = open(m4a, "rb").read()
cut = False


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        global cut
        if self.path != "/audio.m4a":
            self.send_response(204)
            self.end_headers()
            return
        m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", "bytes=0-"))
        start = int(m[1])
        end = int(m[2]) if m[2] else len(AUDIO) - 1
        body = AUDIO[start:end + 1]
        self.send_response(206)
        self.send_header("Content-Type", "audio/mp4")
        self.send_header("Content-Range", f"bytes {start}-{end}/{len(AUDIO)}")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if not cut and len(body) > 100_000:
            cut = True
            body = body[: len(body) // 2]
            self.close_connection = True
        self.wfile.write(body)


http.server.ThreadingHTTPServer(("127.0.0.1", 8765), Handler).serve_forever()
