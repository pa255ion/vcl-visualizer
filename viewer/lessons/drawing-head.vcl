# Drawing a head (docs/SPEC.md: ellipse, arc, divide, pen=, group fade, sphere + path in 3D).
# Light construction lines first, a confident line over them, then the guides
# fade; the ball on the right turns to show why the guide lines curve.
title "Drawing a head: ball and guides"
say "Every head starts as a ball, with a jaw hung underneath."
c1: circle -4,0.7 1.9 dash=true width=0.03 color=gray
& jaw: path -5.7,0.3 -5.1,-1.9 -4,-2.7 -2.9,-1.9 -2.3,0.3 smooth=true dash=true width=0.03 color=gray
say "Two guide lines: one down the middle, one across at the brow."
mid: line -4,2.8 -4,-2.9 dash=true width=0.03 color=gray
& brow: line -6.1,0.3 -1.9,0.3 dash=true width=0.03 color=gray
say "From hairline to chin, the face splits into thirds."
thirds: divide -7.6,1.68 -7.6,-2.45 n=3 labels="forehead,nose,chin"
guides: group c1 jaw mid brow
say "Now the confident lines, built on the guides."
face: ellipse -4,0 1.75,2.45 width=0.08 pen=taper
eyeL: ellipse -4.75,0.15 0.42,0.18 width=0.06 pen=taper
& eyeR: ellipse -3.25,0.15 0.42,0.18 width=0.06 pen=taper
nose: arc -4,-0.95 0.32 200..340 width=0.07 pen=taper
mouth: arc -4,-1.45 0.6 225..315 width=0.07 pen=brush
fade guides 0.2
say "The guides fade back; they did their job."
d: data python <<END
r = 1.62; cx, cy, cz = 4, 0.2, 1.6
t = np.linspace(0, 2 * np.pi, 73)
brow = np.round(np.column_stack([cx + r * np.cos(t), cy + 0 * t, cz + r * np.sin(t)]), 3)
mid = np.round(np.column_stack([cx + 0 * t, cy + r * np.sin(t), cz + r * np.cos(t)]), 3)
END
ball: sphere 4,0.2,1.6 1.6 color=#8796ab opacity=0.35
b1: path {d.brow} color=orange width=0.05
& b2: path {d.mid} color=cyan width=0.05
head: group ball b1 b2
say "On a ball, the same two lines wrap around it."
rot head 0,40,0 dur=2
say "Turn the head, and the middle line curves away from you."
rot head 20,40,0 dur=1.5
say "Tilt it up, and the brow line bends into a smile."
q_dh_1: quiz "The head tilts down. Which way does the brow line curve?" "Like a frown: its ends bend up" "Like a smile: its ends bend up" "It stays straight" answer=1 explain="Tilted down, you see the top of the ball, so the line around it arches like a frown."
