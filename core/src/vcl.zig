//! VCL: parser, validator and IR (JSON) emitter.
//!
//! Pure library: no I/O, no globals. Used natively by the stream server and
//! compiled to wasm32 for the browser viewer.
//!
//! Two pieces of state:
//!   * `Scene`  — names that currently exist (shared by every producer).
//!   * `Stream` — per-producer line buffering and prose/fence mode.
//!
//! Output is newline-delimited JSON written to a `std.Io.Writer`; one object
//! per command or diagnostic. See docs/IR.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const expr = @import("expr.zig");

test {
    _ = expr;
}

pub const version = "0.1";

/// Bumped whenever figure rendering changes (the style sheet, the output), so
/// cached figures from before are not reused: it seeds every figure's key.
pub const fig_version: u64 = 2;

/// A `fig`'s key: a hash of its language and code. The rendered figure is
/// `figs/<key>.svg` (and `.png` for clients that can't draw every SVG), both
/// from `vcl serve` and in a published static copy.
pub fn figKey(lang: []const u8, code: []const u8) [16]u8 {
    return codeKey("", lang, code);
}

/// A `data` command's key (its results are `figs/<key>.data.json`).
pub fn dataKey(lang: []const u8, code: []const u8) [16]u8 {
    return codeKey("data:", lang, code);
}

fn codeKey(kind: []const u8, lang: []const u8, code: []const u8) [16]u8 {
    var h = std.hash.Wyhash.init(fig_version);
    h.update(kind);
    h.update(lang);
    h.update("\x00");
    h.update(code);
    var out: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>16}", .{h.final()}) catch unreachable;
    return out;
}

// ───────────────────────────── schema ─────────────────────────────

pub const Ty = enum { num, vec, point, str, color, range, boolean, id, word, nums };

pub const Param = struct {
    name: []const u8,
    ty: Ty,
    /// Positional only: may be omitted.
    opt: bool = false,
    /// Positional only: consumes the remaining positionals (min..max).
    many: bool = false,
    min: u8 = 1,
    max: u8 = 255,
    /// For `.word`: the accepted values (empty: any plain word, e.g. a language name).
    words: []const []const u8 = &.{},
    /// For `.id`: the op that created the referenced entity must be this.
    of_op: ?[]const u8 = null,
    /// For `.str`: keep backslashes (LaTeX); only \" is unescaped.
    raw: bool = false,
    /// For `.id`: `name.pin` is accepted for diagrams with parts (`part_ops`).
    part: bool = false,
    /// For `.id` with `part`: any pin will do (`t.R2`, `c.L3`, `R1.a`), not only parts.
    any_pin: bool = false,
    /// For `.boolean`: a quoted list of numbers is accepted too (`xticks="1,2,4"`).
    nums: bool = false,
};

/// Ops whose pins are also parts that `hl`, `color` and `fade` can target.
pub const part_ops = [_][]const u8{ "nn", "grid", "bits", "bars", "hist", "sketch" };

pub const Kind = enum { draw, change, flow };

pub const Op = struct {
    name: []const u8,
    kind: Kind,
    pos: []const Param = &.{},
    keys: []const Param = &.{},
    dur: f64,
    needs_name: bool = false,
    /// Kept in the replay log (late joiners rebuild the scene from it).
    replay: bool = true,
    /// A question for the learner (§4.10): may be named, waits for an answer.
    question: bool = false,
};

fn P(name: []const u8, ty: Ty) Param {
    return .{ .name = name, .ty = ty };
}
fn W(name: []const u8, words: []const []const u8) Param {
    return .{ .name = name, .ty = .word, .words = words };
}

const ease_words = &[_][]const u8{ "linear", "in", "out", "inout" };
const fx_words = &[_][]const u8{ "draw", "fade", "grow", "pop", "none" };
const timing_keys = [_]Param{ P("dur", .num), W("ease", ease_words) };
/// `on=` axes (data coordinates), or a `fig` (its first axes' data coordinates).
const on_key: Param = .{ .name = "on", .ty = .id, .of_op = "axes" };
const draw_keys = [_]Param{
    P("color", .color), P("opacity", .num), W("fx", fx_words), P("label", .str),
    on_key,
};

const width = P("width", .num);
const dash = P("dash", .boolean);
/// How a stroke is drawn: even (default), taper (thin at both ends), brush (and pressure-like).
const pen = W("pen", &.{ "even", "taper", "brush" });
const fill = P("fill", .color);
const size = P("size", .num);
const wire = P("wire", .boolean);
const on_axes: Param = .{ .name = "axes", .ty = .id, .of_op = "axes" };
/// A change target that may also be one part of a diagram (`n.L1_3`, `g.r2c3`).
const part_target: Param = .{ .name = "target", .ty = .id, .part = true };

/// Schematic symbols and their pins (the renderer draws them; see viewer/js/parts.js).
pub const part_pins = [_]struct { []const u8, []const u8 }{
    .{ "resistor", "a,b" },  .{ "capacitor", "a,b" }, .{ "inductor", "a,b" },   .{ "vsource", "a,b" },
    .{ "isource", "a,b" },   .{ "battery", "a,b" },   .{ "switch", "a,b" },     .{ "diode", "a,k" },
    .{ "led", "a,k" },       .{ "ground", "a" },      .{ "vdd", "a" },          .{ "npn", "b,c,e" },
    .{ "pnp", "b,c,e" },     .{ "nmos", "g,d,s" },    .{ "pmos", "g,d,s" },     .{ "opamp", "inp,inn,out" },
    .{ "and", "a,b,y" },     .{ "or", "a,b,y" },      .{ "nand", "a,b,y" },     .{ "nor", "a,b,y" },
    .{ "xor", "a,b,y" },     .{ "xnor", "a,b,y" },    .{ "not", "a,y" },        .{ "buf", "a,y" },
    .{ "dff", "d,clk,q,qn" }, .{ "mux2", "a,b,s,y" },
};
const part_kind_names = blk: {
    var n: [part_pins.len][]const u8 = undefined;
    for (part_pins, 0..) |pp, i| n[i] = pp[0];
    break :blk n;
};

pub const ops = [_]Op{
    // flow & talk
    .{ .name = "wait", .kind = .flow, .pos = &.{P("secs", .num)}, .dur = 0, .replay = false },
    .{ .name = "say", .kind = .flow, .pos = &.{P("text", .str)}, .dur = 0, .replay = false },
    .{ .name = "point", .kind = .flow, .pos = &.{.{ .name = "at", .ty = .point, .opt = true }}, .keys = &.{on_key}, .dur = 0.4, .replay = false },
    .{ .name = "title", .kind = .flow, .pos = &.{P("text", .str)}, .dur = 0.5 },
    .{ .name = "clear", .kind = .flow, .dur = 0.5 },
    .{ .name = "board", .kind = .flow, .pos = &.{.{ .name = "size", .ty = .vec, .opt = true }}, .dur = 0.8 },
    .{ .name = "del", .kind = .flow, .pos = &.{.{ .name = "ids", .ty = .id, .many = true }}, .dur = 0.3 },
    // questions for the learner: playback waits for the answer
    // `predict=true`: a guess before the teaching (shown as such, not scored); `from="8.2"`: review of an earlier lesson.
    .{ .name = "quiz", .kind = .flow, .pos = &.{ P("q", .str), .{ .name = "options", .ty = .str, .many = true, .min = 2, .max = 8 } }, .keys = &.{ P("answer", .nums), P("explain", .str), P("predict", .boolean), P("from", .str), P("hide", .str) }, .dur = 0, .replay = false, .question = true },
    .{ .name = "pick", .kind = .flow, .pos = &.{ P("q", .str), .{ .name = "ids", .ty = .id, .many = true, .part = true, .any_pin = true, .min = 2, .max = 12 } }, .keys = &.{ P("answer", .nums), P("explain", .str), P("predict", .boolean), P("from", .str), P("hide", .str) }, .dur = 0, .replay = false, .question = true },
    .{ .name = "estimate", .kind = .flow, .pos = &.{ P("q", .str), P("range", .range) }, .keys = &.{ P("answer", .num), P("tol", .num), P("step", .num), P("unit", .str), P("explain", .str), P("predict", .boolean), P("from", .str), P("hide", .str) }, .dur = 0, .replay = false, .question = true },
    .{ .name = "recall", .kind = .flow, .pos = &.{ P("q", .str), P("answer", .str) }, .keys = &.{ P("explain", .str), P("from", .str), P("hide", .str) }, .dur = 0, .replay = false, .question = true },
    // match: "left|right" pairs (extra="x|y": right-hand decoys); order: steps in the right order
    // (shown shuffled); fill: a sentence with [right|wrong|wrong] blanks (options shown shuffled).
    .{ .name = "match", .kind = .flow, .pos = &.{ P("q", .str), .{ .name = "pairs", .ty = .str, .many = true, .min = 2, .max = 8 } }, .keys = &.{ P("extra", .str), P("explain", .str), P("predict", .boolean), P("from", .str), P("hide", .str) }, .dur = 0, .replay = false, .question = true },
    .{ .name = "order", .kind = .flow, .pos = &.{ P("q", .str), .{ .name = "items", .ty = .str, .many = true, .min = 3, .max = 8 } }, .keys = &.{ P("explain", .str), P("predict", .boolean), P("from", .str), P("hide", .str) }, .dur = 0, .replay = false, .question = true },
    .{ .name = "fill", .kind = .flow, .pos = &.{ P("q", .str), P("text", .str) }, .keys = &.{ P("explain", .str), P("predict", .boolean), P("from", .str), P("hide", .str) }, .dur = 0, .replay = false, .question = true },
    // 2D
    .{ .name = "pt", .kind = .draw, .pos = &.{P("at", .point)}, .keys = &.{size}, .dur = 0.3 },
    .{ .name = "line", .kind = .draw, .pos = &.{ P("from", .point), P("to", .point) }, .keys = &.{ pen, width, dash }, .dur = 0.6 },
    .{ .name = "arrow", .kind = .draw, .pos = &.{ P("from", .point), P("to", .point) }, .keys = &.{ pen, width, dash, W("head", &.{ "end", "both" }) }, .dur = 0.6 },
    .{ .name = "path", .kind = .draw, .pos = &.{.{ .name = "pts", .ty = .point, .many = true, .min = 2 }}, .keys = &.{ pen, width, dash, P("closed", .boolean), P("smooth", .boolean) }, .dur = 0.9 },
    .{ .name = "poly", .kind = .draw, .pos = &.{.{ .name = "pts", .ty = .point, .many = true, .min = 3 }}, .keys = &.{ pen, fill, width, dash }, .dur = 0.6 },
    .{ .name = "rect", .kind = .draw, .pos = &.{ P("at", .point), P("size", .vec) }, .keys = &.{ pen, fill, width, dash, P("radius", .num) }, .dur = 0.6 },
    .{ .name = "circle", .kind = .draw, .pos = &.{ P("at", .point), P("r", .num) }, .keys = &.{ pen, fill, width, dash }, .dur = 0.6 },
    // ellipse: radii rx,ry, turned rot= degrees; arc: radius and a span of angles (degrees, 0 = right, counter-clockwise).
    .{ .name = "ellipse", .kind = .draw, .pos = &.{ P("at", .point), P("radii", .vec) }, .keys = &.{ pen, fill, width, dash, P("rot", .num) }, .dur = 0.6 },
    .{ .name = "arc", .kind = .draw, .pos = &.{ P("at", .point), P("r", .num), P("span", .range) }, .keys = &.{ pen, width, dash, W("head", &.{ "none", "end", "start", "both" }) }, .dur = 0.6 },
    // divide: a segment split into n equal parts, with ticks; pins P0…Pn; labels= one per part.
    .{ .name = "divide", .kind = .draw, .pos = &.{ P("from", .point), P("to", .point) }, .keys = &.{ P("n", .num), P("labels", .str), P("tick", .num), width, dash, P("segment", .boolean) }, .dur = 0.8 },
    .{ .name = "angle", .kind = .draw, .pos = &.{ P("a", .point), P("vertex", .point), P("b", .point) }, .keys = &.{ P("radius", .num), P("right", .boolean), width, dash }, .dur = 0.5 },
    .{ .name = "text", .kind = .draw, .pos = &.{ P("at", .point), P("text", .str) }, .keys = &.{ size, W("align", &.{ "left", "center", "right" }) }, .dur = 0.5 },
    .{ .name = "tex", .kind = .draw, .pos = &.{ P("at", .point), .{ .name = "text", .ty = .str, .raw = true } }, .keys = &.{size}, .dur = 0.6 },
    .{ .name = "node", .kind = .draw, .pos = &.{ P("at", .point), P("text", .str) }, .keys = &.{ W("shape", &.{ "circle", "box", "pill", "none" }), fill, size }, .dur = 0.5 },
    .{ .name = "edge", .kind = .draw, .pos = &.{ P("from", .id), P("to", .id) }, .keys = &.{ W("dir", &.{ "fwd", "back", "both", "none" }), P("bend", .num), width, dash }, .dur = 0.5 },
    .{ .name = "img", .kind = .draw, .pos = &.{ P("at", .point), P("url", .str) }, .keys = &.{size}, .dur = 0.6 },
    .{ .name = "svg", .kind = .draw, .pos = &.{ P("at", .point), P("src", .str) }, .keys = &.{size}, .dur = 0.6 },
    // A drawing in inline SVG, drawn stroke by stroke like a pen; elements with id= become parts.
    .{ .name = "sketch", .kind = .draw, .pos = &.{ P("at", .point), P("src", .str) }, .keys = &.{ pen, size }, .dur = 2.5 },
    // a figure drawn by code (matplotlib, Octave) on the server: see `figKey`
    .{ .name = "data", .kind = .flow, .pos = &.{ W("lang", &.{ "python", "octave" }), P("code", .str) }, .dur = 0, .replay = false, .needs_name = true },
    .{ .name = "fig", .kind = .draw, .pos = &.{ P("at", .point), W("lang", &.{ "python", "octave" }), P("code", .str) }, .keys = &.{size}, .dur = 0.8 },
    // engineering diagrams
    .{ .name = "part", .kind = .draw, .pos = &.{ P("at", .point), W("kind", &part_kind_names) }, .keys = &.{ P("rot", .num), P("flip", .boolean), P("value", .str), size }, .dur = 0.5 },
    .{ .name = "wire", .kind = .draw, .pos = &.{.{ .name = "pts", .ty = .point, .many = true, .min = 2 }}, .keys = &.{
        W("route", &.{ "auto", "hv", "vh", "direct" }), W("dot", &.{ "none", "start", "end", "both" }),
        P("arrow", .boolean), P("bus", .num), width, dash,
    }, .dur = 0.5 },
    .{ .name = "block", .kind = .draw, .pos = &.{ P("at", .point), P("size", .vec), .{ .name = "text", .ty = .str, .opt = true } }, .keys = &.{
        P("in", .str), P("out", .str), P("top", .str), P("bottom", .str), fill, P("flip", .boolean),
    }, .dur = 0.6 },
    .{ .name = "frame", .kind = .draw, .pos = &.{.{ .name = "ids", .ty = .id, .many = true }}, .keys = &.{ P("title", .str), P("pad", .num), dash, fill }, .dur = 0.5 },
    .{ .name = "code", .kind = .draw, .pos = &.{ P("at", .point), P("text", .str) }, .keys = &.{
        .{ .name = "lang", .ty = .word }, size, P("lines", .boolean), P("focus", .range), P("title", .str),
    }, .dur = 0.6 },
    .{ .name = "table", .kind = .draw, .pos = &.{ P("at", .point), .{ .name = "rows", .ty = .str, .many = true } }, .keys = &.{ size, P("header", .boolean), P("focus", .range) }, .dur = 0.6 },
    .{ .name = "wave", .kind = .draw, .pos = &.{ P("at", .point), .{ .name = "rows", .ty = .str, .many = true } }, .keys = &.{ P("step", .num), size }, .dur = 1.0 },
    // graphs
    .{ .name = "axes", .kind = .draw, .pos = &.{P("at", .point)}, .keys = &.{
        P("x", .range),      P("y", .range),      P("z", .range),       P("size", .vec),
        P("grid", .boolean), P("ticks", .boolean), .{ .name = "xticks", .ty = .boolean, .nums = true },
        .{ .name = "yticks", .ty = .boolean, .nums = true }, P("xlabel", .str), P("ylabel", .str), P("zlabel", .str),
        P("xlog", .boolean), P("ylog", .boolean),
    }, .dur = 1.0 },
    .{ .name = "plot", .kind = .draw, .pos = &.{ on_axes, .{ .name = "exprs", .ty = .str, .many = true, .max = 3 } }, .keys = &.{ P("x", .range), P("t", .range), width, dash, P("step", .boolean) }, .dur = 1.2 },
    .{ .name = "surf", .kind = .draw, .pos = &.{ on_axes, P("expr", .str) }, .keys = &.{ P("x", .range), P("y", .range), P("res", .num), fill, wire }, .dur = 1.2 },
    .{ .name = "contour", .kind = .draw, .pos = &.{ on_axes, P("expr", .str) }, .keys = &.{ P("x", .range), P("y", .range), P("res", .num), P("levels", .num), width }, .dur = 1.2 },
    .{ .name = "bars", .kind = .draw, .pos = &.{ on_axes, P("data", .str) }, .keys = &.{ width, P("labels", .str), P("series", .str) }, .dur = 0.8 },
    .{ .name = "hist", .kind = .draw, .pos = &.{ on_axes, P("data", .str) }, .keys = &.{ P("bins", .num), P("range", .range), P("density", .boolean) }, .dur = 0.8 },
    .{ .name = "scatter", .kind = .draw, .pos = &.{ on_axes, P("data", .str) }, .keys = &.{size}, .dur = 0.6 },
    .{ .name = "errbar", .kind = .draw, .pos = &.{ on_axes, P("data", .str) }, .keys = &.{ P("horiz", .boolean), P("cap", .num), width, size }, .dur = 0.6 },
    .{ .name = "band", .kind = .draw, .pos = &.{on_axes}, .keys = &.{ P("x", .range), P("y", .range), fill }, .dur = 0.5 },
    // structured diagrams
    .{ .name = "nn", .kind = .draw, .pos = &.{ P("at", .point), P("layers", .str) }, .keys = &.{
        P("size", .vec), P("labels", .str), W("edges", &.{ "dense", "none" }), P("pairs", .boolean), P("feedback", .boolean), P("max", .num),
    }, .dur = 1.2 },
    .{ .name = "grid", .kind = .draw, .pos = &.{ P("at", .point), P("dims", .vec), P("values", .str) }, .keys = &.{
        P("size", .vec), W("cmap", &.{ "gray", "div", "heat" }), P("text", .boolean), P("range", .range),
    }, .dur = 0.8 },
    .{ .name = "bits", .kind = .draw, .pos = &.{ P("at", .point), P("pattern", .str) }, .keys = &.{ P("labels", .str), P("values", .str), size, P("index", .boolean) }, .dur = 0.8 },
    // 3D
    .{ .name = "box", .kind = .draw, .pos = &.{ P("at", .point), P("size", .vec) }, .keys = &.{wire}, .dur = 0.6 },
    .{ .name = "sphere", .kind = .draw, .pos = &.{ P("at", .point), P("r", .num) }, .keys = &.{wire}, .dur = 0.6 },
    .{ .name = "cyl", .kind = .draw, .pos = &.{ P("from", .point), P("to", .point), P("r", .num) }, .keys = &.{wire}, .dur = 0.6 },
    .{ .name = "model", .kind = .draw, .pos = &.{ P("at", .point), P("url", .str) }, .keys = &.{size}, .dur = 0.8 },
    // change
    .{ .name = "move", .kind = .change, .pos = &.{ P("target", .id), P("to", .point) }, .keys = &.{on_key}, .dur = 0.6 },
    .{ .name = "rot", .kind = .change, .pos = &.{ P("target", .id), P("rot", .vec) }, .dur = 0.6 },
    .{ .name = "scale", .kind = .change, .pos = &.{ P("target", .id), P("scale", .num) }, .dur = 0.5 },
    .{ .name = "color", .kind = .change, .pos = &.{ part_target, P("color", .color) }, .dur = 0.4 },
    .{ .name = "fade", .kind = .change, .pos = &.{ part_target, P("opacity", .num) }, .dur = 0.4 },
    .{ .name = "set", .kind = .change, .pos = &.{P("target", .id)}, .keys = &.{
        P("pos", .point), P("rot", .vec), P("scale", .num), P("color", .color), P("opacity", .num), P("text", .str),
        P("focus", .range),
    }, .dur = 0.5 },
    .{ .name = "hl", .kind = .change, .pos = &.{.{ .name = "ids", .ty = .id, .many = true, .part = true, .any_pin = true }}, .keys = &.{P("color", .color)}, .dur = 0.8, .replay = false },
    .{ .name = "spin", .kind = .change, .pos = &.{ P("target", .id), P("rate", .vec) }, .dur = 0 },
    .{ .name = "group", .kind = .flow, .pos = &.{.{ .name = "ids", .ty = .id, .many = true }}, .dur = 0, .needs_name = true },
};

pub fn findOp(name: []const u8) ?*const Op {
    for (&ops) |*op| if (std.mem.eql(u8, op.name, name)) return op;
    return null;
}

pub const default_board: Vec3 = .{ 16, 9, 0 };
pub const board_min: Vec3 = .{ 8, 4.5, 0 };
pub const board_max: Vec3 = .{ 40, 24, 24 };

pub const Anchor = enum { center, top, bottom, left, right, front, back, start, end };

pub const named_colors = [_]struct { []const u8, u24 }{
    .{ "red", 0xef5350 },    .{ "orange", 0xffa726 }, .{ "yellow", 0xffee58 },
    .{ "green", 0x66bb6a },  .{ "teal", 0x26a69a },   .{ "cyan", 0x4dd0e1 },
    .{ "blue", 0x42a5f5 },   .{ "purple", 0xab47bc }, .{ "pink", 0xf06292 },
    .{ "white", 0xf5f5f5 },  .{ "gray", 0x9e9e9e },   .{ "grey", 0x9e9e9e },
    .{ "black", 0x212121 },  .{ "brown", 0x8d6e63 },
};

// ───────────────────────────── values ─────────────────────────────

const Vec3 = [3]f64;

const Point = union(enum) {
    abs: Vec3,
    ref: struct { id: []const u8, anchor: []const u8, off: Vec3 },
};

const Value = union(enum) {
    num: f64,
    vec: Vec3,
    point: Point,
    str: []const u8,
    color: u24,
    range: [2]f64,
    boolean: bool,
    id: []const u8,
    word: []const u8,
    list: []Value,
};

// ───────────────────────────── scene ─────────────────────────────

const Entity = struct {
    op: []const u8, // static string from `ops`
    parent: ?[]const u8, // owned by the names map (key of the parent)
    /// Pin names, comma-separated (owned; "" if none): `R1.a`, `cpu.clk`.
    ports: []const u8 = "",
    /// Words it shows on the board (its text and label; owned; "" if none),
    /// and whether it is faded out: a question's answer mustn't be readable there.
    shown: []const u8 = "",
    hidden: bool = false,
    /// Where a `pt` sits (board coordinates), so `A.top+0,0.4` can be placed.
    pos: ?[2]f64 = null,
    /// Estimated board-space extent (x0, y0, x1, y1) of text, panels, blocks,
    /// waves and nodes placed at board coordinates; null when unknown or moved.
    box: ?[4]f64 = null,
    /// For axes: their data ranges (plots are sampled against them).
    axes: ?AxesRanges = null,

    fn hasPort(e: Entity, name: []const u8) bool {
        var it = std.mem.splitScalar(u8, e.ports, ',');
        while (it.next()) |p| if (p.len > 0 and std.mem.eql(u8, p, name)) return true;
        return false;
    }
};

const AxesRanges = struct {
    is3: bool,
    x: [2]f64,
    y: [2]f64,
    z: [2]f64,
    xlog: bool = false,
    ylog: bool = false,
    /// 2D axes at board coordinates: the plot area (x0, y0, x1, y1), for the label lint.
    body: ?[4]f64 = null,
};

/// Names that currently exist. Shared by every producer feeding one scene.
pub const Scene = struct {
    gpa: Allocator,
    names: std.StringArrayHashMapUnmanaged(Entity) = .empty,
    auto_id: u32 = 0,
    /// Usable board area (x -w/2..w/2, y -h/2..h/2) and the depth of the stage in
    /// front of it; set by `board`, kept by `clear`.
    board: Vec3 = default_board,
    /// The title's length in characters (0: none); it sits at the board's top.
    title_len: usize = 0,
    /// Set by `Stream` for the lines of a `par` … `end` block after the first.
    force_par: bool = false,
    /// Sample `plot` and `surf` into points (IR fields `polys` and `zgrid`).
    /// Off only in tests that check the rest of the output.
    sample: bool = true,
    /// Values computed by `data` commands, as text: "d.x" → "1 2 3". Later
    /// lines (and prose) use them as {d.x}. They outlive `clear`.
    vars: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Drawings defined with `def` (name → the op and its arguments, and its block),
    /// placed with `use`. They outlive `clear`.
    defs: std.StringArrayHashMapUnmanaged(Def) = .empty,
    /// What runs a `data` command's code (the server, `vcl figs`; in the
    /// browser, a table of results computed ahead of time). Null: none.
    compute: ?Compute = null,

    pub const Compute = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, lang: []const u8, code: []const u8, key: []const u8) Computed,
    };
    /// JSON of the code's variables, or why there is none (both owned by the scene's gpa).
    pub const Computed = union(enum) { json: []u8, err: []u8, missing };

    pub fn init(gpa: Allocator) Scene {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Scene) void {
        s.freeAll();
        s.names.deinit(s.gpa);
        var it = s.vars.iterator();
        while (it.next()) |kv| {
            s.gpa.free(kv.key_ptr.*);
            s.gpa.free(kv.value_ptr.*);
        }
        s.vars.deinit(s.gpa);
        for (s.defs.keys(), s.defs.values()) |k, d| {
            s.gpa.free(k);
            d.free(s.gpa);
        }
        s.defs.deinit(s.gpa);
    }

    pub const Def = struct {
        op: []const u8, // static, from `ops`
        args: []u8, // the arguments after the position, as written
        body: ?[]u8,
        fn free(d: Def, gpa: Allocator) void {
            gpa.free(d.args);
            if (d.body) |b| gpa.free(b);
        }
    };

    fn setVar(s: *Scene, name: []const u8, text: []const u8) !void {
        const v = try s.gpa.dupe(u8, text);
        errdefer s.gpa.free(v);
        if (s.vars.getPtr(name)) |old| {
            s.gpa.free(old.*);
            old.* = v;
            return;
        }
        const k = try s.gpa.dupe(u8, name);
        errdefer s.gpa.free(k);
        try s.vars.put(s.gpa, k, v);
    }

    /// `text` with every {name.field} of a `data` result replaced by its value
    /// (other braces, as in LaTeX, stay). Allocated in `a` (or `text` itself).
    pub fn expand(s: *const Scene, a: Allocator, text: []const u8) Allocator.Error![]const u8 {
        if (s.vars.count() == 0 or std.mem.indexOfScalar(u8, text, '{') == null) return text;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '{') if (std.mem.indexOfScalarPos(u8, text, i, '}')) |j| {
                if (s.vars.get(text[i + 1 .. j])) |v| {
                    try out.appendSlice(a, v);
                    i = j + 1;
                    continue;
                }
            };
            try out.append(a, text[i]);
            i += 1;
        }
        return out.items;
    }

    pub fn reset(s: *Scene) void {
        s.freeAll();
        s.names.clearRetainingCapacity();
        s.title_len = 0;
    }

    /// The title's box (as drawn: 0.62 high, centred 0.65 below the board's top edge).
    fn titleBox(s: *const Scene) ?[4]f64 {
        if (s.title_len == 0) return null;
        const sz = 0.62;
        const w = @as(f64, @floatFromInt(s.title_len)) * 0.45 * sz + 0.4 * sz;
        const y = s.board[1] / 2 - 0.65;
        const h: f64 = 1.0 * sz; // the letters, not the text's padding
        return .{ -w / 2, y - h / 2, w / 2, y + h / 2 };
    }

    fn freeAll(s: *Scene) void {
        for (s.names.keys(), s.names.values()) |k, e| {
            s.gpa.free(k);
            s.gpa.free(e.ports);
            s.gpa.free(e.shown);
        }
    }

    fn setShown(s: *Scene, name: []const u8, text: []const u8) !void {
        const e = s.names.getPtr(name) orelse return;
        const t = try s.gpa.dupe(u8, text);
        s.gpa.free(e.shown);
        e.shown = t;
    }

    fn add(s: *Scene, name: []const u8, op: []const u8, parent: ?[]const u8, ports: []const u8) !void {
        if (s.names.contains(name)) s.remove(name);
        const key = try s.gpa.dupe(u8, name);
        errdefer s.gpa.free(key);
        const owned_ports = try s.gpa.dupe(u8, ports);
        errdefer s.gpa.free(owned_ports);
        const parent_key: ?[]const u8 = if (parent) |p| (s.names.getKey(p) orelse null) else null;
        try s.names.put(s.gpa, key, .{ .op = op, .parent = parent_key, .ports = owned_ports });
    }

    /// Remove `name` and everything parented (transitively) to it.
    fn remove(s: *Scene, name: []const u8) void {
        const key = s.names.getKey(name) orelse return;
        // Children first, since they point at `key`.
        var i: usize = 0;
        while (i < s.names.count()) {
            const e = s.names.values()[i];
            if (e.parent) |p| if (p.ptr == key.ptr) {
                s.remove(s.names.keys()[i]);
                i = 0;
                continue;
            };
            i += 1;
        }
        const gone = s.names.get(key).?;
        _ = s.names.orderedRemove(key);
        s.gpa.free(key);
        s.gpa.free(gone.ports);
        s.gpa.free(gone.shown);
    }

    fn setParent(s: *Scene, child: []const u8, parent: []const u8) void {
        const pk = s.names.getKey(parent) orelse return;
        if (s.names.getPtr(child)) |e| e.parent = pk;
    }

    /// Parse and execute one complete line, writing IR/diagnostic JSON lines.
    pub fn command(s: *Scene, text: []const u8, line_no: u32, out: *Writer) Writer.Error!void {
        return s.commandBody(text, null, line_no, out);
    }

    /// A command whose last string argument is a `<<TAG` … `TAG` block.
    pub fn commandBody(s: *Scene, text: []const u8, body: ?[]const u8, line_no: u32, out: *Writer) Writer.Error!void {
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        var p: LineParser = .{ .scene = s, .arena = arena_state.allocator(), .line_no = line_no, .out = out, .body = body };
        // def/use: a definition, or a line that becomes the defined op.
        const run_text = s.defOrUse(&p, text, body) catch |err| switch (err) {
            error.Bad => return p.emitDiag("error", p.err_msg),
            error.OutOfMemory => return p.emitDiag("error", "out of memory"),
            error.WriteFailed => return error.WriteFailed,
        } orelse return;
        p.run(run_text) catch |err| switch (err) {
            error.Bad => try p.emitDiag("error", p.err_msg),
            error.OutOfMemory => try p.emitDiag("error", "out of memory"),
            error.WriteFailed => return error.WriteFailed,
        };
    }

    /// `def NAME OP [args] [<<END …]`: remember a drawing (null: nothing more to run).
    /// `[&] [name:] use NAME P [key=value…]`: the defined OP at P, these keys replacing
    /// the defined ones (returns the line to run instead). Anything else runs as is.
    fn defOrUse(s: *Scene, p: *LineParser, text: []const u8, body: ?[]const u8) LineParser.Error!?[]const u8 {
        const code = std.mem.trim(u8, text, " \t");
        var rest = code;
        var prefix: std.ArrayList(u8) = .empty; // "& name: "
        if (std.mem.startsWith(u8, rest, "&")) {
            try prefix.appendSlice(p.arena, "& ");
            rest = std.mem.trimStart(u8, rest[1..], " \t");
        }
        var word_end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
        if (std.mem.indexOfScalar(u8, rest[0..word_end], ':')) |c| { // name: op
            try prefix.appendSlice(p.arena, rest[0 .. c + 1]);
            try prefix.append(p.arena, ' ');
            rest = std.mem.trimStart(u8, rest[c + 1 ..], " \t");
            word_end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
        }
        const word = rest[0..word_end];
        const args = std.mem.trim(u8, rest[word_end..], " \t");
        if (std.mem.eql(u8, word, "def")) {
            if (prefix.items.len > 0) return p.fail("def: give the name after def (def flower sketch …), not before it", .{});
            const toks = try splitArgs(p.arena, args);
            if (toks.len < 2) return p.fail("def: def NAME OP [arguments…], then use NAME x,y: e.g. def flower sketch size=3 <<END … END", .{});
            const name = toks[0];
            if (!isIdent(name)) return p.fail("def: '{s}' isn't a plain name", .{name});
            if (findOp(name) != null or std.mem.eql(u8, name, "def") or std.mem.eql(u8, name, "use")) return p.fail("def: '{s}' is an op; pick another name", .{name});
            const op = findOp(toks[1]) orelse return p.fail("def: unknown op '{s}'", .{toks[1]});
            if (op.pos.len == 0 or !std.mem.eql(u8, op.pos[0].name, "at") or op.pos[0].ty != .point)
                return p.fail("def: {s} can't be defined (only ops placed at a point: sketch, svg, text, tex, node, code, table, nn, block, …)", .{op.name});
            const op_args = std.mem.trim(u8, args[std.mem.indexOf(u8, args, toks[1]).? + toks[1].len ..], " \t");
            // Try it at 0,0 on a blank scene, so mistakes show on this line.
            var trial = Scene.init(s.gpa);
            defer trial.deinit();
            trial.sample = false;
            trial.compute = s.compute;
            var aw: Writer.Allocating = .init(p.arena);
            const line = try std.fmt.allocPrint(p.arena, "{s} 0,0 {s}", .{ op.name, op_args });
            try trial.commandBody(line, body, p.line_no, &aw.writer);
            var it = std.mem.splitScalar(u8, aw.written(), '\n');
            var bad = false;
            while (it.next()) |l| if (std.mem.startsWith(u8, l, "{\"op\":\"diag\"")) {
                if (std.mem.indexOf(u8, l, "\"level\":\"error\"") != null) bad = true;
                // Placement and overlap advice is about where it is used, not the definition.
                if (std.mem.indexOf(u8, l, "runs off the") != null or std.mem.indexOf(u8, l, "overlaps") != null) continue;
                try p.out.writeAll(l);
                try p.out.writeAll("\n");
            };
            if (bad) return null;
            const gop = try s.defs.getOrPut(s.gpa, name);
            if (gop.found_existing) gop.value_ptr.free(s.gpa) else gop.key_ptr.* = try s.gpa.dupe(u8, name);
            gop.value_ptr.* = .{ .op = op.name, .args = try s.gpa.dupe(u8, op_args), .body = if (body) |b| try s.gpa.dupe(u8, b) else null };
            return null;
        }
        if (!std.mem.eql(u8, word, "use")) return text;
        const toks = try splitArgs(p.arena, args);
        if (toks.len < 2) return p.fail("use: use NAME x,y [key=value…] (a drawing made with def)", .{});
        const d = s.defs.get(toks[0]) orelse {
            if (suggest(toks[0], s.defs.keys())) |sg| return p.fail("use: nothing is defined as '{s}' (did you mean '{s}'?)", .{ toks[0], sg });
            return p.fail("use: nothing is defined as '{s}'; define it first: def {s} sketch … ", .{ toks[0], toks[0] });
        };
        if (body != null and d.body != null) return p.fail("use: '{s}' already has its block; give only key=value changes", .{toks[0]});
        if (body != null) p.body = body;
        if (d.body) |b| p.body = b;
        // The defined arguments, minus keys this line gives again, then this line's.
        const given = toks[2..];
        var line: std.ArrayList(u8) = .empty;
        try line.print(p.arena, "{s}{s} {s}", .{ prefix.items, d.op, toks[1] });
        const defined = try splitArgs(p.arena, d.args);
        for (defined) |t| {
            const eq = std.mem.indexOfScalar(u8, t, '=');
            const replaced = if (eq) |e| for (given) |g| {
                if (std.mem.startsWith(u8, g, t[0 .. e + 1])) break true;
            } else false else false;
            if (replaced) continue;
            try line.append(p.arena, ' ');
            try line.appendSlice(p.arena, t);
        }
        for (given) |g| {
            try line.append(p.arena, ' ');
            try line.appendSlice(p.arena, g);
        }
        return line.items;
    }

    /// Emit a `say` (used by mixed mode for prose).
    pub fn say(s: *Scene, raw: []const u8, line_no: u32, out: *Writer) Writer.Error!void {
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        const text = s.expand(arena_state.allocator(), raw) catch raw;
        if (unroundedNumber(text)) |n| {
            const msg = std.fmt.allocPrint(arena_state.allocator(), "round numbers for speech (\"{s}\" is hard to follow by ear: \"about …\")", .{n}) catch "";
            try out.print("{{\"op\":\"diag\",\"level\":\"warning\",\"line\":{d},\"msg\":", .{line_no});
            try writeJsonString(out, msg);
            try out.writeAll("}\n");
        }
        try out.print("{{\"op\":\"say\",\"line\":{d},\"par\":false,\"dur\":", .{line_no});
        try writeNum(out, speechDuration(text));
        try out.writeAll(",\"text\":");
        try writeJsonString(out, text);
        try out.writeAll("}\n");
    }
};

