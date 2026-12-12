# VCL visualizer

A compact, streamable **visual communication language** (VCL) that a teacher
(an LLM) writes while it talks, and a **WebXR viewer** that animates it on a
board in VR/AR, next to a teacher avatar, in real time.

```
LLM reply ──text chunks──▶ vcl serve (Zig) ──JSON IR over WebSocket──▶ viewers (WebXR, Unity/Quest)
   prose + ```vcl fences        parse · validate · diagnostics             schedule · animate · render
                                └──── diagnostics back to the producer (to feed to the model)
```

* **Language:** [docs/SPEC.md](docs/SPEC.md). For a system prompt: [docs/PRIMER.md](docs/PRIMER.md).
* **Renderer contract** (for new front ends): [docs/IR.md](docs/IR.md).
* **Unity client** (a native Quest app, same stream): [clients/unity/README.md](clients/unity/README.md).

## What it can show

| Area | Ops |
|---|---|
| Geometry and annotation | points, lines, arrows, paths, polygons, rectangles, circles, angle marks, text, LaTeX |
| Math | 2D and 3D axes, function and parametric plots, step plots, surfaces `z = f(x, y)`, contour lines |
| Charts and data | `bars` (stacked, with categories and a legend), `hist`, `scatter`, `errbar` (incl. forest plots), shaded `band`s; heatmaps (`grid`) |
| Structured diagrams | neural networks (`nn`, with error nodes and feedback edges for predictive coding), bit fields (`bits`, for fixed-point formats); `hl n.L1_3`, `color n.E2 red` act on their parts |
| Diagrams | labelled nodes and edges; hierarchical `block`s with named ports, `frame`s around subsystems |
| Circuits | 26 schematic `part`s (passives, sources, diodes, BJTs, MOSFETs, op-amp, logic gates, D flip-flop, mux) with named pins, and right-angle `wire`s with junction dots and bus widths |
| Code and data | syntax-highlighted `code` with line focus, `table`s (truth tables) with row focus, timing diagrams (`wave`) |
| Your files | `svg` (URL or inline), `img`, 3D `model`s from glTF/GLB, STL and OBJ |
| Sketches | `sketch`: inline SVG drawn like a pen, stroke by stroke, then filled; every `id=` is a part to highlight, point at or ask about, for things no other op draws (a flower, a cell, a pulley) |
| 3D | boxes, spheres, cylinders, models; rotate, spin, and walk around them in VR |
| Teaching | `say`, `point` (the robot points), `hl` pulses, `set … focus=` steps through code/tables, timed and parallel beats |
| Questions | `quiz` (multiple choice), `pick` (point at it on the board), `estimate` (slider), `recall` (flashcard), `match` (pair them up), `order` (put steps in sequence), `fill` (choose each blank's word); the lesson waits for the answer, explains, and reports it to the tutor, with the learner's reasoning if they typed any |

Pins (`R1.a`, `cpu.clk`, `c.L3`, `t.R2`, `w.clk`) work anywhere a point does,
so wires and arrows attach to the right spot without the model computing
coordinates, and wires drawn between pins follow the parts when they move.

Not there yet:
- Automatic layout: the model chooses coordinates (on a board it can enlarge with `board`). Lint warnings catch blocks
  that are too small, and text, panels, blocks, waves and nodes that run off
  the board or onto each other; labels, lines, shapes and LaTeX aren't checked.
- Smart wire routing: the routes are simple right-angle shapes. A wire doubling
  back around a part needs corner points.
- Analog waveforms on a time axis (use `plot`), state machines (use
  `node`/`edge`), and text-diff views.

## Quick start

```sh
nix develop                 # zig 0.16, node, adb
zig build                   # zig-out/bin/vcl + viewer/vcl.wasm
zig build run -- serve      # http://127.0.0.1:8080
```

Open http://127.0.0.1:8080, click **Editor**, pick a lesson (or **Open…** a `.vcl`/`.md` file from your computer, or drop one on the editor), press **Run** (Ctrl+Enter). "wrap lines" soft-wraps long lines.

The gear button opens the settings: the **Scene** (Night, the plain dark room;
Aero, bright sky, glossy platform, hills, clouds and soap bubbles; Tech, glowing
grid and distant towers; Demo, synthwave sun, scrolling grid, vector shapes;
Math, graph paper at dusk with a golden-angle sunflower, drifting symbols and a
sine-wave horizon; Circuits, a circuit board whose copper traces carry pulses
out to chips and capacitors; Space, a deck among the stars with a ringed planet,
nebulae, asteroids and meteors; Lakeside, golden hour on a wooden dock with
pines, mountains, fireflies and birds),
**Music** and **Effects** volume sliders, the teacher's voice and step mode. Each
scene has its own generative music and background sound, and things being drawn
make soft sounds in the music's key; the music dips while the teacher speaks.
Everything is synthesized (Web Audio, shaders): no audio or image files.
`?scene=aero` in the URL picks a scene too. Playback (pause, step back and
forward, progress, speed) is in the dock at the bottom; messages fade after a
few seconds, and the editor shows them all.

**Figures from code:** `fig P python <<END … END` (matplotlib, with numpy,
scipy, sympy, networkx) or `fig P octave <<END … END` draws a figure computed by
code. `vcl serve` renders it in a bubblewrap sandbox (no network, nothing of
your files, CPU and memory limits) and caches it in `~/.cache/vcl/figs`; run the
server inside `nix develop` for Python, Octave and bwrap. `vcl figs FILE…`
renders ahead of time; `tools/publish.sh` does that for the static copy.
`d: data python <<END … END` runs code only for its numbers: later lines use
its variables as `{d.var}`, so VCL's own animated ops draw them (`path {d.curve}
on=ax`). See `viewer/lessons/figures.vcl`.

**Teaching that sticks:** `docs/LESSON-DESIGN.md` is how to write lessons
people remember (retrieval before restating, a guess before teaching, a
question every 1–2 minutes, review from older lessons, the learner's recap
first); the tutor reads it after the primer. Questions take `predict=true` (a
guess, not scored) and `from="8.2"` (review); the parser warns when a question
gives its answer away, and `vcl check --design FILE…` reviews a whole lesson.
**Practice** (in the playback dock; on the Quest, the transcript) replays just
a lesson's questions, each with its board.

Files you want to show (SVG drawings, CAD exports as STL/OBJ, glTF models)
go in `viewer/assets/`, or anywhere with `vcl serve --assets DIR`. They're then
at `assets/<name>`, and the tutor tells Claude which ones exist.

A folder of lessons elsewhere (`.vcl` files, and `.md` files with ```` ```vcl ````
fences) can be served alongside with `vcl serve --lessons DIR`: they appear in
the web page's lesson list and the Quest app's menu, grouped by subfolder
(`GET /library/index.json` lists them, `/library/<path>` serves each).

