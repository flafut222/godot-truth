extends Node
## Truth: the engine's ground truth per captured frame (Godot's missing "Perception" layer). Stock Godot 4, no binaries.
## Autoload; does nothing unless started: `-- --truth=<dir>` on the command line, or Truth.start({...}) from a tool.
##
## Per captured frame it writes one TruthFrame line to <dir>/truth.jsonl and (every --truth-png=N frames) the ID image
## <dir>/id/<frame>.png: R = entity id, G = part id, B = material id (0 = none), A = 255 on geometry, 0 elsewhere;
## exact, no anti-aliasing. Material ids come from the entity's material mask (parts.json "materials" +
## "material_mask": one PNG, or one per surface material; see truth_parts.gd), sampled per pixel.
##   - entities: Truth.register(node, name, parts_json) or nodes in group "truth_entity" (meta truth_name, truth_parts)
##   - state: node.qa_state() if it exists, plus transform; CharacterBody3D adds velocity and on_floor
##   - per part: px (visible), box, solo_px/solo_box (as if nothing hid it), vis = px / solo_px, occ {entity.part: px}
##   - per material (entities with a mask): px, box
##   - geo: clipping measured on the skinned, part-labelled geometry itself (truth_geo.gd): cm inside / below floor,
##     and how far a part stepped or popped since the last frame. A run without a RenderingDevice gets the floor,
##     step and pop from the CPU (truth_skin.gd). geo.<entity>.worst names the worst part of each.
##   - anim: {clip, t, len, phase} of the entity's AnimationTree state machine or playing AnimationPlayer
## How: twin instances of every tracked mesh live in a private scenario (the game world is never touched), sharing the
## source skeleton; an ID viewport and a coverage viewport (one additive bit per part, stencil keeps it idempotent)
## follow the active camera; one compute pass reduces both to the per-part numbers. Needs a RenderingDevice
## (Forward+/Mobile; under xvfb + lavapipe in WSL). With --headless it writes state, anim and the CPU geo checks
## (low_cm, step_cm, pop_cm): no pixels, no never_inside.
##
## Flags: --truth=<dir> --truth-every=N (capture every Nth drawn frame, default 1) --truth-png=N (ID png every Nth
## captured frame, 0 = never, default 1) --truth-res=WxH (default: the window) --truth-seed=S (seeds the global RNG)
## --truth-geo=N (geometric checks every Nth captured frame, 0 = never, default 1) --truth-frames=N (quit after N)
## --truth-rgb=N: also save the window's own picture every Nth captured frame to <dir>/rgb/<frame>.png (capture mode;
## the same frame as the ID image by construction: labelled pairs for a detector)
## --truth-live=1: real-time mode. Readbacks are asynchronous (a record is written 2-3 frames after its frame, same
## content; the last few frames before exit are dropped) and ID pngs default to off. Capture mode (the default) reads
## back in the same frame: use it under Movie Maker (--write-movie + --fixed-fps), where frame time does not matter.
## --truth-rules=<json>: scene rules {entity name: [rules]}, added to those of the entity's parts.json (add_rules()).
## --truth-lod0=1: the game draws every mesh at full detail. The ID image is always the full mesh, so without this a
## far-away model, drawn by the game at a lower LOD, differs from its labels by a few silhouette pixels (under 1%).

signal frame_written(frame: Dictionary)

const TruthParts := preload("truth_parts.gd")   # preloaded, not global classes: the addon adds one name, the Truth autoload
const TruthGeo := preload("truth_geo.gd")
const TruthSkin := preload("truth_skin.gd")
const VERSION := 1
const MAX_SLOTS := 64      # (entity, part) pairs with pixel stats
const COV_BITS := 33       # of those, the first 33 also get coverage bits (11 per RGB16F channel)
const SLOT_WORDS := 10
const LAYER_ID := 1
const LAYER_COV := 2
const MAT_ROWS := 8        # entities with material pixel counts
const MAT_IDS := 32        # material ids 0..31 (TruthParts.MAX_MATERIAL_ID + 1)
const MAT_WORDS := 5       # px and box per (entity, material)