/// A `data` value as VCL text: a number (6 significant digits), a string as
/// it is, a list as "a b c", a list of rows as "x,y x,y". False: not usable.
fn dataText(a: Allocator, out: *std.ArrayList(u8), v: std.json.Value, depth: u8) Allocator.Error!bool {
    switch (v) {
        .integer => |i| try out.print(a, "{d}", .{i}),
        .float => |f| try dataNum(a, out, f),
        .number_string => |s| try out.appendSlice(a, s),
        .string => |s| try out.appendSlice(a, s),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .array => |arr| {
            if (depth > 1) return false;
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(a, if (depth == 0) ' ' else ',');
                if (!try dataText(a, out, item, depth + 1)) return false;
            }
        },
        else => return false,
    }
    return true;
}

fn dataNum(a: Allocator, out: *std.ArrayList(u8), f: f64) Allocator.Error!void {
    if (!std.math.isFinite(f)) return out.appendSlice(a, "0");
    if (f == @round(f) and @abs(f) < 1e15) return out.print(a, "{d}", .{@as(i64, @intFromFloat(f))});
    const mag = std.math.log10(@abs(f));
    const decimals: usize = @intFromFloat(std.math.clamp(5 - @floor(mag), 0, 12));
    var buf: [64]u8 = undefined;
    var s: []const u8 = std.fmt.bufPrint(&buf, "{d:.[1]}", .{ f, decimals }) catch return out.appendSlice(a, "0");
    if (std.mem.indexOfScalar(u8, s, '.') != null) {
        s = std.mem.trimEnd(u8, s, "0");
        s = std.mem.trimEnd(u8, s, ".");
    }
    try out.appendSlice(a, s);
}

/// Does board text `hay` contain the answer `needle` (ignoring case and runs
/// of spaces)? Numbers must stand alone ("36" isn't in "360").
fn containsAnswer(hay: []const u8, needle: []const u8) bool {
    const n = std.mem.trim(u8, needle, " \t\n.");
    if (n.len == 0) return false;
    var i: usize = 0;
    while (i + n.len <= hay.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(hay[i .. i + n.len], n)) continue;
        const before = if (i > 0) hay[i - 1] else ' ';
        const after = if (i + n.len < hay.len) hay[i + n.len] else ' ';
        const numeric = std.ascii.isDigit(n[0]) or std.ascii.isDigit(n[n.len - 1]);
        if (numeric and (std.ascii.isDigit(before) or before == '.' or std.ascii.isDigit(after) or (after == '.' and i + n.len + 1 < hay.len and std.ascii.isDigit(hay[i + n.len + 1])))) continue;
        if (!numeric and (std.ascii.isAlphanumeric(before) or std.ascii.isAlphanumeric(after))) continue;
        return true;
    }
    // A formula matches however it is spaced: "V=IR" is "V = I R".
    if (std.mem.indexOfAny(u8, n, "=+*/^<>") != null) {
        var buf_h: [512]u8 = undefined;
        var buf_n: [256]u8 = undefined;
        const h2 = squeeze(&buf_h, hay);
        const n2 = squeeze(&buf_n, n);
        if (n2.len >= 3 and std.ascii.indexOfIgnoreCase(h2, n2) != null) return true;
    }
    return false;
}

/// The text without spaces (truncated to the buffer).
fn squeeze(buf: []u8, t: []const u8) []const u8 {
    var k: usize = 0;
    for (t) |c| {
        if (c == ' ' or c == '\t' or c == '\n') continue;
        if (k == buf.len) break;
        buf[k] = c;
        k += 1;
    }
    return buf[0..k];
}

/// Does the text hold most of the answer's key words (at least 3 of them, and
/// 80%)? A near-quote of a recall answer gives it away as surely as a quote.
fn holdsKeyWords(hay: []const u8, answer: []const u8) bool {
    var keys: usize = 0;
    var found: usize = 0;
    var it = std.mem.tokenizeAny(u8, answer, " \t\n,.?!:;'\"()");
    while (it.next()) |w| {
        if (w.len < 4 or isStopWord(w)) continue;
        keys += 1;
        if (containsWord(hay, w)) found += 1;
    }
    return keys >= 3 and found * 5 >= keys * 4;
}

/// A LaTeX formula's rough size: width in symbols, height in lines (a fraction
/// is about two, a matrix one per row). Commands count as one symbol (\alpha)
/// or none (\left, \mathbf, spacing); sub- and superscripts count 0.7.
pub fn texExtent(tex: []const u8) struct { w: f64, h: f64 } {
    const R = struct { w: f64, h: f64 };
    const Scan = struct {
        src: []const u8,
        i: usize = 0,
        fn group(sc: *@This()) R {
            // A {…} group, or a single symbol.
            if (sc.i < sc.src.len and sc.src[sc.i] == '{') {
                sc.i += 1;
                const r = sc.seq('}');
                if (sc.i < sc.src.len) sc.i += 1;
                return r;
            }
            return sc.atom();
        }
        fn atom(sc: *@This()) R {
            if (sc.i >= sc.src.len) return .{ .w = 0, .h = 1 };
            const c = sc.src[sc.i];
            if (c == '\\') {
                sc.i += 1;
                const st = sc.i;
                while (sc.i < sc.src.len and std.ascii.isAlphabetic(sc.src[sc.i])) sc.i += 1;
                const cmd = sc.src[st..sc.i];
                if (cmd.len == 0) { // \, \; \{ …
                    if (sc.i < sc.src.len) sc.i += 1;
                    return .{ .w = if (st < sc.src.len and (sc.src[st] == '{' or sc.src[st] == '}' or sc.src[st] == '|')) 1 else 0.3, .h = 1 };
                }
                if (std.mem.eql(u8, cmd, "frac") or std.mem.eql(u8, cmd, "dfrac") or std.mem.eql(u8, cmd, "tfrac")) {
                    const a = sc.group();
                    const b = sc.group();
                    return .{ .w = @max(a.w, b.w) + 0.4, .h = a.h + b.h };
                }
                if (std.mem.eql(u8, cmd, "sqrt")) {
                    const a = sc.group();
                    return .{ .w = a.w + 1, .h = a.h + 0.15 };
                }
                if (std.mem.eql(u8, cmd, "begin")) return sc.env();
                if (std.mem.eql(u8, cmd, "end")) {
                    _ = sc.group();
                    return .{ .w = 0, .h = 1 };
                }
                if (std.mem.eql(u8, cmd, "quad")) return .{ .w = 1.7, .h = 1 };
                if (std.mem.eql(u8, cmd, "qquad")) return .{ .w = 3.4, .h = 1 };
                const zero = [_][]const u8{ "left", "right", "mathbf", "mathrm", "mathit", "mathcal", "mathbb", "boldsymbol", "operatorname", "text", "textbf", "displaystyle", "limits", "big", "Big", "bigg", "Bigg", "hat", "bar", "vec", "tilde", "dot", "ddot", "overline", "underline" };
                for (zero) |z| if (std.mem.eql(u8, cmd, z)) {
                    if (sc.i < sc.src.len and sc.src[sc.i] == '{') return sc.group();
                    return .{ .w = 0, .h = 1 };
                };
                const wide = [_][]const u8{ "sum", "prod", "int", "lim", "log", "ln", "sin", "cos", "tan", "exp", "max", "min", "det" };
                for (wide) |z| if (std.mem.eql(u8, cmd, z)) return .{ .w = if (z.len > 3) 2.2 else @as(f64, @floatFromInt(@max(z.len, 2))) * 0.8, .h = 1 };
                return .{ .w = 1, .h = 1 }; // \alpha, \cdot, \to …
            }
            sc.i += 1;
            return switch (c) {
                ' ', '\t', '\n', '{', '}', '&' => .{ .w = 0, .h = 1 },
                '=', '+', '-', '<', '>' => .{ .w = 1.6, .h = 1 }, // with spacing around
                ',', '.', ';' => .{ .w = 0.5, .h = 1 },
                else => .{ .w = 1, .h = 1 },
            };
        }
        /// A sequence up to `stop` (or the end): widths add, heights take the tallest.
        fn seq(sc: *@This(), stop: u8) R {
            var r: R = .{ .w = 0, .h = 1 };
            while (sc.i < sc.src.len and sc.src[sc.i] != stop) {
                const c = sc.src[sc.i];
                if (c == '^' or c == '_') {
                    sc.i += 1;
                    const a = sc.group();
                    r.w += 0.7 * a.w;
                    r.h = @max(r.h, 1 + 0.35 * a.h);
                    continue;
                }
                const a = if (c == '{') sc.group() else sc.atom();
                r.w += a.w;
                r.h = @max(r.h, a.h);
            }
            return r;
        }
        /// \begin{env}…\end{env}: rows split at \\\\, columns at &.
        fn env(sc: *@This()) R {
            _ = sc.group(); // its name
            const start = sc.i;
            const end = std.mem.indexOfPos(u8, sc.src, start, "\\end") orelse sc.src.len;
            const body = sc.src[start..end];
            sc.i = end;
            var rows = std.mem.splitSequence(u8, body, "\\\\");
            var nrow: f64 = 0;
            var cols: [16]f64 = @splat(0);
            var ncol: usize = 0;
            var row_h: f64 = 0;
            while (rows.next()) |row| {
                if (std.mem.trim(u8, row, " \t\n").len == 0) continue;
                nrow += 1;
                var cells = std.mem.splitScalar(u8, row, '&');
                var k: usize = 0;
                while (cells.next()) |cell| : (k += 1) if (k < cols.len) {
                    var inner: @This() = .{ .src = cell };
                    const r = inner.seq(0);
                    cols[k] = @max(cols[k], r.w);
                    row_h = @max(row_h, r.h);
                    ncol = @max(ncol, k + 1);
                };
            }
            var w: f64 = 1.6; // the brackets
            for (cols[0..ncol]) |cw| w += cw + 1.0;
            return .{ .w = w, .h = @max(1, nrow * row_h * 0.95) };
        }
    };
    var sc: Scan = .{ .src = tex };
    const r = sc.seq(0);
    return .{ .w = r.w, .h = r.h };
}

/// Do two boxes (x0, y0, x1, y1) overlap by more than a touch?
fn overlapArea(a: [4]f64, b: [4]f64) bool {
    return @min(a[2], b[2]) - @max(a[0], b[0]) > 0.1 and @min(a[3], b[3]) - @max(a[1], b[1]) > 0.1;
}

/// A grid cell's row and column from its part name ("r2c3"), 1-based.
fn gridCellOf(part: []const u8) ?[2]usize {
    if (part.len < 4 or part[0] != 'r') return null;
    const c = std.mem.indexOfScalar(u8, part, 'c') orelse return null;
    const r = std.fmt.parseInt(usize, part[1..c], 10) catch return null;
    const k = std.fmt.parseInt(usize, part[c + 1 ..], 10) catch return null;
    return .{ r, k };
}

/// How many numbers the text holds (runs of digits, with their decimal point).
fn countNumbers(t: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < t.len) {
        if (!std.ascii.isDigit(t[i])) {
            i += 1;
            continue;
        }
        n += 1;
        while (i < t.len and (std.ascii.isDigit(t[i]) or (t[i] == '.' and i + 1 < t.len and std.ascii.isDigit(t[i + 1])))) i += 1;
    }
    return n;
}

fn containsWord(hay: []const u8, w: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, hay, " \t\n,.?!:;'\"()");
    while (it.next()) |t| if (std.ascii.eqlIgnoreCase(t, w)) return true;
    return false;
}

fn isStopWord(w: []const u8) bool {
    const stop = [_][]const u8{ "which", "what", "where", "when", "that", "this", "these", "those", "there", "their", "with", "from", "into", "does", "have", "most", "more", "less", "than", "then", "they", "them", "your", "point", "board", "show", "shows", "part", "one", "each", "about", "would", "could", "should" };
    for (stop) |sw| if (std.ascii.eqlIgnoreCase(sw, w)) return true;
    return false;
}

fn clip(s: []const u8, n: usize) []const u8 {
    return if (s.len <= n) s else s[0..n];
}

/// Numbers with many decimals are hard to follow by ear: the first such, if any.
fn unroundedNumber(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (!std.ascii.isDigit(text[i]) or (i > 0 and (std.ascii.isDigit(text[i - 1]) or text[i - 1] == '.'))) continue;
        var j = i;
        while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
        if (j + 1 < text.len and text[j] == '.' and std.ascii.isDigit(text[j + 1])) {
            var k = j + 1;
            while (k < text.len and std.ascii.isDigit(text[k])) k += 1;
            if (k - j - 1 >= 3) return text[i..k];
            i = k;
        } else i = j;
    }
    return null;
}

fn speechDuration(text: []const u8) f64 {
    var words: f64 = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t\n");
    while (it.next()) |_| words += 1;
    return @max(1.2, words * 0.38 + 0.4);
}

// ───────────────────────────── line parser ─────────────────────────────

const Token = struct { text: []const u8, col: usize };