Feed it from anywhere:

```sh
curl --data-binary @viewer/lessons/bfs.vcl localhost:8080/vcl            # whole file
curl --data-binary @viewer/lessons/bfs.vcl 'localhost:8080/vcl?pace=400' # one line every 400 ms
node tools/stream.mjs viewer/lessons/mixed-reply.md                     # token-sized chunks, like an LLM
zig-out/bin/vcl check viewer/lessons/*.vcl                              # lint
zig-out/bin/vcl compile viewer/lessons/tour.vcl                         # print IR
```

Every connected viewer animates the same scene; one that joins late is sent a
replay of the current scene. The viewer also works without the server: it
falls back to the same parser compiled to wasm (`?offline=1` forces this).

Viewer URL options: `?lesson=derivative` autoplays a lesson, `?skip=1` jumps
to its end state, `?view=side` puts the desktop camera off to the side, and
`?server=ws://host:8080/ws` connects to another server.

## Talking to the teacher (Claude)

`tools/tutor` connects Claude to a running server. Questions come from the
viewer's **Ask** box, its **Talk** button (where the browser has speech
recognition), push-to-talk in VR, or the tutor's own terminal prompt. The reply
streams straight into the scene: prose becomes speech and subtitles, and
```` ```vcl ```` blocks draw as they arrive.

```sh
tools/live.sh                          # server + tutor together; Ctrl-C stops both
tools/live.sh --effort low --resume last --host 0.0.0.0   # options pass through to the tutor
```

or the desktop app, one window for all of it:

```sh
tools/vcl-desktop                      # Qt app (runs in the flake's `desktop` shell)
tools/desktop/install-launcher.sh      # add it to the application menu (--remove takes it out)
```

It starts and stops the server and the tutor (port, reach from the headset, a
lesson library; Claude Code or the API, model, effort), picks the session (new,
an earlier one, or a copy of a Claude Code session), shows the tutor's state
live, has the board and the Home page in tabs, the lessons with a design check,
the headset (adb status, Wi-Fi link, install the app), study notes and
transcripts, and both programs' logs. If the board tab stays blank (no WebGL
there), **Open in browser**.

**On a phone.** Tick “Reachable from the headset and phone” (or
`tools/live.sh --host 0.0.0.0`): the app and the Home page then show a QR code
for each way in. **Tailscale** works anywhere once the phone runs Tailscale on
the same tailnet; **same Wi-Fi** needs the computer's firewall to let devices in
on the port. The published copy installs as an app (Brave or Chrome menu →
Install app); its Home page has a **Connect** box that remembers your
computer's address and opens the live server.

or by hand:

```sh
nix develop
(cd tools/tutor && npm install)        # official Anthropic SDK
zig-out/bin/vcl serve &                # if it isn't already running
node tools/tutor/tutor.mjs             # --effort low for snappier replies; --model …
```

* **Home:** `home.html` (the VCL logo on the board) gathers it all: whether
  the tutor is active, the current session and where it lives, a review queue
  of everything the teacher noted to revisit across sessions (**Revisit**
  resumes that session and asks about it), lessons and the library, saved
  sessions with their study notes and transcripts, and the tools.
* **Drawing library:** drawings kept for later lessons, in
  `~/.local/share/vcl/tutor/library/NAME.vcl`, each a `def`. Keep one from the
  Tutor panel (pick a named drawing on the board, give it a name), or the
  teacher keeps one itself (a ```` ```keep ```` fence). The tutor loads them
  into the server and lists them to Claude, which places them with
  `use NAME x,y` (`size=`, `color=` for variants) instead of drawing them again.
  Home shows them with previews.
