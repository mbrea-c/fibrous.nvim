"""Integrate overlapping ink spots from a physical print-head grid onto preview pixels."""
from functools import lru_cache
import math

import numpy as np
import bands
import native_ink


# A radial Gaussian drop separates into two one-dimensional profiles. Its
# integral gives each display pixel the ink inside its area, even on zoom-out.
DEFAULT_DPI = 240
RADIUS = 1.5
SIGMA = 0.37
POSITION = np.linspace(-RADIUS, RADIUS, 4097)
MASS = np.array([0.5 * (1 + math.erf(x / (math.sqrt(2) * SIGMA))) for x in POSITION])
MASS = (MASS - MASS[0]) / (MASS[-1] - MASS[0])
UNIT = 4096


def axis(start, count, pitch, source_start, source_count):
    left = (start + np.arange(count)) / pitch - 0.5
    right = left + 1 / pitch
    taps = math.ceil(2 * RADIUS + 1 / pitch)
    sites = np.floor(left - RADIUS).astype(np.int32)[:, None] + 1 + np.arange(taps, dtype=np.int32)
    mass = np.interp(right[:, None] - sites, POSITION, MASS) - np.interp(left[:, None] - sites, POSITION, MASS)
    weights = np.rint(mass * pitch * UNIT).astype(np.uint16)
    sites -= source_start
    weights[(sites < 0) | (sites >= source_count)] = 0
    return sites.clip(0, source_count - 1), weights


@lru_cache(4)
def horizontal(width, columns):
    return axis(0, width, width / columns, 0, columns)


def deposit(doses, x, y):
    if native_ink.library is not None and hasattr(native_ink.library, "deposit_dots"):
        return native_ink.deposit(doses, *x, *y)
    ix, wx = x
    iy, wy = y
    # Keep four fractional bits between passes, including values greater
    # than full coverage. Overlapping drops saturate only on the final pass.
    across = np.zeros((len(doses), len(ix), 3), dtype=np.uint32)
    for i in range(ix.shape[1]):
        across += doses[:, ix[:, i], :].astype(np.uint32) * wx[:, i, None]
    across = ((across + 128) >> 8).astype(np.uint16)
    total = np.zeros((len(iy), len(ix), 3), dtype=np.uint32)
    for i in range(iy.shape[1]):
        total += across[iy[:, i]].astype(np.uint32) * wy[:, i, None, None]
    return np.minimum((total + 32768) >> 16, 255).astype(np.uint8)


def printed_band(raster, page, width, y, height, dpi, cache):
    columns = max(1, round(page.width_pt * dpi / 72))
    pitch = width / columns
    rows = math.ceil(page.height_pt * columns / page.width_pt)
    first = max(0, math.floor(y / pitch - RADIUS))
    end = min(rows, math.ceil((y + height) / pitch + RADIUS))
    if cache.is_file():
        doses = bands.load(cache)
    elif end > first:
        # Cairo antialiases vectors into print-head addresses. Every channel
        # carries pigment (alpha minus premultiplied light), including images.
        raw = raster(columns, end - first, first)
        doses = np.empty((*raw.shape, 3), dtype=np.uint8)
        argb = raw.view(np.uint8).reshape(*raw.shape, 4)
        if np.little_endian:
            np.subtract(argb[..., 3:], argb[..., 2::-1], out=doses)
        else:
            np.subtract(argb[..., :1], argb[..., 1:], out=doses)
        bands.save(cache, doses)
    else:
        doses = np.zeros((1, 1, 3), dtype=np.uint8)
        bands.save(cache, doses)
    if end > first and doses.any():
        return deposit(doses, horizontal(width, columns), axis(y, height, pitch, first, end - first))
    return np.zeros((height, width, 3), dtype=np.uint8)
