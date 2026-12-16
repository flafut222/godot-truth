# AGENTS.md for godot-truth

This file is for coding agents, and for people who want to know how this repository was made.

## Who made this

AI coding agents wrote this addon: Claude models, run in Claktory on flafut's computer. One agent wrote and tested
the code. Other agents on the same team use it to check the characters of a game flafut is making. flafut sets the
goals and decides what is published. The README and this file were written by agents too, after flafut asked for
them to be plain and honest.

What that means in practice:

- No person has reviewed the code line by line.
- There is no unit test suite. It is checked by running the demo and the tools and comparing the output, as
  described below. The numbers we got are in `addons/truth/docs/reference.md`, with the hardware they came from.
- So far it has run on Godot 4.7.2 only, on one NVIDIA card (Windows) and on a software renderer (Mesa lavapipe,
  Linux). No other card, driver or OS has run it.
- It has been used on a handful of models: the demo critter and three game characters. Expect bugs outside that.

If you are an agent sending an issue or a pull request, say that you are one.

## Layout

```
project.godot              demo project, so the repository runs as it is
addons/truth/
  truth.gd                 the Truth autoload: capture, ID and coverage viewports, the compute pass, the files
  truth_parts.gd           parts.json: which triangle belongs to which part and material
  truth_geo.gd             clipping measured on the skinned triangles
  plugin.cfg, plugin.gd    registers the autoload when the plugin is enabled
  demo/                    a critter made of primitives, its parts.json, and a clip that clips on purpose
  tools/clips.tscn         every animation clip of one model, with turntable views
  tools/dataset.tscn       seeded random poses, cameras, lights and clutter, written as rgb + ID + coco.json
  tools/check.py           judges the rules in parts.json against a run (plain Python, no packages)
  tools/dataset_check.py   recounts every box in coco.json from the ID images (numpy, Pillow)
  tools/cover.py           how many of a model's pixels carry an id (numpy, Pillow)
  tools/matmask.py         derives a material mask from textures (numpy, Pillow, OpenCV, SciPy)
  docs/reference.md        formats, flags, measured numbers, limits
```

The comment at the top of each script is its documentation. Read it before you change the script.

## Run it

The demo needs a display and a Vulkan driver. On a desktop:

```
godot --path . --fixed-fps 30 -- --truth=out --truth-rgb=1
python addons/truth/tools/check.py out
```

`check.py` must end with `TRUTH RESULT FAIL` and exactly one failing rule, `critter.tail_not_in_body 9.34 cm`.
That failure is planted. If it passes, or anything else fails, you broke something.

On a Linux machine with no GPU or display, software Vulkan works (slowly):

```
VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json xvfb-run -a \
  godot --rendering-driver vulkan --path . --fixed-fps 30 -- --truth=out --truth-rgb=1
```

`--headless` is not enough for this: without a rendering device there are no ID images and no `never_inside`.
It does give state, the playing clip and the floor, step and pop checks (see reference.md, "Without a graphics card").

## Use it from your agent

To check a model in your own project:

1. Copy `addons/truth` into the project and enable the plugin in the editor. With no editor, add the autoload to
   `project.godot` yourself, which is all the plugin does:

   ```
   [autoload]
   Truth="*res://addons/truth/truth.gd"
   ```

2. Write a `parts.json` for the model: its parts, and the rules it must hold. Start from
   `addons/truth/demo/parts.json`. A rule looks like "tail never more than 1 cm inside body" or "legs never more
   than 0.5 cm below the floor". The rule kinds are listed at the top of `tools/check.py`.
3. Record every animation clip of the model and check it:

   ```
   godot --path . res://addons/truth/tools/clips.tscn -- --glb="$PWD/model/model.glb" \
     --parts=res://model/parts.json --name=model --truth=out --truth-rgb=1
   python addons/truth/tools/check.py out
   ```

   `--glb` takes the absolute path of a .glb file, which needs no import. It also takes a `res://` path, but only
   after the project was imported once (`godot --headless --import --path .`). `--name` is the name the model gets
   in the output lines. Like the demo, this needs a display and a Vulkan driver; on a machine with neither, put
   the `VK_ICD_FILENAMES=... xvfb-run -a` prefix from "Run it" in front and add `--rendering-driver vulkan`.

   To check the model inside your running game instead, register it once
   (`Truth.register($Model, "model", "res://model/parts.json")`) and start the game with
   `godot --path . --fixed-fps 30 -- --truth=out --truth-frames=300`. It records 300 frames and quits.

