"""Render local, remote and unavailable Markdown images through Pandoc and Typst."""
import base64
import io
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

from PIL import Image

assets = Path(__file__).resolve().parents[1] / "typeset"
png = io.BytesIO()
Image.new("RGB", (60, 24), "#ed145b").save(png, format="PNG")
requests = []


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
        if self.path.startswith("/offline"):
            self.send_error(404)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(png.getvalue() if self.path == "/240x96/png?text=A+B" else b"not an image")

    def log_message(self, *args):
        pass


with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    root = Path(tmp)
    (root / "local image.png").write_bytes(png.getvalue())
    url = f"http://127.0.0.1:{server.server_port}"
    # A changing server port used to make cache hits depend on luck when
    # the other assets happened to hash to the same slot as the real image.
    def prefix(path):
        return hashlib.sha1((url + path).encode()).hexdigest()[0]
    bucket = prefix("/240x96/png?text=A+B")
    def collision(path):
        return next(candidate for i in range(1000) if prefix(candidate := f"/{path}?{i}") == bucket)
    markdown = (f"![remote]({url}/240x96/png?text=A+B){{width=60px}}\n\n"
                f"![offline]({url}{collision('offline')}) and ![bad response]({url}{collision('invalid')})\n\n"
                "![missing][m] and ![local](local%20image.png)\n\n[m]: ./missing.png\n\nAfter the images.\n")
    pandoc = ["pandoc", "-f", "commonmark_x+sourcepos", "-t", "typst",
              "--lua-filter", str(assets / "positions.lua"), "--template", str(assets / "preview.typ")]

    def convert(text, fetch):
        return subprocess.check_output(pandoc, cwd=tmp, input=text, text=True,
            env={**os.environ, "FIBROUS_TYPESET_IMAGE_CACHE": str(root / "cache") if fetch else ""})

    def compile_page(source):
        subprocess.run(["typst", "compile", "--root", tmp, "-", "page.png"], cwd=tmp, check=True,
            input='#set page(width: 180pt, height: auto, margin: 2pt)\n' + source, text=True)
        with Image.open(root / "page.png") as page:
            return any(color == (237, 20, 91) for _, color in page.convert("RGB").getcolors(page.width * page.height))

    try:
        source = convert(markdown, True)
        assert compile_page(source)
        assert all(label in source for label in ("offline", "bad response", "missing", "After the images"))
        remote_only = convert(f"![graphic]({url}/240x96/png?text=A+B)", True)
        assert compile_page(remote_only), "remote image lost its pixels"
        assert requests.count("/240x96/png?text=A+B") == 1, requests
        inline = "data:image/png;base64," + base64.b64encode(png.getvalue()).decode()
        assert compile_page(convert(f"![inline]({inline})", False))
        assert not compile_page(convert("![missing](../absent.png)", False))
        before = requests.copy()
        passive = convert(f"![graphic]({url}/never-requested)", False)
        assert "graphic" in passive and not compile_page(passive) and requests == before
    finally:
        server.shutdown()
