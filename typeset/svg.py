"""Measure and rasterize Typst SVGs with librsvg and Cairo."""

import ctypes as C
import ctypes.util
import math
import os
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


SVG = "{http://www.w3.org/2000/svg}"
HREF = "{http://www.w3.org/1999/xlink}href"


measure = bind(rsvg, "rsvg_handle_get_geometry_for_layer", integer, ptr, C.c_char_p,
               C.POINTER(Rectangle), C.POINTER(Rectangle), C.POINTER(Rectangle), ptr)


def link_boxes(root):
    """Measure Typst's link rectangles in page points, including ancestor transforms."""
    probe = ET.Element(root.tag, root.attrib)
    ids = []

    def visit(node, transforms):
        transform = node.get("transform")
        if transform:
            transforms = (*transforms, transform)
        if node.tag == SVG + "a":
            href = node.get("href", node.get(HREF, ""))
            if href.startswith("fibrous-link:") and href[13:].isdigit():
                for rect in node.findall(SVG + "rect"):
                    shape = ET.SubElement(probe, rect.tag, dict(rect.attrib))
                    shape.set("id", f"link-{len(ids)}")
                    shape.set("transform", " ".join((*transforms, rect.get("transform", ""))).strip())
                    ids.append(int(href[13:]))
        elif node.tag in (SVG + "g", SVG + "svg"):
            for child in node:
                visit(child, transforms)

    visit(root, ())
    if not ids:
        return
    sheet = Sheet(probe)
    try:
        for i, target in enumerate(ids):
            ink, box = Rectangle(), Rectangle()
            if measure(sheet.handle, f"#link-{i}".encode(), C.byref(sheet.bounds),
                       C.byref(ink), C.byref(box), None) and box.width > 0 and box.height > 0:
                yield target, box.x, box.y, box.width, box.height
    finally:
        sheet.close()


def glyph_bounds(root):
    """Measure each glyph once, in the same coordinate system used by librsvg."""
    probe = ET.Element(root.tag, root.attrib)
    probe.extend(root.findall(SVG + "defs"))
    glyphs = [sym.get("id") for sym in probe.iter(SVG + "symbol") if sym.get("id", "").startswith("g")]
    for glyph in glyphs:
        ET.SubElement(probe, SVG + "use", {HREF: "#" + glyph, "id": "bounds-" + glyph})
    sheet = Sheet(probe)
    bounds = {}
    try:
        for glyph in glyphs:
            ink, logical = Rectangle(), Rectangle()
            if measure(sheet.handle, ("#bounds-" + glyph).encode(), C.byref(sheet.bounds),
                       C.byref(ink), C.byref(logical), None):
                bounds["#" + glyph] = (ink.y, ink.y + ink.height)
    finally:
        sheet.close()
    return bounds


def text_bounds(root):
    """Only cull plain Typst text runs. Keep other geometry in its original paint order."""
    if root.find(".//" + SVG + "style") is not None:
        return [None] * len(root)
    glyphs = glyph_bounds(root)
    result = []
    for group in root:
        transform = group.get("transform", "")
        result.append(None)
        if (group.tag != SVG + "g" or set(group.attrib) != {"transform"}
                or not transform.startswith("matrix(1 0 0 -1 ") or not len(group)):
            continue
        baseline = float(transform.removesuffix(")").split()[-1])
        top, bottom = math.inf, -math.inf
        for child in group:
            ref = child.get(HREF, child.get("href"))
            if (child.tag != SVG + "use" or ref not in glyphs
                    or child.attrib.keys() - {HREF, "href", "x", "y", "fill", "fill-rule"}):
                break
            y = baseline - float(child.get("y", 0))
            low, high = glyphs[ref]
            top, bottom = min(top, y - high), max(bottom, y - low)
        else:
            result[-1] = (top, bottom)
    return result
