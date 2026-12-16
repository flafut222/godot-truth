# Reference

Everything the [README](../README.md) leaves out: the files it writes, the flags, parts.json, the tools, what we
measured and the full list of limits.

![rgb and ID pairs from the dataset tool, with the measured boxes](dataset.jpg)

## What you get per captured frame

- `id/<frame>.png`: R = entity id, G = part id, B = material id, A = 255 on geometry. Exact bytes, no anti-aliasing.
- `rgb/<frame>.png`: the game's own picture of the same frame.
- One line in `truth.jsonl` (a TruthFrame): camera, and per entity its transform, state and per part `px`, `box`,
  `solo_px`/`solo_box` (the part as if nothing hid it), `vis` and `occ` (which part of which entity hides how many of
  its pixels). Per material `px` and `box`.
- `geo`: clipping measured on the skinned triangles, not on pixels, so it holds from any camera: how far each part
  is below the floor, and how deep part A is inside part B (winding number), in cm.
- `meta.json`: entities, parts, rules, triangle counts and what the layer cost.

## Use

1. Copy `addons/truth` into your project and enable the plugin. It registers the `Truth` autoload, which does
   nothing until started.
2. Say what to track: `Truth.register(node, "critter", "res://critter/parts.json")`, or put the node in the group
   `truth_entity`. Without a parts.json the entity is one part.
3. Run with `-- --truth=<dir>`, or call `Truth.start({"dir": dir})`. An entity's `qa_state()` dictionary, if it has
   one, is copied into its record.

Flags: `--truth-every=N --truth-png=N --truth-rgb=N --truth-geo=N --truth-frames=N --truth-res=WxH --truth-seed=S
--truth-live=1 --truth-lod0=1`; they are described at the top of `truth.gd`. Capture mode (the default) reads back
in the same frame, for `--write-movie` and `--fixed-fps` runs where the same seed must give the same bytes. Live
mode reads back asynchronously, a few frames late, for runs that must keep their frame rate.

## parts.json: the contract

```json
{"asset": "critter",
 "parts": [{"id": 1, "name": "body", "mesh": "body"}, {"id": 3, "name": "tail", "bones": ["tail_01"]}],
 "rules": [{"name": "tail_not_in_body", "kind": "never_inside", "a": ["tail"], "b": ["body"], "max_cm": 1.0}]}
```

A part claims triangles by mesh (the material's name, else the node's), by bone subtree (the vertex's strongest
bone; deeper subtrees win), or by painted material; `"rest": true` takes what is left. Rule kinds:
`never_inside`, `never_below_floor`, `never_hidden_by`, `min_visible`. The game only writes truth; `check.py`
judges it afterwards. Optional `materials` plus a `material_mask` PNG in the mesh's UVs (texel = material id) give
a material id per pixel on one-atlas meshes; `truth_parts.gd` has the details.

## Tools (`addons/truth/tools`)

- `clips.tscn -- --glb=<glb or scene> --parts=<parts.json> --truth=<dir>`: every clip of one model, turntable views.
- `dataset.tscn -- --out=<dir> --seed=S --count=N --entity=<name>,<glb or scene>[,<parts.json>]`: seeded
  randomizers over pose, camera, light and clutter; writes rgb + id pairs and a COCO-style `coco.json` whose boxes
  are the measured ones.
- `check.py <dir>` (no dependencies), `dataset_check.py <dir> [--other <second run>]` and `cover.py <dir>` (numpy,
  Pillow), `matmask.py` (numpy, Pillow, OpenCV, SciPy).

## What we measured

On the demo in an empty project, Godot 4.7.2, software Vulkan (lavapipe in WSL2), 640x480:

- 165 of 165 frames carry exact per-part labels, 0 unlabelled pixels; the planted clip is caught (9.34 cm).
  Two runs give 67 of 67 files byte-identical.
- Dataset tool: 32 samples in 11 s; 240 of 240 boxes and areas equal a recount from the ID image; a second run with
  the same seed gives 66 of 66 files byte-identical.
- `clips.tscn`: the labels' silhouette against the game's own render, IoU 1.0000 on 144 frames.

On two skinned game characters (12 and 14 parts, 50k triangles each), same setup: 1570 of 1570 boxes exact, two
runs byte-identical, IoU 1.0000 with `--truth-lod0=1` (Godot's automatic mesh LOD otherwise moves up to 0.7% of a
far model's silhouette pixels away from its labels).

All of this ran on a software renderer. Not measured yet: the cost per frame on a real GPU, and whether a real
driver changes any of the numbers above. The layer writes its own cost into `meta.json` (`cost_ms`), so you can
measure it on your machine.

## Limits

- Needs Forward+ or Mobile (a RenderingDevice). With `--headless` it writes state only.
- Godot 4.5 or newer (stencil in spatial shaders); tested on 4.7.2 only.
- The ID image is always the full-detail mesh; `--truth-lod0=1` makes the game draw that too.
- 64 (entity, part) pairs get pixel numbers, the first 33 also `solo` and `occ`; 8 entities get material numbers.
- Only registered MeshInstance3D nodes exist for it: what isn't registered gets no id and hides nothing (register
  the scenery as one entity, as the demo's `world`), and neither do MultiMesh, particles, CSG, GridMap or sprites.
  A transparent or alpha-cut surface counts as solid. Physics interpolation isn't handled.
- Same bytes need the same machine, driver, flags and seed.