* **Reasoning:** while a question is open in a live session, a box under the
  card takes the learner's reasoning (optional); it goes with the answer, so
  the teacher responds to the thinking, not just the pick.
* **Answers:** each question the teacher asks counts once. Answering it again
  (after rewinding, it shows again) is practice and isn't sent. When one reply
  asks several questions, their answers wait until the last is in, then go to
  the teacher together as one turn (the Tutor panel says how many are left).
  Asking something sends whatever is waiting along with your question.
* **Your files:** `--read DIR` (repeatable), or *Can read* in VCL Desktop, or
  *Files it can read* in the Tutor panel, lets the teacher read and search those
  folders, so you can say "look at my parser" and it teaches from your code.
  It's read-only: Claude Code gets only its Read, Grep and Glob tools, limited
  to those folders (the API backend has its own read-only tools with the same
  limit). It can't see anything else, change files or run commands. Each file
  it opens shows in the Tutor panel ("Reading…") and in the transcript.
* **Courses:** a course follows a book or syllabus on your computer.
  `tools/live.sh --course mml --title "Mathematics for Machine Learning" --material ~/books/mml.pdf`
  makes one (or use *Courses…* in the Tutor panel, or *Course → New…* in VCL
  Desktop). In the first session the teacher looks through the material and
  writes an outline. Every session then follows it: the teacher reads the pages
  it's teaching from, uses the book's notation and exercises, and keeps your
  progress (where you are, what's done, what's shaky, what's next). Sessions
  are short sittings: a new session in the same course picks up from the
  progress. Files: `~/.local/share/vcl/tutor/courses/NAME/` (`course.json`,
  `outline.md`, `progress.md`; edit them if you like). Home lists each
  course with its progress.
* **Tutor panel:** the viewer's **Tutor** button (its dot: grey no tutor,
  amber connected, green active, pulsing while thinking) shows the session, the notes
  the teacher keeps while teaching, and buttons for study notes, the transcript,
  earlier sessions (resume one, with its memory), a new session, and the model
  and effort. The tutor's terminal has the same as commands (`/help`).
