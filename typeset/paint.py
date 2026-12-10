"""Paint Typst's vector pages in terminal-row-aligned strips in a worker process."""

import ctypes as C
import ctypes.util
import json
import math
import os
from pathlib import Path
import sys
import xml.etree.ElementTree as ET


def library(name):
    path = os.environ.get(
        "FIBROUS_" + name.upper().split("-")[0]
    ) or ctypes.util.find_library(name)
    if not path:
        raise RuntimeError("Install " + name + " for typeset Markdown")
    return C.CDLL(path)


def bind(lib, name, result, *args):
    func = getattr(lib, name)
    func.restype, func.argtypes = result, args
    return func


ptr, integer, number = C.c_void_p, C.c_int, C.c_double
cairo, rsvg = library("cairo"), library("rsvg-2")
new_surface = bind(cairo, "cairo_image_surface_create", ptr, integer, integer, integer)
surface_status = bind(cairo, "cairo_surface_status", integer, ptr)
context = bind(cairo, "cairo_create", ptr, ptr)
destroy_context = bind(cairo, "cairo_destroy", None, ptr)
destroy_surface = bind(cairo, "cairo_surface_destroy", None, ptr)
translate = bind(cairo, "cairo_translate", None, ptr, number, number)
scale = bind(cairo, "cairo_scale", None, ptr, number, number)
set_rgb = bind(cairo, "cairo_set_source_rgb", None, ptr, number, number, number)
fill = bind(cairo, "cairo_paint", None, ptr)
pixels = bind(cairo, "cairo_image_surface_get_data", ptr, ptr)
flush = bind(cairo, "cairo_surface_flush", None, ptr)
load_svg = bind(rsvg, "rsvg_handle_new_from_data", ptr, C.c_char_p, C.c_size_t, ptr)
unref = bind(rsvg, "g_object_unref", None, ptr)


class Rectangle(C.Structure):
    _fields_ = [(name, number) for name in ("x", "y", "width", "height")]


draw = bind(
    rsvg, "rsvg_handle_render_document", integer, ptr, ptr, C.POINTER(Rectangle), ptr
)


class Sheet:
    def __init__(self, xml):
        self.bounds = Rectangle(*map(float, xml.get("viewBox").split()))
        data = ET.tostring(xml)
        self.handle = load_svg(data, len(data), None)
        if not self.handle:
            raise ValueError("Invalid Typst SVG")

    def close(self):
        unref(self.handle)

    def tile(self, width, height, y, background=None):
        surface = new_surface(0, width, height)
        if surface_status(surface):
            destroy_surface(surface)
            raise ValueError("Invalid raster band dimensions")
        ctx = context(surface)
        try:
            if background:
                set_rgb(ctx, *(int(background[i : i + 2], 16) / 255 for i in (0, 2, 4)))
                fill(ctx)
            translate(ctx, 0, -y)
            zoom = width / self.bounds.width
            scale(ctx, zoom, zoom)
            if not draw(self.handle, ctx, C.byref(self.bounds), None):
                raise ValueError("Could not rasterize Typst page")
            import numpy as np

            flush(surface)
            raw = C.string_at(pixels(surface), width * height * 4)
            return np.frombuffer(raw, dtype=np.uint32).reshape(height, width)
        finally:
            destroy_context(ctx)
            destroy_surface(surface)


def paint(directory, config):
    width, row_px = config["width"], config["row_px"]
    dynamic, effects = config["dynamic"], config.get("effects")
    files = sorted(
        directory.glob("sheet-*.svg"), key=lambda p: int(p.stem.split("-")[1])
    )
    heights, offsets, origins = [], [], []
    total = 0
    for page, path in enumerate(files):
        root = ET.parse(path).getroot()
        sheet = white = None
        try:
            if effects:
                from paper import paint_paper

                # Black/white glyph renders give the visible glyph coverage even
                # where an image or a filled shape paints over earlier text.
                glyphs = [
                    e
                    for e in root.iter("{http://www.w3.org/2000/svg}use")
                    if e.get(
                        "{http://www.w3.org/1999/xlink}href", e.get("href", "")
                    ).startswith("#g")
                ]
                for e in glyphs:
                    e.set("fill", "#000")
                sheet = Sheet(root)
                for e in glyphs:
                    e.set("fill", "#fff")
                white = Sheet(root)
            else:
                sheet = Sheet(root)
            physical = sheet.bounds.height * width / sheet.bounds.width
            rows = (
                max(1, math.ceil(physical / row_px - 1e-7))
                if dynamic
                else max(1, min(296, int(physical / row_px + 0.5)))
            )
            origins.append(
                dict(
                    top=total,
                    rows_per_pt=(
                        width / sheet.bounds.width / row_px
                        if dynamic
                        else rows / sheet.bounds.height
                    ),
                )
            )
            stride = min(296, config["slice_rows"]) if dynamic else rows
            # Raster bands are independent of the terminal's transfer size. Even
            # Cairo antialiasing can round differently when a clip edge moves.
            # Keep one canonical band plus the current output in memory.
            from PIL import Image
            import numpy as np

            band_size = 256
            pixel_height = rows * row_px if dynamic else max(1, round(physical))
            band, band_top = None, -1
            for start in range(0, rows, stride):
                count = min(rows - start, stride)
                out = directory / f"page-{len(heights) + 1}.png"
                y = start * row_px
                height = count * row_px if dynamic else pixel_height
                tile = Image.new("RGB", (width, height))
                cursor = y
                while cursor < y + height:
                    origin = cursor // band_size * band_size
                    if band_top != origin:
                        band_top = origin
                        bh = min(pixel_height - origin, band_size)
                        if effects:
                            # Immutable pre-composite rasters are reusable across settings edits.
                            halo = max(
                                4,
                                math.ceil(14 * width / (sheet.bounds.width * 96 / 72)),
                            )
                            cache = directory / f"mask-{page}-{origin}.npz"
                            if cache.exists():
                                with np.load(cache) as data:
                                    black, light = data["black"], data["white"]
                            else:
                                black = sheet.tile(width, bh + 2 * halo, origin - halo)
                                light = white.tile(width, bh + 2 * halo, origin - halo)
                                np.savez_compressed(cache, black=black, white=light)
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
                    end = min(y + height, band_top + band.height)
                    tile.paste(
                        band.crop((0, cursor - band_top, width, end - band_top)),
                        (0, cursor - y),
                    )
                    cursor = end
                tile.save(out)
                heights.append(count)
                offsets.append(total)
                total += count
            if not dynamic and page + 1 < len(files):
                total += 1
        finally:
            if sheet:
                sheet.close()
            if white:
                white.close()
    if not heights:
        raise ValueError("No sheets produced")
    return dict(
        heights=heights,
        offsets=offsets,
        origins=origins,
        total_rows=total,
        vectors=len(files),
        bytes=sum(p.stat().st_size for p in directory.iterdir()),
        pixel_height=heights[0] * row_px if dynamic else round(physical),
    )


if __name__ == "__main__":
    try:
        print(json.dumps(paint(Path(sys.argv[1]), json.load(sys.stdin))))
    except ImportError as error:
        sys.exit(f"Missing Python rendering dependency: {error.name}")
    except (OSError, RuntimeError, ValueError) as error:
        sys.exit(str(error))
