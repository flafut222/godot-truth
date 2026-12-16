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
- So far it has run on one machine, on Godot 4.7.2, on a software renderer (Mesa lavapipe under WSL2). Nothing
  here is proven on a real GPU yet.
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

`--headless` is not enough: without a rendering device the addon writes state only, no ID images.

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

- Never run on a real GPU, on Windows, macOS or a Linux desktop driver.
- Never run on a Godot version other than 4.7.2. Godot 4.5 is the oldest that can work (it needs stencil in
  spatial shaders), but that is from reading the documentation, not from a run.
- Per-frame cost is unknown outside a software renderer.
- Fixed slot counts: 64 (entity, part) pairs, 33 of them with occlusion numbers, 8 entities with materials.
- Physics interpolation is not handled.
