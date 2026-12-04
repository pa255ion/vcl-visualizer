// `sketch`: inline SVG drawn like a pen (docs/SPEC.md §4.7), a port of
// viewer/js/sketch.js. Every outline is traced in document order at an even
// pace, and each fill fades in once its outline is done. An element with id=
// (and everything inside it) is a part (an element inside several is in each),
// with pins at its centre (f.eye) and at its first and last points (f.eye_start,
// f.eye_end): `hl f.petal`, `pick … f.stem f.leaf`, `arrow n.left f.stem`.
// `on=f` places things in its SVG coordinates (pt 120,80 on=f); stroke-dasharray draws dashed.
// Near-black strokes and fills become the chalk colour (the board is dark); a
// shape with neither stroke nor fill is drawn as a chalk outline. color= draws it
// all in one colour (a variant of a kept drawing).
using System;
using System.Collections.Generic;
using System.Linq;
using UnityEngine;

namespace Vcl
{
    public partial class Runtime
    {
        class SketchItem
        {
            public float Start, End;
            public List<List<Vector3>> Polys;
            public Stroke Stroke;
            public Tint Fill;
            public float FillBase = 1;
        }

        static Color? Chalk(Color? c)
        {
            if (!c.HasValue) return null;
            var l = c.Value.linear; // three.js compares in linear sRGB
            return 0.2126f * l.r + 0.7152f * l.g + 0.0722f * l.b < 0.12f ? Draw.FG : c;
        }

