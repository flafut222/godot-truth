extends RefCounted
## Clipping measured on the geometry itself, not on pixels: the entity's part-labelled vertices (TruthParts soup) are
## skinned on the GPU with the final bone poses (after IK and spring bones, taken at Skeleton3D.skeleton_updated), then
##   low_cm[part]      lowest vertex of the part above the entity's origin plane (its feet level); negative = below
##   inside_cm[rule]   parts.json rule {kind: never_inside, a: [...], b: [...]}: the deepest A vertex inside B, where
##                     depth = distance behind the nearest B vertex along its normal and "inside" = generalized winding
##                     number of the B triangles >= 0.5.
##                     "*" in a or b = every part; "a_not" / "b_not": parts left out of it (a fur shell).
##                     inside_part[rule] names the part of that deepest A vertex. "b_entity": <name> takes B from another entity (a rider inside
##                     its mount): measured in world space on the frames where both exist. "reach_cm" (default 12,
##                     100 with b_entity): an A vertex farther than this from every B vertex is not looked at, so
##                     it is also the deepest depth the rule can report.
## Camera-independent, exact to float precision, one small readback per frame.

const TruthParts := preload("truth_parts.gd")

const REACH := 0.12        # m: an A vertex farther than this from every B vertex is not a candidate (rule "reach_cm")
const CROSS_REACH := 1.0   # m: the same for a rule against another entity, where A can sit whole and deep inside B
const MIN_DEPTH := 0.001   # m: shallower candidates are reported as 0 (and skip the winding sum)
const RULE_WORDS := 36
const MAX_RANGES := 8

const SKIN_GLSL := """
#version 450
layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;
layout(set = 0, binding = 0, std430) restrict readonly buffer A0 { vec4 pos_part[]; };
layout(set = 0, binding = 1, std430) restrict readonly buffer A1 { vec4 nrm_piece[]; };
layout(set = 0, binding = 2, std430) restrict readonly buffer A2 { ivec4 bind_idx[]; };
layout(set = 0, binding = 3, std430) restrict readonly buffer A3 { vec4 weight[]; };
layout(set = 0, binding = 4, std430) restrict readonly buffer A4 { mat4 bind[]; };
layout(set = 0, binding = 5, std430) restrict readonly buffer A5 { int bind_bone[]; };
layout(set = 0, binding = 6, std430) restrict readonly buffer A6 { mat4 pose[]; };
layout(set = 0, binding = 7, std430) restrict readonly buffer A7 { mat4 piece[]; };
struct S { vec4 p; vec4 n; };
layout(set = 0, binding = 8, std430) restrict writeonly buffer A8 { S sk[]; };
layout(set = 0, binding = 9, std430) restrict buffer A9 { uint low[]; };
layout(push_constant, std430) uniform Params { uint nv; uint pad0; uint pad1; uint pad2; } p;
void main() {
	uint v = gl_GlobalInvocationID.x;
	if (v >= p.nv) return;
	vec4 w = weight[v];
	ivec4 bi = bind_idx[v];
	mat4 m = mat4(0.0);
	for (int k = 0; k < 4; k++) {
		if (w[k] == 0.0) continue;
		int b = bind_bone[bi[k]];
		if (b >= 0) m += w[k] * (pose[b] * bind[bi[k]]); else m += w[k] * mat4(1.0);
	}
	mat4 M = piece[int(nrm_piece[v].w)] * m;
	vec3 wp = (M * vec4(pos_part[v].xyz, 1.0)).xyz;
	sk[v].p = vec4(wp, pos_part[v].w);
	sk[v].n = vec4(normalize(mat3(M) * nrm_piece[v].xyz), 0.0);
	atomicMin(low[uint(pos_part[v].w)], uint(clamp((wp.y + 1000.0) * 100000.0, 0.0, 4.0e9)));
}
"""