const LineParser = struct {
    scene: *Scene,
    arena: Allocator,
    line_no: u32,
    out: *Writer,
    err_msg: []const u8 = "",
    op: *const Op = undefined,
    /// Text of a `<<TAG` block; stands in as the last positional argument.
    body: ?[]const u8 = null,
    /// The board position lintBounds resolved for this command (for a pt's `pos`).
    at_resolved: ?[2]f64 = null,
    /// This line's sketch, checked once (its parts, shape count, aspect).
    sketch: ?SketchInfo = null,

    const Error = error{ Bad, OutOfMemory, WriteFailed };

    fn fail(p: *LineParser, comptime fmt: []const u8, args: anytype) Error {
        p.err_msg = std.fmt.allocPrint(p.arena, fmt, args) catch "error";
        return error.Bad;
    }

    fn emitDiag(p: *LineParser, level: []const u8, msg: []const u8) Writer.Error!void {
        try p.out.print("{{\"op\":\"diag\",\"level\":\"{s}\",\"line\":{d},\"msg\":", .{ level, p.line_no });
        try writeJsonString(p.out, msg);
        try p.out.writeAll("}\n");
    }

    fn warn(p: *LineParser, comptime fmt: []const u8, args: anytype) Error!void {
        const msg = try std.fmt.allocPrint(p.arena, fmt, args);
        try p.emitDiag("warning", msg);
    }

    fn tokenize(p: *LineParser, line: []const u8) Error![]Token {
        var toks: std.ArrayList(Token) = .empty;
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (c == ' ' or c == '\t' or c == '\r') {
                i += 1;
                continue;
            }
            // Comment: '#' at line start or followed by whitespace/end.
            if (c == '#' and (toks.items.len == 0 or i + 1 == line.len or line[i + 1] == ' ' or line[i + 1] == '\t')) break;
            const start = i;
            var in_str = false;
            while (i < line.len) : (i += 1) {
                const ch = line[i];
                if (in_str) {
                    if (ch == '\\' and i + 1 < line.len) {
                        i += 1;
                    } else if (ch == '"') {
                        in_str = false;
                        // A string ends the token: `"a": "b"` is a typo, not one value.
                        if (i + 1 < line.len and !(line[i + 1] == ' ' or line[i + 1] == '\t' or line[i + 1] == '\r'))
                            return p.fail("unexpected '{c}' right after the closing quote at column {d} (a quoted string must be followed by a space)", .{ line[i + 1], i + 1 });
                    }
                } else if (ch == '"') {
                    in_str = true;
                } else if (ch == ' ' or ch == '\t' or ch == '\r') break;
            }
            if (in_str) return p.fail("unterminated string starting at column {d}", .{start + 1});
            try toks.append(p.arena, .{ .text = line[start..i], .col = start + 1 });
        }
        return toks.items;
    }

    /// A {d.x} left after expansion, where d is a `data` block: x isn't among its results.
    fn warnUnknownVars(p: *LineParser, line: []const u8) Error!void {
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, i, '{')) |a| {
            const b = std.mem.indexOfScalarPos(u8, line, a, '}') orelse return;
            i = a + 1;
            const ref = line[a + 1 .. b];
            const dot = std.mem.indexOfScalar(u8, ref, '.') orelse continue;
            const block = ref[0..dot];
            const v = ref[dot + 1 ..];
            if (v.len == 0 or !isIdent(v)) continue;
            if (p.scene.vars.get(try std.fmt.allocPrint(p.arena, "{s}.__data__", .{block})) == null) continue;
            const skipped = p.scene.vars.get(try std.fmt.allocPrint(p.arena, "{s}.__skipped__", .{block})) orelse "";
            var it = std.mem.tokenizeScalar(u8, skipped, ' ');
            while (it.next()) |s| if (std.mem.eql(u8, s, v))
                return p.warn("{{{s}}}: {s}'s '{s}' isn't numbers in rows (a ragged list, or one holding None or tuples?), so it can't be used; make it an array or a list of numbers", .{ ref, block, v });
            return p.warn("{{{s}}}: the data block {s} sets no variable '{s}'", .{ ref, block, v });
        }
    }

    fn run(p: *LineParser, src_line: []const u8) Error!void {
        // {d.x} from `data` results, except in code that runs (fig/data: f-strings use braces).
        var line = src_line;
        if (p.scene.vars.count() > 0) {
            const first = try p.tokenize(src_line);
            const runs_code = for (first) |t| {
                const op_text = if (std.mem.indexOfScalar(u8, t.text, ':')) |c| t.text[c + 1 ..] else t.text;
                if (op_text.len == 0 or std.mem.eql(u8, t.text, "&")) continue;
                break std.mem.eql(u8, op_text, "fig") or std.mem.eql(u8, op_text, "data") or std.mem.eql(u8, op_text, "&fig") or std.mem.eql(u8, op_text, "&data");
            } else false;
            if (!runs_code) {
                line = try p.scene.expand(p.arena, src_line);
                if (p.body) |b| p.body = try p.scene.expand(p.arena, b);
                try p.warnUnknownVars(line);
            }
        }
        var toks = try p.tokenize(line);
        if (toks.len == 0) return;

        var par = p.scene.force_par;
        var name: ?[]const u8 = null;

        // '&' prefix, alone or glued to the next token.
        if (std.mem.eql(u8, toks[0].text, "&")) {
            par = true;
            toks = toks[1..];
        } else if (toks[0].text[0] == '&') {
            par = true;
            toks[0].text = toks[0].text[1..];
        }
        if (toks.len == 0) return p.fail("'&' must be followed by a command", .{});

        // 'name:' or 'name:op'.
        if (std.mem.indexOfScalar(u8, toks[0].text, ':')) |colon| {
            const n = toks[0].text[0..colon];
            if (!isIdent(n)) return p.fail("invalid name '{s}' (names are letters, digits and _, not starting with a digit)", .{n});
            name = n;
            const rest = toks[0].text[colon + 1 ..];
            if (rest.len == 0) {
                toks = toks[1..];
            } else toks[0].text = rest;
            if (toks.len == 0) return p.fail("'{s}:' must be followed by a command", .{n});
        }

        const op_name = toks[0].text;
        p.op = findOp(op_name) orelse {
            var names: [ops.len][]const u8 = undefined;
            for (ops, 0..) |o, i| names[i] = o.name;
            if (looksLikeProse(toks))
                return p.fail("unknown command '{s}': this line looks like prose; text that mixes prose and ```vcl fences must be sent with mode=mixed", .{op_name});
            if (suggest(op_name, &names)) |s|
                return p.fail("unknown command '{s}' (did you mean '{s}'?)", .{ op_name, s });
            return p.fail("unknown command '{s}'", .{op_name});
        };
        const op = p.op;
        if (name) |n| {
            if (op.kind != .draw and !op.needs_name and !op.question)
                return p.fail("{s}: does not create anything, so it can't be named '{s}'", .{ op.name, n });
        }
        if (op.needs_name and name == null)
            return p.fail("{s}: needs a name, e.g. 'g: {s} a b'", .{ op.name, op.name });

        // Split positionals and key=value.
        var positional: std.ArrayList(Token) = .empty;
        var keyed: std.ArrayList(struct { key: []const u8, val: Token }) = .empty;
        for (toks[1..]) |t| {
            if (t.text[0] != '"') if (std.mem.indexOfScalar(u8, t.text, '=')) |eq| {
                const k = t.text[0..eq];
                if (isIdent(k)) {
                    if (eq + 1 == t.text.len) return p.fail("{s}: '{s}=' needs a value", .{ op.name, k });
                    try keyed.append(p.arena, .{ .key = k, .val = .{ .text = t.text[eq + 1 ..], .col = t.col + eq + 1 } });
                    continue;
                }
            };
            try positional.append(p.arena, t);
        }
        if (p.body != null) try positional.append(p.arena, .{ .text = heredoc_marker, .col = 0 });

        // Positionals.
        const Field = struct { name: []const u8, val: Value };
        var fields: std.ArrayList(Field) = .empty;
        var pi: usize = 0;
        for (op.pos) |param| {
            if (param.many) {
                const rest = positional.items[pi..];
                if (rest.len < param.min and p.body == null) return p.fail("{s}: expected at least {d} {s} for '{s}', got {d}{s}", .{
                    op.name, param.min, tyName(param.ty), param.name, rest.len, usageHint(op),
                });
                if (rest.len > param.max) return p.fail("{s}: at most {d} values for '{s}', got {d}", .{ op.name, param.max, param.name, rest.len });
                var list: std.ArrayList(Value) = .empty;
                for (rest) |t| {
                    if (t.text.ptr == heredoc_marker.ptr and param.ty == .str) {
                        var lines = std.mem.splitScalar(u8, p.body.?, '\n');
                        while (lines.next()) |l| if (std.mem.trim(u8, l, " \t\r").len > 0)
                            try list.append(p.arena, .{ .str = std.mem.trimEnd(u8, l, "\r") });
                    } else try list.append(p.arena, try p.value(param, t.text));
                }
                try fields.append(p.arena, .{ .name = param.name, .val = .{ .list = list.items } });
                pi = positional.items.len;
                break;
            }
            if (pi >= positional.items.len) {
                if (param.opt) break;
                return p.fail("{s}: missing '{s}' ({s}){s}", .{ op.name, param.name, tyName(param.ty), usageHint(op) });
            }
            try fields.append(p.arena, .{ .name = param.name, .val = try p.value(param, positional.items[pi].text) });
            pi += 1;
        }
        if (pi < positional.items.len) {
            const extra = positional.items[pi];
            if (extra.text.ptr == heredoc_marker.ptr)
                return p.fail("{s}: has no text argument for a <<TAG block{s}", .{ op.name, usageHint(op) });
            if (isIdent(extra.text))
                return p.fail("{s}: unexpected argument '{s}' (optional settings are written key=value){s}", .{ op.name, extra.text, usageHint(op) });
            return p.fail("{s}: unexpected argument '{s}'{s}", .{ op.name, extra.text, usageHint(op) });
        }

        // Keys.
        var dur: f64 = op.dur;
        var ease: ?[]const u8 = null;
        var on: ?[]const u8 = null;
        key_loop: for (keyed.items) |kv| {
            const k = kv.key;
            if (std.mem.eql(u8, k, "op") or std.mem.eql(u8, k, "id") or std.mem.eql(u8, k, "par") or std.mem.eql(u8, k, "line"))
                return p.fail("{s}: '{s}' is reserved", .{ op.name, k });
            const param = blk: {
                for (op.keys) |kp| if (std.mem.eql(u8, kp.name, k)) break :blk kp;
                for (timing_keys) |kp| if (std.mem.eql(u8, kp.name, k)) break :blk kp;
                if (op.kind == .draw) for (draw_keys) |kp| if (std.mem.eql(u8, kp.name, k)) break :blk kp;
                // Unknown: warn and skip.
                var cands: std.ArrayList([]const u8) = .empty;
                for (op.keys) |kp| try cands.append(p.arena, kp.name);
                for (timing_keys) |kp| try cands.append(p.arena, kp.name);
                if (op.kind == .draw) for (draw_keys) |kp| try cands.append(p.arena, kp.name);
                if (suggest(k, cands.items)) |s|
                    try p.warn("{s}: unknown key '{s}' ignored (did you mean '{s}'?)", .{ op.name, k, s })
                else
                    try p.warn("{s}: unknown key '{s}' ignored", .{ op.name, k });
                continue :key_loop;
            };
            for (fields.items) |f| if (std.mem.eql(u8, f.name, k))
                return p.fail("{s}: '{s}' given twice", .{ op.name, k });
            const v = try p.value(param, kv.val.text);
            if (std.mem.eql(u8, k, "dur")) {
                if (v.num < 0) return p.fail("{s}: dur must be >= 0", .{op.name});
                dur = v.num;
                continue;
            }
            if (std.mem.eql(u8, k, "ease")) {
                ease = v.word;
                continue;
            }
            if (std.mem.eql(u8, k, "on")) on = v.id;
            try fields.append(p.arena, .{ .name = k, .val = v });
        }

        // Ops drawn on axes (plot, bars, …) belong to them: deleting the axes deletes them.
        if (op.pos.len > 0 and op.pos[0].of_op != null and std.mem.eql(u8, op.pos[0].name, "axes"))
            on = fields.items[0].val.id;

        // Op-specific checks.
        if (std.mem.eql(u8, op.name, "wait")) {
            if (fields.items[0].val.num < 0) return p.fail("wait: seconds must be >= 0", .{});
            dur = fields.items[0].val.num;
        }
        const axes_label_box: ?[4]f64 = if (std.mem.eql(u8, op.name, "axes")) try p.checkAxes(fields.items, on == null) else null;
        if (op.question) try p.checkQuestion(&fields);
        if (std.mem.eql(u8, op.name, "data")) return p.runData(name.?, fieldStr(fields.items, "lang").?, fieldStr(fields.items, "code").?);
        if (std.mem.eql(u8, op.name, "fig") and std.mem.trim(u8, fieldStr(fields.items, "code").?, " \t\r\n").len == 0)
            return p.fail("fig: the code is empty; put it in a <<END block: f: fig 0,0 python <<END … END", .{});
        if (std.mem.eql(u8, op.name, "say") and !hasKey(keyed.items, "dur")) dur = speechDuration(fields.items[0].val.str);
        if (fieldStr(fields.items, "pen")) |pn| if (!std.mem.eql(u8, pn, "even")) if (fieldVal(fields.items, "dash")) |d| if (d.boolean)
            try p.warn("{s}: dash=true is ignored with pen={s} (a tapered stroke is drawn solid)", .{ op.name, pn });
        if (std.mem.eql(u8, op.name, "divide")) {
            // n defaults to 2 (halves); labels, if given, one per part.
            const nv = fieldVal(fields.items, "n");
            const n = if (nv) |v| v.num else 2;
            if (n != @floor(n) or n < 2 or n > 24) return p.fail("divide: n must be a whole number of parts, 2..24", .{});
            if (nv == null) try fields.append(p.arena, .{ .name = "n", .val = .{ .num = 2 } });
            if (fieldStr(fields.items, "labels")) |l| {
                var k: usize = 0;
                var it = std.mem.splitScalar(u8, l, ',');
                while (it.next()) |_| k += 1;
                if (k != @as(usize, @intFromFloat(n))) return p.fail("divide: {d} labels for {d} parts; give one per part (or none)", .{ k, n });
            }
        }
        if (std.mem.eql(u8, op.name, "ellipse")) {
            const r = fields.items[1].val.vec;
            if (r[0] <= 0 or r[1] <= 0) return p.fail("ellipse: radii must be > 0: rx,ry", .{});
        }
        if (std.mem.eql(u8, op.name, "arc")) {
            const sp = fields.items[2].val.range;
            if (fields.items[1].val.num <= 0) return p.fail("arc: the radius must be > 0", .{});
            if (sp[0] == sp[1]) return p.fail("arc: the span {d}..{d} is empty; give from..to in degrees (0 is right, 90 up)", .{ sp[0], sp[1] });
        }
        if (std.mem.eql(u8, op.name, "sketch")) {
            p.sketch = try p.checkSketch(fieldStr(fields.items, "src").?);
            const info = p.sketch.?;
            // About a third of a second a stroke, so a pen can be followed.
            if (!hasKey(keyed.items, "dur")) dur = std.math.clamp(0.6 + 0.3 * @as(f64, @floatFromInt(info.shapes)), 1.5, 8);
        }
        if (std.mem.eql(u8, op.name, "say")) if (unroundedNumber(fields.items[0].val.str)) |n|
            try p.warn("say: round numbers for speech (\"{s}\" is hard to follow by ear: \"about …\")", .{n});
        if (std.mem.eql(u8, op.name, "title")) {
            const t = fields.items[0].val.str;
            p.scene.title_len = std.unicode.utf8CountCodepoints(t) catch t.len;
            if (p.scene.titleBox()) |tb| try p.lintOverlap("the title", tb);
        }
        if (std.mem.eql(u8, op.name, "board")) {
            var b = default_board;
            if (fields.items.len > 0) {
                b = fields.items[0].val.vec;
                for (0..3) |k| if (b[k] < board_min[k] or b[k] > board_max[k]) {
                    const axis = [_][]const u8{ "width", "height", "depth" };
                    return p.fail("board: {s} {d} is out of range ({d}..{d}); the default is 16,9 (and depth 0)", .{ axis[k], b[k], board_min[k], board_max[k] });
                };
                fields.items[0].val.vec = b;
            }
            p.scene.board = b;
        }
        const box: ?[4]f64 = if (on == null) (try p.lintBounds(fields.items)) orelse axes_label_box else null;
        var samples: ?[]const u8 = null;
        if (std.mem.eql(u8, op.name, "plot") or std.mem.eql(u8, op.name, "surf") or std.mem.eql(u8, op.name, "contour"))
            samples = try p.sample(fields.items);
        const derived: ?Derived = try p.derive(fields.items);
        if (std.mem.eql(u8, op.name, "group")) {
            for (fields.items[0].val.list) |v| if (std.mem.eql(u8, v.id, name.?))
                return p.fail("group: '{s}' can't contain itself", .{v.id});
        }

        // Effects on the scene.
        var id_buf: [16]u8 = undefined;
        const id: ?[]const u8 = if (op.kind == .draw or op.needs_name) name orelse blk: {
            p.scene.auto_id += 1;
            break :blk std.fmt.bufPrint(&id_buf, "_{d}", .{p.scene.auto_id}) catch unreachable;
        } else if (op.question) name else null;

        if (op.question) {
            // A question's name only labels its answer; it isn't on the board.
        } else if (std.mem.eql(u8, op.name, "clear")) {
            p.scene.reset();
        } else if (op.kind == .change and !std.mem.eql(u8, op.name, "color") and !std.mem.eql(u8, op.name, "hl")) {
            // Moved, turned, scaled or faded: its old extent no longer holds.
            if (p.scene.names.getPtr(fields.items[0].val.id)) |e| {
                e.box = null;
                if (std.mem.eql(u8, op.name, "fade")) e.hidden = fields.items[1].val.num < 0.1;
            }
            if (std.mem.eql(u8, op.name, "set")) if (fieldStr(fields.items, "text")) |t|
                try p.scene.setShown(fields.items[0].val.id, t);
        } else if (std.mem.eql(u8, op.name, "del")) {
            for (fields.items[0].val.list) |v| p.scene.remove(v.id);
        } else if (id) |i| {
            var ports: []const u8 = "";
            if (std.mem.eql(u8, op.name, "part")) {
                const kind = fieldStr(fields.items, "kind").?;
                for (part_pins) |pp| if (std.mem.eql(u8, pp[0], kind)) {
                    ports = pp[1];
                };
            } else if (std.mem.eql(u8, op.name, "sketch")) {
                ports = p.sketch.?.ids;
            } else if (std.mem.eql(u8, op.name, "divide")) {
                const n: usize = @intFromFloat(fieldVal(fields.items, "n").?.num);
                var all: std.ArrayList(u8) = .empty;
                for (0..n + 1) |k| try all.print(p.arena, "{s}P{d}", .{ if (k > 0) "," else "", k });
                ports = all.items;
            } else if (std.mem.eql(u8, op.name, "block")) {
                var all: std.ArrayList(u8) = .empty;
                for ([_][]const u8{ "in", "out", "top", "bottom" }) |side| {
                    const list = fieldStr(fields.items, side) orelse continue;
                    var it = std.mem.splitScalar(u8, list, ',');
                    while (it.next()) |raw| {
                        const port = std.mem.trim(u8, raw, " ");
                        if (port.len == 0) continue;
                        if (!isIdent(port)) return p.fail("block: port '{s}' must be a plain name (letters, digits, _)", .{port});
                        if (std.meta.stringToEnum(Anchor, port) != null) return p.fail("block: port '{s}' clashes with the anchor of the same name; pick another", .{port});
                        var dup = std.mem.splitScalar(u8, all.items, ',');
                        while (dup.next()) |d| if (std.mem.eql(u8, d, port)) return p.fail("block: port '{s}' listed twice", .{port});
                        if (all.items.len > 0) try all.append(p.arena, ',');
                        try all.appendSlice(p.arena, port);
                    }
                }
                ports = all.items;
                try p.lintBlock(fields.items);
            } else if (std.mem.eql(u8, op.name, "code") or std.mem.eql(u8, op.name, "table")) {
                // Numbered rows: code lines L1…, table data rows R1… (after the header).
                const is_code = op.name[0] == 'c';
                var n: usize = 0;
                if (is_code) {
                    n = std.mem.count(u8, fieldStr(fields.items, "text").?, "\n") + 1;
                } else {
                    for (fields.items) |f| if (std.mem.eql(u8, f.name, "rows")) {
                        n = f.val.list.len;
                    };
                    const header = for (fields.items) |f| {
                        if (std.mem.eql(u8, f.name, "header")) break f.val.boolean;
                    } else true;
                    if (header and n > 0) n -= 1;
                }
                var all: std.ArrayList(u8) = .empty;
                for (1..@min(n, 999) + 1) |k| {
                    if (all.items.len > 0) try all.append(p.arena, ',');
                    try all.print(p.arena, "{c}{d}", .{ @as(u8, if (is_code) 'L' else 'R'), k });
                }
                ports = all.items;
            } else if (std.mem.eql(u8, op.name, "wave")) {
                // Signals are pins under their identifier form: "FIFO write" → w.FIFO_write, d[7:0] → w.d.
                var all: std.ArrayList(u8) = .empty;
                var owners: std.ArrayList(struct { []const u8, []const u8 }) = .empty; // pin, signal name
                for (fields.items) |f| if (std.mem.eql(u8, f.name, "rows")) for (f.val.list) |row| {
                    const head = std.mem.sliceTo(row.str, '|');
                    const colon = std.mem.lastIndexOfScalar(u8, head, ':');
                    const pat = if (colon) |c| head[c + 1 ..] else head;
                    for (pat) |ch| if (std.mem.indexOfScalar(u8, "01zxpn=.23456789 \t", ch) == null)
                        return p.fail("wave: unknown symbol '{c}' in \"{s}\" (use 0 1 z x . = p n, after 'name:')", .{ ch, row.str });
                    const nm = std.mem.trim(u8, head[0 .. colon orelse 0], " ");
                    if (nm.len == 0) continue;
                    const pin = try wavePin(p.arena, nm);
                    if (pin.len == 0 or std.meta.stringToEnum(Anchor, pin) != null) {
                        try p.warn("wave: signal '{s}' gets no pin (point at it with an offset from the wave instead, or rename it)", .{nm});
                        continue;
                    }
                    const earlier = for (owners.items) |o| {
                        if (std.mem.eql(u8, o[0], pin)) break o[1];
                    } else null;
                    if (earlier) |e| {
                        try p.warn("wave: signals '{s}' and '{s}' both become the pin '{s}'; only '{s}' gets it", .{ e, nm, pin, e });
                        continue;
                    }
                    try owners.append(p.arena, .{ pin, nm });
                    if (all.items.len > 0) try all.append(p.arena, ',');
                    try all.appendSlice(p.arena, pin);
                };
                ports = all.items;
            }
            if (derived) |d| ports = d.ports;
            if (box) |b| try p.lintOverlap(i, b);
            try p.scene.add(i, op.name, on, ports);
            {
                // What it shows in words (text, node, tex, code, table rows; and any label).
                var words: std.ArrayList(u8) = .empty;
                for (fields.items) |f| {
                    const is_words = std.mem.eql(u8, f.name, "text") or std.mem.eql(u8, f.name, "label") or
                        (std.mem.eql(u8, f.name, "rows") and !std.mem.eql(u8, op.name, "wave"));
                    if (!is_words) continue;
                    switch (f.val) {
                        .str => |t| try words.appendSlice(p.arena, t),
                        .list => |l| for (l) |v| if (v == .str) {
                            try words.appendSlice(p.arena, v.str);
                            try words.append(p.arena, '\n');
                        },
                        else => {},
                    }
                    try words.append(p.arena, '\n');
                }
                // A grid with text=true shows its numbers: one line per row.
                if (std.mem.eql(u8, op.name, "grid")) if (fieldVal(fields.items, "text")) |t| if (t == .boolean and t.boolean) {
                    const cols: usize = @intFromFloat(fieldVal(fields.items, "dims").?.vec[1]);
                    var it = std.mem.tokenizeAny(u8, fieldStr(fields.items, "values").?, " \t\r\n,;");
                    var k: usize = 0;
                    while (it.next()) |v| : (k += 1) {
                        try words.appendSlice(p.arena, v);
                        try words.append(p.arena, if ((k + 1) % cols == 0) '\n' else ' ');
                    }
                };
                if (words.items.len > 0) try p.scene.setShown(i, words.items);
                if (fieldVal(fields.items, "opacity")) |o| if (o == .num and o.num < 0.1) {
                    p.scene.names.getPtr(i).?.hidden = true;
                };
            }
            if (std.mem.eql(u8, op.name, "axes")) p.scene.names.getPtr(i).?.axes = axesRanges(fields.items);
            if (box) |b| p.scene.names.getPtr(i).?.box = b;
            if (std.mem.eql(u8, op.name, "pt")) p.scene.names.getPtr(i).?.pos = p.at_resolved;
            if (std.mem.eql(u8, op.name, "group"))
                for (fields.items[0].val.list) |v| {
                    p.scene.setParent(v.id, i);
                    if (p.scene.names.getPtr(v.id)) |e| e.box = null; // the group may move them
                };
        }

        // Emit.
        const o = p.out;
        try o.print("{{\"op\":\"{s}\"", .{op.name});
        if (id) |i| {
            try o.writeAll(",\"id\":");
            try writeJsonString(o, i);
        }
        try o.print(",\"line\":{d},\"par\":{},\"dur\":", .{ p.line_no, par });
        try writeNum(o, dur);
        if (ease) |e| try o.print(",\"ease\":\"{s}\"", .{e});
        for (fields.items) |f| {
            try o.writeAll(",");
            try writeJsonString(o, f.name);
            try o.writeAll(":");
            try writeValue(o, f.val);
        }
        if (samples) |sm| if (p.scene.sample) try o.writeAll(sm);
        if (std.mem.eql(u8, op.name, "fig")) {
            const key = figKey(fieldStr(fields.items, "lang").?, fieldStr(fields.items, "code").?);
            try o.print(",\"key\":\"{s}\"", .{&key});
        }
        if (derived) |d| try o.writeAll(d.json);
        try o.writeAll("}\n");
    }

    /// `name: data LANG <<END … END`: run the code (through the scene's
    /// `compute`) and keep its variables as {name.var}. No IR of its own.
    fn runData(p: *LineParser, name: []const u8, lang: []const u8, code: []const u8) Error!void {
        if (std.mem.trim(u8, code, " \t\r\n").len == 0) return p.fail("data: the code is empty; put it in a <<END block: d: data python <<END … END", .{});
        const key = dataKey(lang, code);
        const c = p.scene.compute orelse return p.fail("data: nothing here runs code: open the lesson through `vcl serve` run inside `nix develop` (it has Python), or compute its results ahead with `vcl figs FILE`", .{});
        const result = c.run(c.ctx, lang, code, &key);
        const json = switch (result) {
            .json => |j| j,
            .err => |e| {
                defer p.scene.gpa.free(e);
                return p.fail("data: {s}", .{e});
            },
            .missing => return p.fail("data: not computed here (offline, or a published copy without this lesson's results): open it through `vcl serve` run inside `nix develop`, or run `vcl figs FILE` before publishing", .{}),
        };
        defer p.scene.gpa.free(json);
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, p.arena, json, .{}) catch return p.fail("data: unreadable results", .{});
        if (parsed != .object) return p.fail("data: unreadable results", .{});
        var it = parsed.object.iterator();
        var n: usize = 0;
        try p.scene.setVar(try std.fmt.allocPrint(p.arena, "{s}.__data__", .{name}), "");
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key_ptr.*, "__skipped__")) {
                // Variables the lesson can't use: named if a line asks for one.
                var names: std.ArrayList(u8) = .empty;
                if (kv.value_ptr.* == .array) for (kv.value_ptr.array.items) |x| if (x == .string) {
                    try names.appendSlice(p.arena, x.string);
                    try names.append(p.arena, ' ');
                };
                try p.scene.setVar(try std.fmt.allocPrint(p.arena, "{s}.__skipped__", .{name}), names.items);
                continue;
            }
            var buf: std.ArrayList(u8) = .empty;
            if (!try dataText(p.arena, &buf, kv.value_ptr.*, 0)) continue;
            const full = try std.fmt.allocPrint(p.arena, "{s}.{s}", .{ name, kv.key_ptr.* });
            try p.scene.setVar(full, buf.items);
            n += 1;
        }
        if (n == 0) try p.warn("data: the code set no numbers, lists or strings to use as {{{s}.…}}", .{name});
    }

    /// quiz/pick need answer=N (1-based, several for quiz/pick: 1,3) among
    /// their choices; estimate's answer must lie in its range. match, order and
    /// fill are parsed into the lists the clients use (pairs, extra; parts, blanks).
    fn checkQuestion(p: *LineParser, list: anytype) Error!void {
        const op = p.op.name;
        try p.shapeQuestion(list);
        const fields = list.items;
        // hide=a,b: board things hidden while the question is open (back once it's answered).
        for (fields) |*f| if (std.mem.eql(u8, f.name, "hide")) {
            var ids: std.ArrayList(Value) = .empty;
            var it = std.mem.tokenizeAny(u8, f.val.str, ", ");
            while (it.next()) |id| {
                if (p.scene.names.get(id) == null) return p.fail("{s}: hide: unknown name '{s}'", .{ op, id });
                try ids.append(p.arena, .{ .id = id });
            }
            if (ids.items.len == 0) return p.fail("{s}: hide= needs names: hide=a,b", .{op});
            f.val = .{ .list = ids.items };
        };
        const choices: ?usize = for (fields) |f| {
            if (std.mem.eql(u8, f.name, "options") or std.mem.eql(u8, f.name, "ids")) break f.val.list.len;
        } else null;
        if (choices) |n| {
            if (n < 2) return p.fail("{s}: needs at least 2 choices, got {d}", .{ op, n });
            if (n > (if (op[0] == 'q') @as(usize, 8) else 12)) return p.fail("{s}: at most {d} choices, got {d}", .{ op, @as(usize, if (op[0] == 'q') 8 else 12), n });
            const answer = for (fields) |f| {
                if (std.mem.eql(u8, f.name, "answer")) break f.val.list;
            } else return p.fail("{s}: needs answer=N, the number of the right choice (1 is the first; answer=1,3 if several are right)", .{op});
            for (answer, 0..) |a, i| {
                const k = a.num;
                if (k != @floor(k) or k < 1 or k > @as(f64, @floatFromInt(n)))
                    return p.fail("{s}: answer {d} isn't one of the choices (1..{d})", .{ op, k, n });
                for (answer[0..i]) |b| if (b.num == k) return p.fail("{s}: answer {d} listed twice", .{ op, k });
            }
        }
        if (std.mem.eql(u8, op, "estimate")) {
            const r = fields[1].val.range;
            const answer = for (fields) |f| {
                if (std.mem.eql(u8, f.name, "answer")) break f.val.num;
            } else return p.fail("estimate: needs answer=N, the right value", .{});
            if (answer < r[0] or answer > r[1]) return p.fail("estimate: answer {d} is outside the slider's range {d}..{d}", .{ answer, r[0], r[1] });
            for (fields) |f| if (std.mem.eql(u8, f.name, "tol") and f.val.num < 0) return p.fail("estimate: tol must be >= 0", .{});
            for (fields) |f| if (std.mem.eql(u8, f.name, "step") and f.val.num <= 0) return p.fail("estimate: step must be > 0", .{});
            // A guess lands in the middle (and the slider used to start there).
            const span = r[1] - r[0];
            if (span > 0 and @abs(answer - (r[0] + r[1]) / 2) < span * 0.08)
                try p.warn("estimate: the answer sits in the middle of {d}..{d}, where a guess lands; shift or widen the range", .{ r[0], r[1] });
        }
        try p.lintQuestion(fields);
    }

    /// Advice on how well a question tests memory (docs/LESSON-DESIGN.md):
    /// one fact per recall card, no giveaway option lengths, and above all no
    /// answer left readable on the board.
    fn lintQuestion(p: *LineParser, fields: anytype) Error!void {
        const op = p.op.name;
        const q = fieldStr(fields, "q") orelse "";
        var needles: std.ArrayList([]const u8) = .empty; // texts that would give the answer away
        var short_num: ?[]const u8 = null; // an estimate answer of one or two digits
        if (std.mem.eql(u8, op, "recall")) {
            const a = fieldStr(fields, "answer").?;
            var words: usize = 0;
            var it = std.mem.tokenizeAny(u8, a, " \t\n");
            while (it.next()) |_| words += 1;
            const recap = containsWord(q, "list") or containsWord(q, "recap") or containsWord(q, "summarise") or containsWord(q, "summarize");
            if (words > 20 and !recap) try p.warn("recall: the answer has {d} words; one fact per card (about 20 words at most) keeps the self-rating honest: split it into cards", .{words});
            try needles.append(p.arena, a);
        }
        if (std.mem.eql(u8, op, "estimate")) {
            const a = fieldVal(fields, "answer").?.num;
            var buf: std.ArrayList(u8) = .empty;
            try dataNum(p.arena, &buf, a);
            if (buf.items.len >= 2) try needles.append(p.arena, buf.items);
            var digits: usize = 0;
            for (buf.items) |c| digits += @intFromBool(std.ascii.isDigit(c));
            if (digits <= 2) short_num = buf.items;
        }
        const answer: []const Value = if (fieldVal(fields, "answer")) |v| (if (v == .list) v.list else &.{}) else &.{};
        if (std.mem.eql(u8, op, "quiz")) {
            const opts = fieldVal(fields, "options").?.list;
            var right_len: usize = 0;
            var wrong_max: usize = 0;
            for (opts, 1..) |o, k| {
                const is_right = for (answer) |a| {
                    if (a.num == @as(f64, @floatFromInt(k))) break true;
                } else false;
                if (is_right) {
                    right_len = @max(right_len, o.str.len);
                    if (o.str.len >= 4) try needles.append(p.arena, o.str);
                } else wrong_max = @max(wrong_max, o.str.len);
            }
            if (answer.len == 1 and right_len > wrong_max + 15 and @as(f64, @floatFromInt(right_len)) > 1.4 * @as(f64, @floatFromInt(wrong_max)))
                try p.warn("quiz: the right option is much the longest, and the longest is what a guess picks; even out their lengths", .{});
        }
        if (std.mem.eql(u8, op, "fill")) {
            const parts = fieldVal(fields, "parts").?.list;
            const blanks = fieldVal(fields, "blanks").?.list;
            var full: std.ArrayList(u8) = .empty; // the sentence filled in right
            for (parts, 0..) |part, i| {
                try full.appendSlice(p.arena, part.str);
                if (i < blanks.len) try full.appendSlice(p.arena, blanks[i].list[0].str);
            }
            const t = std.mem.trim(u8, full.items, " \t");
            if (t.len >= 5) try needles.append(p.arena, t);
            for (blanks, 1..) |b, k| {
                const right = b.list[0].str.len;
                var wrong_max: usize = 0;
                for (b.list[1..]) |o| wrong_max = @max(wrong_max, o.str.len);
                if (b.list.len > 1 and right > wrong_max + 10 and @as(f64, @floatFromInt(right)) > 1.4 * @as(f64, @floatFromInt(wrong_max)))
                    try p.warn("fill: in blank {d} the right option is much the longest, and the longest is what a guess picks; even out their lengths", .{k});
            }
            for (blanks, 1..) |b, k| if (b.list.len == 1)
                try p.warn("fill: blank {d} has only one option, so it answers itself; add wrong ones: [right|wrong|wrong]", .{k});
        }
        // order: every step, in order, in one text on the board (the list it asks for).
        if (std.mem.eql(u8, op, "order")) {
            const items = fieldVal(fields, "items").?.list;
            for (p.scene.names.keys(), p.scene.names.values()) |id, e| {
                if (e.hidden or e.shown.len == 0 or isHidden(fields, id)) continue;
                var at: usize = 0;
                const all = for (items) |v| {
                    const k = std.ascii.indexOfIgnoreCasePos(e.shown, at, std.mem.trim(u8, v.str, " \t.")) orelse break false;
                    at = k + 1;
                } else true;
                if (all) return p.warn("order: its steps are on the board in order (in {s}); add hide={s} to the question (hidden while asked, back after)", .{ id, id });
            }
        }
        // match: most pairs side by side in one text on the board (a table of them).
        if (std.mem.eql(u8, op, "match")) {
            const pairs = fieldVal(fields, "pairs").?.list;
            for (p.scene.names.keys(), p.scene.names.values()) |id, e| {
                if (e.hidden or e.shown.len == 0 or isHidden(fields, id)) continue;
                var both: usize = 0;
                for (pairs) |pr| {
                    if (containsAnswer(e.shown, pr.list[0].str) and containsAnswer(e.shown, pr.list[1].str)) both += 1;
                }
                if (both >= 2 and both * 2 >= pairs.len)
                    return p.warn("match: {d} of its {d} pairs are on the board together (in {s}); add hide={s} to the question (hidden while asked, back after)", .{ both, pairs.len, id, id });
            }
        }
        // Readable on the board right now?
        for (needles.items) |n| {
            for (p.scene.names.keys(), p.scene.names.values()) |id, e| {
                if (e.hidden or e.shown.len == 0 or isHidden(fields, id)) continue;
                // A one- or two-digit number among many (a table of weights) is chance.
                if (short_num != null and short_num.?.ptr == n.ptr and countNumbers(e.shown) >= 4) continue;
                if (containsAnswer(e.shown, n)) {
                    return p.warn("{s}: its answer is on the board (\"{s}\" in {s}); add hide={s} to the question (hidden while asked, back after)", .{ op, clip(n, 40), id, id });
                }
                if (std.mem.eql(u8, op, "recall") and holdsKeyWords(e.shown, n)) {
                    return p.warn("recall: most of its answer's words are on the board (in {s}); add hide={s} to the question (hidden while asked, back after)", .{ id, id });
                }
            }
        }
        // pick: the right one labelled with a word the question uses, and no other is.
        if (std.mem.eql(u8, op, "pick")) {
            const ids = fieldVal(fields, "ids").?.list;
            // A grid cell whose number is printed (text=true): asked by its value, or for the largest…
            for (answer) |a| {
                const k: usize = @intFromFloat(a.num);
                const id = ids[k - 1].id;
                const dot = std.mem.indexOfScalar(u8, id, '.') orelse continue;
                const e = p.scene.names.get(id[0..dot]) orelse continue;
                if (!std.mem.eql(u8, e.op, "grid") or e.shown.len == 0 or e.hidden or isHidden(fields, id[0..dot])) continue;
                const cell = gridCellOf(id[dot + 1 ..]) orelse continue;
                var rows = std.mem.splitScalar(u8, e.shown, '\n');
                var r: usize = 1;
                const v = while (rows.next()) |row| : (r += 1) {
                    if (r != cell[0]) continue;
                    var cs = std.mem.tokenizeScalar(u8, row, ' ');
                    var c: usize = 1;
                    break while (cs.next()) |x| : (c += 1) {
                        if (c == cell[1]) break x;
                    } else null;
                } else null;
                const superlative = for ([_][]const u8{ "largest", "smallest", "highest", "lowest", "biggest", "greatest", "maximum", "minimum", "max", "min", "most", "least", "strongest", "weakest" }) |w| {
                    if (containsWord(q, w)) break true;
                } else false;
                if (superlative or (v != null and containsAnswer(q, v.?)))
                    return p.warn("pick: {s} prints its numbers (text=true), so the right cell can be read off the board; ask on a copy drawn without text=true", .{id[0..dot]});
            }
            var qw = std.mem.tokenizeAny(u8, q, " \t\n,.?!:;'\"()");
            while (qw.next()) |w| {
                if (w.len < 4 or isStopWord(w)) continue;
                var right_has = false;
                var wrong_has = false;
                var right_id: []const u8 = "";
                for (ids, 1..) |v, k| {
                    const base = v.id[0 .. std.mem.indexOfScalar(u8, v.id, '.') orelse v.id.len];
                    const e = p.scene.names.get(base) orelse continue;
                    if (e.hidden or isHidden(fields, base) or !containsWord(e.shown, w)) continue;
                    const is_right = for (answer) |a| {
                        if (a.num == @as(f64, @floatFromInt(k))) break true;
                    } else false;
                    if (is_right) {
                        right_has = true;
                        right_id = base;
                    } else wrong_has = true;
                }
                if (right_has and !wrong_has)
                    return p.warn("pick: the right choice is labelled with \"{s}\", a word the question uses: that tests reading, not memory; fade its label first", .{w});
            }
        }
    }

    /// match: "a|b" pairs → [["a","b"],…] and extra="x|y" → ["x","y"]; order: no
    /// repeats; fill: its text → parts (the text around the blanks) and blanks
    /// (each blank's options, the right one first).
    fn shapeQuestion(p: *LineParser, list: anytype) Error!void {
        const op = p.op.name;
        const fields = list.items;
        if (std.mem.eql(u8, op, "match")) {
            var rights: std.ArrayList([]const u8) = .empty;
            var lefts: std.ArrayList([]const u8) = .empty;
            for (fields) |*f| if (std.mem.eql(u8, f.name, "pairs")) {
                const pairs = try p.arena.alloc(Value, f.val.list.len);
                for (f.val.list, 0..) |v, i| {
                    const bar = std.mem.indexOfScalar(u8, v.str, '|') orelse
                        return p.fail("match: \"{s}\" needs a | between the two sides: \"term|meaning\"", .{clip(v.str, 40)});
                    const a = std.mem.trim(u8, v.str[0..bar], " \t");
                    const b = std.mem.trim(u8, v.str[bar + 1 ..], " \t");
                    if (a.len == 0 or b.len == 0) return p.fail("match: \"{s}\" has an empty side", .{clip(v.str, 40)});
                    for (lefts.items) |x| if (std.mem.eql(u8, x, a)) return p.fail("match: \"{s}\" is on the left twice", .{clip(a, 40)});
                    for (rights.items) |x| if (std.mem.eql(u8, x, b)) return p.fail("match: \"{s}\" is on the right twice; each right-hand item matches one left-hand item", .{clip(b, 40)});
                    try lefts.append(p.arena, a);
                    try rights.append(p.arena, b);
                    const pair = try p.arena.alloc(Value, 2);
                    pair[0] = .{ .str = a };
                    pair[1] = .{ .str = b };
                    pairs[i] = .{ .list = pair };
                }
                f.val = .{ .list = pairs };
            };
            for (fields) |*f| if (std.mem.eql(u8, f.name, "extra")) {
                var extra: std.ArrayList(Value) = .empty;
                var it = std.mem.splitScalar(u8, f.val.str, '|');
                while (it.next()) |raw| {
                    const x = std.mem.trim(u8, raw, " \t");
                    if (x.len == 0) continue;
                    for (rights.items) |r| if (std.mem.eql(u8, r, x)) return p.fail("match: extra \"{s}\" is already a right-hand side", .{clip(x, 40)});
                    try rights.append(p.arena, x);
                    try extra.append(p.arena, .{ .str = x });
                }
                if (extra.items.len == 0) return p.fail("match: extra= needs decoys: extra=\"x|y\"", .{});
                if (rights.items.len > 10) return p.fail("match: at most 10 right-hand items with the decoys, got {d}", .{rights.items.len});
                f.val = .{ .list = extra.items };
            };
        } else if (std.mem.eql(u8, op, "order")) {
            const items = fieldVal(fields, "items").?.list;
            for (items, 0..) |v, i| {
                if (std.mem.trim(u8, v.str, " \t").len == 0) return p.fail("order: step {d} is empty", .{i + 1});
                for (items[0..i]) |w| if (std.mem.eql(u8, v.str, w.str)) return p.fail("order: \"{s}\" is listed twice", .{clip(v.str, 40)});
            }
        } else if (std.mem.eql(u8, op, "fill")) {
            const text = fieldStr(fields, "text").?;
            var parts: std.ArrayList(Value) = .empty;
            var blanks: std.ArrayList(Value) = .empty;
            var start: usize = 0; // where the current part began
            var i: usize = 0;
            while (std.mem.indexOfScalarPos(u8, text, i, '[')) |open| {
                const close = std.mem.indexOfScalarPos(u8, text, open, ']') orelse break;
                const inner = text[open + 1 .. close];
                i = close + 1;
                if (std.mem.indexOfScalar(u8, inner, '|') == null) continue; // [x]: just text
                var opts: std.ArrayList(Value) = .empty;
                var it = std.mem.splitScalar(u8, inner, '|');
                while (it.next()) |raw| {
                    const o = std.mem.trim(u8, raw, " \t");
                    if (o.len == 0) return p.fail("fill: blank {d} has an empty option: [{s}]", .{ blanks.items.len + 1, inner });
                    for (opts.items) |x| if (std.mem.eql(u8, x.str, o)) return p.fail("fill: blank {d} lists \"{s}\" twice", .{ blanks.items.len + 1, o });
                    try opts.append(p.arena, .{ .str = o });
                }
                if (opts.items.len > 6) return p.fail("fill: blank {d} has {d} options; at most 6", .{ blanks.items.len + 1, opts.items.len });
                try parts.append(p.arena, .{ .str = text[start..open] });
                try blanks.append(p.arena, .{ .list = opts.items });
                start = close + 1;
            }
            try parts.append(p.arena, .{ .str = text[start..] });
            if (blanks.items.len == 0) return p.fail("fill: no blanks; write each as [right|wrong|wrong] (the right one first; they're shown shuffled)", .{});
            if (blanks.items.len > 6) return p.fail("fill: {d} blanks; at most 6 (split it into two questions)", .{blanks.items.len});
            try list.append(p.arena, .{ .name = "parts", .val = .{ .list = parts.items } });
            try list.append(p.arena, .{ .name = "blanks", .val = .{ .list = blanks.items } });
        }
    }

    /// Is `id` in the question's hide= list?
    fn isHidden(fields: anytype, id: []const u8) bool {
        const h = fieldVal(fields, "hide") orelse return false;
        if (h != .list) return false;
        for (h.list) |v| if (std.mem.eql(u8, v.id, id)) return true;
        return false;
    }

    fn value(p: *LineParser, param: Param, text: []const u8) Error!Value {
        const op = p.op.name;
        if (text.ptr == heredoc_marker.ptr) {
            if (param.ty != .str) return p.fail("{s}: a <<END block can only fill a string argument, not '{s}'", .{ op, param.name });
            return .{ .str = p.body.? };
        }
        switch (param.ty) {
            .num => return .{ .num = parseNum(text) orelse
                return p.fail("{s}: expected a number for '{s}', got '{s}'", .{ op, param.name, text }) },
            .nums => {
                var vals: std.ArrayList(Value) = .empty;
                var it = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\""), ',');
                while (it.next()) |t| try vals.append(p.arena, .{ .num = parseNum(std.mem.trim(u8, t, " ")) orelse
                    return p.fail("{s}: expected a number or numbers like 1,3 for '{s}', got '{s}'", .{ op, param.name, text }) });
                return .{ .list = vals.items };
            },
            .vec => return .{ .vec = parseVec(text) orelse
                return p.fail("{s}: expected a vector like 1,2 or 1,2,3 for '{s}', got '{s}'", .{ op, param.name, text }) },
            .range => {
                const lines_ok = std.mem.eql(u8, param.name, "focus"); // line/row numbers: 3 or 3..5
                if (lines_ok) if (parseNum(text)) |n| return .{ .range = .{ n, n } };
                const dots = std.mem.indexOf(u8, text, "..") orelse
                    return p.fail("{s}: expected a range like -3..3 for '{s}', got '{s}'", .{ op, param.name, text });
                const a = parseNum(text[0..dots]);
                const b = parseNum(text[dots + 2 ..]);
                if (a == null or b == null) return p.fail("{s}: expected a range like -3..3 for '{s}', got '{s}'", .{ op, param.name, text });
                if (!(a.? < b.?) and !(lines_ok and a.? == b.?)) return p.fail("{s}: range '{s}' must go from low to high", .{ op, text });
                return .{ .range = .{ a.?, b.? } };
            },
            .str => {
                // hide=a,b: names, quoted or not.
                if (text[0] != '"' and std.mem.eql(u8, param.name, "hide")) return .{ .str = text };
                if (text[0] != '"') return p.fail("{s}: '{s}' must be a quoted string, e.g. \"{s}\"", .{ op, param.name, text });
                return .{ .str = try unescape(p.arena, text[1 .. text.len - 1], param.raw) };
            },
            .boolean => {
                if (param.nums and text[0] == '"') {
                    var vals: std.ArrayList(Value) = .empty;
                    var it = std.mem.tokenizeAny(u8, text[1 .. text.len - 1], ", \t");
                    while (it.next()) |t| try vals.append(p.arena, .{ .num = parseNum(t) orelse
                        return p.fail("{s}: '{s}' takes true/false or a list of numbers like \"1,2,5\"; got '{s}'", .{ op, param.name, t }) });
                    if (vals.items.len == 0) return p.fail("{s}: '{s}' is an empty list (use {s}=false for no ticks)", .{ op, param.name, param.name });
                    return .{ .list = vals.items };
                }
                const t = [_][]const u8{ "true", "on", "yes", "1" };
                const f = [_][]const u8{ "false", "off", "no", "0" };
                for (t) |w| if (std.ascii.eqlIgnoreCase(text, w)) return .{ .boolean = true };
                for (f) |w| if (std.ascii.eqlIgnoreCase(text, w)) return .{ .boolean = false };
                return p.fail("{s}: expected true/false for '{s}', got '{s}'", .{ op, param.name, text });
            },
            .word => {
                if (param.words.len == 0) {
                    for (text) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '+' or c == '#' or c == '-' or c == '.'))
                        return p.fail("{s}: '{s}' should be a plain word, got '{s}'", .{ op, param.name, text });
                    return .{ .word = text };
                }
                for (param.words) |w| if (std.mem.eql(u8, w, text)) return .{ .word = w };
                const list = try std.mem.join(p.arena, "|", param.words);
                return p.fail("{s}: '{s}' must be one of {s}, got '{s}'", .{ op, param.name, list, text });
            },
            .color => {
                if (text[0] == '#') {
                    const hex = text[1..];
                    const v = std.fmt.parseInt(u24, hex, 16) catch null;
                    if (v) |n| switch (hex.len) {
                        6 => return .{ .color = n },
                        3 => {
                            const r: u24 = (n >> 8) & 0xf;
                            const g: u24 = (n >> 4) & 0xf;
                            const b: u24 = n & 0xf;
                            return .{ .color = (r * 17) << 16 | (g * 17) << 8 | b * 17 };
                        },
                        else => {},
                    };
                    return p.fail("{s}: bad colour '{s}' (use #rgb or #rrggbb)", .{ op, text });
                }
                for (named_colors) |nc| if (std.ascii.eqlIgnoreCase(nc[0], text)) return .{ .color = nc[1] };
                var names: [named_colors.len][]const u8 = undefined;
                for (named_colors, 0..) |nc, i| names[i] = nc[0];
                if (suggest(text, &names)) |s| return p.fail("{s}: unknown colour '{s}' (did you mean '{s}'?)", .{ op, text, s });
                return p.fail("{s}: unknown colour '{s}' (use a name like blue or #rrggbb)", .{ op, text });
            },
            .id => {
                if (param.part) if (std.mem.indexOfScalar(u8, text, '.')) |dot| {
                    const n = text[0..dot];
                    const pin = text[dot + 1 ..];
                    if (!isIdent(n)) return p.fail("{s}: expected a name or name.part for '{s}', got '{s}'", .{ op, param.name, text });
                    const e = try p.lookup(n);
                    const ok = for (part_ops) |po| {
                        if (std.mem.eql(u8, po, e.op)) break true;
                    } else false;
                    if (!ok and !param.any_pin) return p.fail("{s}: '{s}' is a {s}; only parts of nn, grid, bits, bars, hist and sketch can be targeted (name.part)", .{ op, n, e.op });
                    if (!e.hasPort(pin)) {
                        var cands: std.ArrayList([]const u8) = .empty;
                        var it = std.mem.splitScalar(u8, e.ports, ',');
                        while (it.next()) |pn| if (pn.len > 0) try cands.append(p.arena, pn);
                        const hint = if (suggest(pin, cands.items)) |sg| try std.fmt.allocPrint(p.arena, " (did you mean '{s}'?)", .{sg}) else "";
                        if (param.any_pin and e.ports.len == 0) return p.fail("{s}: '{s}' (a {s}) has no pins; pick it whole", .{ op, n, e.op });
                        return p.fail("{s}: '{s}' has no {s} '{s}'{s}", .{ op, n, if (param.any_pin) "pin" else "part", pin, hint });
                    }
                    return .{ .id = text };
                };
                if (!isIdent(text)) return p.fail("{s}: expected a name for '{s}', got '{s}'", .{ op, param.name, text });
                const e = try p.lookup(text);
                if (param.of_op) |want| if (!std.mem.eql(u8, e.op, want)) {
                    // Things can sit on a figure from code too: in its axes' data coordinates.
                    // …and in a sketch, in its own SVG coordinates.
                    const on_fig = std.mem.eql(u8, param.name, "on") and (std.mem.eql(u8, e.op, "fig") or std.mem.eql(u8, e.op, "sketch"));
                    if (!on_fig) return p.fail("{s}: '{s}' is a {s}, not {s}{s}", .{ op, text, e.op, want, if (std.mem.eql(u8, param.name, "on")) ", fig or sketch" else "" });
                };
                return .{ .id = text };
            },
            .point => {
                const c = text[0];
                if (std.ascii.isDigit(c) or c == '-' or c == '+' or c == '.') {
                    return .{ .point = .{ .abs = parseVec(text) orelse
                        return p.fail("{s}: expected a point like 1,2 or a name for '{s}', got '{s}'", .{ op, param.name, text }) } };
                }
                var rest = text;
                var off: Vec3 = .{ 0, 0, 0 };
                if (std.mem.indexOfScalar(u8, rest, '+')) |plus| {
                    off = parseVec(rest[plus + 1 ..]) orelse
                        return p.fail("{s}: bad offset in '{s}' (write name.anchor+dx,dy)", .{ op, text });
                    rest = rest[0..plus];
                }
                var anchor: []const u8 = "center";
                var name = rest;
                if (std.mem.indexOfScalar(u8, rest, '.')) |dot| {
                    anchor = rest[dot + 1 ..];
                    name = rest[0..dot];
                }
                if (!isIdent(name)) return p.fail("{s}: expected a point like 1,2 or a name for '{s}', got '{s}'", .{ op, param.name, text });
                const e = try p.lookup(name);
                if (std.meta.stringToEnum(Anchor, anchor) == null and !e.hasPort(anchor)) {
                    // Suggest among this entity's pins and the standard anchors.
                    var cands: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.splitScalar(u8, e.ports, ',');
                    while (it.next()) |pin| if (pin.len > 0) try cands.append(p.arena, pin);
                    const pins = try std.mem.join(p.arena, ", ", cands.items);
                    for (std.meta.fieldNames(Anchor)) |f| try cands.append(p.arena, f);
                    const hint = if (suggest(anchor, cands.items)) |sg| try std.fmt.allocPrint(p.arena, " (did you mean '{s}'?)", .{sg}) else "";
                    if (pins.len > 0)
                        return p.fail("{s}: '{s}' has no pin '{s}'{s}; its pins are {s}", .{ op, name, anchor, hint, pins });
                    return p.fail("{s}: unknown anchor '{s}' in '{s}'{s}", .{ op, anchor, text, hint });
                }
                return .{ .point = .{ .ref = .{ .id = name, .anchor = anchor, .off = off } } };
            },
        }
    }

    /// Warn when a block is too small for its title and port names (the
    /// renderer can't move things the model placed, so say so up front).
    /// Estimates: title glyphs ~0.23 wide, port names ~0.15, as the viewer draws them.
    /// Log axes need a positive 2D range; explicit ticks should fall inside it.
    /// Also: do explicit axis labels stay on the board? Returns the xlabel's box
    /// (for the overlap lint) when the axes sit on the board at plain coordinates.
    fn checkAxes(p: *LineParser, fields: anytype, on_board: bool) Error!?[4]f64 {
        const A = axesRanges(fields);
        const box = if (on_board and !A.is3) try p.lintAxisLabels(fields, A) else null;
        try p.checkAxesRanges(fields, A);
        return box;
    }

    fn lintAxisLabels(p: *LineParser, fields: anytype, A: AxesRanges) Error!?[4]f64 {
        const at = if (fieldVal(fields, "at")) |v| (if (v == .point and v.point == .abs) v.point.abs else return null) else return null;
        const dims = if (fieldVal(fields, "size")) |v| v.vec else Vec3{ 8, 5, 0 };
        const s = 0.34; // label text size (viewer/js/runtime.js BUILD.axes)
        const bx = p.scene.board[0] / 2;
        const by = p.scene.board[1] / 2;
        // A label may use the board's margin (0.5 at the sides, 0.4 at the top: viewer/js/board.js), not beyond.
        const mx = 0.55;
        const my = 0.45;
        // Where the axis lines cross: 0, or the nearer end of the range.
        const cross = struct {
            fn pos(r: [2]f64, log: bool, len: f64) f64 {
                const t = struct {
                    fn f(v: f64, lg: bool, lo: f64) f64 {
                        return if (lg) @log10(if (v > 0) v else lo) else v;
                    }
                }.f;
                const v = std.math.clamp(0, r[0], r[1]);
                const a = t(r[0], log, r[0]);
                const b = t(r[1], log, r[0]);
                return (t(v, log, r[0]) - (a + b) / 2) * len / (b - a);
            }
        };
        var box: ?[4]f64 = null;
        if (fieldStr(fields, "xlabel")) |l| if (std.mem.trim(u8, l, " ").len > 0) {
            const chars: f64 = @floatFromInt(std.unicode.utf8CountCodepoints(l) catch l.len);
            const x0 = at[0] + dims[0] / 2 + 0.35;
            const x1 = x0 + chars * 0.45 * s + 0.4 * s;
            const y = at[1] + cross.pos(A.y, A.ylog, dims[1]);
            box = .{ x0, y - 0.4 * s, x1, y + 0.4 * s };
            if (x1 > bx + mx)
                try p.warn("axes: the xlabel \"{s}\" runs off the right of the board (to x {d:.1}; its edge is at {d:.1}); shorten it, or move or narrow the axes (size=)", .{ l, x1, bx + 0.5 });
        };
        if (fieldStr(fields, "ylabel")) |l| if (std.mem.trim(u8, l, " ").len > 0) {
            const chars: f64 = @floatFromInt(std.unicode.utf8CountCodepoints(l) catch l.len);
            const w = chars * 0.45 * s + 0.4 * s;
            const x = at[0] + cross.pos(A.x, A.xlog, dims[0]);
            const top = at[1] + dims[1] / 2 + 0.35 + 0.8 * s;
            if (top > by + my or x - w / 2 < -bx - mx or x + w / 2 > bx + mx)
                try p.warn("axes: the ylabel \"{s}\" runs off the board (it sits above the axes, x {d:.1}..{d:.1}, up to y {d:.1}; the board is {d}x{d}); shorten it, or move or shrink the axes", .{ l, x - w / 2, x + w / 2, top, 2 * bx, 2 * by });
        };
        // Labels and other charts: this xlabel into another's plot area, or this plot area onto another's xlabel.
        const body = A.body;
        for (p.scene.names.keys(), p.scene.names.values()) |k, e| {
            const o = e.axes orelse continue;
            if (box) |b| if (o.body) |ob| if (overlapArea(b, ob)) {
                try p.warn("axes: the xlabel \"{s}\" runs into the axes '{s}'; shorten it, or move the axes apart", .{ fieldStr(fields, "xlabel").?, k });
                break;
            };
            if (body) |nb| if (e.box) |eb| if (overlapArea(nb, eb)) {
                try p.warn("axes: these axes land on the xlabel of '{s}'; move them apart, or shorten that label", .{k});
                break;
            };
        }
        return box;
    }

    fn checkAxesRanges(p: *LineParser, fields: anytype, A: AxesRanges) Error!void {
        inline for (.{ "x", "y" }) |ax| {
            const log = @field(A, ax ++ "log");
            const r = @field(A, ax);
            if (log and A.is3) return p.fail("axes: " ++ ax ++ "log works on 2D axes only", .{});
            if (log and !(r[0] > 0)) return p.fail("axes: " ++ ax ++ "log=true needs a positive " ++ ax ++ " range, like " ++ ax ++ "=0.1..100; got {d}..{d}", .{ r[0], r[1] });
            if (fieldVal(fields, ax ++ "ticks")) |v| if (v == .list) {
                var out: usize = 0;
                for (v.list) |t| if (t.num < r[0] or t.num > r[1]) {
                    out += 1;
                };
                if (out > 0) try p.warn("axes: {d} of the " ++ ax ++ "ticks fall outside " ++ ax ++ "={d}..{d} and won't show", .{ out, r[0], r[1] });
            };
        }
    }

    /// Evaluate a `plot`/`surf` and return its sample fields as a JSON fragment
    /// (",\"polys\":…" or ",\"zgrid\":…"), in the axes' data coordinates.
    /// Mirrors what viewer/js/runtime.js used to sample client-side.
    fn sample(p: *LineParser, fields: anytype) Error![]const u8 {
        const op = p.op.name;
        const ax_name = fieldVal(fields, "axes").?.id;
        const A = (p.scene.names.get(ax_name) orelse return p.fail("{s}: unknown name '{s}'", .{ op, ax_name })).axes orelse
            return p.fail("{s}: '{s}' is not axes", .{ op, ax_name });
        var ep: expr.Parser = .{ .arena = p.arena };
        var buf: std.Io.Writer.Allocating = .init(p.arena);
        const w = &buf.writer;
        const decimals = struct {
            fn of(r: [2]f64) u8 {
                const q = @abs(r[1] - r[0]) / 20000;
                if (!(q > 0)) return 4;
                return @intFromFloat(std.math.clamp(@ceil(-@log10(q)), 0, 8));
            }
        };
        // On a log axis precision follows the low end (0.001 needs more digits than 1000).
        const dx = if (A.xlog) decimals.of(.{ 0, A.x[0] * 10 }) else decimals.of(A.x);
        const dy = if (A.ylog) decimals.of(.{ 0, A.y[0] * 10 }) else decimals.of(A.y);
        const dz = decimals.of(if (A.is3) A.z else A.y);

        if (std.mem.eql(u8, op, "surf")) {
            if (!A.is3) return p.fail("surf: needs 3D axes (give '{s}' a z=range)", .{ax_name});
            const src = fieldVal(fields, "expr").?.str;
            const f = expr.compile(&ep, src, "xy") catch |e| return p.exprFail(e, src, &ep);
            const xr = if (fieldVal(fields, "x")) |v| v.range else A.x;
            const yr = if (fieldVal(fields, "y")) |v| v.range else A.y;
            const res = if (fieldVal(fields, "res")) |v| v.num else 56;
            const n: usize = @intFromFloat(std.math.clamp(@floor(res + 0.5), 4, 160));
            const nf: f64 = @floatFromInt(n);
            w.print(",\"zgrid\":{{\"n\":{d},\"z\":[", .{n}) catch return error.OutOfMemory;
            for (0..n + 1) |j| for (0..n + 1) |i| {
                const x = xr[0] + (xr[1] - xr[0]) * @as(f64, @floatFromInt(i)) / nf;
                const y = yr[0] + (yr[1] - yr[0]) * @as(f64, @floatFromInt(j)) / nf;
                const z = f.eval(.{ .x = x, .y = y });
                if (i + j > 0) w.writeByte(',') catch return error.OutOfMemory;
                writeFixed(w, if (std.math.isFinite(z)) std.math.clamp(z, A.z[0], A.z[1]) else 0, dz) catch return error.OutOfMemory;
            };
            w.writeAll("]}") catch return error.OutOfMemory;
            return buf.written();
        }

        if (std.mem.eql(u8, op, "contour")) {
            if (A.is3) return p.fail("contour: needs 2D axes (for a height field on 3D axes use surf)", .{});
            if (A.xlog or A.ylog) return p.fail("contour: log axes aren't supported; plot log(z) on linear axes instead", .{});
            const src = fieldVal(fields, "expr").?.str;
            const f = expr.compile(&ep, src, "xy") catch |e| return p.exprFail(e, src, &ep);
            const xr = if (fieldVal(fields, "x")) |v| v.range else A.x;
            const yr = if (fieldVal(fields, "y")) |v| v.range else A.y;
            const res = if (fieldVal(fields, "res")) |v| v.num else 64;
            const n: usize = @intFromFloat(std.math.clamp(@floor(res + 0.5), 8, 200));
            const nf: f64 = @floatFromInt(n);
            const zs = try p.arena.alloc(f64, (n + 1) * (n + 1));
            var lo = std.math.inf(f64);
            var hi = -std.math.inf(f64);
            for (0..n + 1) |j| for (0..n + 1) |i| {
                const z = f.eval(.{
                    .x = xr[0] + (xr[1] - xr[0]) * @as(f64, @floatFromInt(i)) / nf,
                    .y = yr[0] + (yr[1] - yr[0]) * @as(f64, @floatFromInt(j)) / nf,
                });
                zs[j * (n + 1) + i] = z;
                if (std.math.isFinite(z)) {
                    lo = @min(lo, z);
                    hi = @max(hi, z);
                }
            };
            if (!(lo < hi)) return p.fail("contour: \"{s}\" is constant or undefined over this range: no levels to draw", .{src});
            const nl: usize = @intFromFloat(std.math.clamp(@round(if (fieldVal(fields, "levels")) |v| v.num else 8), 1, 40));
            w.writeAll(",\"contours\":[") catch return error.OutOfMemory;
            for (0..nl) |k| {
                const lv = lo + (hi - lo) * @as(f64, @floatFromInt(k + 1)) / @as(f64, @floatFromInt(nl + 1));
                if (k > 0) try w.writeByte(',');
                try w.writeAll("{\"z\":");
                try writeFixed(w, lv, 6);
                try w.writeAll(",\"polys\":");
                try contourLevel(p.arena, w, zs, n, xr, yr, lv, .{ dx, dy });
                try w.writeByte('}');
            }
            try w.writeByte(']');
            return buf.written();
        }

        const srcs = fieldVal(fields, "exprs").?.list;
        var fns: [3]expr.Expr = undefined;
        for (srcs, 0..) |v, k| fns[k] = expr.compile(&ep, v.str, "xt") catch |e| return p.exprFail(e, v.str, &ep);
        var polys: usize = 0;
        var cur: usize = 0; // points in the current polyline
        w.writeAll(",\"polys\":[") catch return error.OutOfMemory;
        const S = struct {
            fn brk(wr: *Writer, n_polys: *usize, n_cur: *usize) !void {
                if (n_cur.* > 0) {
                    try wr.writeAll("]");
                    n_polys.* += 1;
                }
                n_cur.* = 0;
            }
            fn push(wr: *Writer, n_polys: usize, n_cur: *usize, v: Vec3, d: [3]u8) !void {
                if (n_cur.* == 0) try wr.writeAll(if (n_polys > 0) ",[" else "[");
                if (n_cur.* > 0) try wr.writeAll(",");
                try wr.writeAll("[");
                try writeFixed(wr, v[0], d[0]);
                try wr.writeAll(",");
                try writeFixed(wr, v[1], d[1]);
                try wr.writeAll(",");
                try writeFixed(wr, v[2], d[2]);
                try wr.writeAll("]");
                n_cur.* += 1;
            }
        };
        const d3: [3]u8 = .{ dx, dy, dz };
        // A one-point polyline draws nothing: drop it (the writer can't unwrite,
        // so points are buffered until a second one arrives).
        var pending: ?Vec3 = null;
        const step = struct {
            fn ok(wr: *Writer, n_polys: *usize, n_cur: *usize, pend: *?Vec3, v: Vec3, d: [3]u8) !void {
                if (n_cur.* == 0) {
                    if (pend.*) |first| {
                        try S.push(wr, n_polys.*, n_cur, first, d);
                        pend.* = null;
                    } else {
                        pend.* = v;
                        return;
                    }
                }
                try S.push(wr, n_polys.*, n_cur, v, d);
            }
            fn brk(wr: *Writer, n_polys: *usize, n_cur: *usize, pend: *?Vec3) !void {
                pend.* = null;
                try S.brk(wr, n_polys, n_cur);
            }
        };
        if (srcs.len == 1) {
            const xr = if (fieldVal(fields, "x")) |v| v.range else A.x;
            // Work in screen units: log10 on a log axis (so sampling is even across decades).
            const toS = struct {
                fn f(y: f64, log: bool) f64 {
                    return if (!log) y else if (y > 0) @log10(y) else std.math.nan(f64);
                }
            }.f;
            const ylo = toS(A.y[0], A.ylog);
            const yhi = toS(A.y[1], A.ylog);
            const yspan = yhi - ylo;
            if (A.xlog and !(xr[0] > 0)) return p.fail("plot: x={d}..{d} must be positive on a log x axis", .{ xr[0], xr[1] });
            const N = 600;
            const stairs = if (fieldVal(fields, "step")) |v| v.boolean else false;
            var prev: ?f64 = null;
            var prev_x: f64 = xr[0];
            for (0..N + 1) |i| {
                const u = @as(f64, @floatFromInt(i)) / N;
                const x = if (A.xlog) xr[0] * std.math.pow(f64, xr[1] / xr[0], u) else xr[0] + (xr[1] - xr[0]) * u;
                const y = fns[0].eval(.{ .x = x, .t = x });
                const yv = toS(y, A.ylog);
                const in = std.math.isFinite(yv) and (A.is3 or (yv >= ylo - 0.05 * yspan and yv <= yhi + 0.05 * yspan));
                if (stairs and in and prev != null and y != prev.?) {
                    // A staircase: find where the value jumps (bisection), then run flat to it and rise.
                    var a = prev_x;
                    var b = x;
                    for (0..40) |_| {
                        const m = (a + b) / 2;
                        const ym = fns[0].eval(.{ .x = m, .t = m });
                        if (@abs(ym - prev.?) <= @abs(ym - y)) a = m else b = m;
                    }
                    step.ok(w, &polys, &cur, &pending, .{ b, prev.?, 0 }, d3) catch return error.OutOfMemory;
                    step.ok(w, &polys, &cur, &pending, .{ b, y, 0 }, d3) catch return error.OutOfMemory;
                    if (x - b < 1e-9 * @abs(xr[1] - xr[0])) { // the riser is at this sample: done with it
                        prev_x = x;
                        prev = y;
                        continue;
                    }
                } else if (!in or (prev != null and !A.is3 and @abs(yv - toS(prev.?, A.ylog)) > yspan))
                    step.brk(w, &polys, &cur, &pending) catch return error.OutOfMemory;
                prev_x = x;
                if (stairs and in and prev != null and y == prev.? and i != N) continue; // flat: only the corners matter
                if (in) step.ok(w, &polys, &cur, &pending, .{ x, y, 0 }, d3) catch return error.OutOfMemory;
                prev = if (in) y else null;
            }
        } else {
            const tr = if (fieldVal(fields, "t")) |v| v.range else [2]f64{ 0, 2 * std.math.pi };
            const N = 800;
            for (0..N + 1) |i| {
                const t = tr[0] + (tr[1] - tr[0]) * @as(f64, @floatFromInt(i)) / N;
                var v: Vec3 = .{ 0, 0, 0 };
                var finite = true;
                for (srcs, 0..) |_, k| {
                    v[k] = fns[k].eval(.{ .x = t, .t = t });
                    finite = finite and std.math.isFinite(v[k]);
                }
                if (!finite) {
                    step.brk(w, &polys, &cur, &pending) catch return error.OutOfMemory;
                    continue;
                }
                step.ok(w, &polys, &cur, &pending, v, d3) catch return error.OutOfMemory;
            }
        }
        step.brk(w, &polys, &cur, &pending) catch return error.OutOfMemory;
        w.writeAll("]") catch return error.OutOfMemory;
        if (polys == 0) {
            if (srcs.len == 1) return p.fail("plot: nothing to draw: \"{s}\" has no values inside the axes' y range {d}..{d} for x in this range", .{ srcs[0].str, A.y[0], A.y[1] });
            return p.fail("plot: nothing to draw: the curve has no finite points for t in this range", .{});
        }
        return buf.written();
    }

    const Derived = struct { json: []const u8, ports: []const u8 };
    const PinList = struct {
        arena: Allocator,
        list: std.ArrayList(u8) = .empty,
        fn add(l: *PinList, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
            if (l.list.items.len > 0) try l.list.append(l.arena, ',');
            try l.list.print(l.arena, fmt, args);
        }
        fn has(l: *PinList, name: []const u8) bool {
            var it = std.mem.splitScalar(u8, l.list.items, ',');
            while (it.next()) |x| if (std.mem.eql(u8, x, name)) return true;
            return false;
        }
    };

    /// The data strings of nn, grid, bits, bars, hist, scatter and errbar,
    /// parsed into JSON arrays (renderers never parse them), and their pins.
    fn derive(p: *LineParser, fields: anytype) Error!?Derived {
        const op = p.op.name;
        var buf: std.Io.Writer.Allocating = .init(p.arena);
        const w = &buf.writer;
        var pins: PinList = .{ .arena = p.arena };
        if (std.mem.eql(u8, op, "nn")) {
            try p.deriveNn(fields, w, &pins);
        } else if (std.mem.eql(u8, op, "grid")) {
            try p.deriveGrid(fields, w, &pins);
        } else if (std.mem.eql(u8, op, "bits")) {
            try p.deriveBits(fields, w, &pins);
        } else if (std.mem.eql(u8, op, "bars")) {
            try p.deriveBars(fields, w, &pins);
        } else if (std.mem.eql(u8, op, "hist")) {
            try p.deriveHist(fields, w, &pins);
        } else if (std.mem.eql(u8, op, "scatter")) {
            const A = try p.axesOf(fields);
            try w.writeAll(",\"pts\":[");
            var it = std.mem.tokenizeAny(u8, fieldStr(fields, "data").?, " \t\r\n;");
            var n: usize = 0;
            while (it.next()) |item| : (n += 1) {
                const v = parseVec(item) orelse return p.fail("scatter: expected points like \"1,2 3,4\", got '{s}'", .{item});
                if (std.mem.count(u8, item, ",") == 2 and !A.is3) return p.fail("scatter: '{s}' has a z, but the axes are 2D", .{item});
                if (n > 0) try w.writeByte(',');
                try writeVec(w, v);
                try pins.add("P{d}", .{n + 1});
            }
            if (n == 0) return p.fail("scatter: no points; write them as \"x,y x,y …\"", .{});
            try w.writeByte(']');
        } else if (std.mem.eql(u8, op, "errbar")) {
            try w.writeAll(",\"bars\":[");
            var it = std.mem.tokenizeAny(u8, fieldStr(fields, "data").?, " \t\r\n;");
            var n: usize = 0;
            var warned = false;
            while (it.next()) |item| : (n += 1) {
                const bad = "errbar: expected \"x,lo..hi\" or \"x,y,lo..hi\" items (y,lo..hi with horiz=true), got '{s}'";
                const last = std.mem.lastIndexOfScalar(u8, item, ',') orelse return p.fail(bad, .{item});
                const dots = std.mem.indexOf(u8, item[last + 1 ..], "..") orelse return p.fail(bad, .{item});
                const lo = parseNum(item[last + 1 ..][0..dots]) orelse return p.fail(bad, .{item});
                const hi = parseNum(item[last + 1 ..][dots + 2 ..]) orelse return p.fail(bad, .{item});
                if (lo > hi) return p.fail("errbar: interval '{s}' must go from low to high", .{item[last + 1 ..]});
                var head = std.mem.splitScalar(u8, item[0..last], ',');
                const x = parseNum(head.next().?) orelse return p.fail(bad, .{item});
                const y: ?f64 = if (head.next()) |t| parseNum(t) orelse return p.fail(bad, .{item}) else null;
                if (head.next() != null) return p.fail(bad, .{item});
                if (y) |v| if ((v < lo or v > hi) and !warned) {
                    warned = true;
                    try p.warn("errbar: the value {d} in '{s}' lies outside its interval {d}..{d}; the order is {s},value,lo..hi", .{ v, item, lo, hi, if (fieldVal(fields, "horiz") != null and fieldVal(fields, "horiz").?.boolean) "row" else "x" });
                };
                if (n > 0) try w.writeByte(',');
                try w.writeByte('[');
                try writeNum(w, x);
                try w.writeByte(',');
                if (y) |v| try writeNum(w, v) else try w.writeAll("null");
                try w.writeByte(',');
                try writeNum(w, lo);
                try w.writeByte(',');
                try writeNum(w, hi);
                try w.writeByte(']');
                try pins.add("E{d}", .{n + 1});
            }
            if (n == 0) return p.fail("errbar: no intervals; write them as \"x,lo..hi …\"", .{});
            try w.writeByte(']');
        } else if (std.mem.eql(u8, op, "band")) {
            if (fieldVal(fields, "x") == null and fieldVal(fields, "y") == null)
                return p.fail("band: give x=lo..hi (a vertical strip), y=lo..hi (a horizontal one) or both", .{});
            return null;
        } else return null;
        return .{ .json = buf.written(), .ports = pins.list.items };
    }

    fn axesOf(p: *LineParser, fields: anytype) Error!AxesRanges {
        const name = fieldVal(fields, "axes").?.id;
        const e = p.scene.names.get(name) orelse return p.fail("{s}: unknown name '{s}'", .{ p.op.name, name });
        return e.axes orelse p.fail("{s}: '{s}' is not axes", .{ p.op.name, name });
    }

    fn deriveNn(p: *LineParser, fields: anytype, w: *Writer, pins: *PinList) Error!void {
        var counts: std.ArrayList(u32) = .empty;
        var it = std.mem.tokenizeAny(u8, fieldStr(fields, "layers").?, ", \t");
        while (it.next()) |t| {
            const n = std.fmt.parseInt(u32, t, 10) catch return p.fail("nn: layer sizes are whole numbers, like \"4,6,6,3\"; got '{s}'", .{t});
            if (n < 1 or n > 1_000_000) return p.fail("nn: layer size {d} is out of range (1..1000000)", .{n});
            try counts.append(p.arena, n);
        }
        if (counts.items.len == 0 or counts.items.len > 16) return p.fail("nn: give 1 to 16 layer sizes, like \"4,6,6,3\"", .{});
        const max_shown: u32 = @intFromFloat(std.math.clamp(@round(if (fieldVal(fields, "max")) |v| v.num else 8), 3, 30));
        const pairs = if (fieldVal(fields, "pairs")) |v| v.boolean else false;
        const feedback = if (fieldVal(fields, "feedback")) |v| v.boolean else false;
        const dense = !std.mem.eql(u8, fieldStr(fields, "edges") orelse "dense", "none");
        if (fieldStr(fields, "labels")) |l| {
            const n = std.mem.count(u8, l, ",") + 1;
            if (n != counts.items.len) try p.warn("nn: {d} labels for {d} layers", .{ n, counts.items.len });
        }
        try w.writeAll(",\"sizes\":[");
        for (counts.items, 0..) |n, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{d}", .{n});
        }
        try w.writeAll("],\"shown\":[");
        for (counts.items, 0..) |n, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeByte('[');
            // A big layer shows its first and last few neurons around an ellipsis.
            const c: u32 = @max(3, (max_shown * 6 + 5) / 10);
            const top = if (n <= max_shown) n else (c + 1) / 2;
            const bottom = if (n <= max_shown) 0 else c - top;
            var first = true;
            var j: u32 = 1;
            while (j <= n) : (j += 1) {
                if (j > top and j <= n - bottom) {
                    j = n - bottom;
                    continue;
                }
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("{d}", .{j});
                try pins.add("L{d}_{d}", .{ i, j });
                if (pairs) try pins.add("L{d}_{d}e", .{ i, j });
            }
            try w.writeByte(']');
            try pins.add("L{d},L{d}_top,L{d}_bottom", .{ i, i, i });
            if (i > 0 and dense) try pins.add("E{d}", .{i});
            if (i > 0 and feedback) try pins.add("F{d}", .{i});
        }
        try w.writeByte(']');
    }

    fn deriveGrid(p: *LineParser, fields: anytype, w: *Writer, pins: *PinList) Error!void {
        const d = fieldVal(fields, "dims").?.vec;
        if (d[0] != @round(d[0]) or d[1] != @round(d[1]) or d[0] < 1 or d[1] < 1 or d[0] > 256 or d[1] > 256)
            return p.fail("grid: dims are whole numbers rows,cols (1..256 each), got {d},{d}", .{ d[0], d[1] });
        const rows: usize = @intFromFloat(d[0]);
        const cols: usize = @intFromFloat(d[1]);
        try w.writeAll(",\"cells\":[");
        var it = std.mem.tokenizeAny(u8, fieldStr(fields, "values").?, " \t\r\n,;");
        var n: usize = 0;
        while (it.next()) |t| : (n += 1) {
            const v = parseNum(t) orelse return p.fail("grid: '{s}' is not a number (values are separated by spaces, commas or new lines)", .{t});
            if (n > 0) try w.writeByte(',');
            if (n < rows * cols) try writeNum(w, v);
        }
        if (n != rows * cols) return p.fail("grid: {d}x{d} needs {d} values, got {d}", .{ rows, cols, rows * cols, n });
        try w.writeByte(']');
        for (1..rows + 1) |r| try pins.add("r{d}", .{r});
        for (1..cols + 1) |c| try pins.add("c{d}", .{c});
        if (rows * cols <= 4096) for (1..rows + 1) |r| for (1..cols + 1) |c| try pins.add("r{d}c{d}", .{ r, c });
    }

    fn deriveBits(p: *LineParser, fields: anytype, w: *Writer, pins: *PinList) Error!void {
        const pattern = fieldStr(fields, "pattern").?;
        var widths: std.ArrayList(usize) = .empty;
        var total: usize = 0;
        var it = std.mem.splitScalar(u8, pattern, '|');
        while (it.next()) |g| {
            var n: usize = 0;
            for (g) |ch| if (ch != ' ') {
                n += 1;
            };
            if (n == 0) return p.fail("bits: empty field in \"{s}\" (fields are separated by |, one character per bit)", .{pattern});
            try widths.append(p.arena, n);
            total += n;
        }
        if (total > 64) return p.fail("bits: {d} bits; at most 64", .{total});
        if (fieldStr(fields, "values")) |vals| {
            var vi = std.mem.splitScalar(u8, vals, '|');
            var k: usize = 0;
            while (vi.next()) |g| : (k += 1) {
                var n: usize = 0;
                for (g) |ch| {
                    if (ch == ' ') continue;
                    if (std.mem.indexOfScalar(u8, "01x?-", ch) == null)
                        return p.fail("bits: values are 0, 1 or x per bit, got '{c}' in \"{s}\"", .{ ch, vals });
                    n += 1;
                }
                if (k >= widths.items.len or n != widths.items[k])
                    return p.fail("bits: values \"{s}\" must match the fields of \"{s}\" (same | groups, one digit per bit)", .{ vals, pattern });
            }
            if (k != widths.items.len) return p.fail("bits: values \"{s}\" must match the fields of \"{s}\" (same | groups, one digit per bit)", .{ vals, pattern });
        }
        try w.writeAll(",\"widths\":[");
        for (widths.items, 0..) |n, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{d}", .{n});
        }
        try w.writeByte(']');
        for (0..total) |b| try pins.add("b{d}", .{b});
        for (1..widths.items.len + 1) |f| try pins.add("F{d}", .{f});
        if (fieldStr(fields, "labels")) |labels| {
            const n = std.mem.count(u8, labels, ",") + 1;
            if (n != widths.items.len) return p.fail("bits: {d} labels for {d} fields", .{ n, widths.items.len });
            var li = std.mem.splitScalar(u8, labels, ',');
            while (li.next()) |l| {
                const pin = try wavePin(p.arena, l);
                if (pin.len == 0 or std.meta.stringToEnum(Anchor, pin) != null or pins.has(pin)) continue;
                try pins.add("{s}", .{pin});
            }
        }
    }

    fn deriveBars(p: *LineParser, fields: anytype, w: *Writer, pins: *PinList) Error!void {
        try w.writeAll(",\"bars\":[");
        var it = std.mem.tokenizeAny(u8, fieldStr(fields, "data").?, " \t\r\n;");
        var n: usize = 0;
        var depth: usize = 0;
        while (it.next()) |item| : (n += 1) {
            const comma = std.mem.indexOfScalar(u8, item, ',');
            const x: f64 = if (comma) |c| parseNum(item[0..c]) orelse
                return p.fail("bars: bad x in '{s}' (items are y, x,y or x,y1/y2/y3 for stacks)", .{item}) else @floatFromInt(n + 1);
            if (n > 0) try w.writeByte(',');
            try w.writeByte('[');
            try writeNum(w, x);
            try w.writeAll(",[");
            var ys = std.mem.splitScalar(u8, item[if (comma) |c| c + 1 else 0..], '/');
            var k: usize = 0;
            while (ys.next()) |t| : (k += 1) {
                const y = parseNum(t) orelse return p.fail("bars: bad value '{s}' in '{s}' (items are y, x,y or x,y1/y2/y3 for stacks)", .{ t, item });
                if (k > 0) try w.writeByte(',');
                try writeNum(w, y);
            }
            depth = @max(depth, k);
            try w.writeAll("]]");
            try pins.add("B{d}", .{n + 1});
        }
        if (n == 0) return p.fail("bars: no bars; write them as \"y y y\" or \"x,y x,y\"", .{});
        try w.writeByte(']');
        if (fieldStr(fields, "labels")) |l| {
            const k = std.mem.count(u8, l, ",") + 1;
            if (k != n) return p.fail("bars: {d} labels for {d} bars", .{ k, n });
        }
        if (fieldStr(fields, "series")) |l| {
            const k = std.mem.count(u8, l, ",") + 1;
            if (k != depth) try p.warn("bars: {d} series names for stacks of {d}", .{ k, depth });
        }
    }

    fn deriveHist(p: *LineParser, fields: anytype, w: *Writer, pins: *PinList) Error!void {
        var vals: std.ArrayList(f64) = .empty;
        var it = std.mem.tokenizeAny(u8, fieldStr(fields, "data").?, " \t\r\n,;");
        while (it.next()) |t| try vals.append(p.arena, parseNum(t) orelse return p.fail("hist: '{s}' is not a number", .{t}));
        if (vals.items.len == 0) return p.fail("hist: no values", .{});
        var lo = std.math.inf(f64);
        var hi = -std.math.inf(f64);
        for (vals.items) |v| {
            lo = @min(lo, v);
            hi = @max(hi, v);
        }
        if (fieldVal(fields, "range")) |r| {
            lo = r.range[0];
            hi = r.range[1];
        } else if (lo == hi) {
            lo -= 0.5;
            hi += 0.5;
        }
        const nf: f64 = @floatFromInt(vals.items.len);
        const auto_bins = @ceil(@log2(nf) + 1); // Sturges
        const bins: usize = @intFromFloat(std.math.clamp(@round(if (fieldVal(fields, "bins")) |v| v.num else auto_bins), 1, 200));
        const counts = try p.arena.alloc(f64, bins);
        @memset(counts, 0);
        const bw = (hi - lo) / @as(f64, @floatFromInt(bins));
        var outside: usize = 0;
        for (vals.items) |v| {
            if (v < lo or v > hi) {
                outside += 1;
                continue;
            }
            const k: usize = @min(bins - 1, @as(usize, @intFromFloat(@floor((v - lo) / bw))));
            counts[k] += 1;
        }
        if (outside > 0) try p.warn("hist: {d} of {d} values fall outside the range {d}..{d}", .{ outside, vals.items.len, lo, hi });
        const density = if (fieldVal(fields, "density")) |v| v.boolean else false;
        try w.writeAll(",\"bars\":[");
        for (counts, 0..) |c, k| {
            if (k > 0) try w.writeByte(',');
            try w.writeByte('[');
            try writeFixed(w, lo + (@as(f64, @floatFromInt(k)) + 0.5) * bw, 8);
            try w.writeAll(",[");
            try writeFixed(w, if (density) c / (nf * bw) else c, 6);
            try w.writeAll("]]");
            try pins.add("B{d}", .{k + 1});
        }
        try w.writeAll("],\"bw\":");
        try writeFixed(w, bw, 8);
    }

    fn exprFail(p: *LineParser, e: expr.Error, src: []const u8, ep: *expr.Parser) Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Bad => p.fail("{s}: \"{s}\": {s}", .{ p.op.name, src, ep.msg }),
        };
    }

    fn lintBlock(p: *LineParser, fields: anytype) Error!void {
        var w: f64 = 0;
        var h: f64 = 0;
        for (fields) |f| if (std.mem.eql(u8, f.name, "size")) {
            w = f.val.vec[0];
            h = f.val.vec[1];
        };
        const longest = struct {
            fn names(list: ?[]const u8) struct { len: usize, n: usize } {
                var it = std.mem.splitScalar(u8, list orelse "", ',');
                var m: usize = 0;
                var n: usize = 0;
                while (it.next()) |x| {
                    const t = std.mem.trim(u8, x, " ");
                    if (t.len == 0) continue;
                    m = @max(m, t.len);
                    n += 1;
                }
                return .{ .len = m, .n = n };
            }
        };
        const in = longest.names(fieldStr(fields, "in"));
        const out = longest.names(fieldStr(fields, "out"));
        const top = longest.names(fieldStr(fields, "top"));
        const bottom = longest.names(fieldStr(fields, "bottom"));
        var title_len: usize = 0;
        var title_lines: usize = 0;
        var tl = std.mem.splitScalar(u8, fieldStr(fields, "text") orelse "", '\n');
        while (tl.next()) |l| {
            title_len = @max(title_len, l.len);
            if (l.len > 0) title_lines += 1;
        }
        const f = struct {
            fn of(x: usize) f64 {
                return @floatFromInt(x);
            }
        }.of;
        const sides = in.n + out.n > 0;
        var need_w = f(title_len) * 0.23 + 0.4;
        if (sides) need_w = @max(need_w, f(in.len + out.len) * 0.15 + 0.6);
        need_w = @max(need_w, f(@max(top.n, bottom.n)) * 0.6);
        var need_h = f(title_lines) * 0.5 + 0.3;
        if (sides) need_h = @max(need_h, f(title_lines) * 0.5 + 0.2 + f(@max(in.n, out.n)) * 0.42);
        if (top.n > 0) need_h += 0.3;
        if (bottom.n > 0) need_h += 0.3;
        if (w + 0.05 < need_w or h + 0.05 < need_h)
            try p.warn("block: {d:.1}x{d:.1} is too small for its title and ports (they will overlap); try at least {d:.1}x{d:.1}", .{ w, h, @max(w, need_w), @max(h, need_h) });
    }

    /// Warn when text, a panel, a block or a wave placed at board coordinates
    /// would run off the board (x −8…8, y −4.5…4.5). Sizes are estimates of
    /// what the viewer draws (proportional glyphs ~0.45 em, monospace ~0.6 em),
    /// checked against the renderer in Chromium.
    fn lintBounds(p: *LineParser, fields: anytype) Error!?[4]f64 {
        const op = p.op.name;
        p.at_resolved = null;
        const at: Vec3 = for (fields) |f| {
            if (std.mem.eql(u8, f.name, "at")) switch (f.val) {
                .point => |pt| switch (pt) {
                    .abs => |v| break v,
                    // Placed by another thing (`A.top+0,0.4`): where that is, if we know.
                    .ref => |r| break p.refPoint(r.id, r.anchor, r.off) orelse return null,
                },
                else => return null,
            };
        } else return null;
        p.at_resolved = .{ at[0], at[1] };
        const num = struct {
            fn get(fs: anytype, name: []const u8) ?f64 {
                for (fs) |f| if (std.mem.eql(u8, f.name, name)) return switch (f.val) {
                    .num => |n| n,
                    else => null,
                };
                return null;
            }
            fn of(x: usize) f64 {
                return @floatFromInt(x);
            }
            /// Widest line in characters (UTF-8 code points) and the number of lines.
            fn lines(text: []const u8) struct { w: usize, n: usize } {
                var it = std.mem.splitScalar(u8, text, '\n');
                var w: usize = 0;
                var n: usize = 0;
                while (it.next()) |l| {
                    w = @max(w, std.unicode.utf8CountCodepoints(l) catch l.len);
                    n += 1;
                }
                return .{ .w = w, .n = n };
            }
        };
        const f = num.of;
        var w: f64 = 0;
        var h: f64 = 0;
        var x0: f64 = undefined; // left edge
        var y_mid: f64 = 0; // the box's middle, relative to `at`
        var label_below: ?f64 = null; // text/tex: a label= under it, this far below `at`
        if (std.mem.eql(u8, op, "text")) {
            const s = num.get(fields, "size") orelse 0.45;
            const l = num.lines(fieldStr(fields, "text") orelse "");
            w = f(l.w) * 0.45 * s + 0.4 * s;
            h = f(l.n) * 1.2 * s + 0.4 * s;
            const al = fieldStr(fields, "align") orelse "center";
            x0 = if (al[0] == 'l') at[0] else if (al[0] == 'r') at[0] - w else at[0] - w / 2;
            label_below = (num.get(fields, "size") orelse 0.5) * 0.9;
        } else if (std.mem.eql(u8, op, "tex")) {
            // MathJax sizes: about 1.15 ex a symbol, 2.3 ex a line (more for fractions and
            // matrices); 2.2 ex is one `size`.
            const s = num.get(fields, "size") orelse 0.5;
            const e = texExtent(fieldStr(fields, "text") orelse "");
            w = e.w * 1.15 / 2.2 * s + 0.1; // the ink, not the canvas's transparent padding
            h = e.h * 2.3 / 2.2 * s;
            x0 = at[0] - w / 2;
            label_below = s * 0.9;
        } else if (std.mem.eql(u8, op, "sketch")) {
            const info = p.sketch orelse return null;
            w = num.get(fields, "size") orelse 4;
            h = w * info.aspect;
            x0 = at[0] - w / 2;
        } else if (std.mem.eql(u8, op, "pt")) {
            // The dot, and its label up and to the right.
            const r = num.get(fields, "size") orelse 0.13;
            w = 2 * r;
            h = 2 * r;
            x0 = at[0] - r;
            if (fieldStr(fields, "label")) |lab| {
                const n = f(std.unicode.utf8CountCodepoints(lab) catch lab.len);
                const lw = n * 0.45 * 0.36 + 0.4 * 0.36;
                const lh: f64 = 1.2 * 0.36 + 0.2 * 0.36;
                const ly = r + 0.12;
                w = r + 0.08 + lw + r;
                h = @max(2 * r, ly + lh / 2 + r);
                y_mid = (ly + lh / 2 - r) / 2;
            }
        } else if (std.mem.eql(u8, op, "node")) {
            const s = num.get(fields, "size") orelse 0.45;
            const l = num.lines(fieldStr(fields, "text") orelse "");
            const tw = f(l.w) * 0.45 * s + 0.4 * s;
            const th = f(l.n) * 1.2 * s + 0.4 * s;
            const shape = fieldStr(fields, "shape") orelse (if (l.w <= 3 and l.n == 1) "circle" else "box");
            if (std.mem.eql(u8, shape, "circle")) {
                w = @max(tw, th) + 0.7 * s;
                h = w;
            } else if (std.mem.eql(u8, shape, "none")) {
                w = tw;
                h = th;
            } else {
                w = tw + 0.7 * s;
                h = th + 0.5 * s;
            }
            x0 = at[0] - w / 2;
        } else if (std.mem.eql(u8, op, "code")) {
            const s = num.get(fields, "size") orelse 0.48;
            const l = num.lines(fieldStr(fields, "text") orelse "");
            const gutter: usize = std.math.log10_int(@max(l.n, 1)) + 3; // digits + 2
            w = f(l.w + gutter + 2) * 0.43 * s;
            h = (f(l.n) + 0.86 + (if (fieldStr(fields, "title") != null) @as(f64, 1.2) else 0)) * s;
            x0 = at[0] - w / 2;
        } else if (std.mem.eql(u8, op, "table")) {
            const s = num.get(fields, "size") orelse 0.65;
            var cols: [32]usize = @splat(0);
            var ncol: usize = 0;
            var nrow: usize = 0;
            for (fields) |fd| if (std.mem.eql(u8, fd.name, "rows")) for (fd.val.list) |row| {
                nrow += 1;
                var it = std.mem.splitScalar(u8, row.str, '|');
                var c: usize = 0;
                while (it.next()) |cell| : (c += 1) if (c < cols.len) {
                    const t = std.mem.trim(u8, cell, " ");
                    cols[c] = @max(cols[c], std.unicode.utf8CountCodepoints(t) catch t.len);
                    ncol = @max(ncol, c + 1);
                };
            };
            for (cols[0..ncol]) |cw| w += (f(cw) * 0.30 + 0.875) * s;
            h = f(nrow) * s;
            x0 = at[0] - w / 2;
        } else if (std.mem.eql(u8, op, "block")) {
            for (fields) |fd| if (std.mem.eql(u8, fd.name, "size")) {
                w = fd.val.vec[0];
                h = fd.val.vec[1];
            };
            x0 = at[0] - w / 2;
        } else if (std.mem.eql(u8, op, "bits")) {
            // As drawn (viewer/js/charts.js): boxes from -0.3 to 0.7 cells, the
            // bit numbers above, the braces and field labels below.
            const sz = diagramSize(op, fields) orelse return null;
            const cell = sz[1] / 3.4;
            const index = if (fieldVal(fields, "index")) |v| v.boolean else true;
            const top = 0.7 * cell + (if (index) 0.32 * cell + @max(0.16, 0.36 * cell) * 0.6 else 0);
            const by = -0.38 * cell - @max(0.12, 0.3 * cell);
            const bottom = if (fieldStr(fields, "labels") != null) by - @max(0.2, 0.42 * cell) - @max(0.26, 0.5 * cell) * 0.6 else by;
            w = sz[0];
            h = top - bottom;
            y_mid = (top + bottom) / 2;
            x0 = at[0] - w / 2;
        } else if (std.mem.eql(u8, op, "nn") or std.mem.eql(u8, op, "grid")) {
            const sz = diagramSize(op, fields) orelse return null;
            w = sz[0];
            h = sz[1];
            x0 = at[0] - w / 2;
        } else if (std.mem.eql(u8, op, "wave")) {
            const step = num.get(fields, "step") orelse 0.5;
            const rh = num.get(fields, "size") orelse 0.45;
            var steps: usize = 0;
            var name_len: usize = 0;
            var nrow: usize = 0;
            for (fields) |fd| if (std.mem.eql(u8, fd.name, "rows")) for (fd.val.list) |row| {
                nrow += 1;
                const head = std.mem.sliceTo(row.str, '|');
                const colon = std.mem.lastIndexOfScalar(u8, head, ':');
                const pat = if (colon) |c| head[c + 1 ..] else head;
                var k: usize = 0;
                for (pat) |c| if (c != ' ' and c != '\t') {
                    k += 1;
                };
                steps = @max(steps, k);
                if (colon) |c| name_len = @max(name_len, std.mem.trim(u8, head[0..c], " ").len);
            };
            w = f(steps) * step + f(name_len) * @max(0.32, rh * 0.62) * 0.55 + 0.3;
            h = f(nrow) * rh * 1.9;
            x0 = at[0] - w / 2;
        } else return null;
        const tol = 0.05;
        const bx = p.scene.board[0] / 2;
        const by = p.scene.board[1] / 2;
        var x1 = x0 + w;
        var y0 = at[1] + y_mid - h / 2;
        const y1 = at[1] + y_mid + h / 2;
        if (label_below) |d| if (fieldStr(fields, "label")) |lab| {
            const n = f(std.unicode.utf8CountCodepoints(lab) catch lab.len);
            const lw = n * 0.45 * 0.36 + 0.4 * 0.36;
            y0 = @min(y0, at[1] - d - 0.3);
            x0 = @min(x0, at[0] - lw / 2);
            x1 = @max(x1, at[0] + lw / 2);
            w = x1 - x0;
        };
        var edges: [4][]const u8 = undefined;
        var ne: usize = 0;
        if (x0 < -bx - tol) {
            edges[ne] = "left";
            ne += 1;
        }
        if (x1 > bx + tol) {
            edges[ne] = "right";
            ne += 1;
        }
        if (y1 > by + tol) {
            edges[ne] = "top";
            ne += 1;
        }
        if (y0 < -by - tol) {
            edges[ne] = "bottom";
            ne += 1;
        }
        const box: [4]f64 = .{ x0, y0, x1, y1 };
        if (ne == 0) return box;
        const which = try std.mem.join(p.arena, " and ", edges[0..ne]);
        const fix = if (w > 2 * bx or h > 2 * by) "make it smaller (size=), split it, or enlarge the board (board W,H)" else "move it inward, shorten it or reduce size=";
        try p.warn("{s}: about {d:.1}x{d:.1}, spanning x {d:.1}..{d:.1}, y {d:.1}..{d:.1}: it runs off the {s} of the board (x {d}..{d}, y {d}..{d}); {s}", .{ op, w, h, x0, x1, y0, y1, which, -bx, bx, -by, by, fix });
        return box;
    }

    /// A sketch's markup: inline SVG with a viewBox (or width/height). Returns its
    /// parts (the ids, comma-separated), how many shapes it draws, and its aspect
    /// (height / width). Warns about what won't be drawn.
    const SketchInfo = struct { ids: []const u8, shapes: usize, aspect: f64 };
    fn checkSketch(p: *LineParser, src: []const u8) Error!SketchInfo {
        const t = std.mem.trim(u8, src, " \t\r\n");
        if (!std.mem.startsWith(u8, t, "<svg")) return p.fail("sketch: give the SVG inline in a <<END block, starting with <svg viewBox=\"0 0 W H\">", .{});
        var ids: std.ArrayList(u8) = .empty;
        var it = std.mem.splitSequence(u8, t, "id=");
        _ = it.next();
        while (it.next()) |rest| {
            if (rest.len < 2 or (rest[0] != '"' and rest[0] != '\'')) continue;
            const end = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse continue;
            const id = rest[1..end];
            if (!isIdent(id)) return p.fail("sketch: id \"{s}\" must be a plain name (letters, digits, _) to be a part", .{id});
            if (std.meta.stringToEnum(Anchor, id) != null) return p.fail("sketch: id \"{s}\" clashes with the anchor of the same name; pick another", .{id});
            var dup = std.mem.splitScalar(u8, ids.items, ',');
            while (dup.next()) |d| if (std.mem.eql(u8, d, id)) return p.fail("sketch: id \"{s}\" is used twice", .{id});
            if (ids.items.len > 0) try ids.append(p.arena, ',');
            try ids.print(p.arena, "{s},{s}_start,{s}_end", .{ id, id, id }); // pins at its first and last points
        }
        var shapes: usize = 0;
        for ([_][]const u8{ "<path", "<circle", "<ellipse", "<rect", "<line", "<polyline", "<polygon" }) |tag| {
            var k: usize = 0;
            while (std.mem.indexOfPos(u8, t, k, tag)) |i| : (k = i + 1) shapes += 1;
        }
        if (shapes == 0) return p.fail("sketch: nothing to draw; use path, circle, ellipse, rect, line, polyline or polygon", .{});
        // Size from the viewBox (else width/height).
        var aspect: f64 = 1;
        const vb = blk: {
            const i = std.mem.indexOf(u8, t, "viewBox=\"") orelse break :blk null;
            const j = std.mem.indexOfScalarPos(u8, t, i + 9, '"') orelse break :blk null;
            break :blk t[i + 9 .. j];
        };
        if (vb) |v| {
            var nums: [4]f64 = undefined;
            var n: usize = 0;
            var ns = std.mem.tokenizeAny(u8, v, " ,");
            while (ns.next()) |x| : (n += 1) if (n < 4) {
                nums[n] = std.fmt.parseFloat(f64, x) catch return p.fail("sketch: bad viewBox \"{s}\"", .{v});
            };
            if (n != 4 or nums[2] <= 0 or nums[3] <= 0) return p.fail("sketch: bad viewBox \"{s}\" (want \"0 0 W H\")", .{v});
            aspect = nums[3] / nums[2];
        } else try p.warn("sketch: no viewBox; add viewBox=\"0 0 W H\" so it scales to size= (assuming a square)", .{});
        if (std.mem.indexOf(u8, t, "<text") != null)
            try p.warn("sketch: <text> isn't drawn; label it with text, or label= on the sketch, or point at its parts", .{});
        if (std.mem.indexOf(u8, t, "Gradient") != null or std.mem.indexOf(u8, t, "<image") != null or std.mem.indexOf(u8, t, "<use") != null)
            try p.warn("sketch: gradients, <image> and <use> aren't drawn (plain fills and strokes only); use svg for detailed art", .{});
        return .{ .ids = ids.items, .shapes = shapes, .aspect = aspect };
    }

    /// A point given by another thing: a pt's position, or an anchor of a thing
    /// whose box we know (center, top, bottom, left, right), plus the offset.
    fn refPoint(p: *LineParser, id: []const u8, anchor: []const u8, off: Vec3) ?Vec3 {
        const e = p.scene.names.get(id) orelse return null;
        if (e.pos) |pos| return .{ pos[0] + off[0], pos[1] + off[1], off[2] };
        const b = e.box orelse return null;
        const cx = (b[0] + b[2]) / 2;
        const cy = (b[1] + b[3]) / 2;
        const xy: [2]f64 = if (anchor.len == 0 or std.mem.eql(u8, anchor, "center")) .{ cx, cy } //
            else if (std.mem.eql(u8, anchor, "top")) .{ cx, b[3] } //
            else if (std.mem.eql(u8, anchor, "bottom")) .{ cx, b[1] } //
            else if (std.mem.eql(u8, anchor, "left")) .{ b[0], cy } //
            else if (std.mem.eql(u8, anchor, "right")) .{ b[2], cy } //
            else return null;
        return .{ xy[0] + off[0], xy[1] + off[1], off[2] };
    }

    /// Warn when a new box lands on boxes already on the board (or the title), giving
    /// both boxes (one warning per line, naming up to two). Small touches are ignored.
    /// When the board is crowded, suggest a bigger one.
    fn lintOverlap(p: *LineParser, name: []const u8, b: [4]f64) Error!void {
        var hits: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        var area: f64 = (b[2] - b[0]) * (b[3] - b[1]); // what's on the board, roughly
        const Other = struct { k: []const u8, op: []const u8, box: [4]f64 };
        var others: std.ArrayList(Other) = .empty;
        for (p.scene.names.keys(), p.scene.names.values()) |k, e| {
            const o = e.box orelse continue;
            if (std.mem.eql(u8, k, name) or e.hidden) continue;
            area += (o[2] - o[0]) * (o[3] - o[1]);
            try others.append(p.arena, .{ .k = k, .op = e.op, .box = o });
        }
        if (!std.mem.eql(u8, name, "the title")) if (p.scene.titleBox()) |tb|
            try others.append(p.arena, .{ .k = "the title", .op = "title", .box = tb });
        for (others.items) |o| {
            const x0 = @max(b[0], o.box[0]);
            const y0 = @max(b[1], o.box[1]);
            const x1 = @min(b[2], o.box[2]);
            const y1 = @min(b[3], o.box[3]);
            if (x1 <= x0 or y1 <= y0) continue;
            if (x1 - x0 < 0.1 or y1 - y0 < 0.1) continue; // touching edges is fine
            n += 1;
            if (n <= 2) {
                if (hits.items.len > 0) try hits.appendSlice(p.arena, ", ");
                const who = if (std.mem.eql(u8, o.k, "the title")) "the title" else if (o.k[0] == '_') try std.fmt.allocPrint(p.arena, "an unnamed {s}", .{o.op}) else try std.fmt.allocPrint(p.arena, "'{s}' ({s})", .{ o.k, o.op });
                try hits.print(p.arena, "{s} [x {d:.1}..{d:.1}, y {d:.1}..{d:.1}]", .{ who, o.box[0], o.box[2], o.box[1], o.box[3] });
            }
        }
        if (n == 0) return;
        const more = if (n > 2) try std.fmt.allocPrint(p.arena, " and {d} more", .{n - 2}) else "";
        const bw = p.scene.board[0];
        const bh = p.scene.board[1];
        const crowded = area > 0.4 * bw * bh;
        const fix = if (crowded and bw < board_max[0]) blk: {
            const nw = @min(board_max[0], @round(bw * 1.5));
            const nh = @min(board_max[1], @round(bh * 1.5));
            break :blk try std.fmt.allocPrint(p.arena, "; the board is crowded (things cover about {d:.0}% of it): move one, shrink them (size=), `clear` first, or enlarge the board: `board {d},{d}` gives {d:.1}x the room", .{ 100 * area / (bw * bh), nw, nh, nw * nh / (bw * bh) });
        } else "; move one of them, or shrink them (size=)";
        const self = if (std.mem.eql(u8, name, "the title")) "title" else p.op.name;
        try p.warn("{s}: [x {d:.1}..{d:.1}, y {d:.1}..{d:.1}] overlaps {s}{s}{s}", .{ self, b[0], b[2], b[1], b[3], hits.items, more, fix });
    }

    fn lookup(p: *LineParser, name: []const u8) Error!Entity {
        if (p.scene.names.get(name)) |e| return e;
        if (suggest(name, p.scene.names.keys())) |s|
            return p.fail("{s}: unknown name '{s}' (did you mean '{s}'?)", .{ p.op.name, name, s });
        return p.fail("{s}: unknown name '{s}'", .{ p.op.name, name });
    }
};

