#let horizontalrule = line(start: (25%, 0%), end: (75%, 0%))
#set table(inset: 5pt, stroke: none)
#show figure.where(kind: table): set figure.caption(position: top)
$if(title)$
#align(center)[#text(size: 1.5em, weight: "bold")[$title$]]
$endif$

$body$
