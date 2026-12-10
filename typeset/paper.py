"""Document-space material fields. Raster coordinates never depend on strip height."""

from functools import lru_cache
import hashlib
import json
import math
import numpy as np
from PIL import Image, ImageDraw
from png import save


def sample(seed, kind, slot, field):
    key = json.dumps(
        ["docshow-paper-v2", seed, kind, slot, field],
        ensure_ascii=False,
        separators=(",", ":"),
    ).encode()
    return int.from_bytes(hashlib.sha256(key).digest()[:4], "big") / 2**32


@lru_cache(128)
def ranked(seed, kind, group):
    return sorted(
        range(24 * group, 24 * (group + 1)),
        key=lambda i: (sample(seed, kind, i, "rank"), i),
    )


def random_at(seed, index):
    with np.errstate(over="ignore"):
        a = np.uint32(seed) + (index.astype(np.uint32) + np.uint32(1)) * np.uint32(
            0x6D2B79F5
        )
        v = (a ^ (a >> 15)) * (a | 1)
        v ^= v + (v ^ (v >> 7)) * (v | 61)
        return (v ^ (v >> 14)) / 4294967296.0


def noise(x, y, sx, sy, width, seed):
    xx, yy = x / sx, y / sy
    ix, iy = np.floor(xx), np.floor(yy)
    dx, dy = xx - ix, yy - iy
    dx, dy = dx * dx * (3 - 2 * dx), dy * dy * (3 - 2 * dy)
    stride = math.ceil(width / sx) + 3
    index = iy.astype(np.int64) * stride + ix.astype(np.int64)

    def grid(k):
        return (2 * random_at(seed, k) - 1).astype(np.float32).astype(x.dtype)

    a, b = grid(index), grid(index + stride)
    first = a + (grid(index + 1) - a) * dx
    last = b + (grid(index + stride + 1) - b) * dx
    return first + (last - first) * dy


def stock(x, y, width, seed, pixel_index):
    pulp = noise(x, y, 5.8, 4.5, width, seed + 3)
    relief = noise(x, y, 0.85, 1.24, width, seed + 5) - noise(
        x + 0.58, y + 0.58, 0.85, 1.24, width, seed + 5
    )
    jitter = random_at(seed + 7, pixel_index)
    value = (
        11 * noise(x, y, 35, 45, width, seed + 1)
        + 9 * pulp
        + 15 * relief
        + 4 * (jitter - 0.5)
    )
    return np.stack(
        (239 + value, 230 + value + 1.3 * pulp, 207 + value + 2.8 * pulp), axis=-1
    )


def stain(u, v, radius, phase, pulp, grain):
    theta = np.arctan2(v, u)
    r = radius * (
        1
        + 0.029 * np.sin(theta * 3 + phase)
        + 0.017 * np.sin(theta * 7)
        + 0.012 * np.cos(theta * 11 - phase)
    )
    d = np.hypot(u, v) - r - 1.1 * pulp - 0.23 * grain
    broken = np.clip(
        0.5
        + 0.68 * np.sin(theta * 2 + phase)
        + 0.40 * np.cos(theta * 5 + 0.5)
        + 0.23 * pulp,
        0.035,
        1,
    )
    band = 2.1 + 0.8 * np.sin(theta * 4 + phase)
    tide = np.exp(-((d / band) ** 2)) * (0.72 + 0.25 * grain) + 0.45 * np.exp(
        -(((d + band * 0.9) / (0.75 + 0.34 * pulp)) ** 2)
    )
    wet = 0.105 * np.clip(-d / 5, 0, 1) * (0.76 + 0.45 * pulp)
    density = (
        broken * tide + wet + 0.14 * broken * np.exp(-(((d + band * 2.5) / 1.2) ** 2))
    )
    return np.clip(132 * density, 0, 135)


def fold(d, taper, pulp, grain):
    ridge = (
        0.78 * np.exp(-(((d - 1.15) / 1.12) ** 2))
        + 0.21 * np.exp(-(((d - 4.1) / 4.8) ** 2))
        - 0.99 * np.exp(-(((d + 1.1) / 1.26) ** 2))
        - 0.32 * np.exp(-(((d + 3.5) / 5.6) ** 2))
    )
    return ridge * (0.68 + 0.23 * taper + 0.12 * pulp) * (0.94 + 0.14 * grain)


