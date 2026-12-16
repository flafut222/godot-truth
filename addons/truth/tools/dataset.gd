extends Node3D
## Labelled pictures for a small detector: seeded randomizers over pose, camera, light and scene, one rgb + id pair and
## one TruthFrame per sample, and one COCO-style coco.json with the boxes the truth layer measured (nothing is guessed
## from pixels). Same seed, same flags, same machine and driver = the same bytes (truth.jsonl, id/, rgb/, coco.json).
## usage: godot --path game --resolution 640x480 res://addons/truth/tools/dataset.tscn -- --out=<dir> --seed=1 --count=64
##          --entity=<name>,<glb: abs path | res://...>[,<parts.json>] [--entity=... more of them]
##          [--elev=4,55] [--dist=0.8,2.4] [--fov=28,60] [--aim=0.2] [--clutter=4] [--geo=0] [--plain=0]
## Per sample (its own RNG stream, so sample i doesn't depend on --count):
##   pose    every entity gets a clip and a time in it, and a yaw; one is the focus at the origin, the others stand around it
##   camera  yaw 0-360, --elev degrees above the floor, --dist times the distance that frames the focus, --fov, and it
##           aims off the focus's centre by up to --aim of its size (so boxes get cut by the picture's edge)
##   light   sun direction, energy and warmth, ambient level, sky and floor colour
##   scene   a floor and up to --clutter boxes, labelled as entity "world": what they hide is hidden in the ID image too
## coco.json: images[{id, file_name rgb/N.png, id_file id/N.png, width, height, sample{...the drawn parameters}}],
##   categories[{id, name, supercategory, kind}]: `<entity>` (kind entity), `<entity>.<part>` (part) and
##   `<entity>:<material>` (material), id = entity id * 1000 + (0 | part id | 500 + material id);
##   annotations[{id, image_id, category_id, bbox [x, y, w, h], area (visible px), iscrowd 0}], parts add `vis`
##   (visible share) and `solo_bbox` (the box if nothing hid it). The id png is the pixel mask of every annotation.
## --plain=1: no floor, no clutter, magenta background: for cover.py, which compares the labels with the render.
## Check a finished folder with dataset_check.py. Needs a RenderingDevice (native GPU, or xvfb + lavapipe in WSL).

var _rng := RandomNumberGenerator.new()
var _ents: Array = []       # [{name, node, ap, clips, mid: Vector3, h, across}]
var _cam: Camera3D
var _env: Environment
var _sun: DirectionalLight3D
var _floor: MeshInstance3D
var _clutter: Array = []    # MeshInstance3D
var _a := {"count": "64", "seed": "1", "elev": "4,55", "dist": "0.8,2.4", "fov": "28,60", "aim": "0.2", "clutter": "4", "geo": "0", "plain": "0"}


