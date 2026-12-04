# VCL — Visual Communication Language, v0.1

VCL is a line-oriented, streamable command language for drawing and animating
explanatory visuals in a shared 3D space while a teacher (usually an LLM) talks.

Design goals, in priority order:

1. **An LLM can write it reliably, mid-conversation.** Few rules, no nesting,
   no arithmetic required, names instead of coordinates wherever possible.
2. **Streamable.** Every line is a complete command and runs the moment its
   newline arrives. Nothing ever waits for "the end of the program".
3. **Fail soft.** A bad line is skipped and reported; the rest of the lesson
   keeps playing. Errors are precise enough to feed back to the model.
4. **Renderer-agnostic.** Text compiles to a small JSON IR (see
   [IR.md](IR.md)). The WebXR viewer is one consumer; a Unity client is another.

## 1. Lexical structure

```
[&] [name:] op  positional...  key=value...   # comment
```

| Piece | Meaning |
|---|---|
| `&` | Run in **parallel** with the previous command instead of after it. |
| `name:` | Give the created entity a name so later lines can refer to it. Names are `[A-Za-z_][A-Za-z0-9_]*`. Reusing a name replaces the old entity. |
| `op` | The opcode (table below). |
| positional | Arguments in the order the op defines. |
| `key=value` | Optional named arguments, any order, after or between positionals. |
| `# ...` | Comment: `#` at the start of a line, or `#` followed by a space. (`#f80` is a colour.) |

Blank lines are ignored. A quoted string stays on one line (`\n` makes a
newline). For multi-line text, end the command with `<<TAG` (any name, usually
`END`): the following lines, up to a line containing only `TAG`, become the
command's last string argument, verbatim. For an op taking several strings
(`table`, `wave`) each non-empty line is one string. Inside a block nothing is
interpreted, not even ```` ``` ```` in mixed mode.

```
c: code 0,0 lang=c <<END
int main(void) {
    return 0;
}
END
```

### Value forms

| Form | Examples | Notes |
|---|---|---|
| number | `2`  `-0.5`  `1e-3` | |
| vector | `1,2`  `1,2,3` | no spaces; a missing z is 0 |
| point | `1,2` or `a` or `a.top` or `a.top+0,0.4` | a vector, or a reference to an entity, optionally an anchor and a `+offset` |
| string | `"Hello \"world\""` | escapes: `\"` `\\` `\n`; a closing quote must be followed by a space or the end of the line (`"a": "b"` is an error). UTF-8 is fine on the board (`"τ ≈ 4.7 µs"`); in speech (`say`, prose) write symbols as words, because the robot voice skips them |
| colour | `#f80`  `#ff8800`  `blue` | named: `red orange yellow green teal cyan blue purple pink white gray black brown` |
| range | `-3..3` | |
| bool | `true false on off yes no 1 0` | |

Anchors: `center top bottom left right front back start end`, plus **pins**:
named connection points of parts (`R1.a`, `U1.y`), block ports (`cpu.clk`),
code lines (`c.L3`), table rows (`t.R2`), timing-diagram signals (`w.clk`),
and the parts of `nn`, `grid`, `bits` and chart ops (§4.4, §4.8).
The parser knows every entity's pins and rejects unknown ones with a list of
the valid names.

| Pin | Where it is | Faces |
|---|---|---|
| part pin | the end of the pin's lead | outward along the lead |
| block port | on the box edge, at the port's tick | out of that side |
| code line `L3`, table row `R2` | right edge of the panel, level with the line/row | right |
| wave signal | right end of the signal's trace | right |

So `arrow note.left c.L3` points at line 3 from the right. A wave signal's pin
is its name with a trailing bus range dropped and other non-identifier
characters turned into `_`: `"clk"` → `w.clk`, `"d[7:0]"` → `w.d`,
`"FIFO write"` → `w.FIFO_write`, `"3v3"` → `w.s3v3`.
`start`/`end` are the endpoints of lines, arrows and paths (for anything else
they mean `left`/`right`). Anchors are resolved by the renderer at the moment
the command runs, so they follow entities that have moved.

## 2. Space