def ink(coverage, x, y, width, material):
    f = noise(x, y, 0.7, 0.87, width, material + 21)
    g = noise(x, y, 2.4, 1.1, width, material + 27)
    axis = np.floor((g + 1) * 3.5 + 0.5).astype(int) % 4
    spread = np.zeros_like(coverage)
    touched = coverage > 0
    for i, (dx, dy) in enumerate(
        ((1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0), (-1, -1), (0, -1), (1, -1))
    ):
        wick = np.where(axis == i % 4, 0.64, 0.25) * (0.72 + 0.62 * f)
        for step, weight in ((1, 0.84 + 0.13 * f), (2, wick), (3, wick * 0.32)):
            displaced = np.roll(coverage, (-step * dy, -step * dx), axis=(0, 1))
            if dx > 0:
                displaced[:, -step:] = 0
            if dx < 0:
                displaced[:, :step] = 0
            if dy > 0:
                displaced[-step:] = 0
            if dy < 0:
                displaced[:step] = 0
            if step == 2:
                touched |= displaced > 0
            spread = np.maximum(spread, displaced * weight)
    cover = np.maximum(
        coverage * (0.97 - 0.05 * np.maximum(0, f)),
        spread * (0.88 + 0.1 * g + 0.10 * f),
    )
    tint = (
        np.array([48, 40, 32]) + (9 * g + 5 * f + 23 * np.maximum(0, g * f))[..., None]
    )
    return np.minimum(1, cover) * touched, tint * touched[..., None]


def blend(rgb, colour, alpha):
    rgb += (np.asarray(colour, dtype=np.float32) - rgb) * np.asarray(alpha)[..., None]


def fibres(rgb, width, y0, scale, seed, strength):
    # Fixed logical tiles keep fibre origins stable, including strokes crossing a crop.
    image = Image.fromarray(rgb.clip(0, 255).astype("uint8"))
    draw = ImageDraw.Draw(image, "RGBA")
    for ty in range(
        math.floor((y0 / scale - 13) / 32),
        math.ceil(((y0 + len(rgb)) / scale + 13) / 32),
    ):
        for tx in range(-1, math.ceil(width / 32) + 1):
            n = np.arange(74 * 8).reshape(74, 8) + ((ty * 131071 + tx) * 74 * 8)
            for x, y, a, length, long, bend, radius, alpha in random_at(
                seed, n
            ).tolist():
                x, y = (tx + x) * 32 * scale, (ty + y) * 32 * scale - y0
                length = (
                    2.5 + 9 * length if long < 0.075 else 0.65 + length * 3.2
                ) * scale
                dx, dy = length * math.cos(a * math.pi), length * math.sin(a * math.pi)
                pts = [
                    (x, y),
                    (
                        x + 0.49 * dx - 0.22 * (bend - 0.5) * dy,
                        y + 0.49 * dy + 0.22 * (bend - 0.5) * dx,
                    ),
                    (x + dx, y + dy),
                ]
                opacity = int(255 * (0.09 + 0.16 * alpha) * strength)
                pen = max(1, round(scale * (0.16 + 0.47 * radius)))
                draw.line(
                    [(px + 0.35 * scale, py + 0.42 * scale) for px, py in pts],
                    fill=(99, 80, 51, opacity),
                    width=pen,
                )
                draw.line(pts, fill=(255, 254, 234, round(1.25 * opacity)), width=pen)
    return np.asarray(image).astype(np.float32)


