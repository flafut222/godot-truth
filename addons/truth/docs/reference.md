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
  is below the floor (`low_cm`), how deep part A is inside part B (`inside_cm`, winding number; `inside_part` names
  the part that is deepest), how far each part moved since the last frame (`step_cm`) and how far it is from where
  constant velocity would have put it (`pop_cm`: a teleport, a snapped pose, a clip that starts without a blend),
  all in cm. `geo.<entity>.worst` names the worst part of each.
- `anim`: the clip an entity plays, with its time, length and phase (an AnimationTree state machine's current
  state, else the playing AnimationPlayer).
- `meta.json`: entities, parts, rules, triangle counts and what the layer cost.

## Use

1. Copy `addons/truth` into your project and enable the plugin. It registers the `Truth` autoload, which does
   nothing until started.
2. Say what to track: `Truth.register(node, "critter", "res://critter/parts.json")`, or put the node in the group
   `truth_entity`. Without a parts.json the entity is one part.
   A prop a character holds or wears (a bow, a saddle) is registered as an entity of its own, before the
   character's first captured frame: it is then carved out of the character, with its own id, boxes and
   visibility. Left unregistered, its triangles count as the character's `rest` part, and a `never_inside` rule
   between the hand and the body fires on every frame the hand holds it.
3. Run with `-- --truth=<dir>`, or call `Truth.start({"dir": dir})`. An entity's `qa_state()` dictionary, if it has
   one, is copied into its record.

Flags: `--truth-every=N --truth-png=N --truth-rgb=N --truth-geo=N --truth-frames=N --truth-res=WxH --truth-seed=S
--truth-live=1 --truth-lod0=1 --truth-rules=<json>`; they are described at the top of `truth.gd`. Capture mode (the default) reads back
in the same frame, for `--write-movie` and `--fixed-fps` runs where the same seed must give the same bytes. Live
mode reads back asynchronously, a few frames late, for runs that must keep their frame rate.
`--truth-exact=1` is for checking the addon itself: `inside_cm` sums the solid angle of B's triangles around each
candidate vertex, and normally 16 triangles far from the vertex count as one (their summed area vector), with the
full sum only when that estimate lands within 0.05 of the threshold. The flag makes every candidate take the full
sum; `--truth-exact=0|1` also writes `cand_<rule>` and `full_<rule>` (candidates, full sums) into each `geo` record.

## parts.json: the contract

```json
{"asset": "critter",
 "parts": [{"id": 1, "name": "body", "mesh": "body"}, {"id": 3, "name": "tail", "bones": ["tail_01"]}],
 "rules": [{"name": "tail_not_in_body", "kind": "never_inside", "a": ["tail"], "b": ["body"], "max_cm": 1.0}]}
```

A part claims triangles by mesh (the material's name, else the node's), by bone subtree (the vertex's strongest
bone; deeper subtrees win), or by painted material; `"rest": true` takes what is left. Rule kinds:
`never_inside`, `never_below_floor`, `max_pop`, `max_step`, `never_hidden_by`, `min_visible`. The game only writes truth; `check.py`
judges it afterwards. Optional `materials` plus a `material_mask` PNG in the mesh's UVs (texel = material id) give
a material id per pixel on one-atlas meshes; `truth_parts.gd` has the details.


### Rules about two entities

A rule that needs two entities (a rider inside its mount) belongs to the scene, not to either model. Put it in a
scene rules file, `{entity name: [rules]}`, and start the game with `--truth-rules=<file>`, or call
`Truth.add_rules(entity, rules)` before the first frame:

```json
{"rider": [{"name": "rider_not_in_mount", "kind": "never_inside", "a": ["*"], "b": ["*"], "b_entity": "mount",
            "max_cm": 2.0, "when": {"state_name": ["mount", "ride"]}}]}
```

- `b_entity` takes B from another entity. It is measured in world space, on the frames where both exist.
- `"*"` in `a` or `b` means every part; `a_not` / `b_not` leave parts out of it (a fur shell the rider may sink
  into).
- `reach_cm` is how far from B's vertices an A vertex may be and still be looked at. It is also the deepest depth
  the rule can report: 12 by default, 100 with `b_entity`.
- `when` works on every rule kind: only frames where the entity's record (or its `state`) has one of those values
  count; `when_not` leaves those frames out. A rule that no frame can answer fails.

The rules are copied into `meta.json`, so `check.py` judges them with no extra flag. Checked on a 1 m ball and a
2 cm cube pushed 3, 10, 30 and 60 cm under its surface: read 4.42, 11.37, 31.45 and 61.60 cm (the cube's far corner
adds up to 1.7), and 0.00 when 5 cm outside.

### Without a graphics card

`--headless` has no rendering device, so no ID images and no `never_inside`. It still writes state, `anim`,
`low_cm`, `step_cm` and `pop_cm`: those are skinned on the CPU (`truth_skin.gd`), and `check.py` judges
`never_below_floor`, `max_pop` and `max_step` from them and prints `TRUTH SKIP` for the rules it can't answer.
The numbers are the GPU's: on the demo, 825 of 825 `low_cm` values within 10 cm of the floor are equal in both
runs (a part that stays higher reports a lower bound instead), and so is every `step_cm` and `pop_cm`. `max_pop`
catches the demo's planted clip at its first frame (9.21 cm). Motion is measured in the entity's own frame, so
walking and turning don't count; use `--truth-every=1` for it. With a graphics card the GPU measures step and
pop on every vertex (live mode too); the CPU skips parts its bounds show moved under 2 cm and reports the bound.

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

On a graphics card: Windows, NVIDIA RTX 3060, Godot 4.7.2 Forward+, 1920x1061, a game scene with six entities
(two of 100k triangles with 16 parts, one of 45k with 12, three small ones; 245k triangles), 1289 frames with
seven `never_inside` rules, floor, step and pop on every frame:

- Live mode (`--truth-live=1`, no ID png): the layer takes 1.5 ms of main-thread CPU per frame at the median, 2.1 ms
  at the 99th percentile, plus 0.6 ms of GPU time. Building the entities on the first frame takes 4.9 s.
- Capture mode: 14 ms per frame with an ID png every 100 frames, about 36 ms with one on every frame (the png is
  half of it).
- Two runs of one seed give a byte-identical `truth.jsonl` (14.8 MB) and 1289 of 1289 identical ID pngs.

Not measured: any other card or driver, macOS, and whether the software renderer and the NVIDIA card give the same
numbers for one scene. The layer writes its own cost into `meta.json` (`cost_ms`), so you can measure it on your
machine.

## Limits

- Pixels and `never_inside` need Forward+ or Mobile (a RenderingDevice). `--headless` gives state, `anim` and the
  CPU checks (floor, step, pop).
- Godot 4.5 or newer (stencil in spatial shaders); tested on 4.7.2 only.
- The ID image is always the full-detail mesh; `--truth-lod0=1` makes the game draw that too.
- 64 (entity, part) pairs get pixel numbers, the first 33 also `solo` and `occ`; 8 entities get material numbers.
- Only registered MeshInstance3D nodes exist for it: what isn't registered gets no id and hides nothing (register
  the scenery as one entity, as the demo's `world`), and neither do MultiMesh, particles, CSG, GridMap or sprites.
  A transparent or alpha-cut surface counts as solid. Physics interpolation isn't handled.
- Same bytes need the same machine, driver, flags and seed.
