#!/usr/bin/env python3
"""Judge a truth capture offline: the invariants are data (parts.json "rules"), the game only emits truth.
usage: check.py <truth dir> [--rules extra_rules.json]   -> one line per rule, exit 0 = all pass

Rule kinds (a, b = part names of the entity whose parts.json holds the rule):
  never_inside       geo: deepest a-vertex inside b (cm, winding number >= 0.5) <= max_cm on every frame
  never_below_floor  geo: lowest a-vertex below the entity's feet plane (cm) <= max_cm on every frame it stands
                     on the floor (frames with on_floor false are skipped: a jump tucks the feet under the origin)
  never_hidden_by    pixels: a's pixels hidden behind b (occ) <= max_px on every frame
  min_visible        pixels: a's visible fraction >= min on at least one frame ("frames": "all" = on every frame)
Always checked: every frame labelled (no unknown_px, pixel stats present), no unlabelled triangles, and for an
entity with a material mask at least 98% of its pixels carry a material id on every frame.
Stdlib only."""
import json, sys


def main():
    d = sys.argv[1]
    meta = json.load(open(f"{d}/meta.json"))
    frames = [json.loads(l) for l in open(f"{d}/truth.jsonl")]
    extra = json.load(open(sys.argv[3])) if len(sys.argv) > 3 and sys.argv[2] == "--rules" else {}
    bad = 0

    def say(ok, name, detail):
        nonlocal bad
        bad += 0 if ok else 1
        print(f"TRUTH {'PASS' if ok else 'FAIL'} {name} {detail}")

    n = len(frames)
    px = [f for f in frames if "unknown_px" in f]
    unk = sum(f["unknown_px"] for f in px)
    if meta["pixels"]:
        say(len(px) == n and unk == 0, "labels", f"{len(px)}/{n} frames with exact per-part labels, {unk} px with no known id")
    for e in meta["entities"]:
        say(e["unlabelled_tris"] == 0, f"{e['name']}.coverage", f"{e['unlabelled_tris']} of {e['tris']} triangles match no part")
        if e.get("materials") and meta["pixels"]:   # material ids: at least 98% of the entity's pixels on every frame
            low, at = 1.0, "-"
            for f in frames:
                ent = next((x for x in f["entities"] if x["id"] == e["id"]), None)
                got = sum(m.get("px", 0) for m in ent.get("materials", [])) if ent else 0
                if ent and got + ent.get("material_unknown_px", 0) > 0 and got / (got + ent["material_unknown_px"]) < low:
                    low, at = got / (got + ent["material_unknown_px"]), f"frame {f['frame']} {f['tag']}"
            say(low >= 0.98, f"{e['name']}.materials", f"{low:.4f} of its pixels carry a material id (>= 0.98), worst at {at}")
        ids = {p["name"]: p["id"] for p in e["parts"]}
        for r in e["rules"] + extra.get(e["name"], []):
            kind, name = r["kind"], f"{e['name']}.{r['name']}"
            worst, where, seen = None, "", 0
            for f in frames:
                ent = next((x for x in f["entities"] if x["id"] == e["id"]), None)
                geo = f.get("geo", {}).get(e["name"])
                parts = {p["name"]: p for p in ent["parts"]} if ent else {}
                v = None
                if kind == "never_inside" and geo:
                    v = geo["inside_cm"].get(r["name"])
                elif kind == "never_below_floor" and geo and ent and ent.get("on_floor", True):
                    v = max([-geo["low_cm"][a] for a in r["a"] if a in geo["low_cm"]], default=None)
                elif kind == "never_hidden_by" and ent:
                    keys = [f"{e['id']}.{ids[b]}" for b in r["b"] if b in ids]
                    v = sum(parts[a].get("occ", {}).get(k, 0) for a in r["a"] if a in parts for k in keys)
                elif kind == "min_visible" and ent:
                    vs = [parts[a]["vis"] for a in r["a"] if a in parts and "vis" in parts[a]]
                    v = -min(vs) if vs else None      # negated: "worst" is always the largest
                if v is None:
                    continue
                seen += 1
                if kind == "min_visible" and r.get("frames") != "all":
                    if worst is None or v < worst:   # best frame counts
                        worst, where = v, f"frame {f['frame']} {f['tag']}"
                elif worst is None or v > worst:
                    worst, where = v, f"frame {f['frame']} {f['tag']}"
            if worst is None:
                say(False, name, f"{kind}: no frame carries the data it needs")
            elif kind == "min_visible":
                say(-worst >= r["min"], name, f"visible {-worst:.3f} (>= {r['min']}) at {where}, {seen} frames")
            elif kind == "never_hidden_by":
                say(worst <= r.get("max_px", 0), name, f"{worst} px hidden (<= {r.get('max_px', 0)}) worst at {where}, {seen} frames")
            else:
                say(worst <= r["max_cm"], name, f"{max(0.0, worst):.2f} cm (<= {r['max_cm']}) worst at {where}, {seen} frames")
    print(f"TRUTH RESULT {'PASS' if bad == 0 else 'FAIL'} {n} frames, {len(meta['entities'])} entities")
    sys.exit(0 if bad == 0 else 1)


main()
