#let horizontalrule = context line(start: (25%, 0%), end: (75%, 0%), stroke: 0.65pt + text.fill)
$if(prompt-marker)$
#let fibrous-marker = context box(width: 0pt, height: 0pt,
  place(top + right, dx: -0.32em, dy: -0.60em,
    polygon(fill: fibrous-marker-color, stroke: none, (0pt, 0pt), (0.19em, 0pt),
      (0.49em, 0.30em), (0.19em, 0.60em), (0pt, 0.60em), (0.30em, 0.30em))))
$endif$
#let docshow-box(checked) = context {
  let pen = 0.85pt + text.fill
  box(width: 0.86em, height: 0.86em, baseline: 8%, radius: 0.12em,
    stroke: pen, inset: 0pt, if checked {
      place(top + left, line(start: (0.15em, 0.44em), end: (0.34em, 0.62em), stroke: pen))
      place(top + left, line(start: (0.34em, 0.62em), end: (0.70em, 0.21em), stroke: pen))
    })
}
#let docshow-task(checked, body) = {
  set block(spacing: 0.30em)
  list(marker: docshow-box(checked), body)
}
#show quote.where(block: true): it => context block(
  width: 100%, spacing: 0.50em, inset: (left: 0.85em, y: 0.12em),
  stroke: (left: 1.15pt + text.fill.transparentize(52%)), {
    set par(spacing: 0.50em)
    it.body
  })
#let docshow-alert(kind, title, body) = context {
  let (r, g, b, ..) = rgb(text.fill).components()
  let dark = 0.299 * r + 0.587 * g + 0.114 * b > 55%
  let tones = (
    note: ("205ca8", "86baff"), tip: ("227248", "75d5a0"),
    important: ("7342a0", "c9a4ff"), warning: ("885b13", "edc371"),
    caution: ("a53436", "ff9998"),
  )
  let accent = rgb(tones.at(kind).at(if dark { 1 } else { 0 }))
  block(width: 100%, inset: (left: 0.85em, y: 0.14em), stroke: (left: 1.6pt + accent), {
    set par(spacing: 0.32em)
    text(fill: accent, weight: "bold", title)
    parbreak()
    body
  })
}
#show: doc => context {
  let rule = text.fill.transparentize(68%)
  set table(inset: (x: 0.55em, y: 0.32em), stroke: 0.45pt + rule)
  set table.hline(stroke: 0.85pt + text.fill.transparentize(25%))
  show table: it => align(center, it)
  doc
}
#show figure.where(kind: table): set figure.caption(position: top)
#show link: it => context {
  let ink = text.fill
  show raw.where(block: false): set text(fill: ink)
  underline(it)
}
$if(title)$
#align(center)[#text(size: 1.5em, weight: "bold")[$title$]]
$endif$

$body$
