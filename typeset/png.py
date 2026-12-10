"""Lossless encoding for Paper's RGB/RGBA rasters and atomic band caches."""

import atexit
import ctypes as C
import ctypes.util
from contextlib import contextmanager
from functools import lru_cache
import os
import struct
import zlib

import numpy as np


@contextmanager
def atomic_file(path):
    # Adjacent strip batches may need the same canonical band at their join.
    tmp = path.with_name(f".{path.name}.{os.getpid()}")
    try:
        with tmp.open("wb") as stream:
            yield stream
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)


@lru_cache(1)
def encoder():
    path = os.getenv("FIBROUS_DEFLATE") or ctypes.util.find_library("deflate")
    if not path:
        return None
    try:
        lib = C.CDLL(path)
    except OSError:
        return None
    ptr, size = C.c_void_p, C.c_size_t
    lib.libdeflate_alloc_compressor.argtypes = [C.c_int]
    lib.libdeflate_alloc_compressor.restype = ptr
    lib.libdeflate_free_compressor.argtypes = [ptr]
    lib.libdeflate_free_compressor.restype = None
    bound = lib.libdeflate_zlib_compress_bound
    bound.argtypes, bound.restype = [ptr, size], size
    compress = lib.libdeflate_zlib_compress
    compress.argtypes, compress.restype = [ptr, ptr, size, ptr, size], size
    handle = lib.libdeflate_alloc_compressor(1)
    if not handle:
        return None
    atexit.register(lib.libdeflate_free_compressor, handle)
    return handle, bound, compress


def chunk(stream, kind, data):
    stream.write(struct.pack(">I", len(data)))
    stream.write(kind)
    stream.write(data)
    stream.write(struct.pack(">I", zlib.crc32(data, zlib.crc32(kind))))


def save(image, path):
    codec = encoder()
    with atomic_file(path) as stream:
        if codec is None:
            image.save(stream, format="PNG", compress_level=1)
            return
        pixels = np.asarray(image)
        height, width, channels = pixels.shape
        raw = np.empty((height, 1 + width * channels), dtype=np.uint8)
        raw[:, 0] = 1  # PNG Sub predicts each channel from its left neighbour.
        row = raw[:, 1:].reshape(pixels.shape)
        row[:, 0] = pixels[:, 0]
        np.subtract(pixels[:, 1:], pixels[:, :-1], out=row[:, 1:])
        handle, bound, compress = codec
        capacity = bound(handle, raw.nbytes)
        data = C.create_string_buffer(capacity)
        used = compress(handle, raw.ctypes.data, raw.nbytes, data, capacity)
        if not used:
            raise RuntimeError("Could not compress Paper raster")
        stream.write(b"\x89PNG\r\n\x1a\n")
        header = struct.pack(">IIBBBBB", width, height, 8, {3: 2, 4: 6}[channels], 0, 0, 0)
        chunk(stream, b"IHDR", header)
        chunk(stream, b"IDAT", memoryview(data).cast("B")[:used])
        chunk(stream, b"IEND", b"")
