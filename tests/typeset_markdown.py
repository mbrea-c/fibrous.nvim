"""Exercise the Markdown reader, filters, Typst writer and compiler together."""
from pathlib import Path
import json
import os
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET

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

---

> Ordinary **quote**.
>
> > Nested quotation.

> [!NOTE] Same-line **note**.

> [!IMPORTANT]
> Keep this detail.

> [!WARNING]  Watch out.

> [!CAUTION]
> Take care.

> \[!NOTE] Escaped marker.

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
for kind in ("note", "tip", "important", "warning", "caution"):
    assert doc.count(f'#docshow-alert("{kind}")[') == 1, kind
assert "#strong[note]" in doc and "#footnote[" in doc and "#strike[" in doc
assert doc.count("#quote(block: true)") == 3, "ordinary, nested and escaped-marker quotes"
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
    links = Path(tmp) / "links.json"
    linked = subprocess.check_output(cmd, input="# Intro\n\n[one][r], [`two`](#intro)\n\n[r]: https://example.org/a\n",
                                     text=True, env={**os.environ, "FIBROUS_TYPESET_LINKS": str(links)})
    metadata = json.loads(links.read_text())
    assert metadata["urls"] == ["https://example.org/a", "#intro"], metadata
    assert metadata["headings"]["intro"] == 1, metadata
    assert 'fibrous-link:1' in linked and 'fibrous-link:2' in linked
    # Inline code in a link keeps the link ink and underline.
    styles = ('#show raw.where(block: false): set text(fill: rgb("#993311"))\n'
              '#show link: set text(fill: rgb("#205ca8"))\n')
    subprocess.run(["typst", "compile", "-", f"{tmp}/linked.svg"],
                   input=styles + linked, text=True, check=True)
    painted = Path(tmp, "linked.svg").read_text()
    assert 'stroke="#205ca8"' in painted and 'fill="#993311"' not in painted
    diagram = "```mermaid\nflowchart LR\nA[Open preview] --> B{Ready?}\nB -->|Yes| C[Render]\n```\n"
    sequence = "```mermaid\nsequenceDiagram\nAlice->>Bob: Hello\n```\n"
    cache = Path(tmp, "diagrams")
    env = {**os.environ, "FIBROUS_TYPESET_DIAGRAM_CACHE": str(cache)}
    diagrams = subprocess.check_output(cmd, input=diagram * 2 + sequence, env=env, text=True)
    assert diagrams.count("#let fibrous-diagram-") == 2 and "flowchart LR" not in diagrams
    subprocess.run(["typst", "compile", "-", f"{tmp}/diagrams.svg"], input=diagrams, text=True, check=True)
    assert len(list(ET.parse(f"{tmp}/diagrams.svg").iter("{http://www.w3.org/2000/svg}image"))) >= 3
    # Prove a second Pandoc process uses the disk cache even without a renderer.
    missing = {**env, "FIBROUS_TYPESET_MMDR": str(Path(tmp, "missing"))}
    assert diagrams == subprocess.check_output(cmd, input=diagram * 2 + sequence, env=missing, text=True)
    uncached = subprocess.check_output(cmd, input=diagram.replace("Ready?", "Edited?"), env=missing, text=True)
    assert "flowchart LR" in uncached
    for fill in ("111111", "eeeeee"):
        source = f'#set text(fill: rgb("#{fill}"))\n' + doc
        subprocess.run(["typst", "compile", "-", f"{tmp}/page-{{p}}.svg"], input=source, text=True, check=True)
        paths = ET.parse(f"{tmp}/page-1.svg")
        rails = [p.get("fill") for p in paths.iter("{http://www.w3.org/2000/svg}path")]
        titles = {p.get("fill") for p in paths.iter("{http://www.w3.org/2000/svg}use")}
        accents = ({"#205ca8", "#227248", "#7342a0", "#885b13", "#a53436"} if fill == "111111"
                   else {"#86baff", "#75d5a0", "#c9a4ff", "#edc371", "#ff9998"})
        assert accents <= set(rails) & titles, "alert titles and rails need five distinct inks"
        assert rails.count("#" + fill + "7a") >= 3, "missing plain or nested quote rail"
        # Isolate Markdown rules from math glyphs and footnote decorations.
        rules = subprocess.check_output(cmd, input="| A | B |\n|---|---|\n| x | y |\n\n---", text=True)
        rule_page = f'#set page(width: 200pt, height: 100pt, margin: 0pt)\n#set text(fill: rgb("#{fill}"))\n' + rules
        subprocess.run(["typst", "compile", "-", f"{tmp}/rules.svg"], input=rule_page, text=True, check=True)
        svg = ET.parse(f"{tmp}/rules.svg")
        pens = [p.get("stroke") for p in svg.iter() if p.get("stroke")]
        assert pens and all(p.startswith("#" + fill) for p in pens), pens
        parents = {node: parent for parent in svg.iter() for node in parent}
        vertical = set()
        for line in (p for p in svg.iter() if p.get("stroke")):
            x = 0
            node = line
            while node is not None:
                translation = re.match(r"translate\(([-.\d]+)", node.get("transform", ""))
                if translation:
                    x += float(translation[1])
                node = parents.get(node)
            if re.search(r"v [-.\d]+", line.get("d")):
                vertical.add(round(x, 1))
                continue
            width = float(re.search(r"h ([-.\d]+)", line.get("d"))[1])
            assert abs(x + width / 2 - 100) < 0.5, "off-centre rule in 200pt column"
        assert len(vertical) == 3, ("table needs left, inner and right rules", vertical)
        marks = json.loads(subprocess.check_output(
            ["typst", "query", "-", "<docshow-anchor>", "--field", "value"], input=source, text=True))
        assert any(m["line"] == 1 for m in marks) and len(marks) >= 4, marks
    for size, body in [(9, "A first line.\n\nNext line."), (18, "# First heading\n\nNext line.")]:
        marked = subprocess.check_output(cmd, input=body, text=True,
            env={**os.environ, "FIBROUS_TYPESET_MARKER": "1"})
        prefix = (f'#set page(width: 180pt, margin: 0pt)\n#set text(size: {size}pt)\n'
                  '#let fibrous-marker-color = rgb("#bc6543")\n#show: body => pad(left: 1.15em, body)\n')
        subprocess.run(["typst", "compile", "-", f"{tmp}/marked.svg"], input=prefix + marked, text=True, check=True)
        svg = ET.parse(f"{tmp}/marked.svg")
        marker = next(p for p in svg.iter() if p.get("fill") == "#bc6543")
        parent = next(g for g in svg.iter() if marker in list(g))
        baseline = float(parent.get("transform").removeprefix("translate(").rstrip(")").split()[1])
        first = next(g for g in svg.iter() if g.get("transform", "").startswith("matrix(1 0 0 -1 "))
        text_baseline = float(first.get("transform").rstrip(")").split()[-1])
        assert abs(baseline - text_baseline) < 0.01, (baseline, text_baseline)
