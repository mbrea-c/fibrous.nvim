"""Raw RGBA checks from the approved browser specimen, independent of local fonts."""

import hashlib
from pathlib import Path
import sys
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "typeset"))
from paper import random_at, stock, ink, stain, fold, noise


def grid(scale):
    return (
        np.arange(40 * scale)[None, :] / scale,
        np.arange(24 * scale)[:, None] / scale,
    )


def check(colour, alpha, digest):
    rgba = np.empty((*alpha.shape, 4), dtype=np.uint8)
    rgba[:, :, :3] = np.rint(colour).clip(0, 255)
    rgba[:, :, 3] = np.rint(alpha).clip(0, 255)
    actual = hashlib.sha256(rgba.tobytes()).hexdigest()
    assert actual == digest, (actual, digest)


seed = 36927
assert list(random_at(seed, np.arange(4)) * 2**32) == [
    1762191813,
    1322720388,
    2384005287,
    114910929,
]
x, y = grid(2)
base = stock(x, y, 40, seed, np.arange(80 * 48).reshape(48, 80))
check(
    base,
    np.full((48, 80), 255),
    "96d86205e17bdd32b054dfdfd31a00404f5ef1a49e7c0b859a614478e45da525",
)
x, y = grid(3)
mask = np.zeros((72, 120))
mask[14:53, 24:28] = mask[12:16, 21:43] = 1
mask[27:29, 49:51] = 128 / 255
cover, tint = ink(mask, x, y, 40, seed)
check(
    tint,
    255 * cover,
    "2728c2a9e08ec0bc47faafe61ae83b703e2c4acafc1973175463221f65fd902f",
)

x, y = grid(1.5)
pulp = noise(x, y, 6.6, 6.2, 40, seed + 68)
grain = noise(x, y, 0.9, 1.2, 40, seed + 70)
right, corner, slope, arc_x, arc_y, radius, phase = random_at(seed + 39, np.arange(7))
corner, slope = 40 * (0.21 + 0.13 * corner), 0.56 + 0.34 * slope
edge_x = 40 - x if right > 0.25 else x
phase *= 6.28
edge_y = slope * (corner - edge_x) + 1.55 * np.sin(edge_x * 0.05 + phase) + 0.72 * pulp
d = (y - edge_y) / np.sqrt(1 + slope * slope)
strength = fold(d, np.maximum(0, 1 - edge_x / (corner + 12)), pulp, grain)
high = strength > 0
check(
    np.where(high[:, :, None], [255, 253, 238], [87, 73, 54]),
    np.abs(strength) * np.where(high, 236, 115),
    "8b53a7acc06b7315d49879bb0a4893282f2099e1604f9fd637b16d460470e467",
)
density = stain(
    x - 40 * (0.95 + 0.13 * arc_x),
    1.2 * (y - 24 * (0.85 + 0.19 * arc_y)),
    40 * (0.18 + 0.08 * radius),
    phase,
    pulp,
    grain,
)
check(
    [145, 94, 48],
    density,
    "ea3d74190b99e4b7b3bdb1e56623a914fe611d7d04351cefd50dc9490082882e",
)
print("Stock, ink, crease and coffee RGBA match the approved specimen")
