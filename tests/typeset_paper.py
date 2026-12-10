"""Check actual Typst text, artwork, stable marks, and pixel-exact Dynamic joins."""

from pathlib import Path
import subprocess
import tempfile
import sys
import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "typeset"))
from paint import paint
from paper import sample, ranked

assert round(sample("sample", "coffee", 0, "x"), 6) == 0.005206
assert round(sample("sample", "crease", 0, "y"), 6) == 0.616308
assert set(ranked("sample", "coffee", 0)[:2]) <= set(ranked("sample", "coffee", 0)[:6])
def main():
    with tempfile.TemporaryDirectory() as temp:
        cwd = Path(temp)
        Image.new("RGB", (100, 48), "#1373af").save(cwd / "art.png")
        source = (
            "#set page(width: 120pt, height: auto, margin: 0pt, fill: none)\n"
            "#set text(size: 11pt)\n"
            "An actual *typeset* paragraph with a long sentence.\n\n"
            '#image("art.png",width: 74pt)\n\n'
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
        assert np.any(np.all(whole == [19, 115, 175], axis=2)), "image colour changed"
        mismatches = np.any(whole != slices, axis=2)
        assert not mismatches.any(), (mismatches.sum(), np.where(mismatches)[0][:32])
        print("Paper placement, embedded image and stitched RGBA match")

if __name__ == "__main__":
    main()
