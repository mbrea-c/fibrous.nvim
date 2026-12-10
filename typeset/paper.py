"""Document-space material fields. Raster coordinates never depend on strip height."""

from functools import lru_cache
import hashlib
import json
import math
import numpy as np
from PIL import Image, ImageDraw
from png import save
import native_ink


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
    # Sample each lattice vertex once. A supersampled page has many pixels
    # in every cell, especially in the broad pulp and density fields.
    ix = ix.astype(np.int64).ravel()
    iy = iy.astype(np.int64).ravel()
    cols = np.arange(ix[0], ix[-1] + 2)
    rows = np.arange(iy[0], iy[-1] + 2)[:, None]
    vertices = (2 * random_at(seed, rows * stride + cols) - 1).astype(np.float32).astype(x.dtype, copy=False)
    col, row = ix - ix[0], iy - iy[0]
    left = vertices[:, col]
    across = left + (vertices[:, col + 1] - left) * dx
    top = across[row]
    return top + (across[row + 1] - top) * dy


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


def fold(d, pressure, pulp, grain):
    # Positive d faces the light. The compressed lip catches a narrow
    # highlight; the lifted stock casts a wider shadow on the far side.
    depth = pressure * np.clip(0.88 + 0.09 * pulp + 0.07 * grain, 0.65, 1.1)
    width = 0.65 + 0.55 * pressure
    lit = 0.80 * np.exp(-((d - width) / width) ** 2)
    shadow = 0.60 * np.exp(-((d + 2.0 * width) / (2.15 * width)) ** 2)
    shadow += 0.18 * np.exp(-((d + 4.8 * width) / (4.1 * width)) ** 2)
    return depth * (lit - shadow)


def ink(coverage, x, y, width, material, fibres, scale):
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
    # Ink enters a fibre only where it touches the glyph or another wet
    # segment. Never carry it across a gap, even between parallel fibres.
    cover = np.maximum(coverage, np.minimum(1, cover) * touched)
    if fibres.any():
        absorbency = fibres.astype(np.float32) / 255
        wet = coverage.copy()
        decay = math.exp(-0.57 / scale)
        for _ in range(max(1, round(2.4 * scale))):
            across = wet.copy()
            np.maximum(across[:, 1:], wet[:, :-1], out=across[:, 1:])
            np.maximum(across[:, :-1], wet[:, 1:], out=across[:, :-1])
            neighbours = across.copy()
            np.maximum(neighbours[1:], across[:-1], out=neighbours[1:])
            np.maximum(neighbours[:-1], across[1:], out=neighbours[:-1])
            wet = np.maximum(wet, np.minimum(neighbours, absorbency) * decay)
        cover = np.maximum(cover, wet)
    # Keep saturated interiors dark; variation is strongest at the edges.
    tint += (np.array([48, 41, 33]) - tint) * coverage[..., None] ** 2
    return cover, tint * (cover > 0)[..., None]


def blend(rgb, colour, alpha):
    rgb += (np.asarray(colour, dtype=np.float32) - rgb) * np.asarray(alpha)[..., None]