/// A wave signal's pin name: drop a trailing bus range ([7:0]), turn every run
/// of other characters into '_', trim '_' at the ends, and prefix a leading
/// digit with 's'. Empty means no pin. Mirrors wavePin in viewer/js/panels.js.
pub fn wavePin(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var n = std.mem.trim(u8, name, " \t");
    if (n.len > 0 and n[n.len - 1] == ']') if (std.mem.lastIndexOfScalar(u8, n, '[')) |b| {
        n = std.mem.trimEnd(u8, n[0..b], " \t");
    };
    var out: std.ArrayList(u8) = .empty;
    var gap = false;
    for (n) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            if (gap and out.items.len > 0) try out.append(a, '_');
            gap = false;
            try out.append(a, c);
        } else gap = true;
    }
    var r = std.mem.trim(u8, out.items, "_");
    if (r.len > 0 and std.ascii.isDigit(r[0])) r = try std.mem.concat(a, u8, &.{ "s", r });
    return r;
}

/// Stands in for a `<<TAG` block among the positional tokens (compared by address).
const heredoc_marker: []const u8 = "<<heredoc>>";

/// One contour level of a grid of samples (marching squares), written as a JSON
/// array of polylines in data coordinates. Segments are chained through the
/// cell edges they share, so each curve comes out as one polyline.
fn contourLevel(arena: Allocator, w: *Writer, zs: []const f64, n: usize, xr: [2]f64, yr: [2]f64, lv: f64, dec: [2]u8) (Writer.Error || Allocator.Error)!void {
    const H = n * (n + 1); // horizontal edges: (i,j)-(i+1,j), id j*n+i
    const E = H + (n + 1) * n; // vertical edges: (i,j)-(i,j+1), id H + j*(n+1)+i
    const none = std.math.maxInt(u32);
    const Seg = struct { a: u32, b: u32 };
    var segs: std.ArrayList(Seg) = .empty;
    const z = struct {
        fn at(v: []const f64, nn: usize, i: usize, j: usize) f64 {
            return v[j * (nn + 1) + i];
        }
    }.at;
    for (0..n) |j| for (0..n) |i| {
        const bl = z(zs, n, i, j);
        const br = z(zs, n, i + 1, j);
        const tr = z(zs, n, i + 1, j + 1);
        const tl = z(zs, n, i, j + 1);
        if (!(std.math.isFinite(bl) and std.math.isFinite(br) and std.math.isFinite(tr) and std.math.isFinite(tl))) continue;
        const bottom: u32 = @intCast(j * n + i);
        const top: u32 = @intCast((j + 1) * n + i);
        const left: u32 = @intCast(H + j * (n + 1) + i);
        const right: u32 = left + 1;
        var c: u4 = 0;
        if (bl >= lv) c |= 1;
        if (br >= lv) c |= 2;
        if (tr >= lv) c |= 4;
        if (tl >= lv) c |= 8;
        const centre_up = (bl + br + tr + tl) / 4 >= lv;
        const pairs: []const [2]u32 = switch (c) {
            0, 15 => &.{},
            1, 14 => &.{.{ left, bottom }},
            2, 13 => &.{.{ bottom, right }},
            3, 12 => &.{.{ left, right }},
            4, 11 => &.{.{ right, top }},
            6, 9 => &.{.{ bottom, top }},
            7, 8 => &.{.{ left, top }},
            5 => if (centre_up) &.{ .{ bottom, right }, .{ left, top } } else &.{ .{ left, bottom }, .{ right, top } },
            10 => if (centre_up) &.{ .{ left, bottom }, .{ right, top } } else &.{ .{ bottom, right }, .{ left, top } },
        };
        for (pairs) |pr| try segs.append(arena, .{ .a = pr[0], .b = pr[1] });
    };
    // Each edge is shared by at most two segments.
    const link = try arena.alloc([2]u32, E);
    @memset(link, .{ none, none });
    for (segs.items, 0..) |sg, k| for ([_]u32{ sg.a, sg.b }) |e| {
        if (link[e][0] == none) link[e][0] = @intCast(k) else link[e][1] = @intCast(k);
    };
    const seen = try arena.alloc(bool, segs.items.len);
    @memset(seen, false);
    const pt = struct {
        fn of(v: []const f64, nn: usize, hh: usize, x: [2]f64, y: [2]f64, l: f64, e: u32) [2]f64 {
            var i_a: usize = undefined;
            var j_a: usize = undefined;
            var i_b: usize = undefined;
            var j_b: usize = undefined;
            if (e < hh) {
                j_a = e / nn;
                i_a = e % nn;
                i_b = i_a + 1;
                j_b = j_a;
            } else {
                const k = e - hh;
                j_a = k / (nn + 1);
                i_a = k % (nn + 1);
                i_b = i_a;
                j_b = j_a + 1;
            }
            const va = v[j_a * (nn + 1) + i_a];
            const vb = v[j_b * (nn + 1) + i_b];
            const t = if (vb != va) std.math.clamp((l - va) / (vb - va), 0, 1) else 0.5;
            const fi = @as(f64, @floatFromInt(i_a)) + t * @as(f64, @floatFromInt(i_b - i_a));
            const fj = @as(f64, @floatFromInt(j_a)) + t * @as(f64, @floatFromInt(j_b - j_a));
            const nf: f64 = @floatFromInt(nn);
            return .{ x[0] + (x[1] - x[0]) * fi / nf, y[0] + (y[1] - y[0]) * fj / nf };
        }
    }.of;
    try w.writeByte('[');
    var first_poly = true;
    // Open curves first (start at an edge with one segment), then closed loops.
    for (0..2) |pass| for (segs.items, 0..) |sg, k0| {
        if (seen[k0]) continue;
        var start = sg.a;
        if (pass == 0) {
            if (link[sg.a][1] == none) start = sg.a else if (link[sg.b][1] == none) start = sg.b else continue;
        }
        if (!first_poly) try w.writeByte(',');
        first_poly = false;
        try w.writeByte('[');
        var at = start;
        var cur: u32 = @intCast(k0);
        var p0 = pt(zs, n, H, xr, yr, lv, at);
        try w.writeByte('[');
        try writeFixed(w, p0[0], dec[0]);
        try w.writeByte(',');
        try writeFixed(w, p0[1], dec[1]);
        try w.writeByte(']');
        while (true) {
            seen[cur] = true;
            const s = segs.items[cur];
            const other = if (s.a == at) s.b else s.a;
            p0 = pt(zs, n, H, xr, yr, lv, other);
            try w.writeAll(",[");
            try writeFixed(w, p0[0], dec[0]);
            try w.writeByte(',');
            try writeFixed(w, p0[1], dec[1]);
            try w.writeByte(']');
            const l = link[other];
            const next = if (l[0] != cur and l[0] != none and !seen[l[0]]) l[0] else if (l[1] != cur and l[1] != none and !seen[l[1]]) l[1] else none;
            if (next == none) break;
            cur = next;
            at = other;
        }
        try w.writeByte(']');
    };
    try w.writeByte(']');
}

