#!/usr/bin/env python3
"""Label coverage of one entity, measured on the pictures themselves: of the pixels the game's own render shows
(rgb/<frame>.png against the clear colour of clips.tscn, magenta), how many carry the entity's id with a part id
and a material id in id/<frame>.png. Needs a run with --truth-rgb=N.
usage: cover.py <truth dir> [--entity mammoth] [--min 0.98] [--sheet out.jpg]   exit 0 = every frame >= --min
The sheet shows up to 4 frames: render | parts | materials."""
import json, sys
import numpy as np
from PIL import Image

MAT_PAL = [(0, 0, 0), (110, 70, 40), (240, 225, 180), (255, 255, 255), (70, 120, 200), (255, 160, 0), (200, 40, 60),
           (60, 200, 90), (200, 60, 200), (0, 200, 200)]


def colour(i):
    rng = np.random.default_rng(i * 7919 + 13)
    return tuple(int(v) for v in rng.integers(60, 256, 3)) if i else (0, 0, 0)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    opt = {sys.argv[i][2:]: sys.argv[i + 1] for i in range(1, len(sys.argv) - 1) if sys.argv[i].startswith("--")}
    d = args[0]
    meta = json.load(open(f"{d}/meta.json"))
    ent = next(e for e in meta["entities"] if e["name"] == opt.get("entity", meta["entities"][0]["name"]))
    need = float(opt.get("min", 0.98))
    frames = [json.loads(l) for l in open(f"{d}/truth.jsonl")]
    pairs = [f for f in frames if "id_png" in f and "rgb_png" in f]
    assert pairs, "no frame has both an id and an rgb picture: run with --truth-rgb=N"
    part_pal = np.array([colour(i) for i in range(256)], np.uint8)
    mat_pal = np.array(MAT_PAL + [(128, 128, 128)] * 246, np.uint8)
    worst = {"part": 1.0, "material": 1.0, "iou": 1.0}
    rows, mat_px = [], np.zeros(256, np.int64)
    for f in pairs:
        idp = np.asarray(Image.open(f"{d}/{f['id_png']}").convert("RGBA"))
        rgb = np.asarray(Image.open(f"{d}/{f['rgb_png']}").convert("RGB"))
        seen = np.abs(rgb.astype(int) - (255, 0, 255)).max(-1) > 8        # what the render shows
        mine = (idp[..., 3] == 255) & (idp[..., 0] == ent["id"])
        part = mine & (idp[..., 1] > 0)
        mat = part & (idp[..., 2] > 0) & np.isin(idp[..., 2], [m["id"] for m in ent["materials"]])
        n = max(1, int(seen.sum()))
        iou = (seen & mine).sum() / max(1, (seen | mine).sum())
        cp, cm = (seen & part).sum() / n, (seen & mat).sum() / n
        mat_px += np.bincount(idp[..., 2][mine], minlength=256)
        for k, v in (("part", cp), ("material", cm), ("iou", iou)):
            if v < worst[k]:
                worst[k], worst[k + "_at"] = float(v), f["tag"]
        if len(rows) < 4 and f["tag"].startswith(opt.get("tag", "")):
            rows.append(np.concatenate([rgb, part_pal[idp[..., 1]] * mine[..., None], mat_pal[idp[..., 2]] * mine[..., None]], 1))
    share = {m["name"]: round(float(mat_px[m["id"]] / max(1, mat_px.sum())), 4) for m in ent["materials"]}
    if not ent["materials"]:
        worst["material"], worst["material_at"] = 1.0, "no materials declared"
    ok = worst["part"] >= need and worst["material"] >= need
    print(f"TRUTH COVER {'PASS' if ok else 'FAIL'} {ent['name']}: {len(pairs)} frames, worst part {worst['part']:.4f} "
          f"({worst.get('part_at', '-')}), material {worst['material']:.4f} ({worst.get('material_at', '-')}), "
          f"silhouette IoU {worst['iou']:.4f}; need {need}; material share of its pixels {share}")
    if "sheet" in opt and rows:
        img = Image.fromarray(np.concatenate(rows, 0))
        img.thumbnail((2400, 2400))
        img.save(opt["sheet"], quality=88)
    sys.exit(0 if ok else 1)


main()
