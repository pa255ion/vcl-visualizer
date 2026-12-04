# Sketches (docs/SPEC.md §4.7): inline SVG drawn like a pen, stroke by stroke,
# then filled. Every id= is a part: hl it, point at it, ask about it.
title "Parts of a flower"
f: sketch -2.5,-0.3 size=5 <<END
<svg viewBox="0 0 200 240">
  <path id="stem" d="M100 120 C 96 160, 104 190, 100 235" stroke="#7cc46a" stroke-width="5" fill="none"/>
  <path id="leaf" d="M100 185 C 125 160, 160 165, 170 172 C 150 195, 120 200, 100 185 Z" stroke="#7cc46a" stroke-width="3" fill="#3f9e45" fill-opacity="0.6"/>
  <g id="petals" stroke="#ff8ec2" stroke-width="3" fill="#ff5fa8" fill-opacity="0.55">
    <ellipse cx="100" cy="62" rx="20" ry="36"/>
    <ellipse id="petal" cx="100" cy="62" rx="20" ry="36" transform="rotate(72 100 98)"/>
    <ellipse cx="100" cy="62" rx="20" ry="36" transform="rotate(144 100 98)"/>
    <ellipse cx="100" cy="62" rx="20" ry="36" transform="rotate(216 100 98)"/>
    <ellipse cx="100" cy="62" rx="20" ry="36" transform="rotate(288 100 98)"/>
  </g>
  <circle id="disc" cx="100" cy="98" r="16" stroke="#ffd27a" stroke-width="3" fill="#ffb300"/>
</svg>
END
say "Here is a flower, drawn the way you might sketch one."
t1: text 2.2,0.9 "petals: attract insects" size=0.4 align=left
& hl f.petals
arrow t1.left f.petal color=pink
say "The petals draw in the insects that carry pollen."
t2: text 2.2,-0.4 "disc: pollen" size=0.4 align=left
& hl f.disc
arrow t2.left f.disc color=yellow
say "In the middle, the disc holds the pollen."
q_sk_1: pick "Which part carries water up from the roots?" f.stem f.leaf f.petals answer=1 explain="The stem: its tubes carry water up to the leaves and flower."