* **Sessions:** every conversation is saved as you go under
  `~/.local/share/vcl/tutor/sessions/<date>-<id>/` (`--data DIR` moves it):
  * `transcript.md`: your questions and answers, and the teacher's replies
    (prose and ```` ```vcl ```` blocks).
  * `notes.md`: what the teacher noted while teaching, tagged `revisit`,
    `misconception`, `next` or `solid`. It writes these in ```` ```notes ````
    fences, which are neither spoken nor drawn.
  * `summary.md`: study notes written on request (**Write study notes**, or
    `/notes`): covered, revisit (with a question to test it), misconceptions,
    next.
  * `board.vcl`: the board as it stood (Claude's drawing commands since the
    last `clear`); resuming the session redraws it at once.
  * `session.json`, and `messages.json` for API sessions.

  Resume with the panel, `/resume`, or `--resume ID|last`.
* **From a Claude Code session:** `--from-session ID` (or the first characters
  of its ID; the desktop app lists them) starts the tutor on a copy of that
  conversation, so the teacher knows what it knew; the original is untouched.
  The copy runs with the teaching prompt and no tools. Claude Code only. Through Claude Code
  a session is also a Claude Code session with the same id:
  `cd ~/.local/share/vcl/tutor/work && claude --resume ID` opens it there.

* **Two ways in** (`--via`):
  * `--via claude`, the default without `ANTHROPIC_API_KEY`: your local Claude
    Code (`claude -p`), logged in with your Claude plan, so no API key; usage
    counts against the plan's limits. One `claude` process holds the whole
    conversation. It runs with no tools, settings, hooks, MCP servers or skills,
    from its own directory, with the teaching prompt as its whole system prompt.
    For your own use only: a tool you give to others should use the API.
  * `--via api`, the default when `ANTHROPIC_API_KEY` is set (or after
    `ant auth login`): the Messages API, billed per token.
* **Model:** Claude Opus 5.5 at `medium` effort. Through the API it runs with
  server-side refusal fallbacks (`fallbacks: "default"`), so if a safety
  classifier declines a turn it's retried on Anthropic's recommended model
  instead of going silent.
* **Self-repair:** lines that fail to parse are sent back to Claude once, with
  the error, and it redraws just those.
* **Context:** each question carries the names currently on the board, so the
  teacher can build on what's there (including what you drew yourself).
* **Test:** `cd tools/tutor && npm test` runs the whole loop against a mock
  API and a fake `claude`: no credentials, no cost.

## The teacher's voice

By default the robot speaks with [tts-lab](https://github.com/pa255ion/tts-lab)'s
refined formant synthesizer, compiled into the viewer as `tts.wasm` (177 KB,
pinned in `build.zig.zon`). Each `say` is synthesized in a few milliseconds
when it arrives and then lasts exactly as long as its audio, so speech and
drawing stay in step. The voice comes from the robot's head (positional audio
in VR) and its mouth follows the loudness. This works offline and on the
static site.

The header's voice menu switches to the browser's own speech (its timing stays
an estimate) or turns the voice off. Browsers only allow sound after you click
or press a key, so a lesson that autoplays stays silent until then.

## As a static site

The viewer works on any static host. The parser ships as wasm, so lessons
play without the server, and each lesson works as a replayable transcript.
Link straight to one with `…/?lesson=derivative`.

```sh
nix develop -c tools/publish.sh ../neocities-pa255ion   # copies a build into SITE/vcl/
```

The copy is about 220 KB. It's marked static, so it never looks for
`vcl serve`, and the commit hash is stamped into every module import and data
URL, so caches never mix versions. Then commit and push the site and upload it
with the site's `./deploy.sh`.

On Neocities, `.wasm` and `.vcl` need a supporter account. Its
Content-Security-Policy allows the CDN-hosted three.js and MathJax. It also
serves over HTTPS, so **Enter VR** works when the page is opened directly in
the Quest browser, with no cable or adb.

## On the Quest 3S

WebXR needs a secure origin, which means `localhost` or HTTPS.

* **USB (simplest):** enable developer mode, plug in, run
  `adb reverse tcp:8080 tcp:8080`, then open `http://localhost:8080` in the
  Quest browser and press **Enter VR** or **Enter AR** (passthrough).
* **adb over Wi-Fi (no cable after setup):** open `http://localhost:8080/quest.html`
  on the desktop (the **Headset** button) and press **Connect headset**, or
  run `tools/quest-wifi.sh "" 8080`. The page and script switch adb to Wi-Fi
  and forward the port. They need the cable once after each headset restart.
* **Wi-Fi:** run `vcl serve --host 0.0.0.0`, then either put it behind HTTPS
  (for example `tailscale serve 8080` with Tailscale on the headset) or add
  `http://<desktop-ip>:8080` under *Insecure origins treated as secure* in
  the Quest browser's `chrome://flags`.

In VR:

| Control | Does |
|---|---|
| Grip (either hand) | bring the board in front of you |
| Right stick forward / back | move the board farther / closer |
| Left stick forward / back | raise / lower the board |
| A or X, hold | push-to-talk, if the Quest browser offers speech recognition |
| B or Y | pause / resume |
| Stick left / right | back / forward a step |
| Trigger | press a question's buttons (point at them), else next step in step mode |

On the desktop: ⏮ ⏯ ⏭ in the top bar, or ←, Space, →. Questions are
answered with the mouse.

Distance and height are remembered on each device.

## Layout

```
core/src/vcl.zig     parser · validator · IR emitter (pure; tests inside)
core/src/main.zig    CLI + HTTP/WebSocket stream server
core/src/wasm.zig    browser build of the parser → viewer/vcl.wasm
viewer/              static WebXR viewer (three.js from CDN, no build step)
  js/runtime.js        IR → three.js entities (one builder per op)
  js/timeline.js       scheduler (reference for other renderers)
  js/expr.js           expression compiler (fallback; the parser samples plot/surf)
  js/avatar.js         teacher stand-in + subtitles
  lessons/             example lessons (.vcl, and .md for mixed prose)
clients/unity/       Unity 2022.3 client: a native Quest app (C# port of the viewer runtime)
tools/stream.mjs     simulate an LLM streaming into the server
docs/                SPEC, IR, PRIMER
```

## Tests

```sh
zig build test                        # parser
node --test viewer/test/*.test.mjs    # expression compiler, scheduler
(cd tools/tutor && npm test)          # tutor loop against a mock API (after zig build)
```

## Not done yet

* Lip-sync from tts-lab's phone timings (currently loudness only), and running
  synthesis in a worker for long bursts of speech.
* A rigged avatar, interacting with entities in VR (grab or ask about a thing),
  `morph` between shapes, and a binary wire format.

## Credits

`tts.wasm` is built from [tts-lab](https://github.com/pa255ion/tts-lab) (MIT),
whose built-in pronunciations come from the CMU Pronouncing Dictionary
(© 1993–2015 Carnegie Mellon University, BSD-style licence). Both licence texts
ship with the viewer in `viewer/licenses/`.