/// Default extents of nn, grid and bits (as viewer/js/runtime.js draws them),
/// including their labels. Null when the data doesn't parse (the line fails later).
fn diagramSize(op: []const u8, fields: anytype) ?[2]f64 {
    const given: ?Vec3 = if (fieldVal(fields, "size")) |v| switch (v) {
        .vec => |x| x,
        else => null,
    } else null;
    if (std.mem.eql(u8, op, "nn")) {
        const layers = std.mem.count(u8, fieldStr(fields, "layers") orelse "", ",") + 1;
        const lf: f64 = @floatFromInt(layers);
        const s = given orelse Vec3{ @max(2, 2.6 * (lf - 1)), 4, 0 };
        return .{ s[0] + 1.2, s[1] + 1.1 }; // neurons overhang; labels below
    }
    if (std.mem.eql(u8, op, "grid")) {
        if (given) |s| return .{ s[0], s[1] };
        const d = (fieldVal(fields, "dims") orelse return null).vec;
        const cell = gridCell(d[0], d[1]);
        return .{ d[1] * cell, d[0] * cell };
    }
    var n: f64 = 0;
    for (fieldStr(fields, "pattern") orelse "") |c| if (c != '|' and c != ' ') {
        n += 1;
    };
    const cell = if (fieldVal(fields, "size")) |v| v.num else bitsCell(n);
    return .{ n * cell, cell * 3.4 };
}
/// Cell size of a grid without size=: at most 0.45, and the whole within 8x6.
pub fn gridCell(rows: f64, cols: f64) f64 {
    return @min(0.45, @min(8 / cols, 6 / rows));
}
/// Box size of a bits diagram without size=: at most 0.55, and the whole within 14.
pub fn bitsCell(n: f64) f64 {
    return @min(0.55, 14 / @max(n, 1));
}

