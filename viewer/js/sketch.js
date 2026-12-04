// `sketch`: inline SVG drawn like a pen (docs/SPEC.md §4.7). Every outline is
// traced in document order at an even pace, and each fill fades in once its
// outline is done. An element with id= (and everything inside it) is a part
// (an element inside several is in each), with pins at its centre (f.eye) and at
// its first and last points (f.eye_start, f.eye_end); `on=f` places things in its
// SVG coordinates (pt 120,80 on=f). stroke-dasharray draws dashed:
// `hl f.petal`, `pick … f.stem f.leaf`, and a pin at its centre (`arrow n.left f.stem`).
// Near-black strokes and fills become the board's chalk colour (the board is dark);
// a shape with neither stroke nor fill is drawn as a chalk outline. color= draws
// it all in one colour (a variant of a kept drawing: use house 3,0 color=orange).
import * as THREE from 'three';
import { SVGLoader } from 'three/addons/loaders/SVGLoader.js';
import * as D from './draw.js';

const V3 = (x, y, z = 0) => new THREE.Vector3(x, y, z);

/** Does the element (or an ancestor up to <svg>) set this presentation property? */
function sets(node, prop) {
  for (let n = node; n && n.nodeName !== 'svg'; n = n.parentNode) {
    if (n.getAttribute?.(prop) != null) return true;
    if (new RegExp(`(^|;)\\s*${prop}\\s*:`).test(n.getAttribute?.('style') ?? '')) return true;
  }
  return false;
}

/** Every id on the element and its ancestors (below <svg>): the parts it belongs to. */
function partsOf(node) {
  const ids = [];
  for (let n = node; n && n.nodeName !== 'svg'; n = n.parentNode) {
    const id = n.getAttribute?.('id');
    if (id) ids.push(id);
  }
  return ids;
}

function chalk(color, FG) {
  if (!color || color === 'none') return null;
  const c = new THREE.Color();
  try { c.setStyle(color); } catch { return FG; }
  const lum = 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b;
  return lum < 0.12 ? FG : `#${c.getHexString()}`;
}

/** Points along a polyline up to length `d` (all of it if d >= its length). */
function partial(pl, lens, d) {
  if (d <= 0) return null;
  const out = [pl[0]];
  for (let i = 0; i + 1 < pl.length; i++) {
    const L = lens[i];
    if (d >= L) { out.push(pl[i + 1]); d -= L; continue; }
    out.push(pl[i].clone().lerp(pl[i + 1], d / L));
    break;
  }
  return out.length > 1 ? out : null;
}