func _ready() -> void:
	var specs: Array = []
	for s in OS.get_cmdline_user_args():
		if s.begins_with("--entity="):
			specs.append(s.trim_prefix("--entity=").split(","))
		elif s.begins_with("--") and s.contains("="):
			_a[s.get_slice("=", 0).trim_prefix("--")] = s.substr(s.find("=") + 1)
	assert(_a.has("out") and not specs.is_empty() and not Truth.active, "usage: -- --out=<dir> --seed=S --count=N --entity=<name>,<glb>[,<parts.json>]")
	var plain := int(_a["plain"]) != 0
	for sp: PackedStringArray in specs:
		assert(sp.size() >= 2, "--entity=<name>,<glb>[,<parts.json>]")
		var model := _load(sp[1])
		add_child(model)
		Truth.register(model, sp[0], sp[2] if sp.size() > 2 else "")
		var box := AABB()
		for m: MeshInstance3D in model.find_children("*", "MeshInstance3D", true, false):
			var b := m.global_transform * m.get_aabb()
			box = b if box.size == Vector3.ZERO else box.merge(b)
		var aps := model.find_children("*", "AnimationPlayer", true, false)
		var ap: AnimationPlayer = aps[0] if aps.size() > 0 else null
		var clips: Array = []
		if ap != null:
			for c in ap.get_animation_list():
				if c != &"RESET":
					clips.append(String(c))
			clips.sort()
		_ents.append({"name": sp[0], "node": model, "ap": ap, "clips": clips, "mid": box.get_center(), "h": box.size.y, "across": Vector2(box.size.x, box.size.z).length()})
	_cam = Camera3D.new()
	add_child(_cam)
	_cam.current = true
	_env = Environment.new()
	_env.background_mode = Environment.BG_COLOR
	_env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	_env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	_cam.environment = _env
	_sun = DirectionalLight3D.new()
	_sun.shadow_enabled = not plain
	add_child(_sun)
	if not plain:
		var world := Node3D.new()
		add_child(world)
		_floor = MeshInstance3D.new()
		var pm := PlaneMesh.new()
		pm.size = Vector2(400, 400)
		_floor.mesh = pm
		_floor.material_override = StandardMaterial3D.new()
		world.add_child(_floor)
		for i in int(_a["clutter"]):
			var mi := MeshInstance3D.new()
			mi.mesh = BoxMesh.new() if i % 2 == 0 else CylinderMesh.new()   # unit size, scaled per sample
			mi.material_override = StandardMaterial3D.new()
			world.add_child(mi)
			_clutter.append(mi)
		Truth.register(world, "world")

	var count := int(_a["count"])
	var seed_value := int(_a["seed"])
	get_tree().root.mesh_lod_threshold = 0.0   # as Truth's lod0, already for the warm-up frames
	_sample(seed_value, 0)
	for i in 2:   # the first frames load textures and build pipelines; they aren't samples
		await RenderingServer.frame_post_draw
	Truth.start({"dir": _a["out"], "seed": seed_value, "rgb": 1, "png": 1, "geo": int(_a["geo"]), "lod0": true})
	var names := {}
	for e in _ents:
		names[e["name"]] = true
	var images: Array = []
	var annos: Array = []
	var cats := {}
	for i in count:
		var info := _sample(seed_value, i)
		Truth.tag = "sample@%d" % i
		var rec: Dictionary = await Truth.frame_written
		while rec["tag"] != Truth.tag:
			rec = await Truth.frame_written
		assert(rec["frame"] == i, "one TruthFrame per sample")
		images.append({"id": i, "file_name": rec["rgb_png"], "id_file": rec["id_png"], "width": rec["cam"]["px"][0], "height": rec["cam"]["px"][1], "sample": info})
		for e: Dictionary in rec["entities"]:
			if not names.has(e["name"]):
				continue
			var base: int = e["id"] * 1000
			var whole := []
			var area := 0
			for p: Dictionary in e["parts"]:
				if p.get("px", 0) == 0:
					continue
				cats[base + p["id"]] = {"id": base + p["id"], "name": "%s.%s" % [e["name"], p["name"]], "supercategory": e["name"], "kind": "part"}
				var an := {"id": annos.size() + 1, "image_id": i, "category_id": base + p["id"], "bbox": _bbox(p["box"]), "area": p["px"], "iscrowd": 0}
				if p.has("vis"):
					an["vis"] = p["vis"]
					an["solo_bbox"] = _bbox(p["solo_box"])
				annos.append(an)
				var b: Array = p["box"]
				whole = b.duplicate() if whole.is_empty() else [mini(whole[0], b[0]), mini(whole[1], b[1]), maxi(whole[2], b[2]), maxi(whole[3], b[3])]
				area += p["px"]
			for m: Dictionary in e.get("materials", []):
				if m.get("px", 0) == 0:
					continue
				cats[base + 500 + m["id"]] = {"id": base + 500 + m["id"], "name": "%s:%s" % [e["name"], m["name"]], "supercategory": e["name"], "kind": "material"}
				annos.append({"id": annos.size() + 1, "image_id": i, "category_id": base + 500 + m["id"], "bbox": _bbox(m["box"]), "area": m["px"], "iscrowd": 0})
			if area > 0:
				cats[base] = {"id": base, "name": e["name"], "supercategory": e["name"], "kind": "entity"}
				annos.append({"id": annos.size() + 1, "image_id": i, "category_id": base, "bbox": _bbox(whole), "area": area, "iscrowd": 0})
	Truth.stop()   # before another frame is drawn: the folder holds the samples and nothing else
	var ids := cats.keys()
	var flags := _a.duplicate()
	flags.erase("out")   # where it was written isn't part of what it is
	ids.sort()
	var out := FileAccess.open(String(_a["out"]).path_join("coco.json"), FileAccess.WRITE)
	out.store_string(JSON.stringify({"info": {"description": "truth layer dataset", "seed": seed_value, "count": count, "flags": flags, "truth_v": Truth.VERSION},
		"images": images, "annotations": annos, "categories": ids.map(func(k: int) -> Dictionary: return cats[k])}))
	out.close()
	print("TRUTHDATA %d images, %d annotations, %d categories -> %s" % [images.size(), annos.size(), ids.size(), String(_a["out"]).path_join("coco.json")])
	get_tree().quit(0)