fn fieldVal(fields: anytype, name: []const u8) ?Value {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f.val;
    return null;
}

/// The data ranges of an `axes` command (defaults as in the viewer).
fn axesRanges(fields: anytype) AxesRanges {
    const z = fieldVal(fields, "z");
    const is3 = z != null;
    return .{
        .is3 = is3,
        .x = if (fieldVal(fields, "x")) |v| v.range else .{ -5, 5 },
        .y = if (fieldVal(fields, "y")) |v| v.range else if (is3) .{ -5, 5 } else .{ -3, 3 },
        .z = if (z) |v| v.range else .{ 0, 0 },
        .xlog = if (fieldVal(fields, "xlog")) |v| v.boolean else false,
        .ylog = if (fieldVal(fields, "ylog")) |v| v.boolean else false,
        .body = if (is3 or fieldVal(fields, "on") != null) null else if (fieldVal(fields, "at")) |v| (if (v == .point and v.point == .abs) blk: {
            const at = v.point.abs;
            const d = if (fieldVal(fields, "size")) |sz| sz.vec else Vec3{ 8, 5, 0 };
            break :blk .{ at[0] - d[0] / 2, at[1] - d[1] / 2, at[0] + d[0] / 2, at[1] + d[1] / 2 };
        } else null) else null,
    };
}

/// `v` with at most `decimals` digits after the point, trailing zeros dropped.
fn writeFixed(w: *Writer, v: f64, decimals: u8) Writer.Error!void {
    var b: [64]u8 = undefined;
    const s = switch (decimals) {
        inline 0...8 => |d| std.fmt.bufPrint(&b, std.fmt.comptimePrint("{{d:.{d}}}", .{d}), .{v}) catch return writeNum(w, v),
        else => unreachable,
    };
    var t: []const u8 = s;
    if (std.mem.indexOfScalar(u8, t, '.') != null) {
        t = std.mem.trimEnd(u8, t, "0");
        t = std.mem.trimEnd(u8, t, ".");
    }
    if (std.mem.eql(u8, t, "-0")) t = "0";
    try w.writeAll(t);
}

fn fieldStr(fields: anytype, name: []const u8) ?[]const u8 {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return switch (f.val) {
        .str => |x| x,
        .word => |x| x,
        else => null,
    };
    return null;
}

fn hasKey(items: anytype, k: []const u8) bool {
    for (items) |kv| if (std.mem.eql(u8, kv.key, k)) return true;
    return false;
}

fn tyName(t: Ty) []const u8 {
    return switch (t) {
        .num => "number",
        .vec => "vector",
        .point => "point",
        .str => "string",
        .color => "colour",
        .range => "range",
        .boolean => "true/false",
        .id => "name",
        .word => "word",
        .nums => "numbers",
    };
}

/// " — usage: line FROM TO" style hint, comptime-generated per op.
fn usageHint(op: *const Op) []const u8 {
    inline for (ops) |o| {
        if (std.mem.eql(u8, o.name, op.name)) {
            const s = comptime blk: {
                var u: []const u8 = " — usage: " ++ o.name;
                for (o.pos) |prm| {
                    const tn = switch (prm.ty) {
                        .num => "N",
                        .vec => "V",
                        .point => "P",
                        .str => "\"S\"",
                        .color => "C",
                        .range => "R",
                        .boolean => "B",
                        .id => "NAME",
                        .word => "W",
                        .nums => "N,N",
                    };
                    u = u ++ " " ++ (if (prm.opt) "[" else "") ++ prm.name ++ ":" ++ tn ++ (if (prm.many) "…" else "") ++ (if (prm.opt) "]" else "");
                }
                break :blk u;
            };
            return s;
        }
    }
    return "";
}

// ───────────────────────────── stream (line buffering, mixed mode) ─────────────────────────────

pub const Mode = enum { vcl, mixed };

pub const Stream = struct {
    mode: Mode,
    line_no: u32 = 0,
    fence: enum { none, vcl, other } = .none,
    pending: std.ArrayList(u8) = .empty,
    // An open `<<TAG` block: the command line, its tag, and the lines so far.
    here_tag: std.ArrayList(u8) = .empty,
    here_head: std.ArrayList(u8) = .empty,
    here_body: std.ArrayList(u8) = .empty,
    here_line: u32 = 0,
    warned_cmd: bool = false, // mixed mode: told once that a command sat outside a fence
    // `par` … `end`: every command in the block starts together.
    par: enum { off, first, rest } = .off,
    par_line: u32 = 0,
    here_par: bool = false, // the open <<TAG block's command is inside a par block (after its first)

    const max_block = 256 * 1024;

    pub fn init(mode: Mode) Stream {
        return .{ .mode = mode };
    }

    pub fn deinit(st: *Stream, gpa: Allocator) void {
        st.pending.deinit(gpa);
        st.here_tag.deinit(gpa);
        st.here_head.deinit(gpa);
        st.here_body.deinit(gpa);
    }

    fn closeBlock(st: *Stream) void {
        st.here_tag.clearRetainingCapacity();
        st.here_head.clearRetainingCapacity();
        st.here_body.clearRetainingCapacity();
    }

    /// Feed an arbitrary chunk of text; every completed line is executed.
    pub fn feed(st: *Stream, scene: *Scene, chunk: []const u8, out: *Writer) (Writer.Error || Allocator.Error)!void {
        var rest = chunk;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            if (st.pending.items.len > 0) {
                try st.pending.appendSlice(scene.gpa, rest[0..nl]);
                const full = try scene.gpa.dupe(u8, st.pending.items);
                defer scene.gpa.free(full);
                st.pending.clearRetainingCapacity();
                try st.line(scene, full, out);
            } else try st.line(scene, rest[0..nl], out);
            rest = rest[nl + 1 ..];
        }
        try st.pending.appendSlice(scene.gpa, rest);
    }

    /// Execute any final unterminated line; report a block left open.
    pub fn finish(st: *Stream, scene: *Scene, out: *Writer) (Writer.Error || Allocator.Error)!void {
        if (st.pending.items.len > 0) {
            const full = try scene.gpa.dupe(u8, st.pending.items);
            defer scene.gpa.free(full);
            st.pending.clearRetainingCapacity();
            try st.line(scene, full, out);
        }
        if (st.par != .off) {
            try diagLevel(out, "warning", st.par_line, "par block never closed: end it with a line containing only end");
            st.par = .off;
        }
        if (st.here_tag.items.len > 0) {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "<<{s} block never closed: end it with a line containing only {s}", .{ st.here_tag.items, st.here_tag.items }) catch "<< block never closed";
            try diag(out, st.here_line, msg);
            st.closeBlock();
        }
    }

    pub fn line(st: *Stream, scene: *Scene, raw: []const u8, out: *Writer) (Writer.Error || Allocator.Error)!void {
        st.line_no += 1;
        const text = std.mem.trimEnd(u8, raw, "\r");

        // Inside a <<TAG block everything is content (even ``` lines) until TAG.
        if (st.here_tag.items.len > 0) {
            if (std.mem.eql(u8, std.mem.trim(u8, text, " \t"), st.here_tag.items)) {
                const body = std.mem.trimEnd(u8, st.here_body.items, "\n");
                scene.force_par = st.here_par;
                defer scene.force_par = false;
                try scene.commandBody(st.here_head.items, body, st.here_line, out);
                st.closeBlock();
            } else if (st.here_body.items.len + text.len > max_block) {
                try diag(out, st.here_line, "<< block too long (over 256 KB); it was dropped");
                st.closeBlock();
            } else {
                try st.here_body.appendSlice(scene.gpa, text);
                try st.here_body.append(scene.gpa, '\n');
            }
            return;
        }
        const t = std.mem.trim(u8, text, " \t");
        if (st.mode == .vcl) {
            if (!std.mem.startsWith(u8, t, "```")) return st.vclLine(scene, text, out);
            // A fence in plain VCL: this is mixed text sent in the wrong mode.
            st.mode = .mixed;
            try diagLevel(out, "warning", st.line_no, "this is mixed text (prose with ```vcl fences) sent as plain VCL, so the prose above failed as commands; switched to mixed mode from here. Send it with mode=mixed");
        }
        if (std.mem.startsWith(u8, t, "```")) {
            const lang = std.mem.trim(u8, t[3..], " \t");
            st.fence = switch (st.fence) {
                .none => if (std.mem.eql(u8, lang, "vcl")) .vcl else .other,
                else => .none,
            };
            if (st.fence == .none and st.par != .off) {
                try diagLevel(out, "warning", st.par_line, "par block still open at the end of the ```vcl fence; closed it there (end it with a line containing only end)");
                st.par = .off;
            }
            return;
        }
        switch (st.fence) {
            .vcl => return st.vclLine(scene, text, out),
            .other => return,
            .none => {},
        }
        if (!st.warned_cmd and looksLikeCommand(t)) {
            st.warned_cmd = true;
            try diagLevel(out, "warning", st.line_no, "this looks like a VCL command outside a ```vcl fence, so it was spoken, not drawn. Put commands inside ```vcl fences, or send plain VCL without mode=mixed");
        }
        // Prose: strip light markdown, split into sentences.
        var prose = std.mem.trimStart(u8, t, "#>-* \t");
        if (prose.len == 0) return;
        var buf: [4096]u8 = undefined;
        var n: usize = 0;
        for (prose) |c| {
            if (c == '*' or c == '`' or c == '_') continue;
            if (n == buf.len) break;
            buf[n] = c;
            n += 1;
        }
        prose = buf[0..n];
        var start: usize = 0;
        var i: usize = 0;
        while (i < prose.len) : (i += 1) {
            const c = prose[i];
            if ((c == '.' or c == '?' or c == '!') and (i + 1 == prose.len or prose[i + 1] == ' ')) {
                const sent = std.mem.trim(u8, prose[start .. i + 1], " ");
                if (sent.len > 0) try scene.say(sent, st.line_no, out);
                start = i + 1;
            }
        }
        const tail = std.mem.trim(u8, prose[start..], " ");
        if (tail.len > 0) try scene.say(tail, st.line_no, out);
    }

    fn vclLine(st: *Stream, scene: *Scene, text: []const u8, out: *Writer) (Writer.Error || Allocator.Error)!void {
        const word = bareWord(text);
        if (std.mem.eql(u8, word, "par")) {
            if (st.par != .off) {
                var buf: [96]u8 = undefined;
                return diag(out, st.line_no, std.fmt.bufPrint(&buf, "par: a par block is already open (since line {d}); par blocks don't nest", .{st.par_line}) catch "par: already open");
            }
            st.par = .first;
            st.par_line = st.line_no;
            return;
        }
        if (std.mem.eql(u8, word, "end")) {
            if (st.par == .off) return diag(out, st.line_no, "end: no par block is open");
            st.par = .off;
            return;
        }
        const is_cmd = word.len > 0 or blk: {
            const t = std.mem.trim(u8, text, " \t");
            break :blk t.len > 0 and t[0] != '#';
        };
        const together = st.par == .rest;
        if (is_cmd and st.par == .first) st.par = .rest;
        if (blockStart(text)) |b| {
            try st.here_tag.appendSlice(scene.gpa, b.tag);
            try st.here_head.appendSlice(scene.gpa, b.head);
            st.here_line = st.line_no;
            st.here_par = together;
            return;
        }
        scene.force_par = together;
        defer scene.force_par = false;
        return scene.command(text, st.line_no, out);
    }
};

/// The line's only word (ignoring spaces and a trailing # comment), or "" if it has none or several.
fn bareWord(text: []const u8) []const u8 {
    const code = std.mem.sliceTo(text, '#');
    const t = std.mem.trim(u8, code, " \t\r");
    if (std.mem.indexOfAny(u8, t, " \t") != null) return "";
    return t;
}

/// Words that read like a sentence: 4+ plain tokens ending in punctuation,
/// or a first word with an apostrophe (Let's, It's).
fn looksLikeProse(toks: []const Token) bool {
    if (std.mem.indexOfScalar(u8, toks[0].text, '\'') != null or std.mem.indexOf(u8, toks[0].text, "’") != null) return true;
    if (toks.len < 4) return false;
    for (toks) |t| if (std.mem.indexOfAny(u8, t.text, "=\"") != null) return false;
    const last = toks[toks.len - 1].text;
    return std.mem.indexOfScalar(u8, ".?!:,", last[last.len - 1]) != null;
}

/// A prose line that is really a command: `[&] [name:] op …` with a known op and
/// command-like arguments (key=value, a quoted string, x,y numbers, or nothing),
/// not ending like a sentence.
fn looksLikeCommand(t: []const u8) bool {
    if (t.len == 0 or std.mem.endsWith(u8, t, ".") or std.mem.endsWith(u8, t, "?") or std.mem.endsWith(u8, t, "!")) return false;
    var it = std.mem.tokenizeAny(u8, std.mem.trimStart(u8, t, "& "), " \t");
    var first = it.next() orelse return false;
    if (std.mem.indexOfScalar(u8, first, ':')) |c| {
        if (!isIdent(first[0..c])) return false;
        first = if (c + 1 < first.len) first[c + 1 ..] else it.next() orelse return false;
    }
    if (findOp(first) == null) return false;
    const rest = it.rest();
    if (rest.len == 0) return true; // `clear`, `point`
    if (std.mem.indexOfScalar(u8, rest, '=') != null or std.mem.indexOfScalar(u8, rest, '"') != null) return true;
    for (rest, 0..) |c, i| if (c == ',' and i > 0 and i + 1 < rest.len and
        (std.ascii.isDigit(rest[i - 1]) or rest[i - 1] == '.') and
        (std.ascii.isDigit(rest[i + 1]) or rest[i + 1] == '-' or rest[i + 1] == '.')) return true;
    return false;
}

/// Arguments split at spaces outside double quotes ("a b" stays one; \" is a quote).
fn splitArgs(a: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
        if (i >= text.len) break;
        const start = i;
        var quoted = false;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (c == '\\' and quoted and i + 1 < text.len) {
                i += 1;
                continue;
            }
            if (c == '"') quoted = !quoted;
            if (!quoted and (c == ' ' or c == '\t')) break;
        }
        try out.append(a, text[start..i]);
    }
    return out.items;
}

/// `cmd args… <<TAG` (outside any string) opens a block that ends at a line `TAG`.
pub fn blockStart(text: []const u8) ?struct { head: []const u8, tag: []const u8 } {
    const t = std.mem.trimEnd(u8, text, " \t");
    const sp = std.mem.lastIndexOfAny(u8, t, " \t") orelse return null;
    const last = t[sp + 1 ..];
    if (!std.mem.startsWith(u8, last, "<<") or !isIdent(last[2..])) return null;
    const head = t[0..sp];
    var quotes: usize = 0;
    var i: usize = 0;
    while (i < head.len) : (i += 1) {
        if (head[i] == '\\') {
            i += 1;
        } else if (head[i] == '"') quotes += 1;
    }
    if (quotes % 2 != 0) return null;
    if (std.mem.indexOf(u8, head, " # ") != null) return null; // inside a comment
    return .{ .head = head, .tag = last[2..] };
}

fn diag(out: *Writer, line_no: u32, msg: []const u8) Writer.Error!void {
    return diagLevel(out, "error", line_no, msg);
}

fn diagLevel(out: *Writer, level: []const u8, line_no: u32, msg: []const u8) Writer.Error!void {
    try out.print("{{\"op\":\"diag\",\"level\":\"{s}\",\"line\":{d},\"msg\":", .{ level, line_no });
    try writeJsonString(out, msg);
    try out.writeAll("}\n");
}

// ───────────────────────────── helpers ─────────────────────────────

pub fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

fn parseNum(s: []const u8) ?f64 {
    if (s.len == 0) return null;
    const v = std.fmt.parseFloat(f64, s) catch return null;
    if (!std.math.isFinite(v)) return null;
    // Reject things parseFloat accepts that aren't plain numbers (e.g. "0x10", "inf").
    for (s) |c| if (!(std.ascii.isDigit(c) or c == '.' or c == '-' or c == '+' or c == 'e' or c == 'E')) return null;
    return v;
}

fn parseVec(s: []const u8) ?Vec3 {
    var v: Vec3 = .{ 0, 0, 0 };
    var it = std.mem.splitScalar(u8, s, ',');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == 3) return null;
        v[n] = parseNum(part) orelse return null;
    }
    if (n < 2) return null;
    return v;
}

/// `\"` → `"` always. Unless `raw`: `\\` → `\`, `\n` → newline, `\t` → tab.
/// Any other backslash is kept, so stray LaTeX in a plain string survives.
fn unescape(a: Allocator, s: []const u8, raw: bool) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out = try a.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            const c = s[i + 1];
            const rep: ?u8 = if (c == '"') '"' else if (raw) null else switch (c) {
                '\\' => '\\',
                'n' => '\n',
                't' => '\t',
                else => null,
            };
            if (rep) |r| {
                out[n] = r;
                n += 1;
                i += 1;
                continue;
            }
        }
        out[n] = s[i];
        n += 1;
    }
    return out[0..n];
}

/// Optimal-string-alignment distance (Levenshtein + adjacent transposition).
fn editDistance(a: []const u8, b: []const u8) usize {
    if (a.len > 32 or b.len > 32) return 99;
    var d: [33][33]usize = undefined;
    for (0..a.len + 1) |i| d[i][0] = i;
    for (0..b.len + 1) |j| d[0][j] = j;
    for (1..a.len + 1) |i| for (1..b.len + 1) |j| {
        const ca = std.ascii.toLower(a[i - 1]);
        const cb = std.ascii.toLower(b[j - 1]);
        const cost: usize = if (ca == cb) 0 else 1;
        d[i][j] = @min(@min(d[i - 1][j] + 1, d[i][j - 1] + 1), d[i - 1][j - 1] + cost);
        if (i > 1 and j > 1 and ca == std.ascii.toLower(b[j - 2]) and std.ascii.toLower(a[i - 2]) == cb)
            d[i][j] = @min(d[i][j], d[i - 2][j - 2] + 1);
    };
    return d[a.len][b.len];
}

fn suggest(word: []const u8, cands: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = 99;
    for (cands) |c| {
        const d = editDistance(word, c);
        if (d < best_d) {
            best_d = d;
            best = c;
        }
    }
    if (word.len <= 2) return null;
    const limit: usize = if (word.len <= 4) 1 else 2;
    return if (best_d <= limit) best else null;
}

fn writeNum(w: *Writer, v: f64) Writer.Error!void {
    if (v == @trunc(v) and @abs(v) < 1e15) {
        try w.print("{d}", .{@as(i64, @intFromFloat(v))});
    } else try w.print("{d}", .{v});
}

fn writeVec(w: *Writer, v: Vec3) Writer.Error!void {
    try w.writeAll("[");
    try writeNum(w, v[0]);
    try w.writeAll(",");
    try writeNum(w, v[1]);
    try w.writeAll(",");
    try writeNum(w, v[2]);
    try w.writeAll("]");
}

pub fn writeJsonString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

