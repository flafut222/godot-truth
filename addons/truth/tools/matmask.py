#!/usr/bin/env python3
"""Material mask v0 for the truth layer: one material id per texel, derived from the glb's own maps by the rules in
parts.json ("materials"[].derive). It stands in until the appearance pass (S2b) delivers an authored mask of the
same form; the layer itself only reads the PNG.
  derive.default: true      every texel nothing else claims
  derive.where: "<expr>"    numpy expression over L (0..1), a, b (CIELAB), C (chroma), E (emissive 0..1); later
                            materials win over earlier ones
  derive.keep: true         exempt from the majority vote that removes speckle (small bright things: glow)
  derive.of + part + largest: the N largest connected patches of material `of` on the triangles of part `part`
                            (bone subtree, as the layer assigns it) become this material (tusks fused to a head)
A glb whose primitives each have their own UV space and texture set (say "body" and "hero") gets one mask per
primitive: parts.json then holds "material_mask": {"<glb material name>": "<png>"}, and the rules run on each
primitive's own maps; an `of` rule picks its patches over the whole mesh.
--init 'dir/s2b_{}_mask.png': an authored mask per primitive ({} = glb material name, same ids, 0 = outside the
islands) gives the starting ids instead of the where rules; only the of rules (tusks) run on top. Use it on S2b
glbs, whose painted maps the where rules misread. Gutters take the nearest authored id.
usage: matmask.py <glb> <parts.json> [--size 2048] [--init pattern] [--preview out.jpg]   -> <parts.json dir>/<material_mask ...>
Run capped: prlimit --as=4000000000 (AGENTS.md)."""
import hashlib, io, json, struct, sys
import numpy as np, cv2
from PIL import Image
from PIL.PngImagePlugin import PngInfo
from scipy import ndimage as ndi
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components

Image.MAX_IMAGE_PIXELS = None
PALETTE = [(0, 0, 0), (110, 70, 40), (240, 225, 180), (255, 255, 255), (70, 120, 200), (255, 160, 0), (200, 40, 60),
           (60, 200, 90), (200, 60, 200), (0, 200, 200)]


def load_glb(path):
    f = open(path, "rb")
    f.read(12)
    n, _ = struct.unpack("<II", f.read(8))
    j = json.loads(f.read(n))
    m, _ = struct.unpack("<II", f.read(8))
    blob = f.read(m)

    def acc(i):
        a = j["accessors"][i]
        bv = j["bufferViews"][a["bufferView"]]
        ct = {5120: "i1", 5121: "u1", 5122: "i2", 5123: "u2", 5125: "u4", 5126: "f4"}[a["componentType"]]
        nc = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}[a["type"]]
        size = np.dtype(ct).itemsize * nc
        stride = bv.get("byteStride", 0) or size
        off = bv.get("byteOffset", 0) + a.get("byteOffset", 0)
        raw = np.frombuffer(blob, "u1", stride * (a["count"] - 1) + size, off)
        out = raw[np.arange(a["count"])[:, None] * stride + np.arange(size)[None, :]].copy().view(ct).reshape(a["count"], nc)
        return out / float(np.iinfo(ct).max) if a.get("normalized") else out

    def image(tex_ref):
        if tex_ref is None:
            return None
        bv = j["bufferViews"][j["images"][j["textures"][tex_ref["index"]]["source"]]["bufferView"]]
        o = bv.get("byteOffset", 0)
        return np.asarray(Image.open(io.BytesIO(blob[o:o + bv["byteLength"]])).convert("RGB"))

    return j, acc, image


