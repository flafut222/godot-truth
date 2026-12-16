#!/usr/bin/env python3
"""Check a dataset.tscn folder against its own ID images: every annotation's box and area in coco.json is recomputed
from id/<frame>.png (R entity, G part, B material) and must match exactly; every image has its rgb at the same size;
no pixel of a listed entity lacks a part id.
usage: dataset_check.py <dir> [--sheet out.jpg] [--other <dir of a second run with the same seed>]
--sheet draws 12 samples with the entity (white), part (coloured) and material (dashed) boxes on the render.
--other compares the bytes of truth.jsonl, coco.json and every png with a second run.   exit 0 = PASS"""
import hashlib, json, os, sys
import numpy as np
from PIL import Image, ImageDraw


def box_of(mask):
    ys, xs = np.nonzero(mask)
    if len(xs) == 0:
        return None, 0
    return [int(xs.min()), int(ys.min()), int(xs.max() - xs.min() + 1), int(ys.max() - ys.min() + 1)], len(xs)


def colour(i):
    rng = np.random.default_rng(i * 7919 + 13)
    return tuple(int(v) for v in rng.integers(70, 256, 3))


def main():
    d = sys.argv[1]
    opt = dict(zip(sys.argv[2::2], sys.argv[3::2]))
    coco = json.load(open(f"{d}/coco.json"))
    cats = {c["id"]: c for c in coco["categories"]}
    by_img = {}
    for a in coco["annotations"]:
        by_img.setdefault(a["image_id"], []).append(a)
    bad, checked, orphan, kinds, vis = [], 0, 0, {}, []
    tiles = []
    pick = set(np.linspace(0, len(coco["images"]) - 1, min(12, len(coco["images"]))).astype(int).tolist())
    for n, im in enumerate(coco["images"]):
        idp = np.asarray(Image.open(f"{d}/{im['id_file']}").convert("RGBA"))
        rgb = Image.open(f"{d}/{im['file_name']}").convert("RGB")
        assert rgb.size == (im["width"], im["height"]) == (idp.shape[1], idp.shape[0]), im
        geo = idp[..., 3] == 255
        for a in by_img.get(im["id"], []):
            c = cats[a["category_id"]]
            ent, low = divmod(c["id"], 1000)
            mine = geo & (idp[..., 0] == ent)
            if c["kind"] == "entity":
                m = mine
                orphan += int((mine & (idp[..., 1] == 0)).sum())
            elif c["kind"] == "part":
                m = mine & (idp[..., 1] == low)
                vis.append(a.get("vis", 1.0))
            else:
                m = mine & (idp[..., 2] == low - 500)
            box, area = box_of(m)
            checked += 1
            kinds[c["kind"]] = kinds.get(c["kind"], 0) + 1
            if box != a["bbox"] or area != a["area"]:
                bad.append((im["id"], c["name"], a["bbox"], a["area"], box, area))
        # and nothing the ID image shows of a listed entity is missing from the annotations
        ents = {c["id"] // 1000 for c in cats.values()}
        have = {a["category_id"] for a in by_img.get(im["id"], [])}
        for e in ents:
            mine = geo & (idp[..., 0] == e)
            for g in np.unique(idp[..., 1][mine]):
                if g and e * 1000 + int(g) not in have:
                    bad.append((im["id"], f"entity {e} part {g} is in the id image, not in coco.json"))
        if "--sheet" in opt and n in pick:
            dr = ImageDraw.Draw(rgb)
            for a in sorted(by_img.get(im["id"], []), key=lambda a: cats[a["category_id"]]["kind"] != "material"):
                c = cats[a["category_id"]]
                x, y, w, h = a["bbox"]
                if c["kind"] == "material":
                    continue
                dr.rectangle([x, y, x + w - 1, y + h - 1], outline=(255, 255, 255) if c["kind"] == "entity" else colour(c["id"]),
                             width=2 if c["kind"] == "entity" else 1)
            idc = np.zeros(idp.shape[:2] + (3,), np.uint8)
            pal = np.array([colour(i) for i in range(256)], np.uint8)
            idc[geo] = pal[(idp[..., 0][geo].astype(int) * 37 + idp[..., 1][geo]) % 256]
            idc[geo & ~np.isin(idp[..., 0], list(ents))] = (60, 60, 60)   # the world: floor and clutter
            tiles.append(np.concatenate([np.asarray(rgb), idc], 1))
    msg = (f"{len(coco['images'])} images, {checked} annotations ({kinds}), {len(cats)} categories; boxes and areas exact "
           f"{checked - len([b for b in bad if len(b) > 2])}/{checked}; pixels of an entity without a part id {orphan}")
    if vis:
        v = np.array(vis)
        msg += f"; part visibility: {(v < 0.5).mean():.0%} under half shown, {(v >= 0.999).mean():.0%} fully shown"
    same = True
    if "--other" in opt:
        o = opt["--other"]
        files = ["truth.jsonl", "coco.json"] + [im[k] for im in coco["images"] for k in ("file_name", "id_file")]
        diff = [f for f in files if not os.path.exists(f"{o}/{f}")
                or hashlib.sha256(open(f"{d}/{f}", "rb").read()).digest() != hashlib.sha256(open(f"{o}/{f}", "rb").read()).digest()]
        same = not diff
        msg += f"; second run: {len(files) - len(diff)}/{len(files)} files byte-identical" + (f" (differ: {diff[:5]})" if diff else "")
    ok = not bad and orphan == 0 and same
    print(f"TRUTH DATASET {'PASS' if ok else 'FAIL'} {msg}")
    for b in bad[:10]:
        print("  ", b)
    if tiles:
        rows = [np.concatenate(tiles[i:i + 3], 1) for i in range(0, len(tiles) - len(tiles) % 3 or len(tiles), 3)]
        w = min(r.shape[1] for r in rows)
        sheet = Image.fromarray(np.concatenate([r[:, :w] for r in rows], 0))
        sheet.thumbnail((3000, 3000))
        sheet.save(opt["--sheet"], quality=88)
    sys.exit(0 if ok else 1)


main()
