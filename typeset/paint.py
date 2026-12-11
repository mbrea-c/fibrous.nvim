"""Rasterize Typst pages in bounded batches on a shared terminal-row grid."""

from contextlib import contextmanager
from dataclasses import dataclass
import filecmp
import json
import math
import multiprocessing
import os
from pathlib import Path
import signal
import sys
import xml.etree.ElementTree as ET

import numpy as np
from PIL import Image
from paper import paint_paper
from png import atomic_file, save
from svg import HREF, SVG, Sheet, link_boxes, text_bounds


BAND = 256


@dataclass
class Page:
    source: Path
    number: int
    width_pt: float
    height_pt: float
    pixel_height: int
    rows: int
    stride: int
    first_image: int


def halo_pixels(width, width_pt):
    return max(4, math.ceil(14 * width / (width_pt * 96 / 72)))


def paint_band(directory, config, page, sheet, white, origin, bh):
    width, effects = config["width"], config.get("effects")
    if effects:
        # Immutable pre-composite rasters are reusable across settings edits.
        halo = halo_pixels(width, sheet.bounds.width)
        cache = directory / f"mask-{page}-{origin}.npz"
        if cache.exists():
            with np.load(cache) as data:
                black, light = data["black"], data["white"]
        else:
            black = sheet.tile(width, bh + 2 * halo, origin - halo)
            light = white.tile(width, bh + 2 * halo, origin - halo)
            with atomic_file(cache) as stream:
                np.savez_compressed(stream, black=black, white=light)
        band = paint_paper(
            black,
            light,
            origin - halo,
            halo,
            config,
            page,
            width / (sheet.bounds.width * 96 / 72),
            sheet.bounds.height * 96 / 72,
            directory,
        )
    else:
        raw = sheet.tile(width, bh, origin, config["background"])
        band = Image.frombytes(
            "RGB",
            (width, bh),
            raw.tobytes(),
            "raw",
            "BGRX" if sys.byteorder == "little" else "XRGB",
        )

    return band


@contextmanager
def sheets(page, config, xml=None):
    root = ET.fromstring(xml) if xml is not None else ET.parse(page.source).getroot()
    sheet = white = None
    try:
        if config.get("effects"):
            glyphs = [e for e in root.iter(SVG + "use")
                      if e.get(HREF, e.get("href", "")).startswith("#g")
                      and e.get("fill", "#000000") in ("#302921", "#000000")]
            for glyph in glyphs:
                glyph.set("fill", "#000")
            sheet = Sheet(root)
            for glyph in glyphs:
                glyph.set("fill", "#fff")
            white = Sheet(root)
        else:
            sheet = Sheet(root)

        yield sheet, white
    finally:
        if sheet is not None:
            sheet.close()
        if white is not None:
            white.close()


def paint_batch(task):
    page, config, start, stop, xml = task
    directory = page.source.parent
    width, row_px = config["width"], config["row_px"]
    with sheets(page, config, xml) as (sheet, white):
        band, band_top = None, -1
        for row in range(start, stop, page.stride):
            index = page.first_image + row // page.stride
            y = row * row_px
            height = min(page.stride, page.rows - row) * row_px if config["dynamic"] else page.pixel_height
            tile = Image.new("RGB", (width, height))
            cursor = y
            while cursor < y + height:
                origin = cursor // BAND * BAND
                if band_top != origin:
                    bh = min(page.pixel_height - origin, BAND)
                    band = paint_band(directory, config, page.number, sheet, white, origin, bh)
                    band_top = origin
                end = min(y + height, band_top + band.height)
                tile.paste(band.crop((0, cursor - band_top, width, end - band_top)), (0, cursor - y))
                cursor = end
            out = directory / f"page-{index}.png"
            if white is None:
                tile.save(out)
            else:
                save(tile, out)


def batches(pages, config, workers):
    for page in pages:
        images = math.ceil(page.rows / page.stride)
        batch_rows = max(1, math.ceil(images / (2 * workers))) * page.stride
        if not config.get("effects") or images == 1 or workers == 1:
            yield page, config, 0, page.rows, None
            continue
        root = ET.parse(page.source).getroot()
        bounds = text_bounds(root)
        scale = config["width"] / page.width_pt
        # A strip needs the entire canonical bands it touches plus their ink halos.
        pad = BAND + halo_pixels(config["width"], page.width_pt) + 2
        for start in range(0, page.rows, batch_rows):
            stop = min(start + batch_rows, page.rows)
            top = (start * config["row_px"] - pad) / scale
            bottom = (stop * config["row_px"] + pad) / scale
            fragment = ET.Element(root.tag, root.attrib)
            fragment.extend(node for node, box in zip(root, bounds)
                            if box is None or (box[0] <= bottom and box[1] >= top))
            yield page, config, start, stop, ET.tostring(fragment)


def fixed_part(task):
    page, config, top, bottom = task
    width = config["width"]
    part = Image.new("RGB", (width, bottom - top))
    with sheets(page, config) as (sheet, white):
        for y in range(top, bottom, BAND):
            height = min(BAND, bottom - y)
            band = paint_band(page.source.parent, config, page.number, sheet, white, y, height)
            part.paste(band, (0, y - top))
    return top, part.height, part.tobytes()


def paint_fixed(pool, pages, config, workers):
    # One physical page is one terminal image, but its canonical bands are
    # independent. Assemble one page at a time to bound the parent's memory.
    width = config["width"]
    for page in pages:
        height = page.pixel_height
        step = max(1, math.ceil(height / BAND / workers)) * BAND
        tasks = ((page, config, y, min(y + step, height)) for y in range(0, height, step))
        tile = Image.new("RGB", (width, height))
        for y, rows, data in pool.imap_unordered(fixed_part, tasks):
            tile.paste(Image.frombytes("RGB", (width, rows), data), (0, y))
        save(tile, page.source.parent / f"page-{page.first_image}.png")