fn writeValue(w: *Writer, v: Value) Writer.Error!void {
    switch (v) {
        .num => |n| try writeNum(w, n),
        .vec => |x| try writeVec(w, x),
        .point => |pt| switch (pt) {
            .abs => |x| try writeVec(w, x),
            .ref => |r| {
                try w.writeAll("{\"ref\":");
                try writeJsonString(w, r.id);
                try w.writeAll(",\"anchor\":");
                try writeJsonString(w, r.anchor);
                try w.writeAll(",\"off\":");
                try writeVec(w, r.off);
                try w.writeAll("}");
            },
        },
        .str => |s| try writeJsonString(w, s),
        .color => |c| try w.print("\"#{x:0>6}\"", .{c}),
        .range => |r| {
            try w.writeAll("[");
            try writeNum(w, r[0]);
            try w.writeAll(",");
            try writeNum(w, r[1]);
            try w.writeAll("]");
        },
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .id => |s| try writeJsonString(w, s),
        .word => |s| try writeJsonString(w, s),
        .list => |l| {
            try w.writeAll("[");
            for (l, 0..) |x, i| {
                if (i > 0) try w.writeAll(",");
                try writeValue(w, x);
            }
            try w.writeAll("]");
        },
    }
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

fn runLines(src: []const u8, mode: Mode) ![]u8 {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    scene.sample = false; // tests/"plot and surf are sampled" checks the samples
    var st = Stream.init(mode);
    defer st.deinit(testing.allocator);
    var aw: Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try st.feed(&scene, src, &aw.writer);
    try st.finish(&scene, &aw.writer);
    return aw.toOwnedSlice();
}

fn expectOut(src: []const u8, expected: []const u8) !void {
    const got = try runLines(src, .vcl);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "basic draw command" {
    try expectOut("a: line 0,0 1,2,3 color=#f80 width=0.1\n",
        \\{"op":"line","id":"a","line":1,"par":false,"dur":0.6,"from":[0,0,0],"to":[1,2,3],"color":"#ff8800","width":0.1}
        \\
    );
}

test "auto ids, parallel, refs with anchor and offset" {
    try expectOut(
        \\A: pt -3,-2
        \\& pt 1,1
        \\&arrow A.top+0,0.5 _2 dur=1 ease=out
    ,
        \\{"op":"pt","id":"A","line":1,"par":false,"dur":0.3,"at":[-3,-2,0]}
        \\{"op":"pt","id":"_1","line":2,"par":true,"dur":0.3,"at":[1,1,0]}
        \\{"op":"diag","level":"error","line":3,"msg":"arrow: unknown name '_2'"}
        \\
    );
}

test "comments and colours" {
    try expectOut(
        \\# a comment
        \\c: circle 0,0 1 fill=#abc color=blue  # trailing comment
    ,
        \\{"op":"circle","id":"c","line":2,"par":false,"dur":0.6,"at":[0,0,0],"r":1,"fill":"#aabbcc","color":"#42a5f5"}
        \\
    );
}

test "errors are precise and skip the line" {
    try expectOut(
        \\lien 0,0 1,1
        \\line 0,0
        \\circle 0,0 1 colour=red
        \\del nope
        \\text 0,0 hello
    ,
        \\{"op":"diag","level":"error","line":1,"msg":"unknown command 'lien' (did you mean 'line'?)"}
        \\{"op":"diag","level":"error","line":2,"msg":"line: missing 'to' (point) — usage: line from:P to:P"}
        \\{"op":"diag","level":"warning","line":3,"msg":"circle: unknown key 'colour' ignored (did you mean 'color'?)"}
        \\{"op":"circle","id":"_1","line":3,"par":false,"dur":0.6,"at":[0,0,0],"r":1}
        \\{"op":"diag","level":"error","line":4,"msg":"del: unknown name 'nope'"}
        \\{"op":"diag","level":"error","line":5,"msg":"text: 'text' must be a quoted string, e.g. \"hello\""}
        \\
    );
}

test "strings with escapes and spaces" {
    try expectOut("say \"He said \\\"hi\\\" twice\"\n",
        \\{"op":"say","line":1,"par":false,"dur":1.92,"text":"He said \"hi\" twice"}
        \\
    );
}

test "tex strings keep backslashes; text strings unescape" {
    try expectOut(
        \\tex 0,0 "\frac{a}{b} \neq \nabla \\ x"
        \\text 0,3 "one\ntwo \alpha \"q\""
    ,
        \\{"op":"tex","id":"_1","line":1,"par":false,"dur":0.6,"at":[0,0,0],"text":"\\frac{a}{b} \\neq \\nabla \\\\ x"}
        \\{"op":"text","id":"_2","line":2,"par":false,"dur":0.5,"at":[0,3,0],"text":"one\ntwo \\alpha \"q\""}
        \\
    );
}

test "plot needs axes; del cascades to children" {
    try expectOut(
        \\c: circle 0,0 1
        \\plot c "x^2"
        \\ax: axes 0,0 x=-3..3 y=-1..9
        \\f: plot ax "x^2" color=red
        \\p: pt 1,1 on=ax
        \\del ax
        \\move p 0,0
    ,
        \\{"op":"circle","id":"c","line":1,"par":false,"dur":0.6,"at":[0,0,0],"r":1}
        \\{"op":"diag","level":"error","line":2,"msg":"plot: 'c' is a circle, not axes"}
        \\{"op":"axes","id":"ax","line":3,"par":false,"dur":1,"at":[0,0,0],"x":[-3,3],"y":[-1,9]}
        \\{"op":"plot","id":"f","line":4,"par":false,"dur":1.2,"axes":"ax","exprs":["x^2"],"color":"#ef5350"}
        \\{"op":"pt","id":"p","line":5,"par":false,"dur":0.3,"at":[1,1,0],"on":"ax"}
        \\{"op":"del","line":6,"par":false,"dur":0.3,"ids":["ax"]}
        \\{"op":"diag","level":"error","line":7,"msg":"move: unknown name 'p'"}
        \\
    );
}

test "plot and surf are sampled" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var st = Stream.init(.vcl);
    defer st.deinit(testing.allocator);
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.feed(&scene,
        \\ax: axes 0,0 x=-2..2 y=-1..1
        \\f: plot ax "1/x" x=-1..1
        \\g: plot ax "cos(t)" "sin(t)" t=0..3.1415927
        \\plot ax "x^"
        \\plot ax "x+5"
        \\s: surf ax "x+y"
        \\a3: axes 0,0 z=0..1
        \\s3: surf a3 "x+y" res=4
        \\
    , &aw.writer);
    const out = aw.written();
    var lines = std.mem.splitScalar(u8, out, '\n');
    _ = lines.next(); // axes
    const f = lines.next().?;
    // 1/x splits at the pole into two runs, clipped to y -1..1 (+5%).
    try testing.expect(std.mem.indexOf(u8, f, "\"polys\":[[[-1,-1,0],") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, f, "]],[[") + 1);
    const g = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, g, "\"polys\":[[[1,0,0],") != null);
    try testing.expect(std.mem.endsWith(u8, g, "[-1,0,0]]]}"));
    try testing.expectEqualStrings(
        \\{"op":"diag","level":"error","line":4,"msg":"plot: \"x^\": unexpected end of expression"}
    , lines.next().?);
    try testing.expectEqualStrings(
        \\{"op":"diag","level":"error","line":5,"msg":"plot: nothing to draw: \"x+5\" has no values inside the axes' y range -1..1 for x in this range"}
    , lines.next().?);
    try testing.expectEqualStrings(
        \\{"op":"diag","level":"error","line":6,"msg":"surf: needs 3D axes (give 'ax' a z=range)"}
    , lines.next().?);
    _ = lines.next(); // a3
    // 5×5 grid over x,y -5..5, clamped to z 0..1.
    try testing.expect(std.mem.endsWith(u8, lines.next().?,
        \\"res":4,"zgrid":{"n":4,"z":[0,0,0,0,0,0,0,0,0,1,0,0,0,1,1,0,0,1,1,1,0,1,1,1,1]}}
    ));
}

test "streaming in arbitrary chunks equals whole input" {
    const src = "a: pt 0,0\nb: pt 1,1\nline a b\n";
    const whole = try runLines(src, .vcl);
    defer testing.allocator.free(whole);

    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var st = Stream.init(.vcl);
    defer st.deinit(testing.allocator);
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var i: usize = 0;
    while (i < src.len) : (i += 3) try st.feed(&scene, src[i..@min(i + 3, src.len)], &aw.writer);
    try st.finish(&scene, &aw.writer);
    try testing.expectEqualStrings(whole, aw.written());
}

test "mixed mode: prose becomes say, vcl fences run, other fences skipped" {
    const got = try runLines(
        \\Here is **a line**. Watch it.
        \\```vcl
        \\l: line 0,0 1,1
        \\```
        \\```python
        \\print("x")
        \\```
        \\Done
    , .mixed);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        \\{"op":"say","line":1,"par":false,"dur":1.92,"text":"Here is a line."}
        \\{"op":"say","line":1,"par":false,"dur":1.2,"text":"Watch it."}
        \\{"op":"line","id":"l","line":3,"par":false,"dur":0.6,"from":[0,0,0],"to":[1,1,0]}
        \\{"op":"say","line":8,"par":false,"dur":1.2,"text":"Done"}
        \\
    , got);
}

test "wrong mode: fences in plain VCL switch to mixed; commands in prose are flagged once" {
    const plain = try runLines(
        \\Let's draw a line, shall we?
        \\```vcl
        \\l: line 0,0 1,1
        \\```
        \\Done.
    , .vcl);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings(
        \\{"op":"diag","level":"error","line":1,"msg":"unknown command 'Let's': this line looks like prose; text that mixes prose and ```vcl fences must be sent with mode=mixed"}
        \\{"op":"diag","level":"warning","line":2,"msg":"this is mixed text (prose with ```vcl fences) sent as plain VCL, so the prose above failed as commands; switched to mixed mode from here. Send it with mode=mixed"}
        \\{"op":"line","id":"l","line":3,"par":false,"dur":0.6,"from":[0,0,0],"to":[1,1,0]}
        \\{"op":"say","line":5,"par":false,"dur":1.2,"text":"Done."}
        \\
    , plain);
    const mixed = try runLines(
        \\title "Ohm's law"
        \\l: line 0,0 1,1
        \\Point at the line, then clear the board.
    , .mixed);
    defer testing.allocator.free(mixed);
    try testing.expectEqualStrings(
        \\{"op":"diag","level":"warning","line":1,"msg":"this looks like a VCL command outside a ```vcl fence, so it was spoken, not drawn. Put commands inside ```vcl fences, or send plain VCL without mode=mixed"}
        \\{"op":"say","line":1,"par":false,"dur":1.54,"text":"title \"Ohm's law\""}
        \\{"op":"say","line":2,"par":false,"dur":1.92,"text":"l: line 0,0 1,1"}
        \\{"op":"say","line":3,"par":false,"dur":3.44,"text":"Point at the line, then clear the board."}
        \\
    , mixed);
}

test "overlap lint: boxes that land on each other; moved things are forgotten" {
    try expectOut(
        \\c: code -2,0 "int x = 1;"
        \\n: text -1,0 "note"
        \\move c -2,3
        \\m: text -2.6,0 "ok"
    ,
        \\{"op":"code","id":"c","line":1,"par":false,"dur":0.6,"at":[-2,0,0],"text":"int x = 1;"}
        \\{"op":"diag","level":"warning","line":2,"msg":"text: [x -1.5..-0.5, y -0.4..0.4] overlaps 'c' (code) [x -3.5..-0.5, y -0.4..0.4]; move one of them, or shrink them (size=)"}
        \\{"op":"text","id":"n","line":2,"par":false,"dur":0.5,"at":[-1,0,0],"text":"note"}
        \\{"op":"move","line":3,"par":false,"dur":0.6,"target":"c","to":[-2,3,0]}
        \\{"op":"text","id":"m","line":4,"par":false,"dur":0.5,"at":[-2.6,0,0],"text":"ok"}
        \\
    );
}

test "overlap lint: formulas, the title, point labels and placed-by-reference text" {
    const got = try runLines(
        \\title "A rather long title for the board"
        \\t1: text 0,3.9 "under the title"
        \\f: tex -3,0 "\frac{d}{dx}\,x^n = n\,x^{n-1}" size=0.8
        \\t2: text -2.2,0 "rule"
        \\A: pt 3,-2 label="the point A"
        \\t3: text 4.2,-1.75 "note"
        \\t4: text A.top+0,1 "above A, clear"
        \\t5: text A.top+0.9,0.25 "on A's label"
        \\m: tex 3,2 "\begin{pmatrix}1&2\\\\3&4\end{pmatrix}" size=0.6
        \\t6: text 6.5,0 "clear"
    , .vcl);
    defer testing.allocator.free(got);
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(has(got, "\"line\":2,\"msg\":\"text: [x -1.6..1.6, y 3.5..4.3] overlaps the title [x -4.7..4.7, y 3.5..4.2]"));
    try testing.expect(has(got, "\"line\":4,\"msg\":\"text: [x -2.7..-1.7, y -0.4..0.4] overlaps 'f' (tex) [x -5.3..-0.7, y -0.8..0.8]"));
    try testing.expect(has(got, "\"line\":6,\"msg\":\"text: ["));
    try testing.expect(has(got, "overlaps 'A' (pt)"));
    try testing.expect(!has(got, "\"line\":7,\"msg\""));
    try testing.expect(has(got, "\"line\":8,\"msg\":\"text: ["));
    try testing.expect(!has(got, "\"line\":9,\"msg\""));
    try testing.expect(!has(got, "\"line\":10,\"msg\""));
}

test "overlap lint: a crowded board gets a bigger-board hint" {
    const got = try runLines(
        \\a: table 0,1 "column one|column two|column three" "1|2|3" "4|5|6" "7|8|9" size=1
        \\b: code 0,-1 lang=c <<END
        \\int main(void) { return compute_everything_here(1, 2, 3); }
        \\int more(void) { return compute_everything_here(4, 5, 6); }
        \\END
    , .vcl);
    defer testing.allocator.free(got);
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(std.mem.indexOf(u8, got, "the board is crowded") != null);
    try testing.expect(std.mem.indexOf(u8, got, "`board 24,14` gives 2.3x the room") != null);
}

test "sketch: ids become parts, size and pace from the markup" {
    const got = try runLines(
        \\f: sketch 0,0 size=4 <<END
        \\<svg viewBox="0 0 100 50"><g id="petals"><circle id="petal" cx="20" cy="20" r="5"/><circle cx="40" cy="20" r="5"/></g><path id="stem" d="M50 25 L50 50"/><text>x</text></svg>
        \\END
        \\hl f.petal f.stem
        \\hl f.leaf
        \\pick "Stem?" f.stem f.petals answer=1
        \\g: sketch 0,0 "flower.svg"
        \\h: sketch 0,0 <<END
        \\<svg viewBox="0 0 10 10"><circle id="center" cx="5" cy="5" r="2"/></svg>
        \\END
        \\t: text 0,0.5 "on it"
    , .vcl);
    defer testing.allocator.free(got);
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(has(got, "\"line\":1,\"msg\":\"sketch: <text> isn't drawn"));
    try testing.expect(has(got, "{\"op\":\"sketch\",\"id\":\"f\",\"line\":1,\"par\":false,\"dur\":1.5,")); // 3 shapes: 0.6 + 0.9, at least 1.5
    try testing.expect(has(got, "{\"op\":\"hl\",\"line\":4,\"par\":false,\"dur\":0.8,\"ids\":[\"f.petal\",\"f.stem\"]}"));
    try testing.expect(has(got, "\"line\":5,\"msg\":\"hl: 'f' has no pin 'leaf'"));
    try testing.expect(has(got, "{\"op\":\"pick\",\"line\":6,"));
    try testing.expect(has(got, "\"line\":7,\"msg\":\"sketch: give the SVG inline"));
    try testing.expect(has(got, "\"line\":8,\"msg\":\"sketch: id \\\"center\\\" clashes with the anchor"));
    // 4 wide, viewBox 2:1 → 2 high: the text lands on it.
    try testing.expect(has(got, "\"line\":11,\"msg\":\"text: [x -0.6..0.6, y 0.1..0.9] overlaps 'f' (sketch) [x -2.0..2.0, y -1.0..1.0]"));
}

test "def and use: define once, place many times; defs outlive clear" {
    const got = try runLines(
        \\def flower sketch size=3 <<END
        \\<svg viewBox="0 0 100 100"><g id="petals"><circle cx="50" cy="35" r="15"/></g><path id="stem" d="M50 50 L50 100"/></svg>
        \\END
        \\def note text "hello" size=0.5 color=yellow
        \\a: use flower -4,0
        \\b: use flower 4,0 size=2
        \\hl a.petals b.stem
        \\n: use note 0,3 color=red
        \\clear
        \\& c: use flower 0,0
        \\use flowr 1,1
        \\def x hl a
        \\def text sketch <<END
        \\<svg viewBox="0 0 1 1"><circle r="1"/></svg>
        \\END
    , .vcl);
    defer testing.allocator.free(got);
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(!has(got, "\"line\":1,")); // a def draws nothing
    try testing.expect(has(got, "{\"op\":\"sketch\",\"id\":\"a\",\"line\":5,\"par\":false,\"dur\":1.5,\"at\":[-4,0,0],\"src\":\"<svg"));
    try testing.expect(has(got, "\"id\":\"b\",\"line\":6,\"par\":false,\"dur\":1.5,\"at\":[4,0,0],"));
    try testing.expect(has(got, "</svg>\",\"size\":2}"));
    try testing.expect(has(got, "{\"op\":\"hl\",\"line\":7,\"par\":false,\"dur\":0.8,\"ids\":[\"a.petals\",\"b.stem\"]}"));
    try testing.expect(has(got, "{\"op\":\"text\",\"id\":\"n\",\"line\":8,\"par\":false,\"dur\":0.5,\"at\":[0,3,0],\"text\":\"hello\",\"size\":0.5,\"color\":\"#ef5350\"}"));
    try testing.expect(has(got, "{\"op\":\"sketch\",\"id\":\"c\",\"line\":10,\"par\":true,"));
    try testing.expect(has(got, "\"line\":11,\"msg\":\"use: nothing is defined as 'flowr' (did you mean 'flower'?)\""));
    try testing.expect(has(got, "\"line\":12,\"msg\":\"def: hl can't be defined"));
    try testing.expect(has(got, "\"line\":13,\"msg\":\"def: 'text' is an op; pick another name\""));
}

test "drawing: ellipse, arc, divide, dash everywhere, on=sketch and sketch start/end pins" {
    const got = try runLines(
        \\d: divide -4,-3 -4,3 n=3 labels="hair,brow,nose"
        \\hl d.P1
        \\e: ellipse 0,0 2,1 rot=20 dash=true
        \\a: arc 3,0 1 0..270 head=end
        \\arrow a.end 6,2
        \\c: circle 0,0 3 dash=true width=0.02
        \\f: sketch 0,0 <<END
        \\<svg viewBox="0 0 100 100"><path id="mid" d="M50 0 L50 100"/></svg>
        \\END
        \\arrow 5,3 f.mid_end
        \\pt 50,25 on=f label="a third"
        \\divide 0,0 1,1 n=1
        \\divide 0,0 1,1 n=2 labels="one"
        \\ellipse 0,0 0,1
        \\arc 0,0 1 30..30
        \\divide f.mid_start f.mid_end n=4
        \\pt 1,1 on=c
    , .vcl);
    defer testing.allocator.free(got);
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(has(got, "{\"op\":\"divide\",\"id\":\"d\",\"line\":1,\"par\":false,\"dur\":0.8,\"from\":[-4,-3,0],\"to\":[-4,3,0],\"n\":3,\"labels\":\"hair,brow,nose\"}"));
    try testing.expect(has(got, "{\"op\":\"hl\",\"line\":2,\"par\":false,\"dur\":0.8,\"ids\":[\"d.P1\"]}"));
    try testing.expect(has(got, "\"op\":\"ellipse\",\"id\":\"e\",\"line\":3,\"par\":false,\"dur\":0.6,\"at\":[0,0,0],\"radii\":[2,1,0],\"rot\":20,\"dash\":true}"));
    try testing.expect(has(got, "\"op\":\"arc\",\"id\":\"a\",\"line\":4,\"par\":false,\"dur\":0.6,\"at\":[3,0,0],\"r\":1,\"span\":[0,270],\"head\":\"end\"}"));
    try testing.expect(has(got, "\"from\":{\"ref\":\"a\",\"anchor\":\"end\""));
    try testing.expect(has(got, "\"op\":\"circle\",\"id\":\"c\",\"line\":6,\"par\":false,\"dur\":0.6,\"at\":[0,0,0],\"r\":3,\"dash\":true,\"width\":0.02}"));
    try testing.expect(has(got, "\"to\":{\"ref\":\"f\",\"anchor\":\"mid_end\""));
    try testing.expect(has(got, "\"at\":[50,25,0],\"on\":\"f\""));
    try testing.expect(has(got, "\"line\":12,\"msg\":\"divide: n must be a whole number of parts, 2..24\""));
    try testing.expect(has(got, "\"line\":13,\"msg\":\"divide: 1 labels for 2 parts"));
    try testing.expect(has(got, "\"line\":14,\"msg\":\"ellipse: radii must be > 0"));
    try testing.expect(has(got, "\"line\":15,\"msg\":\"arc: range '30..30' must go from low to high"));
    try testing.expect(has(got, "{\"op\":\"divide\",\"id\":\"_4\",\"line\":16,"));
    try testing.expect(has(got, "\"line\":17,\"msg\":\"pt: 'c' is a circle, not axes, fig or sketch\""));
}

test "pen: taper and brush on strokes and sketches; dash is ignored with a pen" {
    const got = try runLines(
        \\line 0,0 3,0 pen=taper
        \\f: sketch 0,-2 pen=brush <<END
        \\<svg viewBox="0 0 10 10"><path d="M0 0 L10 10"/></svg>
        \\END
        \\arc 0,2 1 0..180 pen=brush dash=true
        \\circle 0,0 1 pen=marker
    , .vcl);
    defer testing.allocator.free(got);
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(has(got, "\"from\":[0,0,0],\"to\":[3,0,0],\"pen\":\"taper\"}"));
    try testing.expect(has(got, "\"op\":\"sketch\",\"id\":\"f\""));
    try testing.expect(has(got, "</svg>\",\"pen\":\"brush\"}"));
    try testing.expect(has(got, "\"line\":5,\"msg\":\"arc: dash=true is ignored with pen=brush"));
    try testing.expect(has(got, "\"line\":6,\"msg\":\"circle: 'pen' must be one of even|taper|brush"));
}

test "texExtent: fractions stack, matrices grow" {
    const a = texExtent("x^2");
    try testing.expect(a.w > 1.4 and a.w < 2 and a.h < 1.5);
    const f = texExtent("\\frac{a+b}{2}");
    try testing.expect(f.h >= 2 and f.w > 3 and f.w < 5);
    const m = texExtent("\\begin{pmatrix}1&2\\\\3&4\\end{pmatrix}");
    try testing.expect(m.h >= 1.8 and m.w > 4);
}

test "overlap lint: stacked bits rows that only touch are fine" {
    const got = try runLines(
        \\a: bits 0,1 "ssss|iiii" labels="sign,int"
        \\b: bits 0,-0.5 "ssss|iiii" labels="sign,int"
        \\c: bits 0,-1.5 "ssss|iiii"
    , .vcl);
    defer testing.allocator.free(got);
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(std.mem.indexOf(u8, got, "\"line\":2,\"msg\":\"bits: [") == null);
    try testing.expect(std.mem.indexOf(u8, got, "\"line\":3,\"msg\":\"bits: [x -2.2..2.2, y -1.9..-0.8] overlaps 'b' (bits)") != null); // b's labels reach down to it
}

test "group needs name and reparents" {
    try expectOut(
        \\a: pt 0,0
        \\b: pt 1,0
        \\group a b
        \\g: group a b
        \\del g
        \\del a
    ,
        \\{"op":"pt","id":"a","line":1,"par":false,"dur":0.3,"at":[0,0,0]}
        \\{"op":"pt","id":"b","line":2,"par":false,"dur":0.3,"at":[1,0,0]}
        \\{"op":"diag","level":"error","line":3,"msg":"group: needs a name, e.g. 'g: group a b'"}
        \\{"op":"group","id":"g","line":4,"par":false,"dur":0,"ids":["a","b"]}
        \\{"op":"del","line":5,"par":false,"dur":0.3,"ids":["g"]}
        \\{"op":"diag","level":"error","line":6,"msg":"del: unknown name 'a'"}
        \\
    );
}

test "every example lesson parses without errors" {
    // Kept in sync with lessons/*.vcl by the CLI `check` command; here we
    // only make sure the spec example parses.
    const got = try runLines(
        \\title "Pythagoras"
        \\A: pt -3,-2 label="A"
        \\& B: pt 3,-2 label="B"
        \\& C: pt 3,2 label="C"
        \\ab: line A B
        \\bc: line B C
        \\ca: line C A color=yellow
        \\& angle A B C right=true
        \\say "Here's a right triangle."
        \\hl ca
        \\tex 0,-3.6 "a^2 + b^2 = c^2" size=0.7
    , .vcl);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"diag\"") == null);
}

test "pins: parts and block ports are checked, with suggestions" {
    try expectOut(
        \\R1: part 0,0 resistor value="10k"
        \\U1: part 3,0 nand
        \\wire R1.b U1.a dot=end
        \\wire R1.c U1.y
        \\cpu: block 0,3 3,2 "CPU" in="clk,rst" out="addr"
        \\wire cpu.addr cpu.clk+0,-1
        \\wire cpu.adr R1.a
        \\b2: block 0,0 1,1 out="left"
    ,
        \\{"op":"part","id":"R1","line":1,"par":false,"dur":0.5,"at":[0,0,0],"kind":"resistor","value":"10k"}
        \\{"op":"part","id":"U1","line":2,"par":false,"dur":0.5,"at":[3,0,0],"kind":"nand"}
        \\{"op":"wire","id":"_1","line":3,"par":false,"dur":0.5,"pts":[{"ref":"R1","anchor":"b","off":[0,0,0]},{"ref":"U1","anchor":"a","off":[0,0,0]}],"dot":"end"}
        \\{"op":"diag","level":"error","line":4,"msg":"wire: 'R1' has no pin 'c'; its pins are a, b"}
        \\{"op":"block","id":"cpu","line":5,"par":false,"dur":0.6,"at":[0,3,0],"size":[3,2,0],"text":"CPU","in":"clk,rst","out":"addr"}
        \\{"op":"wire","id":"_2","line":6,"par":false,"dur":0.5,"pts":[{"ref":"cpu","anchor":"addr","off":[0,0,0]},{"ref":"cpu","anchor":"clk","off":[0,-1,0]}]}
        \\{"op":"diag","level":"error","line":7,"msg":"wire: 'cpu' has no pin 'adr' (did you mean 'addr'?); its pins are clk, rst, addr"}
        \\{"op":"diag","level":"error","line":8,"msg":"block: port 'left' clashes with the anchor of the same name; pick another"}
        \\
    );
}

test "<<TAG blocks: multi-line strings, even ``` inside mixed mode" {
    const got = try runLines(
        \\Here is the loop.
        \\```vcl
        \\c: code 0,0 lang=c focus=2 <<END
        \\for (int i = 0; i < n; i++) {
        \\    sum += a[i];   // "quoted" \n stays
        \\```
        \\}
        \\END
        \\t: table 6,0 <<ROWS
        \\A|B|Y
        \\0|0|1
        \\
        \\1|1|0
        \\ROWS
        \\```
        \\Done.
    , .mixed);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        \\{"op":"say","line":1,"par":false,"dur":1.92,"text":"Here is the loop."}
        \\{"op":"code","id":"c","line":3,"par":false,"dur":0.6,"at":[0,0,0],"text":"for (int i = 0; i < n; i++) {\n    sum += a[i];   // \"quoted\" \\n stays\n```\n}","lang":"c","focus":[2,2]}
        \\{"op":"table","id":"t","line":9,"par":false,"dur":0.6,"at":[6,0,0],"rows":["A|B|Y","0|0|1","1|1|0"]}
        \\{"op":"say","line":16,"par":false,"dur":1.2,"text":"Done."}
        \\
    , got);
}

test "fig: code in a <<END block, keyed by its hash" {
    const src =
        \\f: fig 0,1 python size=8 <<END
        \\x = np.linspace(0, 1)
        \\plt.plot(x, x**2)
        \\END
        \\fig 0,0 matlab "plot(1:3)"
        \\fig 0,0 octave ""
    ;
    const key = figKey("python", "x = np.linspace(0, 1)\nplt.plot(x, x**2)");
    var buf: [600]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf,
        \\{{"op":"fig","id":"f","line":1,"par":false,"dur":0.8,"at":[0,1,0],"lang":"python","code":"x = np.linspace(0, 1)\nplt.plot(x, x**2)","size":8,"key":"{s}"}}
        \\{{"op":"diag","level":"error","line":5,"msg":"fig: 'lang' must be one of python|octave, got 'matlab'"}}
        \\{{"op":"diag","level":"error","line":6,"msg":"fig: the code is empty; put it in a <<END block: f: fig 0,0 python <<END … END"}}
        \\
    , .{&key});
    try expectOut(src, want);
    try std.testing.expect(!std.mem.eql(u8, &key, &figKey("octave", "x = np.linspace(0, 1)\nplt.plot(x, x**2)")));
}

test "data: computed values fill {d.x} in later lines and prose" {
    const Fake = struct {
        fn run(_: *anyopaque, lang: []const u8, code: []const u8, key: []const u8) Scene.Computed {
            _ = lang;
            _ = key;
            if (std.mem.indexOf(u8, code, "boom") != null) return .{ .err = testing.allocator.dupe(u8, "ZeroDivisionError: division by zero (code line 1)") catch unreachable };
            return .{ .json = testing.allocator.dupe(u8,
                \\{"peak": 3.14159265, "n": 4, "ys": [1, 2.5, 4], "pts": [[0, 1], [1, 0.5]], "label": "decay", "mod": null}
            ) catch unreachable };
        }
    };
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var dummy: u8 = 0;
    scene.compute = .{ .ctx = &dummy, .run = Fake.run };
    var st = Stream.init(.mixed);
    defer st.deinit(testing.allocator);
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.feed(&scene,
        \\```vcl
        \\d: data python <<END
        \\peak = np.pi
        \\END
        \\ax: axes 0,0 x=0..4 y=0..4
        \\s: scatter ax "{d.pts}"
        \\bars ax "{d.ys}" labels="{d.label},b,c"
        \\tex 0,0 "\\frac{a}{d.nope}"
        \\e: data python "boom"
        \\```
        \\The peak is {d.peak}, over {d.n} points.
        \\
    , &aw.writer);
    try st.finish(&scene, &aw.writer);
    const got = aw.written();
    try testing.expect(std.mem.indexOf(u8, got, "\"data\"\":\"0,1 1,0.5\"") != null or std.mem.indexOf(u8, got, "\"data\":\"0,1 1,0.5\"") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\"data\":\"1 2.5 4\"") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\"labels\":\"decay,b,c\"") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\\\\frac{a}{d.nope}") != null);
    try testing.expect(std.mem.indexOf(u8, got, "data: ZeroDivisionError: division by zero (code line 1)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "The peak is 3.14159, over 4 points.") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\"op\":\"data\"") == null);
}

