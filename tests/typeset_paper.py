"""Check actual Typst text, artwork, stable marks, and pixel-exact Dynamic joins."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

import numpy as np
from PIL import Image


def paint(directory, config, workers=None):
    binary = os.environ.get("FIBROUS_TYPESET_INKGRAIN", "inkgrain")
    command = [binary, "paint", directory]
    if workers is not None:
        command += ["--workers", str(workers)]
    return json.loads(subprocess.check_output(command, input=json.dumps(config).encode()))


def sample(seed, kind, slot, field):
    key = json.dumps(["docshow-paper-v2", seed, kind, slot, field],
                     ensure_ascii=False, separators=(",", ":")).encode()
    return int.from_bytes(hashlib.sha256(key).digest()[:4], "big") / 2**32


def printed_marks(root):
    seed = "test sheet"  # The complete coffee ring fits on this sheet.
    def render(name, body, grain, coffee, bleed, width=160, dpi=None):
        directory = root / name
        directory.mkdir(exist_ok=True)
        svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 144">' + body + '</svg>'
        (directory / "sheet-1.svg").write_text(svg)
        effects = {k: dict(on=bool(v), amount=v, count=24) for k, v in
                   dict(grain=grain, coffee=coffee, bleed=bleed, crease=0).items()}
        if dpi is not None:
            effects["printer_dpi"] = dpi
        paint(directory, dict(width=width, row_px=16, dynamic=False, slice_rows=32,
                              background="ffffff", seed=seed, effects=effects), workers=1)
        return np.asarray(Image.open(directory / "page-1.png")).astype(float)

    patch = '<rect width="120" height="144" fill="{}"/>'
    blank = render("blank", "", 100, 0, 0)
    assert np.array_equal(render("white", patch.format("white"), 100, 0, 0), blank)
    # At the default strength and terminal display size, measure transfer in
    # the interior of ordinary body-colour strokes against their own stock.
    strokes = ''.join(f'<rect x="{x}" y="4" width="3" height="136" fill="#302921"/>'
                      for x in range(3, 117, 6))
    def display(image):
        h, w = image.shape[:2]
        return image.reshape(h // 2, 2, w // 2, 2, 3).mean(axis=(1, 3))
    def press(name, body, grain):
        return display(render(name, body, grain, 0, 55, width=320))
    stock = press("rough-stock", "", 67)
    print_ink = press("rough-strokes", strokes, 67)
    smooth = press("smooth-strokes", strokes, 0)
    smooth_stock = press("smooth-stock", "", 0)
    density = 1 - print_ink[..., 0] / stock[..., 0]
    reference = 1 - smooth[..., 0] / smooth_stock[..., 0]
    core = reference > 0.78
    transfer = density[core] / reference[core]
    assert transfer.min() > .70, "paper faded out a sound stroke"
    assert np.mean(transfer < .92) > .025, "paper texture disappeared inside strokes"
    assert np.median(transfer) > .96, "too much ink loss across ordinary strokes"
    assert np.corrcoef(1 - transfer, stock[..., 1][core])[0, 1] > 0.4

    # One-display-pixel hairlines at several print-head phases. Compare their
    # peak contrast to ideal area coverage after the terminal downsamples 2:1.
    for phase in (0, .15, .375):
        x = 12 + phase
        hairline = f'<rect x="{x}" y="9" width=".75" height="120"/>'
        ink = 1 - press(f"hairline-{phase}", hairline, 0)[16:160, :, 0] / smooth_stock[16:160, :, 0]
        ideal = 1 - phase * 4 / 3
        assert np.median(ink.max(axis=1)) >= .84 * ideal, "default head blurred a hairline"

    # These two rectangles put the same ink into one 120-dpi address (0.6 pt).
    # At 240 dpi their positions are distinguishable. At both zoom levels
    # the printed spot has a continuous shoulder and a rounded contour.
    def spot(offset, dpi, width):
        body = f'<rect x="{30 + offset}" y="30" width=".3" height=".6" fill="black"/>'
        return render(f"spot-{offset}-{dpi}-{width}", body, 0, 0, 0, width, dpi)[..., 0]
    left, right = (spot(offset, 120, 1200) for offset in (0, .3))
    assert np.abs(left - right).max() <= 2, "sub-dot position survived the print head"
    fine, fine_right = (spot(offset, 240, 1200) for offset in (0, .3))
    assert np.abs(fine - fine_right).max() > 30
    same = '<rect x="30" y="30" width=".3" height=".6" fill="black"/>'
    for dpi, expected in ((120, left), (240, fine), (120, left)):
        actual = render("switch-dpi", same, 0, 0, 0, 1200, dpi)[..., 0]
        assert np.array_equal(actual, expected), "printer setting reused the wrong deposits"
    tile = 242 - left[295:312, 295:312]
    assert len(np.unique(tile)) > 10, "hard square pixels in a magnified deposit"
    assert tile[7, 8] > tile[5, 8] > tile[5, 5] + 5
    small = spot(0, 120, 600)
    assert np.abs(left.reshape(720, 2, 600, 2).mean(axis=(1, 3)) - small).max() < 3

    stripes = ''.join(f'<path d="M{x} 0v144" stroke="#225b9c"/>' for x in range(0, 120, 5))
    dry_stock = render("stock", "", 0, 0, 60)
    wet_stock = render("stock", "", 0, 100, 60)
    dry = render("stripes", stripes, 0, 0, 60)
    wet = render("stripes", stripes, 0, 100, 60)
    extra = dry[:, :, 0] / dry_stock[:, :, 0] - wet[:, :, 0] / wet_stock[:, :, 0]
    assert extra.max() > 0.08, "coffee should spread pigment beyond merely tinting the stock"
    assert np.max(np.abs(extra[wet_stock[:, :, 0] == dry_stock[:, :, 0]])) < 0.01
    assert np.array_equal(dry, render("stripes", stripes, 0, 0, 60)), "cached ink retained a coffee mark"

    # Remove the coffee colour from the measurement. A moving ink film lifts
    # pigment on one edge AND carries it into paper beyond the dry fringe.
    def coffee_print(name, body, amount):
        return display(render(name, body, 67, amount, 55, width=320))[..., 0]
    bare = coffee_print("bare", "", 0)
    stained = coffee_print("bare", "", 46)
    before = 1 - coffee_print("ring", stripes, 0) / bare
    after = 1 - coffee_print("ring", stripes, 46) / stained
    rim = (bare - stained) > 7
    assert np.sum(rim & (before - after > .055)) > 10, "coffee did not lift ink on the rim"
    assert np.sum(rim & (before < .2) & (after - before > .045)) > 10, "missing rim smear"
    assert np.max(before - after) < .32, "coffee erased a stroke"
    # Even at maximum strength, the middle of a cup ring is dry. Compare
    # actual RGB so the paper and the ink in the centre must both match.
    cx = sample(seed, "coffee", 0, "x") * 160
    cy = sample(seed, "coffee", 0, "y") * 192
    yy, xx = np.ogrid[:192, :160]
    interior = (xx - cx) ** 2 + (yy - cy) ** 2 < 14 ** 2
    assert interior.sum() > 100 and np.array_equal(wet[interior], dry[interior]), "coffee wet the centre"
    assert np.max(np.abs(after[bare == stained] - before[bare == stained])) < .01
    dry_off = display(render("bleed-off", stripes, 67, 0, 0, width=320))[..., 0] / bare
    wet_off = display(render("bleed-off", stripes, 67, 46, 0, width=320))[..., 0] / stained
    assert np.max(np.abs(wet_off - dry_off)) < .012, "disabling bleed should stop coffee transport"


def main():
    with tempfile.TemporaryDirectory() as temp:
        cwd = Path(temp)
        linked = cwd / "link"
        linked.mkdir()
        (linked / "sheet-1.svg").write_text(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 40">'
            '<g transform="translate(12 3)"><a href="fibrous-link:2" transform="translate(4 7)">'
            '<rect width="18" height="9"/></a></g></svg>')
        manifest = paint(linked, dict(dynamic=True, width=120, cols=120, row_px=1, has_links=True))
        assert manifest["links"] == [dict(target=2, page=1, x=16, y=10, w=18, h=9)]
        printed_marks(cwd)
        Image.new("RGB", (100, 48), "#1373af").save(cwd / "art.png")
        source = (
            "#set page(width: 120pt, height: auto, margin: 0pt, fill: none)\n"
            "#set text(size: 11pt)\n"
            "An actual *typeset* paragraph with a long sentence.\n\n"
            '#image("art.png",width: 74pt)\n\n'
            '#table(columns: 2, stroke: 1pt, [A], [B])\n\n'
            '$ integral_0^1 x^2 dif x $\n\n'
            '#text(fill: rgb("#235ba4"), size: 24pt)[Blue]\n\n'
            + "\n\n".join(["`a code sample` with text"] * 12)
        )
        subprocess.run(
            ["typst", "compile", "--root", temp, "-", "sheet-1.svg"],
            cwd=cwd,
            input=source,
            text=True,
            check=True,
        )
        cfg = dict(
            dynamic=True,
            width=320,
            row_px=16,
            seed="sample",
            background="ffffff",
            effects={
                k: dict(on=True, amount=v, count=24)
                for k, v in dict(grain=67, bleed=55, coffee=46, crease=42).items()
            },
        )

        def render(rows, workers):
            output = cwd / str(rows)
            output.mkdir()
            (output / "sheet-1.svg").write_bytes((cwd / "sheet-1.svg").read_bytes())
            info = paint(output, dict(cfg, slice_rows=rows), workers=workers)
            assert info["total_rows"] == sum(info["heights"])
            return np.concatenate(
                [
                    np.array(Image.open(output / f"page-{i+1}.png").convert("RGB"))
                    for i in range(len(info["heights"]))
                ]
            )

        whole, slices = render(296, 1), render(7, 3)
        # A style-only repaint can share the print-head samples while changing
        # the material. It must match a fresh render of the same settings.
        repaint = cwd / "repaint"
        repaint.mkdir()
        (repaint / "sheet-1.svg").write_bytes((cwd / "sheet-1.svg").read_bytes())
        variant = dict(cfg["effects"], grain=dict(on=True, amount=45))
        warmed = paint(repaint, dict(cfg, slice_rows=294, effects=variant, previous=str(cwd / "296")), workers=3)
        assert (repaint / "page-1.png").is_file() and warmed["total_rows"] == whole.shape[0] // 16
        for band in repaint.glob("inkgrain-doses-*.band"):
            assert band.samefile(cwd / "296" / band.name)
        assert list(repaint.glob("inkgrain-doses-*.band"))
        fresh = cwd / "fresh"
        fresh.mkdir()
        (fresh / "sheet-1.svg").write_bytes((cwd / "sheet-1.svg").read_bytes())
        paint(fresh, dict(cfg, slice_rows=294, effects=variant), workers=1)
        assert (fresh / "page-1.png").read_bytes() == (repaint / "page-1.png").read_bytes()
        red, green, blue = whole.astype(int).transpose(2, 0, 1)
        # Image and label have distinct blue inks. Both retain their hue and
        # show material variation even inside formerly flat, opaque colours.
        azure = (green - red > 68) & (blue - green > 25)
        navy = (green - red > 27) & (green - red < 57) & (blue - green > 41)
        assert azure.sum() > 1000 and red[azure].std() > 2, "flat or missing printed artwork"
        assert navy.sum() > 80, "coloured glyphs lost their ink"
        mismatches = np.any(whole != slices, axis=2)
        assert not mismatches.any(), (mismatches.sum(), np.where(mismatches)[0][:32])
        # A physical page is one display image. A small edit should only repaint
        # the changed page, even though Typst supplies a fresh set of SVGs.
        imported = cwd / "previous"
        imported.mkdir()
        revised = cwd / "revised"
        revised.mkdir()
        fixture = (cwd / "sheet-1.svg").read_bytes()
        for d in (imported, revised):
            for n in (1, 2):
                (d / f"sheet-{n}.svg").write_bytes(fixture)
        physical = dict(cfg, dynamic=False, slice_rows=32)
        paint(imported, physical, workers=1)
        second = revised / "sheet-2.svg"
        second.write_bytes(fixture.replace(b"</svg>", b"<desc>changed</desc></svg>"))
        paint(revised, dict(physical, previous=str(imported)), workers=3)
        assert (revised / "page-1.png").samefile(imported / "page-1.png")
        assert not (revised / "page-2.png").samefile(imported / "page-2.png")
        assert (revised / "page-2.png").read_bytes() == (imported / "page-2.png").read_bytes()
        print("Paper placement, embedded image and stitched RGBA match")

if __name__ == "__main__":
    main()
