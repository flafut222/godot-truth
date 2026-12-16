extends Node3D
## Truth over every clip of one character, no game around it: rest pose, then each clip sampled at --fps (default 30).
## One TruthFrame per pose (tag "<clip>@<t>"), then a summary per clip:
## floor_sink_cm (lowest non-tail part below the feet plane) and every never_inside rule, worst frame each.
## usage: godot --path game res://addons/truth/tools/clips.tscn -- --glb=<abs path | res://...> --parts=<parts.json>
##          --truth=<dir> [--fps=30] [--name=hero] [--clips=idle,walk | none] [--views=N | --yaws=0,90,180,270]
##          [--elev=5] [--ortho=1]
## The camera frames the model's rest bounds. --views / --yaws add shots of the rest pose, tag "view@<yaw>": yaw 0
## looks at the front (the model faces +Z), 90 at its own left side (figure facing image left, as the concept's
## left.png), from --elev degrees above; --ortho=1 makes those shots orthographic.
## It also prints TRUTHCOVER: the smallest share of the model's pixels that carry a part id and a material id.
## Needs a RenderingDevice (native GPU, or xvfb + lavapipe in WSL); exit 0 = ran, summary in <dir>/clips.json;
## exit 1 = could not start (the reason is printed as TRUTH ERROR).

var _cover := {"part": 1.0, "material": 1.0, "frames": 0, "part_at": "", "material_at": ""}


func _ready() -> void:
	var a := {"fps": "30", "name": "hero", "parts": "", "clips": "", "views": "0", "yaws": "", "elev": "5", "ortho": "0"}
	for s in OS.get_cmdline_user_args():
		if s.begins_with("--") and s.contains("="):
			a[s.get_slice("=", 0).trim_prefix("--")] = s.substr(s.find("=") + 1)
	if not (a.has("glb") and Truth.active):
		return _fail("usage: -- --glb=<file> --parts=<parts.json> --truth=<dir> (and Truth must be an autoload)")
	var model: Node3D
	if String(a["glb"]).begins_with("res://"):
		var scene := load(a["glb"]) as PackedScene
		if scene == null:
			return _fail("cannot load %s: a res:// model must be imported first (godot --headless --import), or pass the file's absolute path" % a["glb"])
		model = scene.instantiate()
	else:
		var doc := GLTFDocument.new()
		var st := GLTFState.new()
		var err := doc.append_from_file(a["glb"], st)
		if err != OK:
			return _fail("cannot read %s (error %d)" % [a["glb"], err])
		model = doc.generate_scene(st, 120.0)
	add_child(model)
	RenderingServer.set_default_clear_color(Color(1, 0, 1))   # a colour no character has: rgb vs id silhouettes can be compared
	Truth.register(model, a["name"], a["parts"])
	var cam := Camera3D.new()
	cam.fov = 35.0
	add_child(cam)
	var box := AABB()
	for m: MeshInstance3D in model.find_children("*", "MeshInstance3D", true, false):
		var b := m.global_transform * m.get_aabb()
		box = b if box.size == Vector3.ZERO else box.merge(b)
	var mid := box.get_center()
	# far enough for the height and for the widest side a turntable shows, plus the near half of the model
	var across := Vector2(box.size.x, box.size.z).length()
	var tanh := tan(deg_to_rad(cam.fov * 0.5))
	var aspect := float(get_viewport().get_visible_rect().size.x) / get_viewport().get_visible_rect().size.y
	var away := Vector3(2.2, 0.45, 4.6).normalized() * (maxf(box.size.y / tanh, across / (tanh * aspect)) * 0.5 * 1.15 + across * 0.5)
	cam.look_at_from_position(mid + away, mid)
	cam.current = true
	var env := Environment.new()   # grey ambient: without it the magenta clear colour lights the model
	env.background_mode = Environment.BG_CLEAR_COLOR
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.6, 0.6, 0.6)
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	cam.environment = env
	var light := DirectionalLight3D.new()
	light.rotation_degrees = Vector3(-40, -35, 0)
	add_child(light)
	for m in model.find_children("*_hard", "MeshInstance3D", true, false):
		(m as MeshInstance3D).visible = false   # a proxy mesh for the geometry rules only: never drawn, so it gets no pixels
	var aps := model.find_children("*", "AnimationPlayer", true, false)
	var ap: AnimationPlayer = aps[0] if aps.size() > 0 else null
	if ap != null:
		ap.stop()
	var fps := float(a["fps"])
	var summary := {}
	await _pose("rest", 0.0, summary)
	var yaws: Array = []
	for v in int(a["views"]):
		yaws.append(360.0 * v / int(a["views"]))
	for y in String(a["yaws"]).split(",", false):
		yaws.append(float(y))
	if int(a["ortho"]) != 0 and not yaws.is_empty():
		cam.projection = Camera3D.PROJECTION_ORTHOGONAL
		cam.size = maxf(box.size.y, across / aspect) * 1.15
	var elev := deg_to_rad(float(a["elev"]))
	for deg: float in yaws:
		var dir := Vector3(sin(deg_to_rad(deg)) * cos(elev), sin(elev), cos(deg_to_rad(deg)) * cos(elev))
		cam.look_at_from_position(mid + dir * away.length(), mid)
		await _pose("view", deg, summary)
	cam.projection = Camera3D.PROJECTION_PERSPECTIVE
	cam.look_at_from_position(mid + away, mid)
	if ap != null:
		var want: PackedStringArray = String(a["clips"]).split(",", false)
		for clip in ap.get_animation_list():
			if clip == &"RESET" or (not want.is_empty() and not want.has(String(clip))):
				continue
			var dur := ap.get_animation(clip).length
			var n := maxi(1, roundi(dur * fps))
			ap.play(clip)
			ap.pause()
			for f in n + 1:
				var t := dur * f / n
				# jump clips: the floor counts only at t=0 and in the last 0.05 s, the game lifts the body
				model.set_meta(&"truth_on_floor", not (String(clip).containsn("jump") and t > 0.0 and t < dur - 0.05))
				model.set_meta(&"truth_anim", {"clip": String(clip), "t": snappedf(t, 0.0001), "len": snappedf(dur, 0.0001), "phase": snappedf(t / dur if dur > 0.0 else 0.0, 0.0001)})
				ap.seek(dur * f / n, true)
				await _pose(String(clip), dur * f / n, summary)
	summary["_cover"] = _cover
	print("TRUTHCOVER part %.4f material %.4f (worst of %d frames: %s, %s)" % [_cover["part"], _cover["material"], _cover["frames"], _cover["part_at"], _cover["material_at"]])
	var out := FileAccess.open(Truth.out_dir.path_join("clips.json"), FileAccess.WRITE)
	out.store_string(JSON.stringify(summary, " "))
	out.close()
	for clip in summary:
		if clip == "_cover":
			continue
		var line := "TRUTHCLIPS %s %d frames" % [clip, summary[clip]["frames"]]
		for k in summary[clip]:
			if k != "frames":
				line += " %s %.2f@%.2f" % [k, summary[clip][k]["cm"], summary[clip][k]["t"]]
		print(line)
	get_tree().quit(0)


