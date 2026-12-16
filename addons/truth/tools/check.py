#!/usr/bin/env python3
"""Judge a truth capture offline: the invariants are data (parts.json "rules"), the game only emits truth.
usage: check.py <truth dir> [--rules extra_rules.json]   -> one line per rule, exit 0 = all pass

Rule kinds (a, b = part names of the entity whose parts.json holds the rule):
  never_inside       geo: deepest a-vertex inside b (cm, winding number >= 0.5) <= max_cm on every frame
  never_below_floor  geo: lowest a-vertex below the entity's feet plane (cm) <= max_cm on every frame it stands
                     on the floor (frames with on_floor false are skipped: a jump tucks the feet under the origin)
  max_pop            geo: no a-vertex is farther than max_cm from where constant velocity would have put it
                     (pop_cm: a teleport, a snapped pose, a clip that starts without a blend); needs --truth-every=1
  max_step           geo: no a-vertex moves more than max_cm between two frames, in the entity's own frame (step_cm)
  never_hidden_by    pixels: a's pixels hidden behind b (occ) <= max_px on every frame
  min_visible        pixels: a's visible fraction >= min on at least one frame ("frames": "all" = on every frame)
"*" in a = every part (geo kinds); "a_not" / "b_not" (never_inside) leave parts out. A geo line names the worst part.
never_below_floor, max_pop and max_step also work on a --headless capture; never_inside needs a RenderingDevice.
never_inside takes "b_entity": <entity name> to measure against another entity's parts (a rider in its mount; "*" =
every part; "reach_cm" = how far from b's vertices to look, which is also the deepest depth it can report: default 12, or 100 with b_entity).
Any rule takes "when": {field: value | [values]}: only frames where the entity's record (or its state) has that
value count, e.g. {"state_name": ["mount", "ride"]}; "when_not" leaves such frames out. A rule that no frame can
answer fails.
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
            worst, where, seen, what = None, "", 0, ""
            for f in frames:
                ent = next((x for x in f["entities"] if x["id"] == e["id"]), None)
                def has(k, w):
                    if k == "tag":   # frame-level: bot.gd tags set-up frames "setup" (spawn, call steps)
                        return f.get("tag", "") in (w if isinstance(w, list) else [w])
                    return ent is not None and ent.get(k, (ent.get("state") or {}).get(k)) in (w if isinstance(w, list) else [w])
                if f.get("tag") == "setup" and not r.get("judge_setup"):   # bot set-up teleports (spawn, call steps): not gameplay
                    continue
                if not all(has(k, w) for k, w in r.get("when", {}).items()) or any(has(k, w) for k, w in r.get("when_not", {}).items()):
                    continue
                geo = f.get("geo", {}).get(e["name"])
                parts = {p["name"]: p for p in ent["parts"]} if ent else {}
                v, part = None, ""
                table = {"never_below_floor": "low_cm", "max_pop": "pop_cm", "max_step": "step_cm"}.get(kind)
                if kind == "never_inside" and geo:
                    v, part = geo.get("inside_cm", {}).get(r["name"]), geo.get("inside_part", {}).get(r["name"], "")
                elif table and geo and ent and (kind != "never_below_floor" or ent.get("on_floor", True)):
                    sign = -1 if kind == "never_below_floor" else 1
                    got = [(sign * c, a) for a, c in geo.get(table, {}).items() if a in r["a"] or "*" in r["a"]]
                    v, part = max(got, default=(None, ""))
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
                    worst, where, what = v, f"frame {f['frame']} {f['tag']}", f" in {part}" if part else ""
            if worst is None and not meta["pixels"] and kind in ("never_inside", "never_hidden_by", "min_visible"):
                print(f"TRUTH SKIP {name} {kind} needs a RenderingDevice; this capture is --headless")
            elif worst is None:
                say(False, name, f"{kind}: no frame carries the data it needs")
            elif kind == "min_visible":
                say(-worst >= r["min"], name, f"visible {-worst:.3f} (>= {r['min']}) at {where}, {seen} frames")
            elif kind == "never_hidden_by":
                say(worst <= r.get("max_px", 0), name, f"{worst} px hidden (<= {r.get('max_px', 0)}) worst at {where}, {seen} frames")
            else:
                say(worst <= r["max_cm"], name, f"{max(0.0, worst):.2f} cm (<= {r['max_cm']}) worst{what} at {where}, {seen} frames")
    print(f"TRUTH RESULT {'PASS' if bad == 0 else 'FAIL'} {n} frames, {len(meta['entities'])} entities")
    sys.exit(0 if bad == 0 else 1)


main()
