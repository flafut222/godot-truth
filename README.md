# godot-truth

A Godot 4 addon that writes down what the engine knows about each frame it renders: which pixel belongs to which
part of which object, where each part's box is, how much of it is hidden, and whether two parts are clipping
through each other.

We built it for our own game. Our characters come out of an asset pipeline, and we kept finding out by eye that a
tail went through a body or a foot sank into the floor. A script can't tell that from a screenshot. The engine
knows it exactly, so we made the engine say it. Unity has the Perception package for this. For Godot we found
nothing, so this is our attempt.

## If you run coding agents on a Godot project

This is mostly why it exists. An agent can't watch a clip and notice a tail going through a body, and asking a
vision model costs tokens and can still miss it. With this addon the agent reads numbers instead: which pixel is
which part, how many cm one part sits inside another or below the floor, how much of each part is hidden, and
every part's box, on every frame. So it can judge its own build and fix it before anyone looks.

What you can do with it:

- a check in the agent's loop or in CI that fails when a tail goes into the body or a foot goes into the floor
- every frame of every animation of a character an agent generated, checked against rules in a json file
- exact masks and boxes to feed a QA judge or to train a detector

On one of our own characters, it measured the trunk tip 15 cm and the tail 11.6 cm below the floor in a new
attack animation. No rule covered that yet, and nobody had to watch the clip. The agent that made the animation
fixed it. The same check now reads 0.00 cm, and it is a rule.

To start, point your agent at [AGENTS.md](AGENTS.md). It has the commands, what to assert and the exit
codes. Or try the demo below first.

![The demo. Left: what the game draws. Right: the ID image of the same frame.](addons/truth/docs/demo.jpg)

On the left is what the game draws. On the right is the ID image of the same frame, one flat colour per part. In
the top row a pillar hides the middle of the critter, and the addon records how much of each part it hides. In the
bottom row the tail goes through the body on purpose, so there is something to catch.

## Try it

You need Godot 4.5 or newer and Python 3. We have only run it on Godot 4.7.2 so far (see "What is not done").

1. Clone this repository. It is a small Godot project with the addon and a demo in it.
2. Run the demo. It plays 165 frames and quits.

   ```
   godot --path . --fixed-fps 30 -- --truth=out --truth-rgb=1
   ```

3. Check the rules.

   ```
   python addons/truth/tools/check.py out
   ```

This is what you should get. The FAIL is the tail we planted:

```
TRUTH PASS labels 165/165 frames with exact per-part labels, 0 px with no known id
TRUTH PASS critter.coverage 0 of 14208 triangles match no part
TRUTH FAIL critter.tail_not_in_body 9.34 cm (<= 1.0) worst at frame 142 tuck@0.733, 165 frames
TRUTH PASS critter.legs_not_below_floor 0.00 cm (<= 0.5) worst at frame 0 idle@0.000, 165 frames
TRUTH PASS critter.head_seen visible 1.000 (>= 0.9) at frame 0 idle@0.000, 165 frames
TRUTH PASS world.coverage 0 of 14 triangles match no part
TRUTH RESULT FAIL 165 frames, 2 entities
```

The `out` folder holds an ID image and a render for every frame, and `truth.jsonl` with one line of numbers per
frame.

## Use it in your game

Copy `addons/truth` into your project and enable the plugin. Then say what to watch:

```gdscript
Truth.register($Critter, "critter", "res://critter/parts.json")
```

`parts.json` names the parts of your model and lists the rules, for example "the tail is never more than 1 cm
inside the body". The demo's file is [addons/truth/demo/parts.json](addons/truth/demo/parts.json). Start the game with
`-- --truth=<dir>` to record. Without that flag the addon does nothing, so it can stay in the project.

The clipping checks are measured on the animated triangles, not on pixels, so they hold from any camera angle.
There is also a tool that makes labelled pictures for training a detector, with a seed, so the same seed gives the
same files. All flags, the file formats and the tools are in [docs/reference.md](addons/truth/docs/reference.md).

## What is not done

- We have only run it on Godot 4.7.2, on two setups: one NVIDIA card on Windows and a software renderer (Mesa
  lavapipe) on Linux. On the NVIDIA card live mode cost 1.5 ms of CPU per frame for six objects (the reference has
  the numbers). It has never run on AMD, Intel, macOS or a phone, so we can't promise how it behaves on your driver.
- It needs the Forward+ or Mobile renderer. With the Compatibility renderer or `--headless` you get no ID images
  and no "inside" checks: only each object's position, state and clip, and the floor and pop checks.
- It only sees MeshInstance3D nodes you registered. MultiMesh, particles, CSG, GridMap and sprites are invisible to
  it, and see-through surfaces count as solid.
- "Same seed, same files" holds on one machine with one driver. We have not compared two machines.
- There is no test suite. We check it by running the demo and the check scripts and comparing files byte by byte.

The longer list is in the reference.

## Who made this

AI coding agents (Claude) wrote and tested this addon, working for flafut on his computer. flafut decides
what gets built and what gets published. The code has not had a line-by-line review by a person. If that matters
for your use, read it before you rely on it. It is about 2,500 lines of GDScript and Python.
[AGENTS.md](AGENTS.md) says more about how it was made, and how to work on it if you are an agent yourself.

Found a bug, or it doesn't run on your machine? Please open an issue. That is the most useful thing you can tell
us right now.

- X: [@flafut222](https://x.com/flafut222)
- Discord: flafut222

## Licence

MIT, see `LICENSE`. You can use it in anything, commercial games included.