const INSIDE_GLSL := """
#version 450
layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;
struct S { vec4 p; vec4 n; };
layout(set = 0, binding = 0, std430) restrict readonly buffer B0 { S ska[]; };   // the A vertices
layout(set = 0, binding = 1, std430) restrict readonly buffer B1 { uvec4 tri[]; };
layout(set = 0, binding = 2, std430) restrict readonly buffer B2 { uint rules[]; };
layout(set = 0, binding = 3, std430) restrict buffer B3 { uint res[]; };
layout(set = 0, binding = 4, std430) restrict readonly buffer B4 { S sk[]; };    // B: the same entity, or b_entity
layout(push_constant, std430) uniform Params { uint a_first; uint a_count; uint rule; uint slot; float reach; float min_depth; float pad1; float pad2; } p;
void main() {
	if (gl_GlobalInvocationID.x >= p.a_count) return;
	uint v = p.a_first + gl_GlobalInvocationID.x;
	vec3 a = ska[v].p.xyz;
	uint r0 = p.rule * 36u;
	float best = 1.0e30;
	uint bq = 0u;
	for (uint i = 0u; i < rules[r0]; i++) {
		uint first = rules[r0 + 2u + i * 2u];
		uint last = first + rules[r0 + 3u + i * 2u];
		for (uint q = first; q < last; q++) {
			vec3 d = sk[q].p.xyz - a;
			float dd = dot(d, d);
			if (dd < best) { best = dd; bq = q; }
		}
	}
	if (best > p.reach * p.reach) return;
	float depth = -dot(a - sk[bq].p.xyz, sk[bq].n.xyz);
	if (depth <= p.min_depth) return;
	atomicAdd(res[p.slot * 4u + 2u], 1u);
	float om = 0.0;
	for (uint i = 0u; i < rules[r0 + 1u]; i++) {
		uint first = rules[r0 + 18u + i * 2u];
		uint last = first + rules[r0 + 19u + i * 2u];
		for (uint t = first; t < last; t++) {
			vec3 x = sk[tri[t].x].p.xyz - a;
			vec3 y = sk[tri[t].y].p.xyz - a;
			vec3 z = sk[tri[t].z].p.xyz - a;
			float lx = length(x), ly = length(y), lz = length(z);
			om += 2.0 * atan(dot(x, cross(y, z)), lx * ly * lz + dot(x, y) * lz + dot(y, z) * lx + dot(z, x) * ly);
		}
	}
	if (-om / 12.566370614 >= 0.5) {   // Godot front faces wind clockwise, so an enclosing surface sums to -4 pi
		// deepest depth in 0.1 mm, with the part of that A vertex in the low byte
		atomicMax(res[p.slot * 4u], (min(uint(depth * 10000.0 + 0.5), 0xFFFFFFu) << 8u) | (uint(ska[v].p.w) & 255u));
		atomicAdd(res[p.slot * 4u + 1u], 1u);
	}
}
"""

var _rd: RenderingDevice
var _skin_shader: RID
var _skin_pipe: RID
var _in_shader: RID
var _in_pipe: RID
var _geos := {}       # entity id -> {..buffers.., skeletons, pose_data, rules}
var _grabs := {}      # entity id -> [Callable] connected to skeleton_updated (kept out of _geos: no reference cycle)


func _init(rd: RenderingDevice) -> void:
	_rd = rd
	_skin_shader = _compile(SKIN_GLSL)
	_skin_pipe = _rd.compute_pipeline_create(_skin_shader)
	_in_shader = _compile(INSIDE_GLSL)
	_in_pipe = _rd.compute_pipeline_create(_in_shader)


func _compile(code: String) -> RID:
	var src := RDShaderSource.new()
	src.source_compute = code
	var spirv := _rd.shader_compile_spirv_from_source(src)
	assert(spirv.compile_error_compute == "", "TRUTH geo shader: " + spirv.compile_error_compute)
	return _rd.shader_create_from_spirv(spirv)


func _buf(bytes: PackedByteArray) -> RID:
	if bytes.is_empty():
		bytes.resize(16)
	return _rd.storage_buffer_create(bytes.size(), bytes)