        void BuildSketch(Entity e, Cmd c)
        {
            float width = c.Flt("size", 4);
            e.Obj.localPosition = e.ToParent(c["at"]);
            List<Svg.Piece> pieces;
            float height;
            Func<Vector2, Vector3> svgMap;
            try { pieces = Svg.Pieces(c.Str("src") ?? "", width, out height, out svgMap); }
            catch (Exception ex) { Log("warning", $"line {c.Line}: sketch: {ex.Message}"); return; }

            var items = new List<SketchItem>();
            float total = 0;
            e.Parts = new Dictionary<string, Part>();
            e.Pins = new Dictionary<string, (Vector3, Vector3)>();
            var boxes = new Dictionary<string, Bounds>();
            var order = new List<string>();
            var ends = new Dictionary<string, (Vector3 first, Vector3 last)>(); // id → its first and last drawn points
            // Transparent renderers in one sortingOrder draw far to near, measured to their bounds'
            // centre: give every shape the same centre, a little nearer for each later shape,
            // so they stack in document order as in SVG.
            Bounds SortBounds(float z) => new Bounds(new Vector3(0, 0, z), new Vector3(width, height, 0.01f));

            for (int k = 0; k < pieces.Count; k++)
            {
                var pc = pieces[k];
                Color? fill = pc.FillSet ? Chalk(pc.Fill) : null;
                Color? stroke = pc.StrokeSet ? Chalk(pc.Stroke) : null;
                if (!pc.FillSet && !pc.StrokeSet) stroke = Draw.FG; // unstyled: a chalk outline, as on a board
                // color=: the whole drawing in that colour (its fills keep their own opacity).
                if (c.Has("color")) { var one = Draw.Hex(c.Str("color")); if (fill != null) fill = one; if (stroke != null) stroke = one; }
                var polys = pc.Subpaths.Select(sp =>
                {
                    var pl = new List<Vector3>(sp.pts);
                    if (sp.closed && pl.Count > 2 && (pl[0] - pl[pl.Count - 1]).sqrMagnitude > 1e-12f) pl.Add(pl[0]);
                    return pl;
                }).Where(pl => pl.Count > 1).ToList();
                float length = polys.Sum(Draw.Length);
                var item = new SketchItem { Start = total, End = total + length, Polys = polys };
                total += length;
                float z = -0.002f * k; // later shapes nearer (Unity's z points away from the learner)
                var tints = new List<Tint>();
                var objs = new List<Transform>();
                var pts = polys.SelectMany(pl => pl).ToList();

                if (fill.HasValue)
                {
                    var parts = pc.Subpaths.Where(sp => sp.pts.Count >= 3).Select(sp => Draw.Fill(sp.pts)).Where(m => m.vertexCount > 0).ToList();
                    if (parts.Count > 0)
                    {
                        var mesh = new Mesh { name = "sketch fill" };
                        mesh.CombineMeshes(parts.Select(m => new CombineInstance { mesh = m, transform = Matrix4x4.identity }).ToArray(), true, true);
                        foreach (var m in parts) Draw.Kill(m);
                        mesh.RecalculateBounds();
                        var mat = Draw.Unlit(fill.Value, 3001);
                        var r = Draw.MeshObject(e.Body, "fill", mesh, mat, 1);
                        r.transform.localPosition = new Vector3(0, 0, z);
                        r.localBounds = SortBounds(0);
                        float op = pc.FillAlpha;
                        item.Fill = e.TrackT(mat, "solid", op);
                        item.FillBase = op;
                        tints.Add(item.Fill);
                        objs.Add(r.transform);
                        if (pts.Count == 0) { pts.Add(mesh.bounds.min); pts.Add(mesh.bounds.max); }
                    }
                }
                if (stroke.HasValue && polys.Count > 0)
                {
                    float w = Mathf.Clamp(pc.StrokeWidth, 0.035f, 0.3f);
                    var st = new Stroke(e.Body, stroke.Value, w, pc.Dash, false, pc.Dash ? null : c.Str("pen")); // pen=: every undashed stroke thins at its ends
                    st.Obj.transform.localPosition = new Vector3(0, 0, z - 0.001f);
                    e.Strokes.Add(st);
                    tints.Add(e.TrackT(st.Material, "stroke", pc.StrokeAlpha));
                    item.Stroke = st;
                    objs.Add(st.Obj.transform);
                }
                foreach (var id in pc.Ids)
                {
                    if (!e.Parts.TryGetValue(id, out var part)) { e.Parts[id] = part = new Part(); order.Add(id); }
                    part.Tints.AddRange(tints);
                    part.Objs.AddRange(objs);
                    if (pts.Count > 0) ends[id] = (ends.TryGetValue(id, out var en) ? en.first : pts[0], pts[pts.Count - 1]);
                    foreach (var p in pts)
                    {
                        if (boxes.TryGetValue(id, out var b)) { b.Encapsulate(p); boxes[id] = b; }
                        else boxes[id] = new Bounds(p, Vector3.zero);
                    }
                }
                items.Add(item);
            }
            foreach (var id in order)
                if (boxes.TryGetValue(id, out var b)) e.Pins[id] = (new Vector3(b.center.x, b.center.y, 0), Vector3.up);
            foreach (var id in order)
                if (ends.TryGetValue(id, out var en))
                {
                    e.Pins[id + "_start"] = (en.first, Vector3.up);
                    e.Pins[id + "_end"] = (en.last, Vector3.up);
                }
            // Things placed on it (on=f) use its SVG coordinates, slightly in front (Unity's z points away).
            var o0 = svgMap(Vector2.zero);
            float unit = Mathf.Max(1e-6f, svgMap(Vector2.right).x - o0.x), vbW = width / unit, vbH = height / unit;
            double vx = -o0.x / unit - vbW / 2, vy = o0.y / unit - vbH / 2; // the viewBox's corner
            e.AxesSelf = new AxesInfo
            {
                Is3 = false, X = new[] { vx, vx + vbW }, Y = new[] { vy, vy + vbH },
                Map = v => { var q = svgMap(new Vector2(v.x, v.y)); q.z = -0.03f - v.z; return q; },
            };

            // The pen covers all outlines by 85% of the time; fills follow their outline.
            float ramp = Mathf.Max(total * 0.15f, 1e-6f);
            float last = -1;
            e.Render = p =>
            {
                if (p == last) return;
                last = p;
                float d = p * (total + ramp);
                foreach (var it in items)
                {
                    if (it.Stroke != null)
                    {
                        float len = it.End - it.Start, local = d - it.Start;
                        it.Stroke.Set(local >= len ? it.Polys : local <= 0 ? new List<List<Vector3>>() : Draw.Partial(it.Polys, local / len));
                        foreach (var r in it.Stroke.Obj.GetComponentsInChildren<Renderer>(true))
                            r.localBounds = SortBounds(0);
                    }
                    if (it.Fill != null) it.Fill.BaseAlpha = it.FillBase * Mathf.Clamp01((d - it.End) / ramp);
                }
                e.ApplyOpacity();
            };
            e.Render(0);
            LabelFor(e, c, new Vector3(0, -height / 2 - 0.3f, 0));
        }
    }
}