All coordinates are in **board units**. The board is a virtual whiteboard in
front of the learner: `x` from −8 (left) to 8 (right), `y` from −4.5 (bottom)
to 4.5 (top), origin at the centre. `+z` comes out of the board toward the
learner, so 3D objects can float in front of it. One unit is about 15 cm.

`board W,H[,D]` resizes the board to W×H units (x −W/2…W/2, y −H/2…H/2; width
8–40, height 4.5–24). It grows sideways and upwards: the bottom edge stays put.
D > 0 (up to 24) adds a **stage**: a floor D units deep at the board's foot,
for 3D content that comes toward the learner (z from 0 to D, standing on
y = −H/2). Bare `board` goes back to 16,9 with no stage. `clear` keeps the
board's size; the off-board lint follows it. The desktop viewer moves its
camera so the whole board stays in view.

`on=AXES` on any drawing op means "my coordinates are data coordinates of that
axes", and the entity becomes a child of the axes (it moves with them).

## 3. Time

Every command has a duration (`dur=`, seconds). The renderer keeps a timeline
cursor:

* A normal command starts when the previous command finishes (or now, if the
  stream has fallen behind real time), and moves the cursor to its own end.
* A command prefixed with `&` starts at the same time as the previous one.
* Lines between `par` and `end` (each alone on its line) all start together,
  as if every command after the first had `&`. The command after `end` waits
  for the longest of them. Blocks don't nest; a block left open closes at the
  end of its ```` ```vcl ```` fence (with a warning).
* `wait N` moves the cursor N seconds forward.
* `say` lasts as long as it takes to speak (≈ 0.4 s per word) unless `dur=` is given.
  A renderer with real speech synthesis replaces that estimate with the audio's
  length (the WebXR viewer does).

So a lesson reads like a script: one beat after another, with `&` or
`par` … `end` to bundle things that should happen together.

```
par
c1: plot L1 "sin(3t)" "sin(2t)" t=0..6.2832 dur=4
c2: plot L2 "sin(5t)" "sin(4t)" t=0..6.2832 dur=4
text 0,-2 "two at once"
end
say "Both curves were drawn together."
```

A **step** is a sentence (a `say` without `&`) or a question (§4.10), with
everything up to the next one. Viewers let the learner pause, skip to the
next step, go back a step, and play step by step: then each step after the
first of a burst waits for the learner (Space, a button or the VR trigger).

`ease=` controls animation curves: `linear in out inout` (default `inout`).

## 4. Opcodes

`P` point · `N` number · `V` vector · `S` string · `C` colour · `R` range ·
`ID` existing name · `…` repeatable.

### 4.1 Common keys

Every drawing op accepts: `color=C` `opacity=N` `fx=draw|fade|grow|pop|none`
(entrance effect) `label=S` `on=ID` `dur=N` `ease=`. Every other op accepts
`dur=` and `ease=`. Unknown keys produce a warning and are ignored.

### 4.2 Flow and talk

| Op | Arguments | Effect |
|---|---|---|
| `wait` | `N` | Pause the timeline. |
| `say` | `S` | The teacher says this (subtitle + speech bubble; TTS later). |
| `point` | `[P]` | The teacher looks and points at a point/entity; no argument stops pointing. |
| `title` | `S` | Heading across the top of the board. Replaces the previous title. |
| `clear` | | Fade out everything on the board (its size stays). |
| `board` | `[V]` | Resize the board to W,H[,D] units (§2); bare `board` restores 16,9. |
| `par` … `end` | | Not ops but block lines: everything between starts together (§3). |
| `del` | `ID…` | Remove entities. |

### 4.3 2D drawing

| Op | Arguments | Keys |
|---|---|---|
| `pt` | `P` | `size=N` |
| `line` | `P P` | `width=N` `dash=bool` |
| `arrow` | `P P` | `width=N` `dash=bool` `head=end|both` |
| `path` | `P P…` | `width=N` `closed=bool` `smooth=bool` `dash=bool` |
| `poly` | `P P P…` | `fill=C` `width=N` `dash=bool` (filled polygon) |
| `rect` | `P V` | centre, size `w,h`; `fill=C` `width=N` `dash=bool` `radius=N` |
| `circle` | `P N` | centre, radius; `fill=C` `width=N` `dash=bool` |
| `ellipse` | `P V` | centre, radii `rx,ry`; `rot=deg` (turned counter-clockwise) `fill=C` `width=N` `dash=bool` |
| `arc` | `P N R` | centre, radius, `from..to` in degrees (0 is right, 90 up; counter-clockwise, so `300..420` crosses 0); `head=end\|start\|both` (arrow heads, for turning) `width=N` `dash=bool`. Anchors `start`, `end` |
| `angle` | `P P P` | marks the angle at the middle point between the other two; `radius=N` `right=bool` `width=N` `dash=bool` |
| `pen=` | | on `line`, `arrow`, `path`, `poly`, `rect`, `circle`, `ellipse`, `arc` and `sketch` (all its strokes): `even` (default), `taper` (thins to points at both ends, like an inked line; the moving tip tapers while it is drawn), `brush` (tapers, and swells and eases like pen pressure). A tapered stroke is solid (`dash` is ignored, with a warning); a 3D path stays even |
| `divide` | `P P` | a segment split into equal parts with a tick at each division: `n=N` parts (default 2) `labels="a,b,c"` (one per part, beside it) `tick=N` (length, default 0.25) `segment=false` (ticks only) `width=N` `dash=bool`. Pins `P0`…`Pn` (`d.P1`), so other things can line up with them |
| `text` | `P S` | `size=N` (cap height, default 0.5) `align=left|center|right` |
| `tex` | `P S` | LaTeX; `size=N` |
| `node` | `P S` | labelled shape for diagrams; `shape=circle|box|pill|none` `fill=C` `size=N` |
| `edge` | `ID ID` | connects two nodes border-to-border; `dir=fwd|back|both|none` `bend=N` `width=N` `dash=bool` |
| `img` | `P S` | image URL; `size=N` (width) |

### 4.4 Graphs

| Op | Arguments | Keys |
|---|---|---|
| `axes` | `P` | centre; `x=R` `y=R` `z=R` (z makes them 3D) `size=V` (extent in board units) `grid=bool` `ticks=bool` `xticks=bool|"v,v,…"` `yticks=bool|"v,v,…"` `xlog=bool` `ylog=bool` `xlabel=S` `ylabel=S` `zlabel=S` |
| `plot` | `ID S [S [S]]` | on axes ID: one string `y=f(x)`; two strings `x(t), y(t)`; three strings `x(t), y(t), z(t)`. `x=R` or `t=R` domain; `width=N` `dash=bool` (e.g. a fit or estimate next to data) `step=bool` (a staircase) |
| `surf` | `ID S` | surface `z=f(x,y)` on 3D axes; `x=R` `y=R` `res=N` `fill=C` `wire=bool` |

| `contour` | `ID S` | contour lines of `z=f(x,y)` on 2D axes; `levels=N` (default 8, evenly between the lowest and highest value) `res=N` (grid, default 64) `x=R` `y=R` `width=N`; coloured low→high unless `color=` |
| `bars` | `ID S` | bar chart: `"y y y"` (at x = 1, 2, 3…) or `"x,y x,y"`; `x,y1/y2/y3` stacks; `width=N` (bar width in data units, default 0.6 of the spacing) `labels="a,b,c"` (category names under the bars; give the axes `xticks=false`) `series="p,q,r"` (legend for stacks). Parts/pins `B1…` |
| `hist` | `ID S` | histogram of the values in the string; `bins=N` (default Sturges) `range=R` (default min..max) `density=bool`. Parts/pins `B1…` |
| `scatter` | `ID S` | points `"x,y x,y …"` (`x,y,z` on 3D axes); `size=N` (dot radius, default 0.09). Pins `P1…` |
| `errbar` | `ID S` | intervals `"x,lo..hi"` or with an estimate `"x,y,lo..hi"`; `horiz=true` makes them horizontal (the first number is then the row's y, the estimate an x: a forest plot); `cap=N` `size=N` (dot) `width=N`. Pins `E1…` |
| `band` | `ID` | shaded band with dashed edges: `y=lo..hi` (horizontal), `x=lo..hi` (vertical) or both (a box); `fill=C`; `label` sits inside its top-left corner. For margins (equivalence bounds) and regions |

`plot … step=true` draws a staircase: flat runs and vertical risers at the
jumps, located exactly (`plot ax "round(4x)/4" step=true` for a quantiser).
`axes … xticks=false` (or `yticks=false`) hides the numbers along one axis only;
`xticks="0.75,1,1.25,2"` ticks, labels and grids exactly those values instead.
`axes … xlog=true` (and/or `ylog=true`, 2D axes only) makes an axis
logarithmic: the range must be positive (`x=0.5..4`, `y=0.001..1000`), ticks
fall on powers of ten (or 1-2-5 / 1…9 multiples over a short range, tiny and
huge ones written 10⁻⁵), and everything on the axes (plots, points, bars,
intervals, bands) is placed by log10 of its value. Plots are sampled evenly in
log x. Ratio CIs and equivalence margins: `axes … x=0.5..4 xlog=true
xticks="0.5,0.8,1,1.25,2,4"` with `errbar … horiz=true` and `band … x=0.8..1.25`.
Bars count from 0 and are clipped to the y range, so on a log axis (or one
not showing 0) they rise from its low end to their value. `contour` doesn't support log axes.

Data strings may be given as a `<<END` block instead (one or more items per
line). The parser checks them: wrong counts and bad numbers are errors.

Expressions use `x y t`, `+ - * / ^`, implicit multiplication (`2x`, `3(x+1)`),
`pi e`, and `sin cos tan asin acos atan atan2 sinh cosh tanh sqrt abs exp ln
log log2 floor ceil round min max pow sign mod`.

### 4.5 3D

| Op | Arguments | Keys |
|---|---|---|
| `box` | `P V` | centre, size `w,h,d` |
| `sphere` | `P N` | centre, radius |
| `cyl` | `P P N` | from, to, radius (rods, bonds, columns) |
| `model` | `P S` | glTF/GLB URL; `size=N` |

3D ops also take `wire=bool`.

### 4.6 Engineering diagrams

| Op | Arguments | Keys / pins |
|---|---|---|
| `part` | `P KIND` | `rot=N` (degrees, counter-clockwise) `flip=bool` `value=S` `size=N`. Kinds and pins: `resistor capacitor inductor vsource isource battery switch` (a, b) · `diode led` (a, k) · `ground vdd` (a) · `npn pnp` (b, c, e) · `nmos pmos` (g, d, s) · `opamp` (inp, inn, out) · `and or nand nor xor xnor` (a, b, y) · `not buf` (a, y) · `dff` (d, clk, q, qn) · `mux2` (a, b, s, y). Two-pin parts lie along x with `a` on the left. |
| `wire` | `P P…` | right-angle route through the points; pins are left along their direction. `route=auto\|hv\|vh\|direct` `dot=none\|start\|end\|both` (junction dots) `arrow=bool` `bus=N` (slash + width) `width` `dash` |
| `block` | `P V [S]` | box of size `w,h` with a title; `in=` `out=` `top=` `bottom=` comma-separated port names become pins on that side. `flip=true` puts inputs on the right and outputs on the left, for rows that flow right to left (the return path of a U-shaped pipeline). Warns when too small for its title and ports. |
| `frame` | `ID…` | dashed, titled boundary around entities that follows them; `title=S` `pad=N` `fill=C`. Frames can contain frames. |

### 4.7 Panels

| Op | Arguments | Keys |
|---|---|---|
| `code` | `P S` | syntax-highlighted source (`<<END` block); `lang=` (c cpp zig rust python js ts java go verilog vhdl haskell (hs, clash) asm sh…) `title=S` `lines=bool` `focus=R` (highlight lines, dim the rest; `set c focus=` moves it) `size=N` (line height, default 0.48). Pins `L1…` |
| `table` | `P S…` | one string per row, cells split by `\|`; `header=bool` (default true) `focus=R` (data rows) `size=N` (row height, default 0.65). Pins `R1…` |
| `wave` | `P S…` | timing diagram, one row per signal: `"name: pattern [\| labels]"` with `0 1` levels, `z` high-Z, `x` unknown, `.` repeat, `=` (or `2`–`9`) a bus value named by the next label, `p`/`n` one clock period. `step=N` `size=N`. Pins: signal names (see §1). |
| `svg` | `P S` | URL or inline markup (`<<END`), rasterized sharply; `size=N` (width) |

`model` loads glTF/GLB, STL (CAD, Z-up) and OBJ by file extension, scaled to
`size` (largest dimension). With `vcl serve --assets DIR` your own files are
at `assets/…`.

### 4.8 Diagrams with parts

| Op | Arguments | Keys / parts |
|---|---|---|
| `nn` | `P S` | neural network: layer sizes `"4,6,6,3"`, layers left to right, neighbouring layers fully connected. `size=w,h` (default 2.6 per layer gap × 4) `labels="x,h,y"` (under the layers) `edges=dense\|none` `max=N` (layers bigger than N, default 8, show their first 3 and last 2 neurons around ⋮, with the size in the label) `pairs=true` (each neuron gets a small error node beside it, for predictive coding) `feedback=true` (dashed edges back from each layer to the previous one's error nodes, or neurons). Parts: `n.L1` layer 1 (`L0` is the input), `n.L1_3` its neuron 3 (1-based; `L0_196` in a collapsed layer of 196), `n.L1_3e` that neuron's error node, `n.E1` the edges into layer 1, `n.F1` the feedback edges out of layer 1. Pins: those, plus `L1_top`/`L1_bottom` above and below a layer |
| `grid` | `P V S` | heatmap: `rows,cols` then rows×cols numbers (spaces, commas or new lines; `<<END` with one row per line reads well). `size=w,h` (default: cells up to 0.45, within 8×6) `cmap=gray\|div\|heat` (default `gray`, or `div` (blue-white-red around 0) when there are negatives) `range=R` (colour limits) `text=true` (print the numbers). Parts: `g.r2` row, `g.c3` column, `g.r2c3` cell (1-based). Pins: `r2` at a row's left end, `c3` at a column's top, `r2c3` at a cell's centre. `set g text="…"` gives it new values (same count) |
| `sketch` | `P S` | a drawing in inline SVG (`<<END`, starting `<svg viewBox="0 0 W H">`), drawn like a pen: outlines traced in document order at an even pace, each fill fading in after its outline. `size=N` (width, default 4; the height follows the viewBox). Shapes: path, circle, ellipse, rect, line, polyline, polygon, with transforms, fill, stroke, stroke-width and opacities, inherited through `<g>`; no text, gradients, images or `<use>` (use `svg` for detailed art, and `text` or `label=` for words). Near-black becomes chalk white on the dark board; a shape with no fill or stroke is a chalk outline; `color=C` draws it all in C (fills keep their opacity), handy for variants of a kept drawing. Its length sets `dur` (about 0.3 s a shape, 1.5–8 s). Parts: each `id=` (plain names, not an anchor such as `center` or `top`), with everything inside it; a shape inside nested ids is in each part. Pins: each part's centre, and its first and last points (`f.eye_start`, `f.eye_end`). `on=f` places things in its SVG coordinates (`pt 120,80 on=f`, `arrow 6,3 120,80 on=f`), and they move with it. `stroke-dasharray` draws dashed |
| `bits` | `P S` | bit fields: one character per bit, fields split by `\|` (`"s\|iiii\|fffffff"` is Q4.7 with a sign bit). `values="0\|0011\|0100000"` (0, 1 or x per bit; without it the pattern's letters show, dimmed) `labels="sign,integer,fraction"` (one per field, under braces) `size=N` (box width, default 0.55, within 14 overall) `index=bool` (bit numbers above, default true). Parts: `b.b0`… single bits (b0 is the least significant, on the right), `b.F1`… fields, and each label as a name (`b.fraction`). `set b text="1\|0011\|…"` changes the values |

`hl`, `color` and `fade` take parts as well as names: `hl n.L1_3`, `color n.E2
red`, `fade n.L0 0.3`, `color g.r2c3 yellow`, `hl b.sign`, `color bars1.B2
pink`. The parser lists the valid parts when one is misspelled.

### 4.8a Define once, use many times

```
def flower sketch size=3 <<END
<svg viewBox="0 0 200 240"> … </svg>
END
f1: use flower -4,0
f2: use flower 3,-1 size=2 label="a smaller one"
hl f1.petals f2.stem
```

`def NAME OP [arguments…]` remembers a drawing: any op placed at a point
(`sketch`, `svg`, `text`, `tex`, `node`, `code`, `table`, `nn`, `block`, …), with
everything after its position, and its `<<END` block. It draws nothing; it is
checked as if placed at 0,0, so mistakes show on the `def` line. `[name:] use NAME
P [key=value…]` places it at P; keys given there replace the defined ones. Each
use is a separate entity with its own parts (`f1.petals`). Definitions outlive
`clear`, and defining a name again replaces it. A tutor's saved drawings (its
library) are definitions it loads into the server.

### 4.9 Change things

| Op | Arguments | Keys / effect |
|---|---|---|
| `move` | `ID P` | animate position (centre) to P; `on=AX` reads P in those axes' (or a figure's) data coordinates |
| `rot` | `ID V` | animate rotation to Euler degrees `x,y,z` |
| `scale` | `ID N` | animate uniform scale |
| `color` | `ID C` | animate colour (also of a part, §4.8) |
| `fade` | `ID N` | animate opacity (0 hides but keeps; also of a part) |
| `set` | `ID` | any of `pos=P rot=V scale=N color=C opacity=N text=S focus=R` |
| `hl` | `ID…` | brief highlight pulse; `color=C`; also parts (`hl n.L1_3`) and pins: a table row `t.R2` or code line `c.L3` glows across its width, any other pin (`R1.a`) gets a ring |
| `spin` | `ID V` | continuous rotation, degrees/second per axis; `0,0,0` stops |
| `group` | `ID…` | needs a name; bundles entities so they move, rotate and fade together (`fade guides 0.2` dims every member: construction lines under the final ones) |

### 4.10 Questions for the learner

A question stops the lesson until the learner answers it, shows whether they
were right (and `explain=`, if given), then continues when they press
Continue. Each answer is also sent to the server, which passes it on as an
`answer` event (IR.md), so a tutor can react to it. Name a question
(`q1: quiz …`) to label its answer. The name isn't an entity: nothing else can
refer to it.

| Op | Arguments | Keys |
|---|---|---|
| `quiz` | `S S…` | multiple choice: the question, then 2–8 options (or a `<<END` block, an option per line). `answer=N` is the right option's number (1 is the first); `answer=1,3` when several are right (the learner then ticks every right one). The viewer shows the options in a random order, so write `explain` without letters; an option naming others by letter ("A and B", "only C") keeps the whole list in order, and one pointing by place ("all of the above", "none of these") stays where it is. `explain=S` |
| `pick` | `S ID…` | the learner points at the right thing on the board: the question, then 2–12 entities, parts or pins (`n.L1`, `g.r2c3`, table rows `t.R2`, code lines `c.L3`, points `s.P3`, `f.E1`, part pins `R1.a`), each marked with a number. `answer=N` (or `N,N`) as for `quiz`. `explain=S` |
| `estimate` | `S R` | a slider over the range: `answer=N` is the right value, `tol=N` how close counts as right (default 5% of the range), `step=N` the slider's step, `unit=S`. `explain=S` |
| `recall` | `S S` | a flashcard: the prompt, then the answer, shown when the learner asks; they say themselves whether they knew it. `explain=S` |
| `match` | `S S…` | pair them up: the question, then 2–8 pairs written `"left\|right"`, right-hand sides all different. The card shows both columns shuffled; the learner presses a left item, then its partner. `extra="x\|y"`: right-hand decoys that match nothing (10 right-hand items at most). `explain=S` |
| `order` | `S S…` | put them in sequence: the question, then 3–8 steps **in the right order** (shown shuffled, never already in order); the learner presses them first to last. For procedures, derivations and chains of reasoning. `explain=S` |
| `fill` | `S S` | fill in the blanks: the question, then a text with 1–6 blanks written `[right\|wrong\|wrong]` (the right option first; 2–6 options, shown shuffled). `[x]` without a `\|` stays as text. `explain=S` |

```
q1: quiz "What does the derivative measure?" "The area under the curve" "The slope at a point" answer=2 explain="It is the rate of change."
pick "Which layer has the most neurons?" n.L0 n.L1 n.L2 answer=1
estimate "Roughly what is e?" 2..3.5 answer=2.718 tol=0.05
recall "State Ohm's law." "V = I R: voltage is current times resistance."
match "Match each quantity to its unit." "charge|coulomb" "current|ampere" "resistance|ohm" extra="volt|watt"
order "Order the steps of one gradient-descent update." "Compute the loss" "Backpropagate the gradient" "Step the weights against it" "Repeat on the next batch"
fill "Complete the law." "Voltage equals [current|power|charge] times [resistance|capacitance|time]."
```

All seven take `hide=ID,ID…`: board things hidden while the card is up and
shown again once it is answered (or skipped), so a table or label that would
give the answer away needs no `fade` before and after. All take `from=S` (review of an earlier lesson: the card says "Review
from S") and, except `recall`, `predict=true` (a guess before the teaching: the
card says "Guess first (not scored)", the score leaves it out and practice
skips it). The estimate slider starts at a random place away from the answer
and must be moved before Check; quiz, estimate, match, order and fill cards also
let the learner say how sure they are (guessing, fairly, sure), sent with the
answer. In a live session (a server with a tutor), the desktop viewer also
shows an optional box under the card for the learner's reasoning, sent with the
answer as `reason`, so the teacher can answer the thinking and not just the pick.
match, order and fill answers that are partly right say how many parts were. A recall
card asks the learner to say the answer out loud before revealing it.

The parser warns when a question gives itself away: its answer readable on the
board (a text, node, table, code, label or `grid … text=true` that is not
faded out or in `hide=`; a recall answer whose key words are mostly in one
board text counts too), a `pick` whose right choice is labelled with a word
from the question or is a grid cell printing its number, a right option
much longer than the others, an estimate answer in the middle of its range, a
recall answer over about 20 words (except a recap that asks to list), an
`order` whose steps stand on the board in order in one text, a `match` with
most of its pairs side by side in one board text (a table of them), a `fill`
whose completed sentence is on the board or whose right option is much the
longest, and numbers in speech with three or more decimals. `vcl check --design` reviews a
whole lesson against docs/LESSON-DESIGN.md.

**Layout checks.** The parser estimates the box of each text, formula (`tex`,
from its LaTeX: fractions stack, matrices grow), node, code, table, block,
diagram, point with its label, and the title, wherever it can place them
(plain coordinates, or an anchor of something placed so: `A.top+0,0.4`). It
warns when one runs off the board, or lands on another, giving both boxes
(`text: [x -2.7..-1.7, y -0.4..0.4] overlaps 'f' (tex) [x -5.3..-0.7, y -0.8..0.8]`).
When things already cover much of the board, the warning suggests a bigger one
(`board 24,14`) besides moving or shrinking them.

**Practice.** A viewer can replay a lesson's questions only (the Practice
button; the Quest transcript's): each question with the board rebuilt as it
stood then, one after another, then the score. Predictions are left out.

Questions don't go into the replay log: someone who joins later isn't asked
old ones.

### 4.11 Figures from code

| Op | Arguments | Keys |
|---|---|---|
| `fig` | `P LANG S` | a figure drawn by code (things go on it with `on=`, see below): `LANG` is `python` (matplotlib) or `octave`; the code is the string, usually a `<<END` block; `size=N` (width, default 8) |

```
p: fig 0,0 python size=9 <<END
from scipy.integrate import solve_ivp
s = solve_ivp(lambda t, y: [y[1], -np.sin(y[0])], (0, 10), [2, 0], dense_output=True)
t = np.linspace(0, 10, 500)
plt.plot(t, s.sol(t)[0])
plt.xlabel("t (s)"); plt.ylabel("θ (rad)")
END
```

Use it for what VCL's own ops can't show: results of computation (ODEs,
transforms, fits, simulations) and specialist plots (phase portraits,
spectrograms, networks, statistics). VCL's ops animate and can be pointed at
part by part; a figure is one picture that fades in.

Python code runs with `np` (numpy) and `plt` (matplotlib.pyplot) imported;
scipy, sympy and networkx are there to import. `plt.show()` isn't needed. The
figure is 8×5 inches, styled for the board (dark, the board's colours and
font). Octave code runs as a script; plot as usual (base Octave, no packages).

The server renders the figure (`vcl serve`; `vcl figs` ahead of time for a
published copy) in a sandbox: no network, no files but a scratch directory, 30 s
of CPU. If the code fails, the figure shows the error and the line gets a
diagnostic `fig: <error> (code line N)`. A figure is keyed by its code: the
same code is rendered once.

| Op | Arguments | Keys |
|---|---|---|
Things can sit on a figure in its data coordinates, as on VCL axes: `pt
0,0 on=p label="rest"`, `arrow 1,2 0,0 on=p`, and the teacher can point there:
`point 0,0 on=p`. The coordinates are those of the figure's first axes (with
subplots, the first one created); log axes are followed. They appear once the
figure has rendered.

| Op | Arguments | Keys |
|---|---|---|
| `data` | `LANG S` | runs code for its numbers (needs a name): later lines use its variables as `{name.var}` |

```
d: data python <<END
from scipy.integrate import solve_ivp
s = solve_ivp(lambda t, y: [y[1], -0.3 * y[1] - 4 * y[0]], (0, 12), [1, 0], t_eval=np.linspace(0, 12, 160))
curve = np.column_stack([s.t, s.y[0]])
period = round(2 * np.pi / np.sqrt(4 - 0.3**2 / 4), 1)
END
ax: axes 0,0 x=0..12 y=-1..1 size=13,6.5
path {d.curve} on=ax
say "Each swing takes about {d.period} seconds."
```

`{d.var}` is replaced by the variable's value as text, in commands, `<<END`
blocks and prose (not in `fig`/`data` code): a number (6 significant digits;
round it in the code for speech), a string as it is, a list as `1 2 3` (for
`bars`, `hist`, `grid`), rows as `x,y x,y` (points: `path`, `poly`, `scatter`).
Only numbers, strings, lists and 1D/2D arrays become variables; others
(a ragged list, one holding `None` or tuples) are skipped, and a line that
uses one gets a warning naming it, as does `{d.x}` for a variable `d` never set. The code runs
while its line is parsed, in the same sandbox as figures, and the lesson waits
for it (the next lines need its numbers); results are cached by the code. A
failure is an error on the line: `data: <error> (code line N)`. It has no IR of
its own. Octave works the same way (`data octave`); its numeric and text
variables are kept.

## 5. Mixed mode (prose + visuals)

An LLM's normal reply can be streamed straight in when the server is told
`mode=mixed`:

````
Let's look at the slope of a line.
```vcl
ax: axes 0,0 x=-4..4 y=-3..3
plot ax "0.5x + 1" color=blue
```
The slope is how much y changes per step in x.
````

Text outside ```` ```vcl ```` fences becomes `say` commands, one per
sentence (a line is split after `.` `?` `!` followed by a space); light
markdown (`*` `_` `` ` `` and leading `#` `>` `-`) is stripped. Fences in
other languages are skipped.

Sending in the wrong mode is caught: a ```` ``` ```` line in plain VCL switches
that stream to mixed mode with a warning (prose lines before it fail with a
hint to use `mode=mixed`), and in mixed mode the first prose line that looks
like a VCL command gets a warning that it was spoken rather than drawn. The
viewer's Editor and `tools/stream.mjs` choose mixed mode by themselves when the
text contains a ```` ```vcl ```` line.

## 6. Errors

Each bad line produces one diagnostic and is skipped:

```
line 7: arrow: expected point for 'to', got "a.topp" (unknown anchor 'topp')
line 9: del: unknown name 'circel'
line 4: warning: rect: unknown key 'colour' (did you mean 'color'?)
```

Warnings are also given for layout the parser can predict: a `block` too
small for its title and ports, and `text`, `code`, `table`, `block`, `wave`,
`nn`, `grid` or `bits` placed at board coordinates that would run off the board
(sizes are estimated from character counts, so treat a near miss as a hint),
and any of those (or a
`node`) that lands on another one already on the board. Anything with `on=` is
in data coordinates and not checked, nor are labels, lines, shapes and `tex`;
an entity that was moved, scaled, faded or grouped is no longer compared.

Diagnostics go back to whoever sent the text, so an LLM harness can return
them to the model as tool output.

## 7. Example

```
title "Pythagoras"
A: pt -3,-2 label="A"
& B: pt 3,-2 label="B"
& C: pt 3,2 label="C"
ab: line A B
bc: line B C
ca: line C A color=yellow
& angle A B C right=true
say "Here's a right triangle."
hl ca
say "The long side, opposite the right angle, is the hypotenuse."
tex 0,-3.6 "a^2 + b^2 = c^2" size=0.7
```