static func _put(a: PackedFloat32Array, o: int, t: Transform3D) -> void:
	var b := t.basis
	a[o] = b.x.x; a[o + 1] = b.x.y; a[o + 2] = b.x.z; a[o + 3] = 0.0
	a[o + 4] = b.y.x; a[o + 5] = b.y.y; a[o + 6] = b.y.z; a[o + 7] = 0.0
	a[o + 8] = b.z.x; a[o + 9] = b.z.y; a[o + 10] = b.z.z; a[o + 11] = 0.0
	a[o + 12] = t.origin.x; a[o + 13] = t.origin.y; a[o + 14] = t.origin.z; a[o + 15] = 1.0


func add_entity(e: Dictionary) -> void:
	var tp: TruthParts = e["parts"]
	var nv := tp.v_pos.size()
	if nv == 0:
		return
	var g := {"nv": nv, "tp": tp, "skels": [], "skel_off": [], "bufs": []}
	# unique skeletons -> pose index offsets
	var nbones := 0
	for sk in tp.skeletons:
		if sk != null and not g["skels"].has(sk):
			g["skels"].append(sk)
			g["skel_off"].append(nbones)
			nbones += (sk as Skeleton3D).get_bone_count()
	var pos := PackedFloat32Array(); pos.resize(nv * 4)
	var nrm := PackedFloat32Array(); nrm.resize(nv * 4)
	var piece_of := PackedInt32Array(); piece_of.resize(tp.palette.size())
	for j in tp.palette.size():
		piece_of[j] = tp.palette[j]["piece"]
	for v in nv:
		var q := tp.v_pos[v]
		var n := tp.v_nrm[v]
		var o := v * 4
		pos[o] = q.x; pos[o + 1] = q.y; pos[o + 2] = q.z; pos[o + 3] = tp.v_part[v]
		nrm[o] = n.x; nrm[o + 1] = n.y; nrm[o + 2] = n.z; nrm[o + 3] = piece_of[tp.v_bone[o]]
	var binds := PackedFloat32Array(); binds.resize(tp.palette.size() * 16)
	var bind_bone := PackedInt32Array(); bind_bone.resize(tp.palette.size())
	for j in tp.palette.size():
		var pe: Dictionary = tp.palette[j]
		_put(binds, j * 16, pe["bind"])
		var sk: Skeleton3D = tp.skeletons[pe["piece"]]
		bind_bone[j] = -1 if pe["bone"] < 0 or sk == null else g["skel_off"][g["skels"].find(sk)] + pe["bone"]
	var tris := PackedInt32Array(); tris.resize(tp.tri_part.size() * 4)
	for t in tp.tri_part.size():
		tris[t * 4] = tp.tri[t * 3]; tris[t * 4 + 1] = tp.tri[t * 3 + 1]; tris[t * 4 + 2] = tp.tri[t * 3 + 2]; tris[t * 4 + 3] = tp.tri_part[t]
	g["pose_data"] = PackedFloat32Array(); g["pose_data"].resize(maxi(1, nbones) * 16)
	g["piece_data"] = PackedFloat32Array(); g["piece_data"].resize(tp.pieces.size() * 16)
	var low_init := PackedInt32Array(); low_init.resize(256); low_init.fill(-1)
	g["low_init"] = low_init.to_byte_array()
	# never_inside rules -> vertex/triangle ranges. Rules with b_entity wait in "cross" until that entity exists.
	var rules: Array = []
	var cross: Array = []
	var table := PackedInt32Array()
	for r: Dictionary in tp.rules:
		if r.get("kind", "") != "never_inside":
			continue
		var other: bool = String(r.get("b_entity", e["name"])) != String(e["name"])
		var rule := {"name": r["name"], "a": _ranges(tp, r["a"], false, r.get("a_not", [])), "reach": float(r.get("reach_cm", (CROSS_REACH if other else REACH) * 100.0)) / 100.0}
		if other:
			rule["b_entity"] = r["b_entity"]
			rule["b"] = r["b"]
			rule["b_not"] = r.get("b_not", [])
			cross.append(rule)
		else:
			table.append_array(_rule_words(tp, r["b"], r.get("b_not", [])))
			rules.append(rule)
	g["name"] = e["name"]
	g["rules"] = rules
	g["cross"] = cross
	g["res_init"] = PackedByteArray(); g["res_init"].resize(maxi(1, rules.size() + cross.size()) * 16)
	var b_pos := _buf(pos.to_byte_array())
	var b_nrm := _buf(nrm.to_byte_array())
	var b_idx := _buf(tp.v_bone.to_byte_array())
	var b_wgt := _buf(tp.v_wgt.to_byte_array())
	var b_bind := _buf(binds.to_byte_array())
	var b_bb := _buf(bind_bone.to_byte_array())
	g["b_pose"] = _buf(g["pose_data"].to_byte_array())
	g["b_piece"] = _buf(g["piece_data"].to_byte_array())
	var sk_bytes := PackedByteArray(); sk_bytes.resize(nv * 32)
	var b_sk := _buf(sk_bytes)
	g["b_low"] = _buf(g["low_init"])
	var b_tri := _buf(tris.to_byte_array())
	var b_rules := _buf(table.to_byte_array())
	g["b_res"] = _buf(g["res_init"])
	g["bufs"] = [b_pos, b_nrm, b_idx, b_wgt, b_bind, b_bb, g["b_pose"], g["b_piece"], b_sk, g["b_low"], b_tri, b_rules, g["b_res"]]
	g["set_skin"] = _uset([b_pos, b_nrm, b_idx, b_wgt, b_bind, b_bb, g["b_pose"], g["b_piece"], b_sk, g["b_low"]], _skin_shader)
	g["b_sk"] = b_sk
	g["b_tri"] = b_tri
	g["set_in"] = _uset([b_sk, b_tri, b_rules, g["b_res"], b_sk], _in_shader)
	_grabs[e["id"]] = []
	for si in g["skels"].size():
		var sk: Skeleton3D = g["skels"][si]
		var cb := _grab.bind(g, si)
		sk.skeleton_updated.connect(cb)
		_grabs[e["id"]].append(cb)
		_grab(g, si)
	_geos[e["id"]] = g