export function addSketch(BUILD, { FG, labelFor }) {
  BUILD.sketch = function (e, c) {
    const width = c.size ?? 4;
    e.obj.position.copy(e.toParent(c.at));
    let data;
    try { data = new SVGLoader().parse(c.src); } catch (err) { e.rt.log('warning', `line ${c.line}: sketch: ${err.message}`); return; }
    const svg = new DOMParser().parseFromString(c.src, 'image/svg+xml').documentElement;
    let vb = (svg.getAttribute('viewBox') || '').split(/[\s,]+/).map(Number);
    if (vb.length !== 4 || vb.some((v) => !Number.isFinite(v))) {
      const w = parseFloat(svg.getAttribute('width')) || 100, h = parseFloat(svg.getAttribute('height')) || w;
      vb = [0, 0, w, h];
    }
    const s = width / vb[2], height = vb[3] * s;
    // SVG space (y down) → the sketch's own space (y up, centred).
    const M = new THREE.Matrix4().makeScale(s, -s, 1).multiply(new THREE.Matrix4().makeTranslation(-(vb[0] + vb[2] / 2), -(vb[1] + vb[3] / 2), 0));
    const map = (p) => V3(p.x, p.y, 0).applyMatrix4(M);

    const items = [];
    let total = 0;
    e.parts = {};
    e.pins = {};
    const partBoxes = new Map();
    const partEnds = new Map(); // id → [first point, last point]
    const addToPart = (id, mats, objs, pts) => {
      if (!id) return;
      const part = (e.parts[id] ??= { mats: [], objs: [] });
      part.mats.push(...mats);
      part.objs.push(...objs);
      const box = partBoxes.get(id) ?? new THREE.Box3();
      for (const p of pts) box.expandByPoint(p);
      partBoxes.set(id, box);
      if (pts.length) { const ends = partEnds.get(id); partEnds.set(id, [ends?.[0] ?? pts[0], pts[pts.length - 1]]); }
    };

    data.paths.forEach((path, k) => {
      const node = path.userData?.node, style = path.userData?.style ?? {};
      const fillSet = node && sets(node, 'fill'), strokeSet = node && sets(node, 'stroke');
      let fill = fillSet ? chalk(style.fill, FG) : null;
      let stroke = strokeSet ? chalk(style.stroke, FG) : null;
      if (!fillSet && !strokeSet) stroke = FG; // unstyled: a chalk outline, as on a board
      // color=: the whole drawing in that colour (its fills keep their own opacity).
      if (c.color) { if (fill) fill = c.color; if (stroke) stroke = c.color; }
      const polys = path.subPaths.map((sp) => {
        const pts = sp.getPoints(24).map(map);
        if (sp.autoClose && pts.length > 2 && !pts[0].equals(pts[pts.length - 1])) pts.push(pts[0].clone());
        return pts;
      }).filter((pl) => pl.length > 1);
      const lens = polys.map((pl) => pl.slice(1).map((p, i) => p.distanceTo(pl[i])));
      const length = lens.flat().reduce((a, b) => a + b, 0);
      const item = { start: total, end: total + length, polys, lens, stroke: null, fill: null, fillBase: 1 };
      total += length;
      const z = 0.001 * k; // later shapes on top, as in SVG
      const mats = [], objs = [], pts = polys.flat();
      if (fill) {
        const op = (style.fillOpacity ?? 1) * (style.opacity ?? 1);
        const geo = new THREE.BufferGeometry();
        const shapes = SVGLoader.createShapes(path);
        const merged = shapes.map((sh) => new THREE.ShapeGeometry(sh, 24));
        for (const g of merged) g.applyMatrix4(M).translate(0, 0, z);
        const mesh = new THREE.Mesh(merged.length === 1 ? merged[0] : mergeGeometries(merged, geo), null);
        mesh.material = e.track(new THREE.MeshBasicMaterial({ color: fill, opacity: op, depthWrite: false, side: THREE.DoubleSide }), 'solid');
        mesh.renderOrder = 1;
        e.own({ dispose: () => mesh.geometry.dispose() });
        e.body.add(mesh);
        item.fill = mesh.material;
        item.fillBase = op;
        mats.push(mesh.material);
        objs.push(mesh);
        if (!pts.length) { const b = new THREE.Box3().setFromObject(mesh); pts.push(b.min, b.max); }
      }
      if (stroke) {
        const w = Math.min(0.3, Math.max(0.035, (style.strokeWidth ?? 1) * s));
        const da = node && (node.getAttribute('stroke-dasharray') ?? /stroke-dasharray\s*:\s*([^;]+)/.exec(node.getAttribute('style') ?? '')?.[1]);
        // pen=taper|brush on the sketch: every stroke thins at its ends (dashes stay even).
        const dashed = !!da && da.trim() !== 'none';
        const st = e.own(new D.Stroke({ color: stroke, width: w, dash: dashed, pen: dashed ? 'even' : c.pen }));
        st.material.opacity = (style.strokeOpacity ?? 1) * (style.opacity ?? 1);
        e.track(st.material, 'stroke');
        st.obj.position.z = z + 0.0005;
        st.obj.renderOrder = 2;
        e.body.add(st.obj);
        item.stroke = st;
        mats.push(st.material);
        objs.push(st.obj);
      }
      for (const id of partsOf(node)) addToPart(id, mats, objs, pts);
      items.push(item);
    });
    for (const [id, box] of partBoxes) if (!box.isEmpty()) e.pins[id] = { at: box.getCenter(V3(0, 0)), dir: V3(0, 1) };
    for (const [id, [a, b]] of partEnds) {
      e.pins[`${id}_start`] = { at: a.clone(), dir: V3(0, 1) };
      e.pins[`${id}_end`] = { at: b.clone(), dir: V3(0, 1) };
    }
    // Things placed on it (on=f) use its SVG coordinates.
    e.axes = { is3: false, x: [vb[0], vb[0] + vb[2]], y: [vb[1], vb[1] + vb[3]], map: (v) => V3(v.x, v.y, 0).applyMatrix4(M).setZ(0.03 + (v.z ?? 0)), plots: 0 };

    // Drawing: the pen covers all outlines by 85% of the time; fills follow their outline.
    const ramp = Math.max(total * 0.15, 1e-6);
    let last = -1;
    e.render = (p) => {
      if (p === last) return;
      last = p;
      const d = p * (total + ramp);
      for (const it of items) {
        if (it.stroke) {
          const local = d - it.start;
          it.stroke.set(local >= it.end - it.start ? it.polys : it.polys.map((pl, i) => {
            let before = 0;
            for (let j = 0; j < i; j++) before += it.lens[j].reduce((a, b) => a + b, 0);
            return partial(pl, it.lens[i], local - before);
          }).filter(Boolean));
        }
        if (it.fill) {
          it.fill.userData.base = it.fillBase * Math.min(1, Math.max(0, (d - it.end) / ramp));
        }
      }
      e.applyOpacity();
    };
    e.render(0);
    labelFor(e, c, V3(0, -height / 2 - 0.3));
  };
}

/** Several geometries as one (positions only; shapes have no other attributes we need). */
function mergeGeometries(geos, into) {
  const pos = [];
  const idx = [];
  let base = 0;
  for (const g of geos) {
    const p = g.getAttribute('position');
    for (let i = 0; i < p.count; i++) pos.push(p.getX(i), p.getY(i), p.getZ(i));
    const ix = g.getIndex();
    if (ix) for (let i = 0; i < ix.count; i++) idx.push(ix.getX(i) + base);
    else for (let i = 0; i < p.count; i++) idx.push(i + base);
    base += p.count;
    g.dispose();
  }
  into.setAttribute('position', new THREE.Float32BufferAttribute(pos, 3));
  into.setIndex(idx);
  return into;
}
