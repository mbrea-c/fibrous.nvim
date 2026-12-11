"""Document-space material fields. Raster coordinates never depend on strip height."""

from functools import lru_cache
import hashlib
import json
import math
import numpy as np
from PIL import Image, ImageDraw, ImageFilter
import bands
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


def random_at(seed, index, dtype=np.float64):
    with np.errstate(over="ignore"):
        a = np.uint32(seed) + (index.astype(np.uint32, copy=False) + np.uint32(1)) * np.uint32(
            0x6D2B79F5
        )
        v = (a ^ (a >> 15)) * (a | 1)
        v ^= v + (v ^ (v >> 7)) * (v | 61)
        return (v ^ (v >> 14)).astype(dtype) * (1 / 4294967296.0)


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
    jitter = random_at(seed + 7, pixel_index, x.dtype)
    value = (
        11 * noise(x, y, 35, 45, width, seed + 1)
        + 9 * pulp
        + 15 * relief
        + 4 * (jitter - 0.5)
    )
    # Quantize each channel straight into the RGB surface.
    pixels = np.empty((*value.shape, 3), dtype=np.uint8)
    pixels[..., 0] = np.clip(239 + value, 0, 255)
    pixels[..., 1] = np.clip(230 + value + 1.3 * pulp, 0, 255)
    pixels[..., 2] = np.clip(207 + value + 2.8 * pulp, 0, 255)
    return pixels


def stain(u, v, radius, phase, pulp, grain, wet_ink=False):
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
    inside = np.clip(-d / 5, 0, 1)
    wet = 0.105 * inside * (0.76 + 0.45 * pulp)
    density = (
        broken * tide + wet + 0.14 * broken * np.exp(-(((d + band * 2.5) / 1.2) ** 2))
    )
    tint = np.clip(132 * density, 0, 135)
    # The middle of a dried stain can be pale even though it was fully wet.
    water = np.maximum(inside * (0.50 + 0.13 * pulp), tint / 135) if wet_ink else None
    return tint, water


def fold(d, pressure, pulp, grain):
    # Positive d faces the light. The compressed lip catches a narrow
    # highlight; the lifted stock casts a wider shadow on the far side.
    depth = pressure * np.clip(0.88 + 0.09 * pulp + 0.07 * grain, 0.65, 1.1)
    width = 0.65 + 0.55 * pressure
    lit = 0.80 * np.exp(-((d - width) / width) ** 2)
    shadow = 0.60 * np.exp(-((d + 2.0 * width) / (2.15 * width)) ** 2)
    shadow += 0.18 * np.exp(-((d + 4.8 * width) / (4.1 * width)) ** 2)
    return depth * (lit - shadow)


def neighbours(values):
    across = values.copy()
    np.maximum(across[:, 1:], values[:, :-1], out=across[:, 1:])
    np.maximum(across[:, :-1], values[:, 1:], out=across[:, :-1])
    result = across.copy()
    np.maximum(result[1:], across[:-1], out=result[1:])
    np.maximum(result[:-1], across[1:], out=result[:-1])
    return result