## A run that cannot start says why and ends with exit code 1, so a script waiting on it never hangs.
func _fail(why: String) -> void:
	printerr("TRUTH ERROR clips: ", why)
	get_tree().quit(1)


func _pose(clip: String, t: float, summary: Dictionary) -> void:
	Truth.tag = "%s@%.3f" % [clip, t]
	var rec: Dictionary = await Truth.frame_written
	while rec["tag"] != Truth.tag:
		rec = await Truth.frame_written
	var ent: String = rec["entities"][0]["name"]
	var e0: Dictionary = rec["entities"][0]
	var px := 0
	for p in e0["parts"]:
		px += p.get("px", 0)
	var mpx := 0
	for m in e0.get("materials", []):
		mpx += m.get("px", 0)
	var all: int = px + rec.get("unknown_px", 0)
	if all > 0:
		_cover["frames"] += 1
		if float(px) / all < _cover["part"]:
			_cover["part"] = float(px) / all
			_cover["part_at"] = rec["tag"]
		if e0.has("materials") and float(mpx) / all < _cover["material"]:
			_cover["material"] = float(mpx) / all
			_cover["material_at"] = rec["tag"]
	var geo: Dictionary = rec.get("geo", {}).get(ent, {})
	if not summary.has(clip):
		summary[clip] = {"frames": 0}
	var s: Dictionary = summary[clip]
	s["frames"] += 1
	var sink := 0.0
	var where := ""
	for p in Truth.parts_of(ent):
		if rec["entities"][0].get("on_floor", true) and p["class"] != "tail" and geo.get("low_cm", {}).has(p["name"]) and -geo["low_cm"][p["name"]] > sink:
			sink = -geo["low_cm"][p["name"]]
			where = p["name"]
	_worst(s, "floor_sink_cm", sink, t, where)
	for r in geo.get("inside_cm", {}):
		_worst(s, r, geo["inside_cm"][r], t, "")


func _worst(s: Dictionary, key: String, cm: float, t: float, where: String) -> void:
	if not s.has(key) or cm > s[key]["cm"]:
		s[key] = {"cm": cm, "t": snappedf(t, 0.001), "where": where}
