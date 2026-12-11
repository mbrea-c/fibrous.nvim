"""Lossless uint8 intermediates shared by successive material repaints."""
from functools import lru_cache
import struct
import zlib

import numpy as np
from png import atomic_file

try:
    import zstandard
except ImportError:
    zstandard = None


@lru_cache(1)
def codecs():
    return zstandard.ZstdCompressor(level=1), zstandard.ZstdDecompressor()


header = struct.Struct("<cIIB")


def save(path, pixels):
    pixels = np.ascontiguousarray(pixels, dtype=np.uint8)
    h, w = pixels.shape[:2]
    channels = pixels.shape[2] if pixels.ndim == 3 else 0
    with atomic_file(path) as out:
        out.write(header.pack(b"Z" if zstandard else b"D", h, w, channels))
        out.write(codecs()[0].compress(pixels) if zstandard else zlib.compress(pixels, 1))


def load(path):
    with path.open("rb") as src:
        codec, h, w, channels = header.unpack(src.read(header.size))
        compressed = src.read()
    if codec == b"Z" and zstandard:
        data = codecs()[1].decompress(compressed, max_output_size=h * w * max(1, channels))
    elif codec == b"D":
        data = zlib.decompress(compressed)
    else:
        raise ValueError("Unsupported Paper band cache")
    return np.frombuffer(data, dtype=np.uint8).reshape((h, w, channels) if channels else (h, w))