def reuse_fixed(pages, previous):
    pending = []
    for page in pages:
        old = previous / page.source.name
        output = f"page-{page.first_image}.png"
        if not old.is_file() or not (previous / output).is_file():
            pending.append(page)
            continue
        with old.open("rb") as source:
            _, root = next(ET.iterparse(source, events=("start",)))
        if tuple(map(float, root.attrib["viewBox"].split()[2:])) != (page.width_pt, page.height_pt):
            pending.append(page)
            continue
        equal = filecmp.cmp(old, page.source, shallow=False)
        # Stock belongs to this paper and page geometry. Text-dependent layers
        # and final pixels can be linked only when the compiled SVG also agrees.
        for prefix, ext in (("stock", "png"), ("ink", "png"), ("mask", "npz")):
            if equal or prefix == "stock":
                for y in range(0, page.pixel_height, BAND):
                    path = previous / f"{prefix}-{page.number}-{y}.{ext}"
                    if path.is_file():
                        os.link(path, page.source.parent / path.name)
        if equal:
            os.link(previous / output, page.source.parent / output)
        else:
            pending.append(page)
    return pending


def paint(directory, config, workers=None):
    width, row_px, dynamic = config["width"], config["row_px"], config["dynamic"]
    files = sorted(directory.glob("sheet-*.svg"), key=lambda p: int(p.stem.split("-")[1]))
    pages, heights, offsets, origins = [], [], [], []
    total = 0
    for number, path in enumerate(files):
        with path.open("rb") as source:
            _, root = next(ET.iterparse(source, events=("start",)))
        _, _, width_pt, height_pt = map(float, root.attrib["viewBox"].split())
        physical = height_pt * width / width_pt
        rows = max(1, math.ceil(physical / row_px - 1e-7)) if dynamic else max(1, min(296, int(physical / row_px + 0.5)))
        stride = min(296, config["slice_rows"]) if dynamic else rows
        pixels = rows * row_px if dynamic else max(1, round(physical))
        pages.append(Page(path, number, width_pt, height_pt, pixels, rows, stride, len(heights) + 1))
        origins.append(dict(top=total, rows_per_pt=width / width_pt / row_px if dynamic else rows / height_pt))
        for row in range(0, rows, stride):
            count = min(stride, rows - row)
            heights.append(count)
            offsets.append(total)
            total += count
        if not dynamic and number + 1 < len(files):
            total += 1
    if not pages:
        raise ValueError("No sheets produced")

    links = []
    if config.get("has_links"):
        for page, origin in zip(pages, origins):
            xs = config["cols"] / page.width_pt
            ys = origin["rows_per_pt"]
            for target, x, y, w, h in link_boxes(ET.parse(page.source).getroot()):
                # Assign cells by their centres. Keep a narrow label hittable.
                left = max(0, math.floor(x * xs + 0.5))
                right = min(config["cols"], max(left + 1, math.floor((x + w) * xs + 0.5)))
                top = max(0, math.floor(y * ys + 0.5))
                end = min(page.rows, max(top + 1, math.floor((y + h) * ys + 0.5)))
                while right > left and top < end:
                    tile, row = divmod(top, page.stride)
                    height = min(end - top, page.stride - row)
                    links.append(dict(target=target, page=page.first_image + tile,
                                      x=left, y=row, w=right-left, h=height))
                    top += height

    pending = pages
    if not dynamic and config.get("effects") and config.get("previous"):
        pending = reuse_fixed(pages, Path(config["previous"]))

    if workers is None:
        cpus = getattr(os, "process_cpu_count", os.cpu_count)() or 1
        # Limit peak working memory on wide or HiDPI previews.
        halo = max(halo_pixels(width, page.width_pt) for page in pages)
        tile = max(min(page.stride * row_px, page.pixel_height) for page in pages)
        estimate = (32 << 20) + width * ((BAND + halo * 2) * 180 + tile * 10)
        workers = max(1, min(8, cpus, (512 << 20) // estimate))
    units = len(heights) if dynamic else sum(math.ceil(p.pixel_height / BAND) for p in pending)
    workers = min(workers, units) if config.get("effects") else 1
    tasks = batches(pending, config, workers)
    if workers > 1:
        # Spawn clean processes on macOS. On Linux the fork server keeps forks
        # out of the live Cairo/librsvg process.
        method = "forkserver" if sys.platform.startswith("linux") else "spawn"
        with multiprocessing.get_context(method).Pool(workers) as pool:
            if not dynamic and len(pending) < workers:
                paint_fixed(pool, pending, config, workers)
            else:
                for _ in pool.imap_unordered(paint_batch, tasks):
                    pass
    else:
        for task in tasks:
            paint_batch(task)
    return dict(heights=heights, offsets=offsets, origins=origins, links=links, total_rows=total,
                vectors=len(files), bytes=sum(p.stat().st_size for p in directory.iterdir()),
                pixel_height=heights[0] * row_px if dynamic else pages[-1].pixel_height)


if __name__ == "__main__":
    # Let Pool.__exit__ terminate children when Neovim cancels the render.
    def cancelled(signum, frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, cancelled)
    try:
        print(json.dumps(paint(Path(sys.argv[1]), json.load(sys.stdin))))
    except (ImportError, OSError, RuntimeError, ValueError) as error:
        sys.exit(str(error))