## Part names -> ranges in the part-sorted soup; "*" = everything; `minus` = parts left out. tris: triangle ranges.
static func _ranges(tp: TruthParts, names: Array, tris: bool, minus: Array = []) -> Array:
	var have: Dictionary = tp.t_range if tris else tp.v_range
	var ids: Array = have.keys() if names.has("*") else Array(tp.ids_of(names))
	var drop := tp.ids_of(minus)
	var spans: Array = []
	for id: int in ids:
		if have.has(id) and not drop.has(id):
			spans.append(have[id])
	spans.sort()
	var out: Array = []   # neighbours in the soup become one range
	for sp: Vector2i in spans:
		if not out.is_empty() and out[-1].x + out[-1].y == sp.x:
			out[-1] = Vector2i(out[-1].x, out[-1].y + sp.y)
		else:
			out.append(sp)
	return out


## One record of the rule table: where B's vertices and triangles are.
static func _rule_words(tp: TruthParts, b_names: Array, b_not: Array) -> PackedInt32Array:
	var bv := _ranges(tp, b_names, false, b_not)
	var bt := _ranges(tp, b_names, true, b_not)
	assert(bv.size() <= MAX_RANGES and bt.size() <= MAX_RANGES, "never_inside: b is at most 8 runs of neighbouring parts")
	var rec := PackedInt32Array(); rec.resize(RULE_WORDS); rec.fill(0)
	rec[0] = bv.size(); rec[1] = bt.size()
	for i in bv.size():
		rec[2 + i * 2] = bv[i].x; rec[3 + i * 2] = bv[i].y
	for i in bt.size():
		rec[18 + i * 2] = bt[i].x; rec[19 + i * 2] = bt[i].y
	return rec


