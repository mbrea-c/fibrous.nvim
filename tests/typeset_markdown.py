"""Exercise the Markdown reader, filters, Typst writer and compiler together."""
from pathlib import Path
import json
import subprocess
import tempfile

assets = Path(__file__).resolve().parents[1] / "typeset"
markdown = r"""- [x] **done**
- [ ] pending
  - [X] nested
- \[x\] escaped
- `[x]` literal

3. [X] numbered
4. ordinary

| Name | Count |
| :--- | ----: |
| Apples | 12 |

> [!TIP]
> Keep this ~~handy~~ note.[^sample]

[^sample]: The footnote.

```math
a^2 + b^2 = c^2
```
"""
cmd = ["pandoc", "--from", "commonmark_x+sourcepos+tex_math_dollars+tex_math_gfm",
       "--to", "typst", "--template", str(assets / "preview.typ"),
       "--lua-filter", str(assets / "positions.lua")]
doc = subprocess.check_output(cmd, input=markdown, text=True)
assert doc.count("#docshow-task(true)[") == 2 and doc.count("#docshow-task(false)[") == 1, doc
assert "#docshow-box(true)" in doc and "numbered" in doc
assert r"\[x\] escaped" in doc and '`[x]`' in doc
assert all(token in doc for token in ("table.header([#strong[Name]", "#strong[Count]", "right,")), doc
assert "#docshow-alert[" in doc and "#footnote[" in doc and "#strike[" in doc
assert "```math" not in doc
with tempfile.TemporaryDirectory() as tmp:
    for fill in ("111111", "eeeeee"):
        source = f'#set text(fill: rgb("#{fill}"))\n' + doc
        subprocess.run(["typst", "compile", "-", f"{tmp}/page-{{p}}.svg"], input=source, text=True, check=True)
        marks = json.loads(subprocess.check_output(
            ["typst", "query", "-", "<docshow-anchor>", "--field", "value"], input=source, text=True))
        assert any(m["line"] == 1 for m in marks) and len(marks) >= 4, marks
