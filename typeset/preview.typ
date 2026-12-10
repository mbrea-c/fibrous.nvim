#let horizontalrule = line(start: (25%, 0%), end: (75%, 0%))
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
#let docshow-alert(body) = context block(
  width: 100%, inset: (left: 0.8em), stroke: (left: 1.4pt + text.fill), body)
#show: doc => context {
  let rule = text.fill.transparentize(68%)
  set table(inset: (x: 0.55em, y: 0.32em), stroke: (bottom: 0.45pt + rule))
  set table.hline(stroke: 0.85pt + text.fill.transparentize(25%))
  show table: it => block(width: 100%, align(left, it))
  doc
}
#show figure.where(kind: table): set figure.caption(position: top)
$if(title)$
#align(center)[#text(size: 1.5em, weight: "bold")[$title$]]
$endif$

$body$