## The entity a cross rule names, once it exists: its table and uniform set are built then, and dropped with it.
func _cross_ready(g: Dictionary, c: Dictionary) -> bool:
	if c.has("b_id") and _geos.has(c["b_id"]):
		return true
	_cross_drop(c)
	for id in _geos:
		var gb: Dictionary = _geos[id]
		if gb["name"] == c["b_entity"]:
			c["b_id"] = id
			c["b_rules"] = _buf(_rule_words(gb["tp"], c["b"], c["b_not"]).to_byte_array())
			c["set"] = _uset([g["b_sk"], gb["b_tri"], c["b_rules"], g["b_res"], gb["b_sk"]], _in_shader)
			return true
	return false


func _cross_drop(c: Dictionary) -> void:
	if c.has("b_rules"):
		_rd.free_rid(c["b_rules"])   # frees the uniform set that uses it
	c.erase("b_id"); c.erase("b_rules"); c.erase("set")


func _uset(bufs: Array, shader: RID) -> RID:
	var us: Array[RDUniform] = []
	for i in bufs.size():
		var u := RDUniform.new()
		u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		u.binding = i
		u.add_id(bufs[i])
		us.append(u)
	return _rd.uniform_set_create(us, shader, 0)


## Final bone poses (model space), valid only inside skeleton_updated: modifiers are rolled back afterwards.
func _grab(g: Dictionary, si: int) -> void:
	var sk: Skeleton3D = g["skels"][si]
	var data: PackedFloat32Array = g["pose_data"]
	var o: int = g["skel_off"][si] * 16
	for b in sk.get_bone_count():
		_put(data, o + b * 16, sk.get_bone_global_pose(b))


func remove_entity(e: Dictionary) -> void:
	if not _geos.has(e["id"]):
		return
	var g: Dictionary = _geos[e["id"]]
	for si in g["skels"].size():
		if is_instance_valid(g["skels"][si]) and g["skels"][si].skeleton_updated.is_connected(_grabs[e["id"]][si]):
			g["skels"][si].skeleton_updated.disconnect(_grabs[e["id"]][si])
	_grabs.erase(e["id"])
	for other: Dictionary in _geos.values():   # cross rules that use this entity, as A or as B, go first
		for c: Dictionary in other["cross"]:
			if is_same(other, g) or c.get("b_id", -1) == e["id"]:
				_cross_drop(c)
	for b in g["bufs"]:
		_rd.free_rid(b)
	_geos.erase(e["id"])


func free_all() -> void:
	for id in _geos.keys():
		remove_entity({"id": id})
	for rid in [_skin_pipe, _skin_shader, _in_pipe, _in_shader]:
		_rd.free_rid(rid)