def scaled(values, factor):
    return ((values.astype(np.uint16) * factor + 127) // 255).astype(np.uint8)


def spread_pigment(dry, x, y, width, material, fibres, scale):
    # A short fringe around every printed edge, with longer transport only
    # along connected fibres. Pigment channels travel independently.
    edge = np.rint(194 + 36 * noise(x, y, 0.7, 0.87, width, material + 21)).astype(np.uint8)
    steps = max(1, round(2.4 * scale))
    decay = round(255 * math.exp(-0.57 / scale))
    if native_ink.library:
        return native_ink.spread(dry, fibres, edge, steps, decay)
    adjacent = neighbours(dry)
    fringe = scaled(adjacent, edge[..., None])
    wet = dry
    for i in range(steps):
        near = adjacent if i == 0 else neighbours(wet)
        flow = scaled(np.minimum(near, fibres[..., None]), decay)
        wet = np.maximum(wet, flow)
    return np.maximum(wet, fringe)


def blend(rgb, colour, alpha):
    rgb += (np.asarray(colour, dtype=np.float32) - rgb) * np.asarray(alpha)[..., None]


def fibre_layers(base, shape, width, y0, scale, seed, need_paths):
    """Draw the visible fibres and their absorbent paths from the same strokes."""
    h, w = shape
    image = Image.fromarray(base) if base is not None else None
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
                reach = length + 2 * scale + 2
                if x < -reach or x >= w + reach or y < -reach or y >= h + reach:
                    continue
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


def wear(rgb, x, y, width, height, seed, effects, page, dynamic, material, wet_ink):
    wet_patches = []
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
                density, water = stain(
                    u, 1.2 * v, radius, a, pulp, grain, wet_ink
                )
                blend(patch, [145, 94, 48], strength * density / 255)
                if water is not None:
                    water = np.maximum(strength * water - 0.025, 0)
                    if water.any():
                        wet_patches.append((top, bottom, left, right, center_x, center_y,
                                            radius, strength, cosa, sina, water))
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
    return wet_patches


def smear(result, stock_rgb, pickup, spread, patch, bleed, halo, y0, scale):
    """Carry a film of ink towards the coffee rim, leaving a lighter trailing edge."""
    top, bottom, left, right, cx, cy, radius, strength, cosa, sina, water = patch
    rows, cols = slice(top, bottom), slice(left, right)
    # Read into the neighbouring band's halo, but only write this band's core.
    pad = math.ceil(10 * scale) + 2
    sx, sy = max(0, left - pad), max(0, top + halo - pad)
    source = spread[sy:bottom + halo + pad, sx:right + pad]
    if not source.any():
        return
    if pickup is not None:
        contact = pickup[sy:bottom + halo + pad, sx:right + pad]
        source = np.rint(source * contact[..., None]).astype(np.uint8)
    image = Image.fromarray(source)
    x, y = left, top + halo
    cx, cy = cx * scale, cy * scale - y0
    size = (right - left, bottom - top)
    travel = math.sqrt(strength * bleed)
    distance = min(0.5, 5.8 * travel / radius)
    drift = 3.5 * travel * scale

    def sample_flow(fraction):
        # An outward radial flow has a simple inverse affine map. Integrate
        # along its short path so a displaced stroke leaves a soft trail.
        f = distance * fraction
        affine = (1 - f, 0, x - sx + (cx - x) * f - fraction * drift * cosa,
                  0, 1 - f, y - sy + (cy - y) * f - fraction * drift * sina)
        return image.transform(size, Image.Transform.AFFINE, affine, Image.Resampling.BILINEAR)

    carried = np.asarray(Image.blend(sample_flow(0.45), sample_flow(1), 0.72), dtype=np.float32)
    wet_print = stock_rgb[rows, cols] * (1 - carried / 255)
    mobility = np.minimum(0.90, 2.35 * np.sqrt(bleed * water))
    region = result[rows, cols]
    region[:] = np.rint(region + (wet_print - region) * mobility[..., None]).clip(0, 255)


@lru_cache(8)
def ink_transfer(grain):
    green = np.arange(256, dtype=np.float32)
    relief = np.clip((green[:, None] - 232) / 22 + (green[None, :] - 229) / 19, 0, 1)
    return 1 - (0.86 * grain * (2 - grain)) * relief * relief * (3 - 2 * relief)


def paint_paper(pigment, y0, halo, config, page, scale, height, directory):
    h, w = pigment.shape[:2]
    x = np.arange(w, dtype=np.float32)[None, :] / scale
    y = (np.arange(h, dtype=np.float32)[:, None] + y0) / scale
    width, seed, fx = w / scale, config["seed"], config["effects"]
    material = int.from_bytes(hashlib.sha256(seed.encode()).digest()[:4], "big")
    material = (material + (0 if config["dynamic"] else 1993 * page)) % (2**32 - 100)
    core = slice(halo, -halo)
    grain = fx["grain"]["amount"] / 100 if fx["grain"]["on"] else 0
    bleed = fx["bleed"]["amount"] / 100 if fx["bleed"]["on"] else 0
    stock_cache = directory / f"stock-{page}-{y0+halo}.band"
    dpi = fx.get("printer_dpi", 120)
    ink_cache = directory / f"wick-{dpi}-{page}-{y0+halo}.band"
    need_stock = grain and not stock_cache.exists()
    printed = bool(pigment.any())
    need_paths = bleed and printed and not ink_cache.exists()
    textured, paths = None, None
    if need_stock or need_paths:
        base = None
        if need_stock:
            rows = np.arange(y0, y0 + h).astype(np.uint32)
            indices = np.arange(w, dtype=np.uint32) + rows[:, None] * np.uint32(w)
            base = stock(x, y, width, material, indices)
            del indices
        textured, paths = fibre_layers(base, (h, w), width, y0, scale, material + 7, need_paths)
        del base
    pickup = None
    if grain:
        rows = h - 2 * halo
        if textured is not None:
            textured = np.asarray(textured)
            green = np.ascontiguousarray(textured[..., 1])
            colour = textured[core]
            # Adjacent colour channels on the stock are strongly correlated.
            # The halo only needs relief, so store its green channel alone.
            planes = np.vstack((green, colour[..., 0] - green[core], colour[..., 2] - green[core]))
            bands.save(stock_cache, planes)
        else:
            planes = bands.load(stock_cache)
            green = planes[:h]
            colour = np.empty((rows, w, 3), dtype=np.uint8)
            colour[..., 1] = green[core]
            colour[..., 0] = planes[h:h + rows] + green[core]
            colour[..., 2] = planes[h + rows:] + green[core]
        rgb = colour.astype(np.float32)
        if grain != 1:
            base_colour = np.array([242, 235, 220], dtype=np.float32)
            rgb -= base_colour
            rgb *= grain
            rgb += base_colour
        if printed:
            # Local crests and broader ridges share the visible stock relief.
            # Use the halo as well: wet coffee carries ink that actually made
            # contact with the sheet, including ink from an adjacent band.
            broad = np.asarray(Image.fromarray(green).filter(ImageFilter.BoxBlur(2.0 * scale)))
            pickup = ink_transfer(grain)[green, broad]
    else:
        rgb = np.empty((h - 2 * halo, w, 3), dtype=np.float32)
        rgb[:] = [242, 235, 220]
    wet_patches = wear(rgb, x, y[core], width, height, seed, fx, page, config["dynamic"], material,
                    wet_ink=bool(printed and bleed))
    if not printed:
        return Image.fromarray(np.rint(rgb).clip(0, 255).astype(np.uint8))
    spread = None
    if bleed:
        if need_paths:
            spread = spread_pigment(pigment, x, y, width, material, paths, scale)
            bands.save(ink_cache, spread - pigment)
        else:
            spread = bands.load(ink_cache) + pigment
    spread_core = spread[core] if spread is not None else None
    dry = pigment[core]
    core_pickup = pickup[core] if pickup is not None else None
    if native_ink.library:
        result = native_ink.composite(rgb, dry, spread_core, bleed, core_pickup)
    else:
        ink = dry.astype(np.float32)
        if spread_core is not None:
            ink += (spread_core - ink) * bleed
        if core_pickup is not None:
            ink *= core_pickup[..., None]
        result = np.rint(rgb * (1 - ink / 255)).clip(0, 255).astype(np.uint8)
    for patch in wet_patches:
        smear(result, rgb, pickup, spread, patch, bleed, halo, y0, scale)
    return Image.fromarray(result)