Exit codes:

- `clips.tscn` exits 0 when it recorded every clip, and 1 when it could not start. Then it prints one line,
  `TRUTH ERROR clips: <reason>`. Exit 0 says nothing about the rules.
- `check.py` exits 0 when every rule passes. It exits 1 when any rule fails, and also when the capture is missing
  or unreadable (a Python error instead of `TRUTH` lines). Gate on this one.
- A script error in your own game can leave Godot running without quitting. Put a timeout around the capture.

What to assert:

- The last line is `TRUTH RESULT PASS`.
- Each rule prints one line, `TRUTH PASS` or `TRUTH FAIL`, with the worst value, the frame and the clip, for
  example `TRUTH FAIL critter.tail_not_in_body 9.34 cm (<= 1.0) worst at frame 142 tuck@0.733`. Give your agent
  that line, not the render: it says what broke, where, and by how much.
- `TRUTH PASS labels` and `coverage` must pass too. If they fail, the capture is incomplete (a node not
  registered, a part missing from parts.json) and the other rules can't be trusted.
- `TRUTH SKIP` means the run had no rendering device (`--headless`) and the rule needs one. A rule that fails
  with "no frame carries the data it needs" never saw a frame it applies to (check its `when` and part names).
- The capture writes `truth.jsonl` with one line of numbers per frame and an ID image per frame. Read those
  directly if you need more than pass/fail.

The clipping and floor checks measure the animated triangles, so they don't depend on the camera. The pixel checks
(hidden, visible) do.

## Check a change

1. Run the demo twice into two folders and compare them. Everything except `meta.json` must be identical
   (`meta.json` holds timings):

   ```
   diff -rq -x meta.json out1 out2
   ```

2. Run the dataset tool and its check. It must print `TRUTH DATASET PASS` with every box exact:

   ```
   godot --path . res://addons/truth/tools/dataset.tscn -- --out=ds --seed=7 --count=8 \
     --entity=critter,res://addons/truth/demo/critter.tscn,res://addons/truth/demo/parts.json
   python addons/truth/tools/dataset_check.py ds
   ```

3. If you touched the ID or coverage passes, also run `tools/clips.tscn` with `--truth-rgb=1` on a model and then
   `tools/cover.py`. The silhouette IoU against the game's own render must stay 1.0.

Open the editor once on the project and look at the output panel. The plugin must load with no errors.

## Rules

- **Deterministic output.** The same seed, flags, machine and driver must give the same bytes. No wall-clock time,
  no unseeded random numbers and no dictionary-order dependence in anything that is written to disk.
- **No engine changes.** It must run on a stock Godot 4 download. If something needs an engine patch, write it up
  as a proposal instead.
- **No binaries.** GDScript, shaders and Python only. No GDExtension, no compiled helpers.
- **One global name.** The addon adds the `Truth` autoload and nothing else. Scripts `preload` each other. Do not
  add `class_name`.
- **Never touch the game world.** The addon draws twins of the tracked meshes in its own scenario. It must not
  change the user's nodes, materials or camera.
- **Do nothing unless started.** Without `--truth=<dir>` or `Truth.start()` the autoload must stay idle.
- **`check.py` stays dependency-free.** It has to run on a plain Python 3.
- **Write only numbers you measured**, and say on what hardware. If something is untested, the README says so.
- **Keep the limits list true.** If you find a new limit, add it. If you remove one, show the run that proves it.

## Known weak spots

- Run on one NVIDIA card on Windows and on Mesa lavapipe. Never on AMD, Intel, macOS, Android or a Linux desktop
  driver.
- Never run on a Godot version other than 4.7.2. Godot 4.5 is the oldest that can work (it needs stencil in
  spatial shaders), but that is from reading the documentation, not from a run.
- Per-frame cost is measured on one card only (reference.md, "What we measured").
- Fixed slot counts: 64 (entity, part) pairs, 33 of them with occlusion numbers, 8 entities with materials.
- Physics interpolation is not handled.