def bone_parts(j, spec):
    """joint index -> part name, the way truth_parts.gd does it: subtree of each listed bone, deeper wins."""
    norm = lambda s: "".join(ch for ch in s.lower().split(":")[-1] if ch.isalnum())
    nodes, joints = j["nodes"], j["skins"][0]["joints"]
    parent = {c: i for i, n in enumerate(nodes) for c in n.get("children", [])}
    depth = lambda i: 0 if i not in parent else 1 + depth(parent[i])
    claim = {norm(b): p["name"] for p in spec["parts"] for b in p.get("bones", [])}
    rest = next((p["name"] for p in spec["parts"] if p.get("rest")), "")
    out = [rest] * len(joints)
    roots = sorted((depth(n), n) for n in joints if norm(nodes[n].get("name", "")) in claim)
    for _, r in roots:
        stack = [r]
        while stack:
            q = stack.pop()
            if q in joints:
                out[joints.index(q)] = claim[norm(nodes[r]["name"])]
            stack += nodes[q].get("children", [])
    return out


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    opt = {sys.argv[i][2:]: sys.argv[i + 1] for i in range(1, len(sys.argv) - 1) if sys.argv[i].startswith("--")}
    glb, parts_json = args[0], args[1]
    N = int(opt.get("size", 2048))
    spec = json.load(open(parts_json))
    mats = spec["materials"]
    assert all(1 <= m["id"] <= 31 for m in mats), "material ids are 1..31"
    j, acc, image = load_glb(glb)
    vis = [m for m in j["meshes"] if not m.get("name", "").endswith("_hard")]  # D13: *_hard truth proxies carry no UVs
    assert len(vis) == 1, "one visible mesh (S2 after P3)"
    prims = vis[0]["primitives"]
    names = [j["materials"][p["material"]].get("name", "") for p in prims]
    files = spec["material_mask"]
    if isinstance(files, str):
        assert len(prims) == 1, f"this glb has {len(prims)} primitives with their own UVs: parts.json needs " \
            f'"material_mask": {json.dumps({n: f"material_mask_{n}.png" for n in names})}'
        files = {names[0]: files}
    assert sorted(files) == sorted(names), f"material_mask names {sorted(files)}, the glb's materials are {sorted(names)}"
    default = next(m["id"] for m in mats if m.get("derive", {}).get("default"))
    by_name = {m["name"]: m["id"] for m in mats}

    # D13: primitives that share one mask file (fur split off the body: same UVs, same maps) are stamped as one texture space
    groups = {}
    for prim, name in zip(prims, names): groups.setdefault(files[name], []).append((prim, name))
    S = []   # per mask file: its triangles, texel -> triangle, and the material id per texel
    for grp in groups.values():
        prim, name = grp[0]
        att = lambda k: np.concatenate([acc(q["attributes"][k]) for q, _ in grp])
        offs = np.cumsum([0] + [len(acc(q["attributes"]["POSITION"])) for q, _ in grp])
        P, UV = att("POSITION"), att("TEXCOORD_0")
        I = np.concatenate([acc(q["indices"]).reshape(-1, 3) + o for (q, _), o in zip(grp, offs)])
        JW = (att("JOINTS_0"), att("WEIGHTS_0")) if all("JOINTS_0" in q["attributes"] for q, _ in grp) else None
        mat = j["materials"][prim["material"]]
        base = image(mat["pbrMetallicRoughness"].get("baseColorTexture"))
        emis = image(mat.get("emissiveTexture"))

        # which triangle owns each texel (gutters: the nearest one, so a nearest lookup at a chart edge is still right)
        tri = np.full((N, N), -1, np.int32)
        pts = np.round(UV[I] * N * 16 - 8).astype(np.int32)
        for t in range(len(I)):
            cv2.fillConvexPoly(tri, pts[t], int(t), lineType=cv2.LINE_8, shift=4)
        cover = tri >= 0
        near = ndi.distance_transform_edt(~cover, return_distances=False, return_indices=True)
        tri = tri[near[0], near[1]]

        rgb = cv2.medianBlur(cv2.resize(base, (N, N), interpolation=cv2.INTER_AREA), 5)[near[0], near[1]]
        lab = cv2.cvtColor(rgb, cv2.COLOR_RGB2LAB).astype(np.float32)
        env = {"L": lab[..., 0] / 255, "a": lab[..., 1] - 128, "b": lab[..., 2] - 128, "np": np}
        env["C"] = np.hypot(env["a"], env["b"])
        env["E"] = np.zeros((N, N), np.float32) if emis is None else \
            cv2.resize(emis, (N, N), interpolation=cv2.INTER_LINEAR).max(-1).astype(np.float32)[near[0], near[1]] / 255

        c = np.full((N, N), default, np.uint8)
        keep = []
        if "init" in opt:   # authored ids (S2b); the where rules and the vote are skipped
            a = np.asarray(Image.open(opt["init"].replace("{}", name)))
            assert a.ndim == 2, f"authored mask for {name} must be 8-bit single channel, got {a.shape}"
            a = cv2.resize(a, (N, N), interpolation=cv2.INTER_NEAREST)
            bad = set(np.unique(a).tolist()) - {0} - {m["id"] for m in mats}
            assert not bad, f"authored mask for {name} has ids {bad} that parts.json lacks"
            fill = ndi.distance_transform_edt(a == 0, return_distances=False, return_indices=True)
            c = a[fill[0], fill[1]].astype(np.uint8)
            del a, fill
        for m in mats if "init" not in opt else []:
            d = m.get("derive", {})
            if "where" in d:
                hit = eval(d["where"], {"__builtins__": {}}, env)
                if d.get("keep"):
                    keep.append((m["id"], cv2.dilate(hit.astype(np.uint8), np.ones((3, 3), np.uint8)) > 0))
                else:
                    c[hit] = m["id"]
        if "init" not in opt:
            votes = np.stack([cv2.boxFilter((c == k).astype(np.float32), -1, (7, 7)) for k in range(max(m["id"] for m in mats) + 1)])
            c = votes.argmax(0).astype(np.uint8)
            del votes
        for mid, hit in keep:
            c[hit] = mid
        S.append({"name": name, "prim": prim, "JW": JW, "P": P, "I": I, "tri": tri, "cover": cover, "c": c, "rgb": rgb})
        del base, emis, lab, env, near

    # patches of one material on one part, largest first over the whole mesh (tusks)
    for m in mats:
        d = m.get("derive", {})
        if "of" not in d:
            continue
        if not j.get("skins") or any(s["JW"] is None for s in S):
            print(f"MATMASK {m['name']}: SKIPPED, the glb has no skin, so part '{d['part']}' can't be found (run it on the rigged glb)")
            continue
        part_of_joint = np.array(bone_parts(j, spec))
        sels, Ps, Is, off = [], [], [], 0
        for s in S:
            J, W = s["JW"]
            vpart = part_of_joint[J[np.arange(len(J)), W.argmax(1)]]
            I = s["I"]
            tpart = np.where(vpart[I[:, 1]] == vpart[I[:, 2]], vpart[I[:, 1]], vpart[I[:, 0]])
            cnt = np.zeros((len(I), 32), np.int64)
            np.add.at(cnt, (s["tri"][s["cover"]], s["c"][s["cover"]]), 1)
            sels.append((cnt[:, by_name[d["of"]]] * 2 > cnt.sum(1)) & (tpart == d["part"]))
            Ps.append(s["P"])
            Is.append(I + off)
            off += len(s["P"])
        P, I, sel = np.concatenate(Ps), np.concatenate(Is), np.concatenate(sels)
        _, weld = np.unique(np.round(P, 5), axis=0, return_inverse=True)
        weld = weld.ravel()
        tv = np.repeat(np.arange(len(I))[sel], 3)
        A = coo_matrix((np.ones(len(tv)), (tv, weld[I][sel].ravel())), shape=(len(I), weld.max() + 1)).tocsr()
        _, comp = connected_components(A @ A.T, directed=False)
        ids, n = np.unique(comp[sel], return_counts=True)
        big = ids[np.argsort(-n)[:int(d["largest"])]]
        tsel = sel & np.isin(comp, big)
        t0 = 0
        for s in S:   # with the cracks and stains inside the patch
            mine = tsel[t0:t0 + len(s["I"])]
            s["c"][mine[s["tri"]] & ((s["c"] == by_name[d["of"]]) | (s["c"] == default))] = m["id"]
            t0 += len(s["I"])
        cen = P[I].mean(1)
        for b in big:
            q = cen[sel & (comp == b)]
            print(f"MATMASK {m['name']}: patch of {len(q)} tris, bounds {np.round(q.min(0), 2)} .. {np.round(q.max(0), 2)}")

    folder = parts_json.rsplit("/", 1)[0] + "/" if "/" in parts_json else ""
    stamp = PngInfo()   # which glb (its UVs) this mask belongs to; sync_assets.sh warns when they part ways
    stamp.add_text("glb", "glb-sha8:" + hashlib.sha256(open(glb, "rb").read()).hexdigest()[:8])
    pal = np.array(PALETTE + [(128, 128, 128)] * 22, np.uint8)
    sides = []
    for s in S:
        out, c, cover = folder + files[s["name"]], s["c"], s["cover"]
        Image.fromarray(c, "L").save(out, optimize=True, pnginfo=stamp)
        share = {m["name"]: round(float((c[cover] == m["id"]).mean()), 4) for m in mats}
        print(f"MATMASK {out} ({s['name']}) {N}x{N}, atlas cover {cover.mean():.3f}, share of covered texels {share}")
        sides.append(np.concatenate([s["rgb"] * cover[..., None], pal[c] * cover[..., None]], 1))
    if "preview" in opt:
        Image.fromarray(np.concatenate(sides, 0)).resize((2048, 1024 * len(sides)), Image.LANCZOS).save(opt["preview"], quality=88)


main()