test "on=FIG: data coordinates of a figure from code" {
    try expectOut(
        \\f: fig 0,0 python "plt.plot([0, 1], [0, 1])"
        \\pt 0.5,0.5 on=f
        \\point 1,1 on=f
        \\t: text 0,0 "x"
        \\pt 0,0 on=t
    ,
        \\{"op":"fig","id":"f","line":1,"par":false,"dur":0.8,"at":[0,0,0],"lang":"python","code":"plt.plot([0, 1], [0, 1])","key":"
    ++ &figKey("python", "plt.plot([0, 1], [0, 1])") ++
        \\"}
        \\{"op":"pt","id":"_1","line":2,"par":false,"dur":0.3,"at":[0.5,0.5,0],"on":"f"}
        \\{"op":"point","line":3,"par":false,"dur":0.4,"at":[1,1,0],"on":"f"}
        \\{"op":"text","id":"t","line":4,"par":false,"dur":0.5,"at":[0,0,0],"text":"x"}
        \\{"op":"diag","level":"error","line":5,"msg":"pt: 't' is a text, not axes, fig or sketch"}
        \\
    );
}

test "question advice: answers on the board, giveaways, long cards" {
    const got = try runLines(
        \\t: text 0,3 "Ohm: V = I R"
        \\q1: recall "State Ohm's law." "V = I R"
        \\fade t 0
        \\q2: recall "State Ohm's law." "V = I R"
        \\n: text 0,2 "36% is the clock"
        \\q3: estimate "Clock share?" 0..100 answer=36 unit="%"
        \\q4: estimate "Clock share?" 0..1000 answer=360
        \\q5: estimate "Middle?" 0..100 answer=52
        \\a: node -3,0 "output layer"
        \\b: node 3,0 "hidden"
        \\q6: pick "Which is the output layer?" a b answer=1
        \\q7: quiz "Why?" "Because the curvature across the valley is far larger than along it, so the step must suit the steep side" "Too small" "Too big" answer=1
        \\q8: recall "Explain it." "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twentyone"
        \\q9: recall "List today's ideas." "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty twentyone"
        \\w: text 0,-2 "w: 0.5 -1 2 | 1 -1 0.25 | 3 4"
        \\f: text 0,-3 "P=IV and clocked flops hold state between edges"
        \\q11: recall "Power?" "P = I V"
        \\q12: recall "What do flops do?" "Clocked flops hold their state between clock edges."
        \\q10: estimate "The weight?" -4..4 answer=-1
        \\say "It is 3.14159 metres."
        \\say "About 3.1 metres, version 1.2.3 aside."
        \\h: text 0,-4 "Q = C V"
        \\q13: recall "Charge?" "Q = C V" hide=h
        \\q14: recall "Charge?" "Q = C V" hide=nope
        \\g: grid 0,4 2,2 "0.1 0.9 0.4 0.2" text=true
        \\q15: pick "Which weight is largest?" g.r1c1 g.r1c2 answer=2
        \\q16: pick "Which weight did the last step update?" g.r1c1 g.r1c2 answer=2
    , .vcl);
    defer testing.allocator.free(got);
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(has(got, "\"line\":2,\"msg\":\"recall: its answer is on the board (\\\"V = I R\\\" in t)"));
    try testing.expect(!has(got, "\"line\":4,\"msg\":\"recall: its answer")); // faded
    try testing.expect(has(got, "\"line\":6,\"msg\":\"estimate: its answer is on the board (\\\"36\\\" in n)"));
    try testing.expect(!has(got, "\"line\":7,\"msg\"")); // 360 isn't 36, and isn't in the middle
    try testing.expect(has(got, "\"line\":8,\"msg\":\"estimate: the answer sits in the middle"));
    try testing.expect(has(got, "\"line\":11,\"msg\":\"pick: the right choice is labelled with \\\"output\\\""));
    try testing.expect(has(got, "\"line\":12,\"msg\":\"quiz: the right option is much the longest"));
    try testing.expect(has(got, "\"line\":13,\"msg\":\"recall: the answer has 21 words"));
    try testing.expect(!has(got, "\"line\":14,\"msg\"")); // a recap may be a list
    try testing.expect(!has(got, "\"line\":19,\"msg\"")); // -1 among a table's numbers is chance
    try testing.expect(has(got, "\"line\":17,\"msg\":\"recall: its answer is on the board (\\\"P = I V\\\" in f)"));
    try testing.expect(has(got, "\"line\":18,\"msg\":\"recall: most of its answer's words are on the board (in f)"));
    try testing.expect(has(got, "\"line\":20,\"msg\":\"say: round numbers for speech (\\\"3.14159\\\""));
    try testing.expect(!has(got, "\"line\":21,\"msg\":\"say: round"));
    try testing.expect(!has(got, "\"line\":23,\"msg\"")); // hidden while asked
    try testing.expect(has(got, "\"hide\":[\"h\"]"));
    try testing.expect(has(got, "\"line\":24,\"msg\":\"recall: hide: unknown name 'nope'\""));
    try testing.expect(has(got, "\"line\":26,\"msg\":\"pick: g prints its numbers (text=true)"));
    try testing.expect(!has(got, "\"line\":27,\"msg\""));
}

test "data: without anything to run the code, an error" {
    try expectOut("d: data python \"x = 1\"\n",
        \\{"op":"diag","level":"error","line":1,"msg":"data: nothing here runs code: open the lesson through `vcl serve` run inside `nix develop` (it has Python), or compute its results ahead with `vcl figs FILE`"}
        \\
    );
}

test "<<TAG blocks: unclosed and misplaced" {
    try expectOut(
        \\pt 0,0 <<X
        \\stuff
        \\X
        \\code 0,0 <<END
        \\never closed
    ,
        \\{"op":"diag","level":"error","line":1,"msg":"pt: has no text argument for a <<TAG block — usage: pt at:P"}
        \\{"op":"diag","level":"error","line":4,"msg":"<<END block never closed: end it with a line containing only END"}
        \\
    );
}

test "row pins: code lines, table rows, wave signals" {
    try expectOut(
        \\c: code 0,0 "a\nb\nc"
        \\point c.L3
        \\point c.L4
        \\t: table 0,2.5 "A|B" "0|1"
        \\point t.R1
        \\w: wave 0,-2.5 "clk: p.p." "data[7:0]: =.= | A B"
        \\point w.clk
    ,
        \\{"op":"code","id":"c","line":1,"par":false,"dur":0.6,"at":[0,0,0],"text":"a\nb\nc"}
        \\{"op":"point","line":2,"par":false,"dur":0.4,"at":{"ref":"c","anchor":"L3","off":[0,0,0]}}
        \\{"op":"diag","level":"error","line":3,"msg":"point: 'c' has no pin 'L4'; its pins are L1, L2, L3"}
        \\{"op":"table","id":"t","line":4,"par":false,"dur":0.6,"at":[0,2.5,0],"rows":["A|B","0|1"]}
        \\{"op":"point","line":5,"par":false,"dur":0.4,"at":{"ref":"t","anchor":"R1","off":[0,0,0]}}
        \\{"op":"wave","id":"w","line":6,"par":false,"dur":1,"at":[0,-2.5,0],"rows":["clk: p.p.","data[7:0]: =.= | A B"]}
        \\{"op":"point","line":7,"par":false,"dur":0.4,"at":{"ref":"w","anchor":"clk","off":[0,0,0]}}
        \\
    );
}

test "a string glued to the next character is an error, not a silent typo" {
    try expectOut(
        \\w: wave 0,0 "clk: p...": "en: 01" step=1
        \\text 0,0 "a"b"
    ,
        \\{"op":"diag","level":"error","line":1,"msg":"unexpected ':' right after the closing quote at column 23 (a quoted string must be followed by a space)"}
        \\{"op":"diag","level":"error","line":2,"msg":"unexpected 'b' right after the closing quote at column 12 (a quoted string must be followed by a space)"}
        \\
    );
}

test "wave: any signal name becomes a pin; bad symbols are caught" {
    try expectOut(
        \\w: wave 0,0 "FIFO write: 0.1" "d[7:0]: =.= | A B" "top: 1.." "FIFO_write: 0"
        \\point w.FIFO_write
        \\point w.d
        \\wave 0,0 "a: 01q"
    ,
        \\{"op":"diag","level":"warning","line":1,"msg":"wave: signal 'top' gets no pin (point at it with an offset from the wave instead, or rename it)"}
        \\{"op":"diag","level":"warning","line":1,"msg":"wave: signals 'FIFO write' and 'FIFO_write' both become the pin 'FIFO_write'; only 'FIFO write' gets it"}
        \\{"op":"wave","id":"w","line":1,"par":false,"dur":1,"at":[0,0,0],"rows":["FIFO write: 0.1","d[7:0]: =.= | A B","top: 1..","FIFO_write: 0"]}
        \\{"op":"point","line":2,"par":false,"dur":0.4,"at":{"ref":"w","anchor":"FIFO_write","off":[0,0,0]}}
        \\{"op":"point","line":3,"par":false,"dur":0.4,"at":{"ref":"w","anchor":"d","off":[0,0,0]}}
        \\{"op":"diag","level":"error","line":4,"msg":"wave: unknown symbol 'q' in \"a: 01q\" (use 0 1 z x . = p n, after 'name:')"}
        \\
    );
}

test "bounds lint: text and panels that run off the board" {
    try expectOut(
        \\text 7,0 "far too long for this spot"
        \\text -7.9,0 "ok" align=left
        \\a: axes 0,0 x=0..10 y=0..1
        \\text 9,0 "data coordinates are not checked" on=a
    ,
        \\{"op":"diag","level":"warning","line":1,"msg":"text: about 5.4x0.7, spanning x 4.3..9.7, y -0.4..0.4: it runs off the right of the board (x -8..8, y -4.5..4.5); move it inward, shorten it or reduce size="}
        \\{"op":"text","id":"_1","line":1,"par":false,"dur":0.5,"at":[7,0,0],"text":"far too long for this spot"}
        \\{"op":"text","id":"_2","line":2,"par":false,"dur":0.5,"at":[-7.9,0,0],"text":"ok","align":"left"}
        \\{"op":"axes","id":"a","line":3,"par":false,"dur":1,"at":[0,0,0],"x":[0,10],"y":[0,1]}
        \\{"op":"text","id":"_3","line":4,"par":false,"dur":0.5,"at":[9,0,0],"text":"data coordinates are not checked","on":"a"}
        \\
    );
}

test "block size lint warns before things overlap" {
    try expectOut(
        \\pc: block 0,0 1.3,1.2 "PC" in="next" out="addr"
        \\ok: block 0,2 2.4,1.2 "PC" in="next" out="addr"
    ,
        \\{"op":"diag","level":"warning","line":1,"msg":"block: 1.3x1.2 is too small for its title and ports (they will overlap); try at least 1.8x1.2"}
        \\{"op":"block","id":"pc","line":1,"par":false,"dur":0.6,"at":[0,0,0],"size":[1.3,1.2,0],"text":"PC","in":"next","out":"addr"}
        \\{"op":"block","id":"ok","line":2,"par":false,"dur":0.6,"at":[0,2,0],"size":[2.4,1.2,0],"text":"PC","in":"next","out":"addr"}
        \\
    );
}

test "board: resizing widens the lint bounds and survives clear" {
    try expectOut(
        \\board 24,13.5,6
        \\clear
        \\text 10,5.5 "fits now"
        \\board
        \\text 10,-5.5 "too far"
        \\board 50,9
    ,
        \\{"op":"board","line":1,"par":false,"dur":0.8,"size":[24,13.5,6]}
        \\{"op":"clear","line":2,"par":false,"dur":0.5}
        \\{"op":"text","id":"_1","line":3,"par":false,"dur":0.5,"at":[10,5.5,0],"text":"fits now"}
        \\{"op":"board","line":4,"par":false,"dur":0.8}
        \\{"op":"diag","level":"warning","line":5,"msg":"text: about 1.6x0.7, spanning x 9.2..10.8, y -5.9..-5.1: it runs off the right and bottom of the board (x -8..8, y -4.5..4.5); move it inward, shorten it or reduce size="}
        \\{"op":"text","id":"_2","line":5,"par":false,"dur":0.5,"at":[10,-5.5,0],"text":"too far"}
        \\{"op":"diag","level":"error","line":6,"msg":"board: width 50 is out of range (8..40); the default is 16,9 (and depth 0)"}
        \\
    );
}

test "par blocks: every command after the first starts with it" {
    try expectOut(
        \\a: pt 0,0
        \\par  # all at once
        \\move a 1,1
        \\# a comment doesn't count as the first
        \\b: pt 2,2
        \\c: code 0,-3 <<END
        \\x = 1
        \\END
        \\end
        \\pt 3,3
        \\end
        \\par
        \\par
    ,
        \\{"op":"pt","id":"a","line":1,"par":false,"dur":0.3,"at":[0,0,0]}
        \\{"op":"move","line":3,"par":false,"dur":0.6,"target":"a","to":[1,1,0]}
        \\{"op":"pt","id":"b","line":5,"par":true,"dur":0.3,"at":[2,2,0]}
        \\{"op":"code","id":"c","line":6,"par":true,"dur":0.6,"at":[0,-3,0],"text":"x = 1"}
        \\{"op":"pt","id":"_1","line":10,"par":false,"dur":0.3,"at":[3,3,0]}
        \\{"op":"diag","level":"error","line":11,"msg":"end: no par block is open"}
        \\{"op":"diag","level":"error","line":13,"msg":"par: a par block is already open (since line 12); par blocks don't nest"}
        \\{"op":"diag","level":"warning","line":12,"msg":"par block never closed: end it with a line containing only end"}
        \\
    );
}

test "par blocks close at the end of a mixed-mode fence" {
    const got = try runLines(
        \\Look.
        \\```vcl
        \\par
        \\a: pt 0,0
        \\b: pt 1,1
        \\```
        \\Done.
        \\
    , .mixed);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"id\":\"b\",\"line\":5,\"par\":true") != null);
    try testing.expect(std.mem.indexOf(u8, got, "par block still open at the end of the ```vcl fence") != null);
}

test "charts and diagrams: data strings become arrays, pins and parts" {
    try expectOut(
        \\n: nn 0,0 "196,4" max=6 pairs=true
        \\hl n.L0_196 n.L1_2e
        \\color n.E1 red
        \\fade n.L1_9 0.2
        \\hl n
        \\c: circle 5,3 0.5
        \\color c.top red
        \\g: grid 6,-3 2,2 "1 2 3 4"
        \\grid 6,-3 2,2 "1 2 3"
        \\set g text="4 3 2 1"
        \\b: bits -5,-3 "s|ii|ff" labels="sign,int,frac" values="1|01|10"
        \\hl b.int b.b0 b.F3
        \\bits 0,0 "s|ii" values="1|0"
    ,
        \\{"op":"nn","id":"n","line":1,"par":false,"dur":1.2,"at":[0,0,0],"layers":"196,4","max":6,"pairs":true,"sizes":[196,4],"shown":[[1,2,195,196],[1,2,3,4]]}
        \\{"op":"hl","line":2,"par":false,"dur":0.8,"ids":["n.L0_196","n.L1_2e"]}
        \\{"op":"color","line":3,"par":false,"dur":0.4,"target":"n.E1","color":"#ef5350"}
        \\{"op":"diag","level":"error","line":4,"msg":"fade: 'n' has no part 'L1_9' (did you mean 'L1_1'?)"}
        \\{"op":"hl","line":5,"par":false,"dur":0.8,"ids":["n"]}
        \\{"op":"circle","id":"c","line":6,"par":false,"dur":0.6,"at":[5,3,0],"r":0.5}
        \\{"op":"diag","level":"error","line":7,"msg":"color: 'c' is a circle; only parts of nn, grid, bits, bars, hist and sketch can be targeted (name.part)"}
        \\{"op":"grid","id":"g","line":8,"par":false,"dur":0.8,"at":[6,-3,0],"dims":[2,2,0],"values":"1 2 3 4","cells":[1,2,3,4]}
        \\{"op":"diag","level":"error","line":9,"msg":"grid: 2x2 needs 4 values, got 3"}
        \\{"op":"set","line":10,"par":false,"dur":0.5,"target":"g","text":"4 3 2 1"}
        \\{"op":"bits","id":"b","line":11,"par":false,"dur":0.8,"at":[-5,-3,0],"pattern":"s|ii|ff","labels":"sign,int,frac","values":"1|01|10","widths":[1,2,2]}
        \\{"op":"hl","line":12,"par":false,"dur":0.8,"ids":["b.int","b.b0","b.F3"]}
        \\{"op":"diag","level":"error","line":13,"msg":"bits: values \"1|0\" must match the fields of \"s|ii\" (same | groups, one digit per bit)"}
        \\
    );
    try expectOut(
        \\ax: axes 0,0 x=0..4 y=0..5
        \\b: bars ax "3 4,2/1" labels="a,b"
        \\bars ax "1 2" labels="a"
        \\h: hist ax "1 1 2 9" bins=2 range=0..4
        \\scatter ax "1,2 3,4"
        \\errbar ax "1,0.5..1.5 2,2,1.5..2.5"
        \\errbar ax "1,2..1"
        \\band ax
        \\band ax y=1..2
        \\hl b.B2 h.B1
        \\del ax
        \\hl b
    ,
        \\{"op":"axes","id":"ax","line":1,"par":false,"dur":1,"at":[0,0,0],"x":[0,4],"y":[0,5]}
        \\{"op":"bars","id":"b","line":2,"par":false,"dur":0.8,"axes":"ax","data":"3 4,2/1","labels":"a,b","bars":[[1,[3]],[4,[2,1]]]}
        \\{"op":"diag","level":"error","line":3,"msg":"bars: 1 labels for 2 bars"}
        \\{"op":"diag","level":"warning","line":4,"msg":"hist: 1 of 4 values fall outside the range 0..4"}
        \\{"op":"hist","id":"h","line":4,"par":false,"dur":0.8,"axes":"ax","data":"1 1 2 9","bins":2,"range":[0,4],"bars":[[1,[2]],[3,[1]]],"bw":2}
        \\{"op":"scatter","id":"_1","line":5,"par":false,"dur":0.6,"axes":"ax","data":"1,2 3,4","pts":[[1,2,0],[3,4,0]]}
        \\{"op":"errbar","id":"_2","line":6,"par":false,"dur":0.6,"axes":"ax","data":"1,0.5..1.5 2,2,1.5..2.5","bars":[[1,null,0.5,1.5],[2,2,1.5,2.5]]}
        \\{"op":"diag","level":"error","line":7,"msg":"errbar: interval '2..1' must go from low to high"}
        \\{"op":"diag","level":"error","line":8,"msg":"band: give x=lo..hi (a vertical strip), y=lo..hi (a horizontal one) or both"}
        \\{"op":"band","id":"_3","line":9,"par":false,"dur":0.5,"axes":"ax","y":[1,2]}
        \\{"op":"hl","line":10,"par":false,"dur":0.8,"ids":["b.B2","h.B1"]}
        \\{"op":"del","line":11,"par":false,"dur":0.3,"ids":["ax"]}
        \\{"op":"diag","level":"error","line":12,"msg":"hl: unknown name 'b'"}
        \\
    );
}

test "errbar: a value outside its interval; move on=AX; hl on a table row; unknown data vars" {
    const got = try runLines(
        \\ax: axes 0,0 x=0..4 y=0..5
        \\errbar ax "1,1,0.5..1.5"
        \\errbar ax "1.5,1,0.2..0.4 2,0.3,0.2..0.4" horiz=true
        \\p: pt 1,1 on=ax
        \\move p 3,4 on=ax
        \\t: table 0,-3 "a|b" "1|2" "3|4"
        \\hl t.R2
        \\hl t.R9
    , .vcl);
    defer testing.allocator.free(got);
    errdefer std.debug.print("{s}", .{got});
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    try testing.expect(!has(got, "\"line\":2,\"msg\""));
    try testing.expect(has(got, "\"line\":3,\"msg\":\"errbar: the value 1 in '1.5,1,0.2..0.4' lies outside its interval 0.2..0.4; the order is row,value,lo..hi\""));
    try testing.expect(has(got, "{\"op\":\"move\",\"line\":5,\"par\":false,\"dur\":0.6,\"target\":\"p\",\"to\":[3,4,0],\"on\":\"ax\"}"));
    try testing.expect(has(got, "{\"op\":\"hl\",\"line\":7,\"par\":false,\"dur\":0.8,\"ids\":[\"t.R2\"]}"));
    try testing.expect(has(got, "\"line\":8,\"msg\":\"hl: 't' has no pin 'R9'"));
}

test "axis labels that run off the board, or into other charts" {
    const got = try runLines(
        \\ax: axes 3,0 xlabel="training samples per second"
        \\clear
        \\ay: axes -3,0 size=8,9 ylabel="energy"
        \\clear
        \\ok: axes 0,0 xlabel="t" ylabel="v"
        \\n: text 5,0 "note"
        \\clear
        \\board 20,11
        \\l: axes -4,0 size=7,5 x=0..2 y=0..1 xlabel="lean, four settings"
        \\r: axes 5.7,0 size=7,5 x=0..2 y=0..1
    , .vcl);
    defer testing.allocator.free(got);
    errdefer std.debug.print("{s}", .{got});
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    try testing.expect(has(got, "\"line\":1,\"msg\":\"axes: the xlabel \\\"training samples per second\\\" runs off the right of the board"));
    try testing.expect(has(got, "\"line\":3,\"msg\":\"axes: the ylabel \\\"energy\\\" runs off the board"));
    try testing.expect(!has(got, "\"line\":5,\"msg\""));
    try testing.expect(has(got, "\"line\":6,\"msg\":\"text: [x 4.5..5.5, y -0.4..0.4] overlaps 'ok' (axes)"));
    try testing.expect(!has(got, "\"line\":9,\"msg\""));
    try testing.expect(has(got, "\"line\":10,\"msg\":\"axes: these axes land on the xlabel of 'l'"));
}

test "log axes and listed ticks" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var st = Stream.init(.vcl);
    defer st.deinit(testing.allocator);
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.feed(&scene,
        \\ax: axes 0,0 x=0.01..100 y=0.1..10 xlog=true ylog=true xticks="0.5,1,2,1000"
        \\plot ax "sqrt(x)"
        \\b: axes 0,0 x=0..1 ylog=true
        \\contour ax "x*y"
        \\c: axes 0,0 yticks="1,a"
        \\
    , &aw.writer);
    const out = aw.written();
    try testing.expect(std.mem.indexOf(u8, out, "\"xlog\":true,\"ylog\":true,\"xticks\":[0.5,1,2,1000]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "1 of the xticks fall outside x=0.01..100") != null);
    try testing.expect(std.mem.indexOf(u8, out, "ylog=true needs a positive y range") != null);
    try testing.expect(std.mem.indexOf(u8, out, "contour: log axes aren't supported") != null);
    try testing.expect(std.mem.indexOf(u8, out, "'yticks' takes true/false or a list of numbers") != null);
    // Sampled evenly in log x: the first steps are tiny (0.01 → 0.010155), and y is kept to 0.1..10.
    var lines = std.mem.splitScalar(u8, out, '\n');
    const plot = while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, "{\"op\":\"plot\"")) break l;
    } else return error.TestExpectedEqual;
    try testing.expect(std.mem.indexOf(u8, plot, "\"polys\":[[[0.01,0.1,0],[0.010155,0.10077,0]") != null);
}

test "contour and step plots are sampled" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var st = Stream.init(.vcl);
    defer st.deinit(testing.allocator);
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try st.feed(&scene,
        \\ax: axes 0,0 x=-2..2 y=-2..2
        \\contour ax "x^2+y^2" levels=1 res=8
        \\plot ax "floor(x)" step=true x=-1..1
        \\contour ax "1"
        \\
    , &aw.writer);
    var lines = std.mem.splitScalar(u8, aw.written(), '\n');
    _ = lines.next();
    // One level halfway (z=4): a single closed loop (first point repeated at the end).
    const c = lines.next().?;
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, c, .{});
    defer parsed.deinit();
    const levels = parsed.value.object.get("contours").?.array.items;
    try testing.expectEqual(@as(usize, 1), levels.len);
    try testing.expectEqual(@as(i64, 4), levels[0].object.get("z").?.integer);
    const polys = levels[0].object.get("polys").?.array.items;
    try testing.expectEqual(@as(usize, 1), polys.len);
    const pts = polys[0].array.items;
    try testing.expect(pts.len > 8);
    const num = struct {
        fn of(v: std.json.Value) f64 {
            return switch (v) {
                .integer => |i| @floatFromInt(i),
                .float => |f| f,
                else => std.math.nan(f64),
            };
        }
    }.of;
    for (0..2) |k| try testing.expectEqual(num(pts[0].array.items[k]), num(pts[pts.len - 1].array.items[k]));
    // floor(x) on -1..1: flat at -1, a riser at 0, flat at 0, the jump to 1 at the end (corners only).
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"polys\":[[[-1,-1,0],[0,-1,0],[0,0,0],[1,0,0],[1,1,0]]]") != null);
    try testing.expectEqualStrings(
        \\{"op":"diag","level":"error","line":4,"msg":"contour: \"1\" is constant or undefined over this range: no levels to draw"}
    , lines.next().?);
}

test "questions: match, order, fill are shaped for the clients" {
    const got = try runLines(
        \\q1: match "Match them." "derivative|rate of change" "integral | area under" extra="slope|chord"
        \\q2: order "In order." "Compute the gradient" "Step against it" "Repeat"
        \\q3: fill "Complete it." "V = [I|P|Q] × [R|C], so [x] stays."
        \\match "M" "a|b" "c"
        \\match "M" "a|b" "c|b"
        \\order "O" "a" "b" "a"
        \\fill "F" "no blanks here"
        \\fill "F" "[a|a]"
        \\t: text 0,0 "Compute the gradient, then step against it, and repeat."
        \\order "Steps?" "compute the gradient" "step against it" "repeat"
        \\order "Steps?" "compute the gradient" "step against it" "repeat" hide=t
        \\u: text 0,-2 "Ohm: V = I R"
        \\fill "Ohm?" "V = [I|P] R"
        \\v: table 4,2 "term|meaning" "mass|kilograms" "time|seconds"
        \\match "Units?" "mass|kilograms" "time|seconds" "length|metres"
        \\fill "Long?" "It is [the steepest direction of increase of the function|up|down]."
    , .vcl);
    defer testing.allocator.free(got);
    const has = struct {
        fn in(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.in;
    errdefer std.debug.print("{s}", .{got});
    try testing.expect(has(got, "{\"op\":\"match\",\"id\":\"q1\",\"line\":1,\"par\":false,\"dur\":0,\"q\":\"Match them.\",\"pairs\":[[\"derivative\",\"rate of change\"],[\"integral\",\"area under\"]],\"extra\":[\"slope\",\"chord\"]}"));
    try testing.expect(has(got, "{\"op\":\"order\",\"id\":\"q2\",\"line\":2,\"par\":false,\"dur\":0,\"q\":\"In order.\",\"items\":[\"Compute the gradient\",\"Step against it\",\"Repeat\"]}"));
    try testing.expect(has(got, "\"op\":\"fill\",\"id\":\"q3\""));
    try testing.expect(has(got, "\"parts\":[\"V = \",\" × \",\", so [x] stays.\"],\"blanks\":[[\"I\",\"P\",\"Q\"],[\"R\",\"C\"]]"));
    try testing.expect(has(got, "\"line\":4,\"msg\":\"match: \\\"c\\\" needs a | between the two sides"));
    try testing.expect(has(got, "\"line\":5,\"msg\":\"match: \\\"b\\\" is on the right twice"));
    try testing.expect(has(got, "\"line\":6,\"msg\":\"order: \\\"a\\\" is listed twice"));
    try testing.expect(has(got, "\"line\":7,\"msg\":\"fill: no blanks"));
    try testing.expect(has(got, "\"line\":8,\"msg\":\"fill: blank 1 lists \\\"a\\\" twice"));
    try testing.expect(has(got, "\"line\":10,\"msg\":\"order: its steps are on the board in order (in t)"));
    try testing.expect(!has(got, "\"line\":11,\"msg\":\"order: its steps"));
    try testing.expect(has(got, "\"line\":13,\"msg\":\"fill: its answer is on the board"));
    try testing.expect(has(got, "\"line\":15,\"msg\":\"match: 2 of its 3 pairs are on the board together (in v)"));
    try testing.expect(has(got, "\"line\":16,\"msg\":\"fill: in blank 1 the right option is much the longest"));
}

test "questions: quiz, pick, estimate, recall; answers are checked" {
    try expectOut(
        \\n: nn 0,0 "3,2" edges=none
        \\q1: quiz "Slope?" "Area" "Slope" answer=2 explain="Rate."
        \\quiz "Primes" answer=1,3 <<END
        \\2
        \\4
        \\5
        \\END
        \\pick "Output layer?" n.L0 n.L1 answer=2
        \\estimate "Neurons?" 0..20 answer=5 tol=1 unit="n"
        \\recall "Overfitting?" "Fitting noise."
        \\quiz "Q" "A" "B" answer=3
        \\quiz "Q" "A" "B"
        \\estimate "Q" 0..1 answer=2
        \\hl q1
    ,
        \\{"op":"nn","id":"n","line":1,"par":false,"dur":1.2,"at":[0,0,0],"layers":"3,2","edges":"none","sizes":[3,2],"shown":[[1,2,3],[1,2]]}
        \\{"op":"quiz","id":"q1","line":2,"par":false,"dur":0,"q":"Slope?","options":["Area","Slope"],"answer":[2],"explain":"Rate."}
        \\{"op":"quiz","line":3,"par":false,"dur":0,"q":"Primes","options":["2","4","5"],"answer":[1,3]}
        \\{"op":"pick","line":8,"par":false,"dur":0,"q":"Output layer?","ids":["n.L0","n.L1"],"answer":[2]}
        \\{"op":"estimate","line":9,"par":false,"dur":0,"q":"Neurons?","range":[0,20],"answer":5,"tol":1,"unit":"n"}
        \\{"op":"recall","line":10,"par":false,"dur":0,"q":"Overfitting?","answer":"Fitting noise."}
        \\{"op":"diag","level":"error","line":11,"msg":"quiz: answer 3 isn't one of the choices (1..2)"}
        \\{"op":"diag","level":"error","line":12,"msg":"quiz: needs answer=N, the number of the right choice (1 is the first; answer=1,3 if several are right)"}
        \\{"op":"diag","level":"error","line":13,"msg":"estimate: answer 2 is outside the slider's range 0..1"}
        \\{"op":"diag","level":"error","line":14,"msg":"hl: unknown name 'q1'"}
        \\
    );
}

test "pick takes any pin: table rows, code lines, scatter points, part pins" {
    try expectOut(
        \\t: table 0,0 "a|b" "1|2" "3|4"
        \\R1: part 4,0 resistor
        \\pick "Which row?" t.R1 t.R2 R1.a answer=2
        \\pick "Q" t.R9 t.R1 answer=1
        \\pick "Q" R1.q t.R1 answer=1
        \\pick "Q" t.R1 nope.a answer=1
    ,
        \\{"op":"table","id":"t","line":1,"par":false,"dur":0.6,"at":[0,0,0],"rows":["a|b","1|2","3|4"]}
        \\{"op":"part","id":"R1","line":2,"par":false,"dur":0.5,"at":[4,0,0],"kind":"resistor"}
        \\{"op":"pick","line":3,"par":false,"dur":0,"q":"Which row?","ids":["t.R1","t.R2","R1.a"],"answer":[2]}
        \\{"op":"diag","level":"error","line":4,"msg":"pick: 't' has no pin 'R9'"}
        \\{"op":"diag","level":"error","line":5,"msg":"pick: 'R1' has no pin 'q'"}
        \\{"op":"diag","level":"error","line":6,"msg":"pick: unknown name 'nope'"}
        \\
    );
}