const ID_SHADER := """
shader_type spatial;
render_mode unshaded, shadows_disabled, fog_disabled, %s;
uniform vec3 id;
void fragment() { ALBEDO = id; }
"""
const ID_MASK_SHADER := """
shader_type spatial;
render_mode unshaded, shadows_disabled, fog_disabled, %s;
uniform vec3 id;
uniform sampler2D mask : filter_nearest, repeat_disable;
uniform float lin[32];
void fragment() { ALBEDO = vec3(id.rg, lin[min(int(textureLod(mask, UV, 0.0).r * 255.0 + 0.5), 31)]); }
"""
const COV_SHADER := """
shader_type spatial;
render_mode unshaded, shadows_disabled, fog_disabled, blend_add, depth_test_disabled, cull_disabled;
stencil_mode read, write, compare_not_equal, %d;
uniform vec3 bits;
void fragment() { ALBEDO = bits; ALPHA = 1.0; }
"""
const REDUCE_GLSL := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D id_tex;
layout(set = 0, binding = 1) uniform sampler2D cov_tex;
layout(set = 0, binding = 2, std430) restrict readonly buffer Lut { uint lut[]; };
layout(set = 0, binding = 3, std430) restrict buffer Stats { uint s[]; };
layout(push_constant, std430) uniform Params { uint w; uint h; uint nslots; uint ncov; } p;
void box(uint base, uvec2 q) {
	atomicAdd(s[base], 1u);
	atomicMin(s[base + 1u], q.x); atomicMin(s[base + 2u], q.y);
	atomicMax(s[base + 3u], q.x); atomicMax(s[base + 4u], q.y);
}
void main() {
	uvec2 q = gl_GlobalInvocationID.xy;
	if (q.x >= p.w || q.y >= p.h) return;
	vec4 c = texelFetch(id_tex, ivec2(q), 0);
	uint slot = 0u;
	if (c.a > 0.5) {
		uint l = lut[(uint(c.r * 255.0 + 0.5) << 8u) | uint(c.g * 255.0 + 0.5)];
		slot = l & 0xFFFFu;
		if (slot == 0u) atomicAdd(s[0], 1u); else box(2u + (slot - 1u) * 10u, q);
		if ((l >> 16u) != 0u) box(MATBASEu + ((l >> 16u) - 1u) * 160u + min(uint(c.b * 255.0 + 0.5), 31u) * 5u, q);
	} else {
		atomicAdd(s[1], 1u);
	}
	if (p.ncov == 0u) return;
	vec4 v = texelFetch(cov_tex, ivec2(q), 0);
	uvec3 bits = uvec3(v.rgb * 2048.0 + 0.5);
	for (uint b = 0u; b < p.ncov; b++) {
		if (((bits[b / 11u] >> (b % 11u)) & 1u) == 0u) continue;
		box(2u + b * 10u + 5u, q);
		if (slot != b + 1u && slot != 0u) atomicAdd(s[2u + p.nslots * 10u + b * p.nslots + (slot - 1u)], 1u);
	}
}
"""

var active := false
var out_dir := ""
var every := 1
var png_every := 1
var geo_every := 1
var max_frames := 0
var live := false
var rgb_every := 0
var res := Vector2i.ZERO
var seed_value := 0
var tag := ""                      # copied into each TruthFrame (scenario step, turntable shot...)
var camera: Camera3D = null        # override; default: the root viewport's active camera
var last_frame := {}
var frames_written := 0
var cost_usec := PackedInt64Array()  # CPU microseconds spent by the layer per captured frame (sync + reduce + write)

var _pending: Array = []           # [{node, name, parts_json}] registered while dormant or not yet built
var _entities: Array = []          # [{id, name, node, parts: TruthParts, twins: [RID], slots: {part: slot}}]
var _slots: Array = []             # slot -> [entity id, part id]
var _mat_rows := 0                 # material count rows handed out (an entity keeps its row for the run)
var _world: World3D
var _vp_id: SubViewport
var _vp_cov: SubViewport
var _cam_id: Camera3D
var _cam_cov: Camera3D
var _mats: Array = []              # keep materials and shaders alive
var _id_shaders := {}
var _jsonl: FileAccess
var _drawn := 0
var _rd: RenderingDevice
var _shader: RID
var _pipeline: RID
var _lut: RID
var _stats: RID
var _sampler: RID
var _stats_init := PackedByteArray()
var _lut_dirty := true
var _uset: RID
var _uset_key: Array = []
var _capturing := false
var _t0 := 0
var _frames_begun := 0
var _t_pre_end := 0
var _geo: TruthGeo
var _skin: TruthSkin               # floor and motion on the CPU, when there is no RenderingDevice
var _headless_due := false
var _tm := {"sync": 0, "post": 0, "async": 0, "write": 0, "geo": 0, "png": 0}   # main-thread usec totals per stage
var _gpu_ms := 0.0                 # summed GPU render time of the two truth viewports (Godot's own measure)
var _queue: Array = []             # records waiting for their readbacks, in frame order
var _png_tasks: Array = []
var _wall0 := 0
var _wall1 := 0
var _meta_entities: Array = []     # every entity seen in this run, for meta.json
var _last_id := 0
var _scene_rules := {}             # entity name -> [rules] from --truth-rules / add_rules()
var _wr_thread: Thread             # live mode: the records become json and reach the disk off the main thread
var _wr_mutex := Mutex.new()
var _wr_sem := Semaphore.new()
var _wr_recs: Array = []
var _wr_quit := false
var _stopping := false


func _ready() -> void:
	process_priority = 1000
	var opts := {}
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--truth="): opts["dir"] = a.trim_prefix("--truth=")
		elif a.begins_with("--truth-every="): opts["every"] = int(a.trim_prefix("--truth-every="))
		elif a.begins_with("--truth-png="): opts["png"] = int(a.trim_prefix("--truth-png="))
		elif a.begins_with("--truth-geo="): opts["geo"] = int(a.trim_prefix("--truth-geo="))
		elif a.begins_with("--truth-frames="): opts["frames"] = int(a.trim_prefix("--truth-frames="))
		elif a.begins_with("--truth-seed="): opts["seed"] = int(a.trim_prefix("--truth-seed="))
		elif a.begins_with("--truth-rgb="): opts["rgb"] = int(a.trim_prefix("--truth-rgb="))
		elif a.begins_with("--truth-live="): opts["live"] = int(a.trim_prefix("--truth-live=")) != 0
		elif a.begins_with("--truth-lod0="): opts["lod0"] = int(a.trim_prefix("--truth-lod0=")) != 0
		elif a.begins_with("--truth-rules="): opts["rules"] = a.trim_prefix("--truth-rules=")
		elif a.begins_with("--truth-res="):
			var wh := a.trim_prefix("--truth-res=").split("x")
			opts["res"] = Vector2i(int(wh[0]), int(wh[1]))
	if opts.has("dir"):
		start(opts)


## A tracked object: every MeshInstance3D under `node` is labelled with this entity and its parts.json part ids.
## An entity registered inside another one (a held bow, a rider's saddle bag) is carved out of the outer one: its
## meshes carry its own id and take no part in the outer entity's rules. Register it before the outer one's first
## captured frame; later, the outer entity has already claimed those meshes and the call is refused.
func register(node: Node3D, entity_name: String, parts_json: String = "") -> void:
	for e in _entities:
		if (e["node"] as Node).is_ancestor_of(node):
			push_error("TRUTH %s: registered after %s, which contains it, was captured; it stays part of %s" % [entity_name, e["name"], e["name"]])
			return
	_pending.append({"node": node, "name": entity_name, "parts_json": parts_json})


## Rules of the scene, on top of the ones in an entity's parts.json: the place for a rule about two entities, such
## as {"name": "rider_not_in_mount", "kind": "never_inside", "a": ["*"], "b": ["*"], "b_entity": "mount", "max_cm": 2}.
## They belong to `entity_name` (the A side) and are judged by check.py like its own. Call before its first frame.
func add_rules(entity_name: String, rules: Array) -> void:
	assert(_entity_named(entity_name).is_empty(), "Truth.add_rules: %s is already captured" % entity_name)
	_scene_rules[entity_name] = _scene_rules.get(entity_name, []) + rules


func start(opts: Dictionary) -> void:
	assert(not active, "Truth already started")
	out_dir = opts["dir"]
	every = maxi(1, opts.get("every", 1))
	live = opts.get("live", false)
	png_every = opts.get("png", 0 if live else 1)
	geo_every = opts.get("geo", 1)
	max_frames = opts.get("frames", 0)
	rgb_every = opts.get("rgb", 0)
	if rgb_every > 0:
		DirAccess.make_dir_recursive_absolute(opts["dir"].path_join("rgb"))
	res = opts.get("res", Vector2i.ZERO)
	seed_value = opts.get("seed", 0)
	seed(seed_value)
	if opts.has("rules"):
		var j: Variant = JSON.parse_string(FileAccess.get_file_as_string(opts["rules"]))
		assert(j is Dictionary, "--truth-rules needs a json object {entity name: [rules]}: " + opts["rules"])
		for k in j:
			add_rules(k, j[k])
	if opts.get("lod0", false):   # the labels are the full mesh: make the game draw that one too
		get_tree().root.mesh_lod_threshold = 0.0
	DirAccess.make_dir_recursive_absolute(out_dir.path_join("id"))
	_jsonl = FileAccess.open(out_dir.path_join("truth.jsonl"), FileAccess.WRITE)
	assert(_jsonl != null, "Truth cannot write " + out_dir)
	_rd = RenderingServer.get_rendering_device()
	active = true
	if live:
		_wr_thread = Thread.new()
		_wr_thread.start(_writer)
	if geo_every > 0 and _rd == null:
		var nat := _native()
		if nat != null:
			_geo = TruthGeo.new(null, nat)
		else:
			_skin = TruthSkin.new()
	if _rd != null:
		_setup_render()
		_geo = TruthGeo.new(_rd)
		RenderingServer.frame_pre_draw.connect(_pre_draw)
		RenderingServer.frame_post_draw.connect(_post_draw)
	print("TRUTH on: %s every=%d png=%d geo=%d seed=%d %s %s" % [out_dir, every, png_every, geo_every, seed_value,
		"live" if live else "capture", "pixels+geo" if _rd != null else ("state + native geo (no RenderingDevice)" if _geo != null else "state + floor and motion (no RenderingDevice, no native library)")])


## The native library for a run without a graphics card (native/truth_native.c), or null when it is not built for
## this platform: then truth_skin.gd gives the floor and motion, and never_inside is skipped.
func _native() -> Object:
	const CFG := "res://addons/truth/native/truth_native.cfg"
	if not ClassDB.class_exists("TruthNative"):
		var cf := ConfigFile.new()
		if cf.load(CFG) != OK:
			return null
		var lib: String = cf.get_value("libraries", "%s.%s" % [OS.get_name().to_lower(), Engine.get_architecture_name()], "")
		if lib == "" or not FileAccess.file_exists(lib):
			return null
		if GDExtensionManager.load_extension(CFG) != GDExtensionManager.LOAD_STATUS_OK:
			return null
	return ClassDB.instantiate("TruthNative")


func stop() -> void:
	if not active or _stopping:
		return
	_stopping = true
	# Live readbacks are 2-3 frames behind, and freeing their buffers with callbacks still owed crashes the engine at
	# quit (access violation, 16 Dec). One blocking readback makes the device deliver every one in flight, here.
	if live and _rd != null and not _queue.is_empty():
		_rd.buffer_get_data(_stats, 0, 4)
	active = false
	_stopping = false
	if _wr_thread != null:
		_wr_mutex.lock()
		_wr_quit = true
		_wr_mutex.unlock()
		_wr_sem.post()
		_wr_thread.wait_to_finish()
		_wr_thread = null
		_wr_quit = false
	for t in _png_tasks:
		WorkerThreadPool.wait_for_task_completion(t)
	_png_tasks.clear()
	if _jsonl != null:
		_jsonl.close()
	_write_meta()
	if _rd != null:
		RenderingServer.frame_pre_draw.disconnect(_pre_draw)
		RenderingServer.frame_post_draw.disconnect(_post_draw)
	for e in _entities:
		_free_entity(e)
	_entities.clear()
	if _geo != null:
		_geo.free_all()
	if _skin != null:
		_skin.free_all()
	for rid in [_pipeline, _shader, _lut, _stats, _sampler]:
		if rid.is_valid():
			_rd.free_rid(rid)
	for vp in [_vp_id, _vp_cov]:
		if vp != null:
			vp.queue_free()
	var n := maxi(1, frames_written) * 1000.0
	print("TRUTH off: %d frames (%d dropped), layer CPU ms/frame p50 %.2f p99 %.2f max %.2f; mean sync %.3f post %.3f (geo %.3f, png %.3f) async %.3f write %.3f; GPU ms/frame %.3f; CPU-skinned verts/frame %d; wall ms/frame %.1f" % [frames_written,
		_queue.size(), cost_ms(0.5), cost_ms(0.99), cost_ms(1.0), _tm["sync"] / n, _tm["post"] / n, _tm["geo"] / n, _tm["png"] / n, _tm["async"] / n, _tm["write"] / n, _gpu_ms / maxi(1, frames_written), (_skin.skinned if _skin != null else 0) / maxi(1, frames_written), (_wall1 - _wall0) / 1000.0 / maxi(1, frames_written - 2)])


func _exit_tree() -> void:
	stop()


func cost_ms(q: float) -> float:
	if cost_usec.is_empty():
		return 0.0
	var a := Array(cost_usec)
	a.sort()
	return a[mini(a.size() - 1, int(q * a.size()))] / 1000.0


func _process(_dt: float) -> void:
	if active and _rd == null:   # headless: no draw signals worth trusting, one state-only record per frame
		_drawn += 1
		if (_drawn - 1) % every == 0:
			_headless_frame.call_deferred()   # after this frame's skeleton updates, which are deferred too


func _headless_frame() -> void:
	if not active:
		return
	var t0 := Time.get_ticks_usec()
	_adopt()
	var rec := _record()
	if _geo != null and rec["frame"] % geo_every == 0:
		rec["geo"] = {}
		_geo.measure(_entities, false, func(entity: String, d: Dictionary) -> void:
			rec["geo"][entity] = d)
	elif _skin != null and rec["frame"] % geo_every == 0:
		rec["geo"] = {}
		for e in _entities:
			rec["geo"][e["name"]] = _skin.measure(e, true, true)
	_write({"rec": rec, "wait": 0, "usec": Time.get_ticks_usec() - t0})


# ---------------------------------------------------------------- entities

func _adopt() -> void:
	for n in get_tree().get_nodes_in_group(&"truth_entity"):
		if not n.has_meta(&"truth_adopted"):
			n.set_meta(&"truth_adopted", true)
			register(n, n.get_meta(&"truth_name", String(n.name)), n.get_meta(&"truth_parts", ""))
	if _pending.is_empty():
		return
	_pending.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return String(a["name"]) < String(b["name"]))
	for p in _pending:
		var node: Node3D = p["node"]
		if not is_instance_valid(node) or not node.is_inside_tree():
			continue
		_last_id += 1   # never reused within a run, also after an entity left
		var e := {"id": _last_id, "name": p["name"], "node": node, "twins": [], "slots": {}, "parts": null, "mat_row": -1}
		assert(e["id"] <= 255, "at most 255 truth entities")
		var t0 := Time.get_ticks_msec()
		var tp := TruthParts.new()
		var inner: Array = []   # entities inside this one keep their own meshes
		for q in _pending + _entities:
			if is_instance_valid(q["node"]) and node.is_ancestor_of(q["node"]):
				inner.append(q["node"])
		tp.build(node, TruthParts.read_spec(p["parts_json"]), inner)
		tp.rules = tp.rules + _scene_rules.get(p["name"], [])
		e["parts"] = tp
		if not tp.materials.is_empty() and _mat_rows < MAT_ROWS:
			e["mat_row"] = _mat_rows
			_mat_rows += 1
		if _rd != null:
			_make_twins(e)
		if _geo != null:
			_geo.add_entity(e)
		if _skin != null:
			_skin.add_entity(e)
		_entities.append(e)
		_meta_entities.append({"id": e["id"], "name": e["name"], "asset": tp.asset, "parts": tp.parts, "rules": tp.rules,
			"tris": tp.tris_total, "unlabelled_tris": tp.unlabelled_tris, "materials": tp.materials, "material_mask": tp.mask_file})
		node.tree_exiting.connect(_drop.bind(e), CONNECT_ONE_SHOT)
		if tp.unlabelled_tris > 0:
			push_error("TRUTH %s: %d of %d triangles match no part in %s" % [e["name"], tp.unlabelled_tris, tp.tris_total, p["parts_json"]])
		print("TRUTH entity %d %s: %d parts, %d materials, %d tris, %d verts, built in %d ms" % [e["id"], e["name"], tp.parts.size(), tp.materials.size(), tp.tris_total, tp.v_pos.size(), Time.get_ticks_msec() - t0])
	_pending.clear()
	_lut_dirty = true


func _drop(e: Dictionary) -> void:
	_free_entity(e)
	_entities.erase(e)   # ids of the others stay; the id is not reused within a run


func _free_entity(e: Dictionary) -> void:
	for t in e["twins"]:
		RenderingServer.free_rid(t["rid"])
	e["twins"] = []
	if _geo != null:
		_geo.remove_entity(e)
	if _skin != null:
		_skin.remove_entity(e)


func _id_material(entity: int, part: int, cull: int, mask: Texture2D) -> ShaderMaterial:
	var key := [cull, mask != null]
	if not _id_shaders.has(key):
		var sh := Shader.new()
		sh.code = (ID_SHADER if mask == null else ID_MASK_SHADER) % ["cull_disabled" if cull == BaseMaterial3D.CULL_DISABLED else ("cull_front" if cull == BaseMaterial3D.CULL_FRONT else "cull_back")]
		_id_shaders[key] = sh
	var m := ShaderMaterial.new()
	m.shader = _id_shaders[key]
	var lin := Color8(entity, part, 0).srgb_to_linear()   # the viewport writes sRGB: hand it linear, get the exact byte back
	m.set_shader_parameter(&"id", Vector3(lin.r, lin.g, lin.b))
	if mask != null:
		var tab := PackedFloat32Array()
		for i in MAT_IDS:
			tab.append(Color8(i, 0, 0).srgb_to_linear().r)
		m.set_shader_parameter(&"mask", mask)
		m.set_shader_parameter(&"lin", tab)
	_mats.append(m)
	return m


func _cov_material(slot: int) -> ShaderMaterial:
	var sh := Shader.new()
	sh.code = COV_SHADER % (slot + 1)
	var m := ShaderMaterial.new()
	m.shader = sh
	m.render_priority = slot - 100   # all draws of one part are contiguous, so the stencil test counts it once per pixel
	var bits := Vector3.ZERO
	bits[slot / 11] = float(1 << (slot % 11)) / 2048.0
	m.set_shader_parameter(&"bits", bits)
	_mats.append(m)
	return m


func _make_twins(e: Dictionary) -> void:
	var tp: TruthParts = e["parts"]
	var scenario := _world.scenario
	for piece in tp.pieces:
		var src: MeshInstance3D = piece["src"]
		var twin: ArrayMesh = piece["twin"]
		if twin.get_surface_count() == 0:
			continue
		var skel_rid := RID()
		if piece["skinned"] and src.get_skin_reference() != null:
			skel_rid = src.get_skin_reference().get_skeleton()
		for layer in [LAYER_ID, LAYER_COV]:
			var rid := RenderingServer.instance_create2(twin.get_rid(), scenario)
			RenderingServer.instance_set_layer_mask(rid, layer)
			RenderingServer.instance_geometry_set_cast_shadows_setting(rid, RenderingServer.SHADOW_CASTING_SETTING_OFF)
			if skel_rid.is_valid():
				RenderingServer.instance_attach_skeleton(rid, skel_rid)
			var any := false
			for s in twin.get_surface_count():
				var part: int = piece["surf_part"][s]
				if not e["slots"].has(part) and _slots.size() < MAX_SLOTS:
					e["slots"][part] = _slots.size()
					_slots.append([e["id"], part])
				var mat: ShaderMaterial = null
				if layer == LAYER_ID:
					mat = _id_material(e["id"], part, piece["surf_cull"][s], piece["surf_mask"][s])
				elif e["slots"].get(part, COV_BITS) < COV_BITS:
					mat = _cov_material(e["slots"][part])
				if mat != null:
					RenderingServer.instance_set_surface_override_material(rid, s, mat.get_rid())
					any = true
				else:
					RenderingServer.instance_set_surface_override_material(rid, s, _hidden_material().get_rid())
			e["twins"].append({"rid": rid, "src": src, "xf": Transform3D(), "vis": true, "first": true, "used": any})
	if _slots.size() >= MAX_SLOTS:
		push_warning("TRUTH: more than %d (entity, part) pairs; the rest get ids but no pixel stats" % MAX_SLOTS)


var _hidden: ShaderMaterial
func _hidden_material() -> ShaderMaterial:
	if _hidden == null:
		var sh := Shader.new()
		sh.code = "shader_type spatial;\nrender_mode unshaded;\nvoid vertex() { POSITION = vec4(2.0, 2.0, 2.0, 1.0); }\n"
		_hidden = ShaderMaterial.new()
		_hidden.shader = sh
	return _hidden


# ---------------------------------------------------------------- render side

func _setup_render() -> void:
	_world = World3D.new()
	var env := Environment.new()
	env.background_mode = Environment.BG_CLEAR_COLOR
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	env.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	_vp_id = _viewport(false, LAYER_ID, env)
	_vp_cov = _viewport(true, LAYER_COV, env)
	_cam_id = _vp_id.get_child(0)
	_cam_cov = _vp_cov.get_child(0)
	var src := RDShaderSource.new()
	src.source_compute = REDUCE_GLSL.replace("MATBASE", str(2 + MAX_SLOTS * SLOT_WORDS + COV_BITS * MAX_SLOTS))
	var spirv := _rd.shader_compile_spirv_from_source(src)
	assert(spirv.compile_error_compute == "", "TRUTH reduce shader: " + spirv.compile_error_compute)
	_shader = _rd.shader_create_from_spirv(spirv)
	_pipeline = _rd.compute_pipeline_create(_shader)
	var lut := PackedByteArray()
	lut.resize(65536 * 4)
	_lut = _rd.storage_buffer_create(lut.size(), lut)
	var mat0 := 2 + MAX_SLOTS * SLOT_WORDS + COV_BITS * MAX_SLOTS
	var words := mat0 + MAT_ROWS * MAT_IDS * MAT_WORDS
	var init := PackedInt32Array()
	init.resize(words)
	init.fill(0)
	for sl in MAX_SLOTS:
		for o in [1, 2, 6, 7]:
			init[2 + sl * SLOT_WORDS + o] = -1   # 0xFFFFFFFF: box minimums
	for m in MAT_ROWS * MAT_IDS:
		init[mat0 + m * MAT_WORDS + 1] = -1
		init[mat0 + m * MAT_WORDS + 2] = -1
	_stats_init = init.to_byte_array()
	_stats = _rd.storage_buffer_create(_stats_init.size(), _stats_init)
	var ss := RDSamplerState.new()
	_sampler = _rd.sampler_create(ss)


func _viewport(hdr: bool, layer: int, env: Environment) -> SubViewport:
	var vp := SubViewport.new()
	vp.world_3d = _world
	vp.transparent_bg = true
	vp.msaa_3d = Viewport.MSAA_DISABLED
	vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
	vp.use_taa = false
	vp.use_debanding = false
	vp.use_hdr_2d = hdr
	vp.scaling_3d_scale = 1.0
	vp.positional_shadow_atlas_size = 0
	vp.gui_disable_input = true
	vp.render_target_update_mode = SubViewport.UPDATE_DISABLED
	RenderingServer.viewport_set_measure_render_time(vp.get_viewport_rid(), true)
	var cam := Camera3D.new()
	cam.environment = env
	cam.cull_mask = layer
	vp.add_child(cam)
	add_child(vp)
	cam.current = true
	return vp


func _pre_draw() -> void:
	_capturing = false
	if not active:
		return
	_drawn += 1
	if (_drawn - 1) % every != 0:
		_vp_id.render_target_update_mode = SubViewport.UPDATE_DISABLED
		_vp_cov.render_target_update_mode = SubViewport.UPDATE_DISABLED
		return
	_t0 = Time.get_ticks_usec()
	_adopt()
	var cam := camera if camera != null else get_viewport().get_camera_3d()
	if cam == null or not cam.is_inside_tree():
		return
	var size := res if res != Vector2i.ZERO else Vector2i(cam.get_viewport().get_visible_rect().size)
	for pair in [[_vp_id, _cam_id], [_vp_cov, _cam_cov]]:
		var vp: SubViewport = pair[0]
		var c: Camera3D = pair[1]
		if vp.size != size:
			vp.size = size
		vp.render_target_update_mode = SubViewport.UPDATE_ONCE
		c.global_transform = cam.global_transform
		c.projection = cam.projection
		c.keep_aspect = cam.keep_aspect
		c.fov = cam.fov
		c.size = cam.size
		c.near = cam.near
		c.far = cam.far
		c.h_offset = cam.h_offset
		c.v_offset = cam.v_offset
		c.frustum_offset = cam.frustum_offset
	for e in _entities:
		for t in e["twins"]:
			var src: MeshInstance3D = t["src"]
			var vis: bool = src.is_visible_in_tree() and t["used"]
			var xf := src.global_transform
			if t["first"] or vis != t["vis"]:
				RenderingServer.instance_set_visible(t["rid"], vis)
				t["vis"] = vis
			if t["first"] or xf != t["xf"]:
				RenderingServer.instance_set_transform(t["rid"], xf)
				t["xf"] = xf
			t["first"] = false
	_capturing = true
	_t_pre_end = Time.get_ticks_usec()
	_tm["sync"] += _t_pre_end - _t0


func _post_draw() -> void:
	if not _capturing:
		return
	_capturing = false
	var t1 := Time.get_ticks_usec()
	var rec := _record()
	var job := {"rec": rec, "wait": 0, "usec": _t_pre_end - _t0}
	_queue.append(job)
	var cam := camera if camera != null else get_viewport().get_camera_3d()
	rec["cam"] = {"xf": _xf(cam.global_transform), "proj": cam.projection, "fov": _r(cam.fov), "size": _r(cam.size),
		"near": _r(cam.near), "far": _r(cam.far), "px": [_vp_id.size.x, _vp_id.size.y]}
	for vp in [_vp_id, _vp_cov]:
		_gpu_ms += RenderingServer.viewport_get_measured_render_time_gpu(vp.get_viewport_rid())
	var ncov := mini(_slots.size(), COV_BITS)
	if _dispatch_reduce(ncov):
		if live:
			job["wait"] += 1
			_rd.buffer_get_data_async(_stats, func(bytes: PackedByteArray) -> void:
				var t := Time.get_ticks_usec()
				_apply_stats(rec, bytes.to_int32_array(), ncov)
				_arrived(job, t))
		else:
			_apply_stats(rec, _rd.buffer_get_data(_stats).to_int32_array(), ncov)
	var t_geo := Time.get_ticks_usec()
	if geo_every > 0 and rec["frame"] % geo_every == 0:
		rec["geo"] = {}
		job["wait"] += _geo.measure(_entities, live, func(entity: String, d: Dictionary) -> void:
			var t := Time.get_ticks_usec()
			rec["geo"].get_or_add(entity, {}).merge(d)
			if live:
				_arrived(job, t))
		if not live:
			job["wait"] = 0
	var t_png := Time.get_ticks_usec()
	_tm["geo"] += t_png - t_geo
	if png_every > 0 and rec["frame"] % png_every == 0:
		var path := out_dir.path_join("id/%06d.png" % rec["frame"])
		rec["id_png"] = "id/%06d.png" % rec["frame"]
		if live:
			var size := _vp_id.size
			job["wait"] += 1
			_rd.texture_get_data_async(RenderingServer.texture_get_rd_texture(_vp_id.get_texture().get_rid()), 0, func(bytes: PackedByteArray) -> void:
				var t := Time.get_ticks_usec()
				var img := Image.create_from_data(size.x, size.y, false, Image.FORMAT_RGBA8, bytes)
				_save_png(img, path)
				_arrived(job, t))
		else:
			_save_png(_vp_id.get_texture().get_image(), path)
	if rgb_every > 0 and not live and rec["frame"] % rgb_every == 0:
		rec["rgb_png"] = "rgb/%06d.png" % rec["frame"]
		cam.get_viewport().get_texture().get_image().save_png(out_dir.path_join(rec["rgb_png"]))
	var dt := Time.get_ticks_usec() - t1
	job["usec"] += dt
	_tm["post"] += dt
	_tm["png"] += Time.get_ticks_usec() - t_png
	_flush()


## The png is packed on a worker thread (160 ms a frame at 1080p on the main one). At most twice the processor
## count wait at a time, so a slow disk holds the capture back instead of filling memory.
func _save_png(img: Image, path: String) -> void:
	_png_tasks.append(WorkerThreadPool.add_task(_png_job.bind(img, path)))   # bound: the task keeps the image alive
	while not _png_tasks.is_empty() and (_png_tasks.size() > 2 * OS.get_processor_count() or WorkerThreadPool.is_task_completed(_png_tasks[0])):
		WorkerThreadPool.wait_for_task_completion(_png_tasks.pop_front())


static func _png_job(img: Image, path: String) -> void:
	img.save_png(path)


func _arrived(job: Dictionary, t_start: int) -> void:
	job["wait"] -= 1
	var dt := Time.get_ticks_usec() - t_start
	job["usec"] += dt
	_tm["async"] += dt
	_flush()


## Records leave in frame order, each once all its readbacks are in.
func _flush() -> void:
	while active and not _queue.is_empty() and _queue[0]["wait"] <= 0 and (max_frames <= 0 or frames_written < max_frames):
		_write(_queue.pop_front())


## Live mode's writer thread. A record is read-only once it is written: listeners of frame_written must not change it.
func _writer() -> void:
	while true:
		_wr_sem.wait()
		_wr_mutex.lock()
		var recs := _wr_recs
		_wr_recs = []
		var quit := _wr_quit
		_wr_mutex.unlock()
		for rec: Dictionary in recs:
			_jsonl.store_line(JSON.stringify(rec))
		if quit:
			return


func _dispatch_reduce(ncov: int) -> bool:
	if _lut_dirty:
		var lut := PackedInt32Array()
		lut.resize(65536)
		lut.fill(0)
		for sl in _slots.size():
			lut[(_slots[sl][0] << 8) | _slots[sl][1]] = sl + 1
		for e in _entities:
			if e["mat_row"] >= 0:   # high half: the entity's material row, on every part id it can draw
				for p in (e["parts"] as TruthParts).parts + [{"id": 0}]:
					lut[(e["id"] << 8) | p["id"]] |= (e["mat_row"] + 1) << 16
		_rd.buffer_update(_lut, 0, lut.size() * 4, lut.to_byte_array())
		_lut_dirty = false
	var id_tex := RenderingServer.texture_get_rd_texture(_vp_id.get_texture().get_rid())
	var cov_tex := RenderingServer.texture_get_rd_texture(_vp_cov.get_texture().get_rid())
	if not id_tex.is_valid() or not cov_tex.is_valid():
		return false
	_rd.buffer_update(_stats, 0, _stats_init.size(), _stats_init)
	if _uset_key != [id_tex, cov_tex]:   # the render targets change only on resize
		if _uset.is_valid() and _rd.uniform_set_is_valid(_uset):
			_rd.free_rid(_uset)
		var us: Array[RDUniform] = []
		for pair in [[0, id_tex], [1, cov_tex]]:
			var u := RDUniform.new()
			u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
			u.binding = pair[0]
			u.add_id(_sampler)
			u.add_id(pair[1])
			us.append(u)
		for pair in [[2, _lut], [3, _stats]]:
			var u := RDUniform.new()
			u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
			u.binding = pair[0]
			u.add_id(pair[1])
			us.append(u)
		_uset = _rd.uniform_set_create(us, _shader, 0)
		_uset_key = [id_tex, cov_tex]
	var w := _vp_id.size.x
	var h := _vp_id.size.y
	var pc := PackedInt32Array([w, h, MAX_SLOTS, ncov]).to_byte_array()
	var cl := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(cl, _pipeline)
	_rd.compute_list_bind_uniform_set(cl, _uset, 0)
	_rd.compute_list_set_push_constant(cl, pc, pc.size())
	_rd.compute_list_dispatch(cl, (w + 7) / 8, (h + 7) / 8, 1)
	_rd.compute_list_end()
	return true


func _apply_stats(rec: Dictionary, s: PackedInt32Array, ncov: int) -> void:
	rec["unknown_px"] = s[0]
	rec["background_px"] = s[1]
	var occ0 := 2 + MAX_SLOTS * SLOT_WORDS
	for e in rec["entities"]:
		var ent: Dictionary = _entity(e["id"])
		if ent.is_empty():
			continue
		if ent["mat_row"] >= 0:
			var m0: int = occ0 + COV_BITS * MAX_SLOTS + ent["mat_row"] * MAT_IDS * MAT_WORDS
			var left := 0
			for i in MAT_IDS:
				left += s[m0 + i * MAT_WORDS]
			for m in e["materials"]:
				var mb: int = m0 + m["id"] * MAT_WORDS
				m["px"] = s[mb]
				m["box"] = [s[mb + 1], s[mb + 2], s[mb + 3], s[mb + 4]] if s[mb] > 0 else []
				left -= m["px"]
			e["material_unknown_px"] = left   # mask texel 0, or an id parts.json doesn't declare
		for part in e["parts"]:
			var sl: int = ent["slots"].get(part["id"], -1)
			if sl < 0:
				continue
			var b := 2 + sl * SLOT_WORDS
			part["px"] = s[b]
			part["box"] = [s[b + 1], s[b + 2], s[b + 3], s[b + 4]] if s[b] > 0 else []
			if sl < ncov:
				part["solo_px"] = s[b + 5]
				part["solo_box"] = [s[b + 6], s[b + 7], s[b + 8], s[b + 9]] if s[b + 5] > 0 else []
				part["vis"] = _r(float(s[b]) / s[b + 5], 0.0001) if s[b + 5] > 0 else 0.0
				var occ := {}
				for o in _slots.size():
					var n := s[occ0 + sl * MAX_SLOTS + o]
					if n > 0:
						occ["%d.%d" % _slots[o]] = n
				part["occ"] = occ


## [{id, name, class}] of a registered entity, by entity name.
func parts_of(entity_name: String) -> Array:
	for e in _entities:
		if e["name"] == entity_name:
			return (e["parts"] as TruthParts).parts
	return []


func _entity_named(entity_name: String) -> Dictionary:
	for e in _entities:
		if e["name"] == entity_name:
			return e
	return {}


func _entity(id: int) -> Dictionary:
	for e in _entities:
		if e["id"] == id:
			return e
	return {}


# ---------------------------------------------------------------- records

func _record() -> Dictionary:
	var ents: Array = []
	for e in _entities:
		var node: Node3D = e["node"]
		var d := {"id": e["id"], "name": e["name"], "xf": _xf(node.global_transform)}
		if node is CharacterBody3D:
			var cb := node as CharacterBody3D
			d["vel"] = [_r(cb.velocity.x), _r(cb.velocity.y), _r(cb.velocity.z)]
			d["on_floor"] = cb.is_on_floor()
		if node.has_meta(&"truth_on_floor"):   # tools without physics say it themselves (clips.gd: airborne jump frames)
			d["on_floor"] = node.get_meta(&"truth_on_floor")
		if node.has_method(&"qa_state"):
			d["state"] = node.call(&"qa_state")
		else:
			for m in [&"state_name", &"current_clip"]:
				if node.has_method(m):
					d[String(m)] = node.call(m)
		var anim := _anim(e)
		if not anim.is_empty():
			d["anim"] = anim
		var ps: Array = []
		for p in (e["parts"] as TruthParts).parts:
			ps.append({"id": p["id"], "name": p["name"]})
		d["parts"] = ps
		if e["mat_row"] >= 0:
			var ms: Array = []
			for m in (e["parts"] as TruthParts).materials:
				ms.append({"id": m["id"], "name": m["name"]})
			d["materials"] = ms
		ents.append(d)
	return {"v": VERSION, "frame": _frame_next(), "drawn": _drawn - 1, "tick": Engine.get_physics_frames(), "seed": seed_value,
		"tag": tag, "entities": ents}


## What the entity is playing: the state machine of its AnimationTree (the current state, its position and length),
## else its playing AnimationPlayer. A tool that poses by seek() says it itself with meta truth_anim.
func _anim(e: Dictionary) -> Dictionary:
	var node: Node3D = e["node"]
	if node.has_meta(&"truth_anim"):
		return node.get_meta(&"truth_anim")
	if not e.has("anim_tree") or (e["anim_tree"] == null and e["anim_player"] == null and e["anim_tries"] < 30):
		var trees := node.find_children("*", "AnimationTree", true, false)
		var players := node.find_children("*", "AnimationPlayer", true, false)
		e["anim_tree"] = trees[0] if trees.size() > 0 else null
		e["anim_player"] = players[0] if players.size() > 0 else null
		e["anim_tries"] = e.get("anim_tries", 0) + 1
	var clip := ""
	var t := 0.0
	var length := 0.0
	var tree := e["anim_tree"] as AnimationTree
	var player := e["anim_player"] as AnimationPlayer
	var sm_root := is_instance_valid(tree) and tree.tree_root is AnimationNodeStateMachine
	var layered := is_instance_valid(tree) and tree.tree_root is AnimationNodeBlendTree and (tree.tree_root as AnimationNodeBlendTree).has_node(&"sm")
	if is_instance_valid(tree) and tree.active and (sm_root or layered):   # layered: a BlendTree over a state machine "sm" (the game's bow layer)
		var pb := tree.get("parameters/sm/playback" if layered else "parameters/playback") as AnimationNodeStateMachinePlayback
		if pb != null:
			clip = String(pb.get_current_node())
			t = pb.get_current_play_position()
			length = pb.get_current_length()
	elif is_instance_valid(player) and player.is_playing():
		clip = String(player.current_animation)
		t = player.current_animation_position
		length = player.current_animation_length
	if clip == "":
		return {}
	return {"clip": clip, "t": _r(t, 0.0001), "len": _r(length, 0.0001), "phase": _r(fposmod(t / length, 1.0) if length > 0.0 else 0.0, 0.0001)}


## The worst part of each geo measure, so a reader need not scan the per-part tables.
static func _worst(geo: Dictionary) -> Dictionary:
	var w := {}
	for pair in [["low_cm", "floor", -1.0], ["step_cm", "step", 1.0], ["pop_cm", "pop", 1.0]]:
		var table: Dictionary = geo.get(pair[0], {})
		var best := ""
		for part: String in table:
			if best == "" or table[part] * pair[2] > table[best] * pair[2]:
				best = part
		if best != "":
			w[pair[1]] = {"part": best, "cm": table[best] * pair[2]}   # floor: cm below the feet plane
	var rule := ""
	for r: String in geo.get("inside_cm", {}):
		if rule == "" or geo["inside_cm"][r] > geo["inside_cm"][rule]:
			rule = r
	if rule != "":
		w["inside"] = {"rule": rule, "part": geo.get("inside_part", {}).get(rule, ""), "cm": geo["inside_cm"][rule]}
	return w


func _write(job: Dictionary) -> void:
	var t := Time.get_ticks_usec()
	var rec: Dictionary = job["rec"]
	for entity: String in rec.get("geo", {}):
		rec["geo"][entity]["worst"] = _worst(rec["geo"][entity])
	if _wr_thread != null:
		_wr_mutex.lock()
		_wr_recs.append(rec)
		_wr_mutex.unlock()
		_wr_sem.post()
	else:
		_jsonl.store_line(JSON.stringify(rec))
	last_frame = rec
	frames_written += 1
	if frames_written == 2:   # the first frame builds the entities
		_wall0 = Time.get_ticks_usec()
	_wall1 = Time.get_ticks_usec()
	var dt := Time.get_ticks_usec() - t
	_tm["write"] += dt
	cost_usec.append(job["usec"] + dt)
	frame_written.emit(rec)
	if max_frames > 0 and frames_written >= max_frames and not _stopping:
		if live:
			stop.call_deferred()   # this is a readback callback: the device must not be stalled from inside one
		else:
			stop()
		get_tree().quit(0)


func _frame_next() -> int:
	_frames_begun += 1
	return _frames_begun - 1


func _write_meta() -> void:
	var f := FileAccess.open(out_dir.path_join("meta.json"), FileAccess.WRITE)
	f.store_string(JSON.stringify({"v": VERSION, "frames": frames_written, "seed": seed_value, "every": every,
		"engine": Engine.get_version_info()["string"], "renderer": RenderingServer.get_current_rendering_method(),
		"adapter": RenderingServer.get_video_adapter_name(), "pixels": _rd != null,
		"geo": "gpu" if _rd != null else ("native" if _geo != null else "script"), "entities": _meta_entities,
		"id_encoding": "R=entity id, G=part id, B=material id (0 = none), A=255 on geometry",
		"live": live,
		"cost_ms": {"p50": cost_ms(0.5), "p99": cost_ms(0.99), "max": cost_ms(1.0), "gpu_mean": _gpu_ms / maxi(1, frames_written)}}, " "))
	f.close()


static func _r(x: float, step: float = 0.00001) -> float:
	return snappedf(x, step)


static func _xf(t: Transform3D) -> Array:
	var b := t.basis
	return [_r(b.x.x), _r(b.x.y), _r(b.x.z), _r(b.y.x), _r(b.y.y), _r(b.y.z), _r(b.z.x), _r(b.z.y), _r(b.z.z),
		_r(t.origin.x), _r(t.origin.y), _r(t.origin.z)]
