"""Exercise the Markdown reader, filters, Typst writer and compiler together."""
from pathlib import Path
import json
import os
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
    # Read fenced code from the parsed document. A nested fence keeps its
    # original text, while fenced math still goes through the math writer.
    payload = '  local s = "#panic(\\"oops\\")"  -- π'
    nested = "> ~~~lua\n> " + payload + "\n> ~~~\n\n```unknown-lang\n  a&b\n```\n"
    sidecar = Path(tmp) / "fences.json"
    preview = subprocess.check_output(cmd, input=markdown + "\n" + nested, text=True,
                                      env={**os.environ, "FIBROUS_TYPESET_FENCES": str(sidecar)})
    entries = json.loads(sidecar.read_text())
    assert entries == [{"language": "lua", "text": payload},
                       {"language": "unknown-lang", "text": "  a&b"}], entries
    assert "#fibrous-fences.at(0)" in preview and "#fibrous-fences.at(1)" in preview
    assert "#fibrous-fences" not in subprocess.check_output(cmd, input=nested, text=True)
    for fill in ("111111", "eeeeee"):
        source = f'#set text(fill: rgb("#{fill}"))\n' + doc
        subprocess.run(["typst", "compile", "-", f"{tmp}/page-{{p}}.svg"], input=source, text=True, check=True)
        marks = json.loads(subprocess.check_output(
            ["typst", "query", "-", "<docshow-anchor>", "--field", "value"], input=source, text=True))
        assert any(m["line"] == 1 for m in marks) and len(marks) >= 4, marks