def fibre_layers(base, shape, width, y0, scale, seed, need_paths):
    """Draw the visible fibres and their absorbent paths from the same strokes."""
    h, w = shape
    image = Image.fromarray(base.clip(0, 255).astype("uint8")) if base is not None else None
    surface = ImageDraw.Draw(image, "RGBA") if image is not None else None
    mask = Image.new("L", (w, h)) if need_paths else None
    paths = ImageDraw.Draw(mask) if mask is not None else None
    ty = np.arange(math.floor((y0 / scale - 13) / 32), math.ceil(((y0 + h) / scale + 13) / 32))
    tx = np.arange(-1, math.ceil(width / 32) + 1)
    # A slow-changing pulp density sets the number of strokes per tile.
    # The seed for each candidate is independent of the number accepted.
    field = noise((tx[None, :] + 0.5) * 32, (ty[:, None] + 0.5) * 32, 94, 128, width, seed + 11)
    counts = np.rint(56 + 40 * field).astype(int)
    for iy, tile_y in enumerate(ty.tolist()):
        for ix, tile_x in enumerate(tx.tolist()):
            count = counts[iy, ix]
            indices = np.arange(count * 8).reshape(count, 8) + (tile_y * 131071 + tile_x) * 96 * 8
            for x, y, a, length, long, bend, radius, alpha in random_at(seed, indices).tolist():
                x, y = (tile_x + x) * 32 * scale, (tile_y + y) * 32 * scale - y0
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
                if paths is not None and (long < 0.075 or (length > 2.8 * scale and alpha > 0.52)):
                    paths.line(pts, fill=round(180 + 75 * alpha), width=max(1, round(0.72 * scale)))
                if surface is not None:
                    opacity = int(255 * (0.09 + 0.16 * alpha))
                    pen = max(1, round(scale * (0.16 + 0.47 * radius)))
                    surface.line(
                        [(px + 0.35 * scale, py + 0.42 * scale) for px, py in pts],
                        fill=(99, 80, 51, opacity), width=pen,
                    )
                    surface.line(pts, fill=(255, 254, 234, round(1.25 * opacity)), width=pen)
    return image, np.asarray(mask) if mask is not None else None


def wear(rgb, x, y, width, height, seed, effects, page, dynamic, material):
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
            cx, cy, angle, size = [sample(seed, kind, i, f) for f in ("x", "y", "angle", "size")]
            center_x, center_y = cx * width, (cy + (i if dynamic else 0)) * span
            a = angle * math.pi * (2 if kind == "coffee" else 1)
            cosa, sina = math.cos(a), math.sin(a)
            if kind == "coffee":
                radius = width * (0.18 + 0.08 * size)
                rx = ry = 1.06 * radius + 46
            else:
                half = (0.35 + 0.43 * size) * min(width, span) / 2
                rx = abs(cosa) * half + abs(sina) * 50
                ry = abs(sina) * half + abs(cosa) * 50
            # The margin includes the irregular edge and the full visible
            # shadow. Blank paper never needs trigonometry or two noise maps.
            left, right = np.searchsorted(x[0], [center_x - rx, center_x + rx])
            top, bottom = np.searchsorted(y[:, 0], [center_y - ry, center_y + ry])
            if left == right or top == bottom:
                continue
            xx, yy = x[:, left:right], y[top:bottom]
            patch = rgb[top:bottom, left:right]
            pulp = noise(xx, yy, 6.6, 6.2, width, material + 68)
            grain = noise(xx, yy, 0.9, 1.2, width, material + 70)
            px, py = xx - center_x, yy - center_y
            u, v = px * cosa + py * sina, py * cosa - px * sina
            strength = effect["amount"] / 100
            if kind == "coffee":
                density = stain(
                    u, 1.2 * v, radius, a, pulp, grain
                )
                blend(patch, [145, 94, 48], strength * density / 255)
            else:
                taper = np.clip((half - np.abs(u)) / max(1, half * 0.32), 0, 1)
                taper = taper * taper * (3 - 2 * taper)
                phase = sample(seed, kind, i, "pressure") * 2 * math.pi
                pressure = taper * (0.70 + 0.19 * np.sin(u * 0.042 + phase)
                                    + 0.11 * np.sin(u * 0.095 - phase))
                d = v - 1.35 * np.sin(u * 0.05 + a) - 0.62 * pulp
                # Project the same upper-left light onto each fold normal.
                incidence = (math.sin(a) - math.cos(a)) / math.sqrt(2)
                ridge = fold(d if incidence > 0 else -d, pressure, pulp, grain)
                ridge *= (0.48 + 0.52 * abs(incidence)) * strength
                blend(patch, [255, 253, 238], np.clip(ridge * 236 / 255, 0, 1))
                blend(patch, [87, 73, 54], np.clip(-ridge * 115 / 255, 0, 1))


