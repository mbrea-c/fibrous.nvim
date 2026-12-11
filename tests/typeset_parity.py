"""Font-independent checks for paper stock, fibre-guided ink, folds and coffee."""

import hashlib
from pathlib import Path
import sys
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "typeset"))
from paper import random_at, stock, fibre_layers, spread_pigment, stain, fold, noise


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
assert hashlib.sha256(base.tobytes()).hexdigest() == (
    "95d298b2c0405522f5a127af69c36bef39ae929fde51bc6d14ca5e6bff42eae6"
)
x, y = grid(3)
mask = np.zeros((72, 120, 3), dtype=np.uint8)
mask[14:53, 24:28] = mask[12:16, 21:43] = [255, 128, 0]
mask[27:29, 49:51] = [128, 64, 0]
# A single absorbent fibre crossing the stroke should carry ink along its
# length without filling nearby untouched paper or washing out the stroke.
path = np.zeros(mask.shape[:2], dtype=np.uint8)
path[30, 25:40] = 255
cover = spread_pigment(mask, x, y, 40, seed, path, 3)
assert cover[30, 33, 0] > 15 and not cover[31, 33].any()
assert not cover[30, 35].any(), "wick extends more than seven pixels at 3x"
assert np.all(cover[18:50, 25:27] == [255, 128, 0])
assert not cover[:, :, 2].any(), "wick added a pigment absent from the source"
path[30, 30:33] = 0
dry = spread_pigment(mask, x, y, 40, seed, path, 3)
assert not dry[30, 33].any()

# Ink still follows exactly the same fibres when the texture switch is off.
sheet = np.full((256, 256, 3), 225, dtype=np.uint8)
texture, paths = fibre_layers(sheet, sheet.shape[:2], 256, 0, 1, seed, True)
_, invisible = fibre_layers(None, sheet.shape[:2], 256, 0, 1, seed, True)
assert np.array_equal(paths, invisible)
surface = np.any(np.asarray(texture) != sheet, axis=2)
assert surface[paths > 0].mean() > 0.9
patches = surface.reshape(4, 64, 4, 64).mean(axis=(1, 3))
assert patches.max() > 1.5 * patches.min()

x, y = grid(1.5)
pulp = noise(x, y, 6.6, 6.2, 40, seed + 68)
grain = noise(x, y, 0.9, 1.2, 40, seed + 70)
_, _, _, arc_x, arc_y, radius, phase = random_at(seed + 39, np.arange(7))
phase *= 6.28
distance = np.array([-5, -2, 1, 5])
shadow_tail, shadow, lip, light_tail = fold(distance, 1, 0, 0)
assert shadow < shadow_tail < 0 < lip
assert abs(shadow_tail) > 3 * abs(light_tail)
assert np.all(fold(distance, 0, 0, 0) == 0)
assert fold(1, 0.35, 0, 0) < lip
density, _ = stain(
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
print("Stock and coffee match the specimen; fibre paths, ink cores and crease lighting verified")