func _load(path: String) -> Node3D:
	if path.begins_with("res://"):
		return (load(path) as PackedScene).instantiate()
	var doc := GLTFDocument.new()
	var st := GLTFState.new()
	var err := doc.append_from_file(path, st)
	assert(err == OK, "glb load error %d: %s" % [err, path])
	return doc.generate_scene(st, 120.0)


## Draws sample i and puts the scene in it. Returns what it drew.
func _sample(seed_value: int, i: int) -> Dictionary:
	_rng.seed = hash("truth-dataset/%d/%d" % [seed_value, i])
	var plain := _floor == null
	var fi := _rng.randi() % _ents.size()
	var focus: Dictionary = _ents[fi]
	var poses := {}
	var blocks: Array = []   # [centre on the floor, radius, height]: where the camera must not stand
	var ring := _rng.randf() * TAU
	var k := 0
	for e: Dictionary in _ents:
		var pos := Vector3.ZERO
		if e != focus:   # the others share the circle around the focus, one sector each
			var ang := ring + TAU * (k + _rng.randf_range(-0.3, 0.3)) / (_ents.size() - 1)
			var r: float = (focus["across"] + e["across"]) * 0.5 * _rng.randf_range(0.9, 1.8)
			pos = Vector3(sin(ang) * r, 0.0, cos(ang) * r)
			k += 1
			blocks.append([pos, e["across"] * 0.5, e["h"]])
		var yaw := _rng.randf() * TAU
		(e["node"] as Node3D).transform = Transform3D(Basis(Vector3.UP, yaw), pos)
		var pose := {"yaw": _deg(yaw), "pos": [_r(pos.x), _r(pos.z)]}
		if not e["clips"].is_empty():
			var ap: AnimationPlayer = e["ap"]
			var clip: String = e["clips"][_rng.randi() % e["clips"].size()]
			var t := snappedf(_rng.randf() * ap.get_animation(clip).length, 0.001)
			ap.play(clip)
			ap.pause()
			ap.seek(t, true)
			pose["clip"] = clip
			pose["t"] = t
		poses[e["name"]] = pose

	var h: float = focus["h"]
	var across: float = focus["across"]
	var shown := 0
	if not plain:
		for c: MeshInstance3D in _clutter:   # every draw happens whether it shows or not: the stream stays the same
			var on := _rng.randf() < 0.7
			var ang := _rng.randf() * TAU
			var r := across * 0.5 * _rng.randf_range(1.1, 2.4)
			var w := h * _rng.randf_range(0.1, 0.5)
			var tall := h * _rng.randf_range(0.2, 1.0)
			var col := Color.from_hsv(_rng.randf(), _rng.randf_range(0.0, 0.8), _rng.randf_range(0.1, 0.9))
			# BoxMesh is 1 m a side, CylinderMesh 1 m across and 2 m tall
			var sy := tall * (0.5 if c.mesh is CylinderMesh else 1.0)
			c.visible = on
			c.transform = Transform3D(Basis(Vector3.UP, _rng.randf() * TAU).scaled(Vector3(w, sy, w)), Vector3(sin(ang) * r, tall * 0.5, cos(ang) * r))
			(c.material_override as StandardMaterial3D).albedo_color = col
			shown += int(on)
			if on:
				blocks.append([c.position, w * 0.71, tall])

	var fov := _range("fov")
	var tanh := tan(deg_to_rad(fov * 0.5))
	var vs := get_viewport().get_visible_rect().size
	var aim := float(_a["aim"])
	var target: Vector3 = (focus["node"] as Node3D).transform * focus["mid"] + Vector3(_rng.randf_range(-1, 1) * across, _rng.randf_range(-1, 1) * h, _rng.randf_range(-1, 1) * across) * 0.5 * aim
	var dist_k := 0.0
	var dist := 0.0
	var yaw_c := 0.0
	var elev := 0.0
	var eye := Vector3.ZERO
	for attempt in 16:   # a camera standing inside the neighbour or a box shows nothing: draw again
		dist_k = _range("dist")
		dist = (maxf(h / tanh, across / (tanh * vs.x / vs.y)) * 0.5 + across * 0.5) * dist_k
		yaw_c = _rng.randf() * TAU
		elev = deg_to_rad(_range("elev"))
		eye = target + Vector3(sin(yaw_c) * cos(elev), sin(elev), cos(yaw_c) * cos(elev)) * dist
		var free := true
		for b in blocks:
			if eye.y < b[2] * 1.15 and Vector2(eye.x - b[0].x, eye.z - b[0].z).length() < b[1] * 1.15 + across * 0.1:
				free = false
		if free:
			break
	_cam.fov = fov
	_cam.far = maxf(200.0, dist * 4.0)
	_cam.look_at_from_position(eye, target)

	var sun_yaw := _rng.randf() * TAU
	var sun_pitch := _rng.randf_range(20.0, 75.0)
	var warm := _rng.randf()
	_sun.rotation = Vector3(-deg_to_rad(sun_pitch), sun_yaw, 0.0)
	_sun.light_energy = _rng.randf_range(0.5, 2.0)
	_sun.light_color = Color(0.75, 0.85, 1.0).lerp(Color(1.0, 0.85, 0.7), warm)
	_sun.directional_shadow_max_distance = dist * 3.0
	var ambient := _rng.randf_range(0.2, 0.9)
	var sky := Color.from_hsv(_rng.randf(), _rng.randf_range(0.0, 0.4), _rng.randf_range(0.3, 1.0))
	var ground := Color.from_hsv(_rng.randf(), _rng.randf_range(0.0, 0.5), _rng.randf_range(0.15, 0.8))
	_env.ambient_light_color = Color(ambient, ambient, ambient)
	_env.background_color = Color(1, 0, 1) if plain else sky
	if not plain:
		(_floor.material_override as StandardMaterial3D).albedo_color = ground
	return {"focus": focus["name"], "poses": poses, "clutter": shown,
		"cam": {"yaw": _deg(yaw_c), "elev": _deg(elev), "dist": _r(dist), "dist_k": _r(dist_k), "fov": _r(fov), "target": [_r(target.x), _r(target.y), _r(target.z)]},
		"light": {"yaw": _deg(sun_yaw), "pitch": _r(sun_pitch), "energy": _r(_sun.light_energy), "warm": _r(warm), "ambient": _r(ambient),
			"sky": sky.to_html(false), "ground": ground.to_html(false)}}


func _range(key: String) -> float:
	var lo_hi := String(_a[key]).split_floats(",")
	return _rng.randf_range(lo_hi[0], lo_hi[1 if lo_hi.size() > 1 else 0])


static func _bbox(b: Array) -> Array:   # [x0, y0, x1, y1] inclusive -> COCO [x, y, w, h]
	return [b[0], b[1], b[2] - b[0] + 1, b[3] - b[1] + 1]


static func _r(x: float) -> float:
	return snappedf(x, 0.001)


static func _deg(rad: float) -> float:
	return snappedf(rad_to_deg(rad), 0.01)