def wear(rgb, x, y, width, height, seed, effects, page, dynamic, material):
    pulp = grain = None
    span = 1024 if dynamic else height
    for kind in ("coffee", "crease"):
        effect = effects[kind]
        if not effect["on"] or not effect["amount"]:
            continue
        # Include slots whose mark reaches into this strip from either side.
        extent = width * 0.4 + 16
        slots = (
            range(
                max(0, math.floor((y.min() - extent) / span)),
                math.floor((y.max() + extent) / span) + 1,
            )
            if dynamic
            else (page,)
        )
        for i in slots:
            if i not in ranked(seed, kind, i // 24)[: effect["count"]]:
                continue
            if pulp is None:
                pulp = noise(x, y, 6.6, 6.2, width, material + 68)
                grain = noise(x, y, 0.9, 1.2, width, material + 70)
            cx, cy, angle, size = [
                sample(seed, kind, i, f) for f in ("x", "y", "angle", "size")
            ]
            px, py = x - cx * width, y - (cy + (i if dynamic else 0)) * span
            a = angle * math.pi * (2 if kind == "coffee" else 1)
            u, v = px * math.cos(a) + py * math.sin(a), py * math.cos(
                a
            ) - px * math.sin(a)
            strength = effect["amount"] / 100
            if kind == "coffee":
                density = stain(
                    u, 1.2 * v, width * (0.18 + 0.08 * size), a, pulp, grain
                )
                blend(rgb, [145, 94, 48], strength * density / 255)
            else:
                half = (0.20 + 0.35 * size) * min(width, span) / 2
                taper = np.clip((half - np.abs(u)) / max(1, half * 0.18), 0, 1)
                d = v - 1.55 * np.sin(u * 0.05 + a) - 0.72 * pulp
                ridge = fold(d, taper, pulp, grain) * taper * strength
                blend(rgb, [255, 253, 238], np.clip(ridge * 236 / 255, 0, 1))
                blend(rgb, [87, 73, 54], np.clip(-ridge * 115 / 255, 0, 1))


def paint_paper(black, white, y0, halo, config, page, scale, height, directory):
    h, w = black.shape
    x = np.arange(w, dtype=np.float32)[None, :] / scale
    y = (np.arange(h, dtype=np.float32)[:, None] + y0) / scale
    width, seed, fx = w / scale, config["seed"], config["effects"]
    material = int.from_bytes(hashlib.sha256(seed.encode()).digest()[:4], "big")
    material = (material + (0 if config["dynamic"] else 1993 * page)) % (2**32 - 100)
    rgb = np.empty((h, w, 3), np.float32)
    rgb[:] = [242, 235, 220]
    strength = fx["grain"]["amount"] / 100 if fx["grain"]["on"] else 0
    if strength:
        cache = directory / f"stock-{page}-{y0+halo}.png"
        if cache.exists():
            with Image.open(cache) as im:
                textured = np.array(im)
        else:
            indices = np.arange(w) + np.arange(y0, y0 + h)[:, None] * w
            textured = fibres(
                stock(x, y, width, material, indices), width, y0, scale, material + 7, 1
            )
            save(Image.fromarray(textured.astype("uint8")), cache)
        blend(rgb, textured, strength)
    wear(rgb, x, y, width, height, seed, fx, page, config["dynamic"], material)
    alpha = (black >> 24) / 255
    # Cairo returns premultiplied RGB. The two passes differ only in glyph colour.
    coverage = ((white & 255).astype(np.float32) - (black & 255)) / 255
    coverage = coverage.astype(np.float32)
    # A black glyph contributes zero RGB. Recover its backdrop and mix the
    # sharp and wicked inks in premultiplied space before compositing once.
    stock_rgb = rgb.copy()
    rgb *= 1 - alpha[..., None]
    for channel, shift in enumerate((16, 8, 0)):
        rgb[:, :, channel] += (black >> shift) & 255
    sharp = np.array([48, 41, 33])
    strength = fx["bleed"]["amount"] / 100 if fx["bleed"]["on"] else 0
    if strength:
        cache = directory / f"ink-{page}-{y0+halo}.png"
        if cache.exists():
            with Image.open(cache) as im:
                mix = np.array(im)
        else:
            cover, tint = ink(coverage, x, y, width, material)
            mix = np.empty((*cover.shape, 4), dtype="uint8")
            mix[:, :, :3] = np.rint(tint).clip(0, 255)
            mix[:, :, 3] = np.rint(255 * cover).clip(0, 255)
            save(Image.fromarray(mix), cache)
        cover, tint = mix[:, :, 3].astype(np.float32) / 255, mix[:, :, :3]
        # Opaque artwork occludes ink from its surroundings.
        cover = coverage + (cover - coverage) * np.where(
            cover > coverage, 1 - alpha + coverage, 1
        )
        backdrop = np.divide(
            rgb, (1 - coverage[..., None]), out=stock_rgb, where=coverage[..., None] < 1
        )
        rgb += (1 - strength) * coverage[..., None] * sharp + strength * cover[
            ..., None
        ] * tint
        rgb += strength * (coverage - cover)[..., None] * backdrop
    else:
        rgb += coverage[..., None] * sharp
    return Image.fromarray(np.rint(rgb[halo:-halo]).clip(0, 255).astype("uint8"))
