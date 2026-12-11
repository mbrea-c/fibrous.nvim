"""Check actual Typst text, artwork, stable marks, and pixel-exact Dynamic joins."""

from pathlib import Path
import subprocess
import tempfile
import sys
import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "typeset"))
from paint import paint
from svg import link_boxes
import xml.etree.ElementTree as ET
from paper import sample, ranked
import native_ink

assert round(sample("sample", "coffee", 0, "x"), 6) == 0.005206
assert round(sample("sample", "crease", 0, "y"), 6) == 0.616308
assert set(ranked("sample", "coffee", 0)[:2]) <= set(ranked("sample", "coffee", 0)[:6])
def main():
    svg = ET.fromstring('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 40">'
                        '<g transform="translate(12 3)"><a href="fibrous-link:2" transform="translate(4 7)">'
                        '<rect width="18" height="9"/></a></g></svg>')
    assert list(link_boxes(svg)) == [(2, 16, 10, 18, 9)]
    with tempfile.TemporaryDirectory() as temp:
        cwd = Path(temp)
        Image.new("RGB", (100, 48), "#1373af").save(cwd / "art.png")
        source = (
            "#set page(width: 120pt, height: auto, margin: 0pt, fill: none)\n"
            "#set text(size: 11pt)\n"
            "An actual *typeset* paragraph with a long sentence.\n\n"
            '#image("art.png",width: 74pt)\n\n'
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
        if native_ink.library:
            library = native_ink.library
            try:
                native_ink.library = None
                reference = render(295, 1)
            finally:
                native_ink.library = library
            difference = np.abs(whole.astype(int) - reference.astype(int))
            assert difference.max() <= 1, ("native material differs", difference.max())
        assert np.any(np.all(whole == [19, 115, 175], axis=2)), "image colour changed"
        assert np.any(np.all(whole == [35, 91, 164], axis=2)), "coloured text lost its ink"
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