def paint_paper(black, white, y0, halo, config, page, scale, height, directory):
    h, w = black.shape
    x = np.arange(w, dtype=np.float32)[None, :] / scale
    y = (np.arange(h, dtype=np.float32)[:, None] + y0) / scale
    width, seed, fx = w / scale, config["seed"], config["effects"]
    material = int.from_bytes(hashlib.sha256(seed.encode()).digest()[:4], "big")
    material = (material + (0 if config["dynamic"] else 1993 * page)) % (2**32 - 100)
    rgb = np.empty((h, w, 3), np.float32)
    rgb[:] = [242, 235, 220]
    grain = fx["grain"]["amount"] / 100 if fx["grain"]["on"] else 0
    bleed = fx["bleed"]["amount"] / 100 if fx["bleed"]["on"] else 0
    stock_cache = directory / f"stock-{page}-{y0+halo}.png"
    ink_cache = directory / f"ink-{page}-{y0+halo}.png"
    need_stock = grain and not stock_cache.exists()
    need_paths = bleed and not ink_cache.exists()
    textured, paths = None, None
    if need_stock or need_paths:
        base = None
        if need_stock:
            indices = np.arange(w) + np.arange(y0, y0 + h)[:, None] * w
            base = stock(x, y, width, material, indices)
        textured, paths = fibre_layers(base, (h, w), width, y0, scale, material + 7, need_paths)
        if textured is not None:
            save(textured, stock_cache)
    if grain:
        if textured is not None:
            blend(rgb, textured, grain)
        else:
            with Image.open(stock_cache) as im:
                blend(rgb, im, grain)
    wear(rgb, x, y, width, height, seed, fx, page, config["dynamic"], material)
    # Cairo returns premultiplied RGB. The two passes differ only in glyph colour.
    coverage = ((white & 255).astype(np.float32) - (black & 255)) / 255
    coverage = coverage.astype(np.float32)
    mix = None
    if bleed:
        if not need_paths:
            with Image.open(ink_cache) as im:
                mix = np.array(im)
        else:
            if native_ink.library:
                fine = noise(x, y, 0.7, 0.87, width, material + 21)
                coarse = noise(x, y, 2.4, 1.1, width, material + 27)
                mix = native_ink.mix(coverage, paths, fine, coarse, max(1, round(2.4 * scale)), math.exp(-0.57 / scale))
            else:
                cover, tint = ink(coverage, x, y, width, material, paths, scale)
                mix = np.empty((*cover.shape, 4), dtype="uint8")
                mix[:, :, :3] = np.rint(tint).clip(0, 255)
                mix[:, :, 3] = np.rint(255 * cover).clip(0, 255)
            save(Image.fromarray(mix), ink_cache)
    if native_ink.library:
        core = slice(halo, -halo)
        return Image.fromarray(native_ink.composite(rgb[core], black[core], white[core],
                                                    mix[core] if mix is not None else None, bleed))
    alpha = (black >> 24) / 255
    # A black glyph contributes zero RGB. Recover its backdrop and mix the
    # sharp and wicked inks in premultiplied space before compositing once.
    stock_rgb = rgb.copy()
    rgb *= 1 - alpha[..., None]
    for channel, shift in enumerate((16, 8, 0)):
        rgb[:, :, channel] += (black >> shift) & 255
    sharp = np.array([48, 41, 33])
    if bleed:
        cover, tint = mix[:, :, 3].astype(np.float32) / 255, mix[:, :, :3]
        # Opaque artwork occludes ink from its surroundings.
        cover = coverage + (cover - coverage) * np.where(
            cover > coverage, 1 - alpha + coverage, 1
        )
        backdrop = np.divide(
            rgb, (1 - coverage[..., None]), out=stock_rgb, where=coverage[..., None] < 1
        )
        rgb += (1 - bleed) * coverage[..., None] * sharp + bleed * cover[
            ..., None
        ] * tint
        rgb += bleed * (coverage - cover)[..., None] * backdrop
    else:
        rgb += coverage[..., None] * sharp
    return Image.fromarray(np.rint(rgb[halo:-halo]).clip(0, 255).astype("uint8"))