## Dispatches the checks for every entity; `done(entity_name, result)` is called per entity, at once (capture mode)
## or when its readbacks arrive (live). Returns how many calls are still to come.
func measure(entities: Array, async: bool, done: Callable) -> int:
	var pending := 0
	var todo: Array = []
	for e in entities:   # 1. skin every entity, and its own rules
		if not _geos.has(e["id"]):
			continue
		var g: Dictionary = _geos[e["id"]]
		var tp: TruthParts = g["tp"]
		var piece: PackedFloat32Array = g["piece_data"]
		for pi in tp.pieces.size():
			_put(piece, pi * 16, (tp.pieces[pi]["src"] as MeshInstance3D).global_transform)
		_rd.buffer_update(g["b_piece"], 0, piece.size() * 4, piece.to_byte_array())
		_rd.buffer_update(g["b_pose"], 0, g["pose_data"].size() * 4, g["pose_data"].to_byte_array())
		_rd.buffer_update(g["b_low"], 0, g["low_init"].size(), g["low_init"])
		_rd.buffer_update(g["b_res"], 0, g["res_init"].size(), g["res_init"])
		var cl := _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(cl, _skin_pipe)
		_rd.compute_list_bind_uniform_set(cl, g["set_skin"], 0)
		var pc := PackedInt32Array([g["nv"], 0, 0, 0]).to_byte_array()
		_rd.compute_list_set_push_constant(cl, pc, pc.size())
		_rd.compute_list_dispatch(cl, (g["nv"] + 63) / 64, 1, 1)
		_rd.compute_list_add_barrier(cl)
		_rd.compute_list_bind_compute_pipeline(cl, _in_pipe)
		_rd.compute_list_bind_uniform_set(cl, g["set_in"], 0)
		for ri in g["rules"].size():
			_inside(cl, g["rules"][ri], ri, ri)
		_rd.compute_list_end()
		todo.append([e, g])
	for eg in todo:   # 2. rules against another entity, now that every entity is skinned for this frame
		var g: Dictionary = eg[1]
		for ci in g["cross"].size():
			var c: Dictionary = g["cross"][ci]
			c["live"] = _cross_ready(g, c)
			if c["live"]:
				var cl := _rd.compute_list_begin()
				_rd.compute_list_bind_compute_pipeline(cl, _in_pipe)
				_rd.compute_list_bind_uniform_set(cl, c["set"], 0)
				_inside(cl, c, 0, g["rules"].size() + ci)
				_rd.compute_list_end()
	for eg in todo:   # 3. read back
		var g: Dictionary = eg[1]
		var floor_y: float = (eg[0]["node"] as Node3D).global_position.y
		var ent_name: String = eg[0]["name"]
		var names: Array = []   # the name of each result slot; "" = a cross rule whose other entity is not there
		for r in g["rules"]:
			names.append(r["name"])
		for c in g["cross"]:
			names.append(c["name"] if c["live"] else "")
		if async:
			var got := {}
			var step := func(bytes: PackedByteArray, key: String) -> void:   # bind() appends its arguments
				got[key] = bytes
				if got.size() == 2:
					done.call(ent_name, _result(g, names, got["low"], got["res"], floor_y))
			_rd.buffer_get_data_async(g["b_low"], step.bind("low"))
			_rd.buffer_get_data_async(g["b_res"], step.bind("res"))
			pending += 1
		else:
			done.call(ent_name, _result(g, names, _rd.buffer_get_data(g["b_low"]), _rd.buffer_get_data(g["b_res"]), floor_y))
	return pending


func _inside(cl: int, rule: Dictionary, table_row: int, slot: int) -> void:
	for a: Vector2i in rule["a"]:
		var pb := PackedInt32Array([a.x, a.y, table_row, slot]).to_byte_array()
		pb.append_array(PackedFloat32Array([rule["reach"], MIN_DEPTH, 0.0, 0.0]).to_byte_array())
		_rd.compute_list_set_push_constant(cl, pb, pb.size())
		_rd.compute_list_dispatch(cl, (a.y + 63) / 64, 1, 1)


func _result(g: Dictionary, names: Array, low_bytes: PackedByteArray, res_bytes: PackedByteArray, floor_y: float) -> Dictionary:
	var tp: TruthParts = g["tp"]
	var low := low_bytes.to_int32_array()
	var res := res_bytes.to_int32_array()
	var d := {"low_cm": {}, "inside_cm": {}, "inside_part": {}, "inside_verts": {}}
	for p in tp.parts:
		var raw := low[p["id"]]
		if raw != -1:
			var y := (raw if raw >= 0 else raw + 4294967296) / 100000.0 - 1000.0
			d["low_cm"][p["name"]] = snappedf((y - floor_y) * 100.0, 0.01)
	for ri in names.size():
		if names[ri] == "":
			continue
		var key := res[ri * 4] if res[ri * 4] >= 0 else res[ri * 4] + 4294967296
		d["inside_cm"][names[ri]] = snappedf((key >> 8) / 100.0, 0.01)
		d["inside_part"][names[ri]] = tp.part_name(key & 255) if (key >> 8) > 0 else ""
		d["inside_verts"][names[ri]] = res[ri * 4 + 1]
		if OS.has_environment("TRUTH_DEBUG"):
			d["cand_%d" % ri] = res[ri * 4 + 2]
	return d
