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
##   step_cm[part], pop_cm[part]   how far the part's fastest vertex moved since the last measured frame, and how
##                     far its worst vertex is from where constant velocity would have put it (see truth_skin.gd,
##                     which gives the same two without a graphics card); here every vertex is looked at, so the
##                     values are exact below 2 cm too. In the entity's own frame; from its second and third frame.
## Camera-independent, exact to float precision, one small readback per frame.
## The nearest-B-vertex search goes through lumps of 64 vertices (Morton order of the rest pose) whose boxes are
## rebuilt from the skinned positions each frame: a lump farther than the best so far, or than the reach, is skipped.
## Same answer as looking at every B vertex (ties go to the lower vertex id), at a fraction of the work; an entity
## that is nowhere near costs one box test per lump.

const TruthParts := preload("truth_parts.gd")
const TruthSkin := preload("truth_skin.gd")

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
layout(set = 0, binding = 9, std430) restrict buffer A9 { uint low[]; };       // [part] low, [256 + part] step, [512 + part] pop
layout(set = 0, binding = 10, std430) restrict readonly buffer A10 { mat4 pose1[]; };   // one measured frame back
layout(set = 0, binding = 11, std430) restrict readonly buffer A11 { mat4 pose2[]; };   // two back
layout(set = 0, binding = 12, std430) restrict readonly buffer A12 { mat4 own[]; };     // [h * np + piece]: piece -> the entity's own frame, h frames back
layout(push_constant, std430) uniform Params { uint nv; uint hist; uint np; uint pad2; } p;
void main() {
	uint v = gl_GlobalInvocationID.x;
	if (v >= p.nv) return;
	vec4 w = weight[v];
	ivec4 bi = bind_idx[v];
	mat4 m = mat4(0.0);
	mat4 m1 = mat4(0.0);
	mat4 m2 = mat4(0.0);
	for (int k = 0; k < 4; k++) {
		if (w[k] == 0.0) continue;
		int b = bind_bone[bi[k]];
		if (b >= 0) {
			m += w[k] * (pose[b] * bind[bi[k]]);
			if (p.hist >= 1u) m1 += w[k] * (pose1[b] * bind[bi[k]]);
			if (p.hist >= 2u) m2 += w[k] * (pose2[b] * bind[bi[k]]);
		} else {
			m += w[k] * mat4(1.0); m1 += w[k] * mat4(1.0); m2 += w[k] * mat4(1.0);
		}
	}
	uint pc = uint(nrm_piece[v].w);
	if (p.hist >= 1u) {   // the difference of the maps first, then the point: small numbers stay precise
		mat4 o0 = own[pc] * m;
		mat4 o1 = own[p.np + pc] * m1;
		vec4 q = vec4(pos_part[v].xyz, 1.0);
		atomicMax(low[256u + uint(pos_part[v].w)], uint(min(length(((o0 - o1) * q).xyz) * 100000.0 + 0.5, 4.0e9)));
		if (p.hist >= 2u)
			atomicMax(low[512u + uint(pos_part[v].w)], uint(min(length(((o0 - 2.0 * o1 + own[2u * p.np + pc] * m2) * q).xyz) * 100000.0 + 0.5, 4.0e9)));
	}
	mat4 M = piece[pc] * m;
	vec3 wp = (M * vec4(pos_part[v].xyz, 1.0)).xyz;
	sk[v].p = vec4(wp, pos_part[v].w);
	sk[v].n = vec4(normalize(mat3(M) * nrm_piece[v].xyz), 0.0);
	atomicMin(low[uint(pos_part[v].w)], uint(clamp((wp.y + 1000.0) * 100000.0, 0.0, 4.0e9)));
}
"""

const BOX_GLSL := """
#version 450
layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;
struct S { vec4 p; vec4 n; };
layout(set = 0, binding = 0, std430) restrict readonly buffer C0 { S sk[]; };
layout(set = 0, binding = 1, std430) restrict readonly buffer C1 { uint order[]; };
layout(set = 0, binding = 2, std430) restrict writeonly buffer C2 { vec4 box[]; };
layout(push_constant, std430) uniform Params { uint nv; uint pad0; uint pad1; uint pad2; } p;
void main() {
	uint c = gl_GlobalInvocationID.x;
	if (c * 64u >= p.nv) return;
	vec3 lo = vec3(1.0e30), hi = vec3(-1.0e30);
	for (uint i = c * 64u; i < min(p.nv, c * 64u + 64u); i++) {
		vec3 q = sk[order[i]].p.xyz;
		lo = min(lo, q); hi = max(hi, q);
	}
	box[c * 2u] = vec4(lo, 0.0);
	box[c * 2u + 1u] = vec4(hi, 0.0);
}
"""

## This frame's summary of every 16 triangles in a row (they sit together: _tri_sorted): where they are, how far
## they reach, and their summed area vector. From far away the 16 fill the solid angle of that one vector.
const TRI_GLSL := """
#version 450
layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;
struct S { vec4 p; vec4 n; };
layout(set = 0, binding = 0, std430) restrict readonly buffer D0 { S sk[]; };
layout(set = 0, binding = 1, std430) restrict readonly buffer D1 { uvec4 tri[]; };
layout(set = 0, binding = 2, std430) restrict writeonly buffer D2 { vec4 tl[]; };   // centre + radius, area vector
layout(push_constant, std430) uniform Params { uint nt; uint pad0; uint pad1; uint pad2; } p;
void main() {
	uint c = gl_GlobalInvocationID.x;
	if (c * 16u >= p.nt) return;
	uint end = min(p.nt, c * 16u + 16u);
	vec3 area = vec3(0.0), cs = vec3(0.0);
	float sum = 0.0;
	for (uint t = c * 16u; t < end; t++) {
		vec3 x = sk[tri[t].x].p.xyz, y = sk[tri[t].y].p.xyz, z = sk[tri[t].z].p.xyz;
		vec3 n = 0.5 * cross(y - x, z - x);
		float one = length(n);
		sum += one; area += n; cs += one * (x + y + z) / 3.0;
	}
	vec3 o = sum > 0.0 ? cs / sum : sk[tri[c * 16u].x].p.xyz;
	float r2 = 0.0;
	for (uint t = c * 16u; t < end; t++) {
		vec3 x = sk[tri[t].x].p.xyz - o, y = sk[tri[t].y].p.xyz - o, z = sk[tri[t].z].p.xyz - o;
		r2 = max(r2, max(dot(x, x), max(dot(y, y), dot(z, z))));
	}
	tl[c * 2u] = vec4(o, sqrt(r2));
	tl[c * 2u + 1u] = vec4(area, 0.0);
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
layout(set = 0, binding = 5, std430) restrict readonly buffer B5 { uint order[]; };   // B's vertices, lump after lump
layout(set = 0, binding = 6, std430) restrict readonly buffer B6 { vec4 box[]; };     // B's lump boxes: min, max
layout(set = 0, binding = 7, std430) restrict readonly buffer B7 { vec4 tl[]; };      // B's triangles, 16 at a time (TRI_GLSL)
layout(push_constant, std430) uniform Params { uint a_first; uint a_count; uint rule; uint slot; float reach; float min_depth; float exact; float pad2; } p;
// The solid angle the rule's B triangles fill around a, over 4 pi (Godot front faces wind clockwise, so an enclosing
// surface sums to -4 pi). Not exact: 16 triangles farther than 3 times their radius count as their one area vector
// (error under 0.01 of a turn on our characters), which decides only when it is clear of the 0.5 threshold.
float winding(vec3 a, uint r0, bool exact) {
	float om = 0.0;
	for (uint i = 0u; i < rules[r0 + 1u]; i++) {
		uint first = rules[r0 + 18u + i * 2u];
		uint last = first + rules[r0 + 19u + i * 2u];
		if (last == first) continue;
		for (uint c = first >> 4u; c <= (last - 1u) >> 4u; c++) {
			uint k0 = max(first, c << 4u), k1 = min(last, (c + 1u) << 4u);
			if (!exact && k1 - k0 == 16u) {
				vec4 l = tl[c * 2u];
				vec3 d = l.xyz - a;
				float d2 = dot(d, d);
				if (d2 > 9.0 * l.w * l.w) { om += dot(tl[c * 2u + 1u].xyz, d) / (d2 * sqrt(d2)); continue; }
			}
			for (uint t = k0; t < k1; t++) {
				vec3 x = sk[tri[t].x].p.xyz - a;
				vec3 y = sk[tri[t].y].p.xyz - a;
				vec3 z = sk[tri[t].z].p.xyz - a;
				float lx = length(x), ly = length(y), lz = length(z);
				om += 2.0 * atan(dot(x, cross(y, z)), lx * ly * lz + dot(x, y) * lz + dot(y, z) * lx + dot(z, x) * ly);
			}
		}
	}
	return -om / 12.566370614;
}
void main() {
	if (gl_GlobalInvocationID.x >= p.a_count) return;
	uint v = p.a_first + gl_GlobalInvocationID.x;
	vec3 a = ska[v].p.xyz;
	uint r0 = p.rule * 36u;
	float best = 1.0e30;
	uint bq = 0xFFFFFFFFu;
	float cut = p.reach * p.reach * 1.0001;
	for (uint i = 0u; i < rules[r0]; i++) {
		uint first = rules[r0 + 2u + i * 2u];
		uint last = first + rules[r0 + 3u + i * 2u];
		if (last == first) continue;
		for (uint c = first >> 6u; c <= (last - 1u) >> 6u; c++) {
			vec3 o = max(max(box[c * 2u].xyz - a, a - box[c * 2u + 1u].xyz), vec3(0.0));
			if (dot(o, o) > min(best * 1.0001, cut)) continue;
			for (uint k = max(first, c << 6u); k < min(last, (c + 1u) << 6u); k++) {
				uint q = order[k];
				vec3 d = sk[q].p.xyz - a;
				float dd = dot(d, d);
				if (dd < best || (dd == best && q < bq)) { best = dd; bq = q; }
			}
		}
	}
	if (best > p.reach * p.reach) return;
	float depth = -dot(a - sk[bq].p.xyz, sk[bq].n.xyz);
	if (depth <= p.min_depth) return;
	atomicAdd(res[p.slot * 4u + 2u], 1u);
	float w = winding(a, r0, p.exact > 0.5);
	if (p.exact <= 0.5 && abs(w - 0.5) < 0.05) {
		w = winding(a, r0, true);
		atomicAdd(res[p.slot * 4u + 3u], 1u);
	}
	if (w >= 0.5) {
		// deepest depth in 0.1 mm, with the part of that A vertex in the low byte
		atomicMax(res[p.slot * 4u], (min(uint(depth * 10000.0 + 0.5), 0xFFFFFFu) << 8u) | (uint(ska[v].p.w) & 255u));
		atomicAdd(res[p.slot * 4u + 1u], 1u);
	}
}
"""

var _rd: RenderingDevice
var _nat: Object      # TruthNative (native/truth_native.c): the same passes on the CPU, when there is no RenderingDevice
var _skin_shader: RID
var _skin_pipe: RID
var _in_shader: RID
var _tri_shader: RID
var _exact := false   # --truth-exact=1: the full triangle sum for every candidate, to check the estimate against
var _counts := false  # with --truth-exact=0|1 or TRUTH_DEBUG: cand_<rule> and full_<rule> (candidates, full sums) in each result
var _tri_pipe: RID
var _in_pipe: RID
var _box_shader: RID
var _box_pipe: RID
var _geos := {}       # entity id -> {..buffers.., skeletons, pose_data, rules}
var _grabs := {}      # entity id -> [Callable] connected to skeleton_updated (kept out of _geos: no reference cycle)


func _init(rd: RenderingDevice, native: Object = null) -> void:
	_rd = rd
	_exact = OS.get_cmdline_user_args().has("--truth-exact=1")
	_counts = _exact or OS.get_cmdline_user_args().has("--truth-exact=0") or OS.has_environment("TRUTH_DEBUG")
	_nat = native
	if _rd == null:
		assert(_nat != null, "TruthGeo needs a RenderingDevice or the native library")
		return
	_skin_shader = _compile(SKIN_GLSL)
	_skin_pipe = _rd.compute_pipeline_create(_skin_shader)
	_in_shader = _compile(INSIDE_GLSL)
	_in_pipe = _rd.compute_pipeline_create(_in_shader)
	_box_shader = _compile(BOX_GLSL)
	_box_pipe = _rd.compute_pipeline_create(_box_shader)
	_tri_shader = _compile(TRI_GLSL)
	_tri_pipe = _rd.compute_pipeline_create(_tri_shader)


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
	tris = _tri_sorted(tp, piece_of, tris)
	g["nt"] = tp.tri_part.size()
	g["pose_data"] = PackedFloat32Array(); g["pose_data"].resize(maxi(1, nbones) * 16)
	g["piece_data"] = PackedFloat32Array(); g["piece_data"].resize(tp.pieces.size() * 16)
	g["pose1"] = g["pose_data"].duplicate()
	g["pose2"] = g["pose_data"].duplicate()
	g["own"] = PackedFloat32Array(); g["own"].resize(tp.pieces.size() * 3 * 16)
	g["hist"] = 0
	var low_init := PackedInt32Array(); low_init.resize(768); low_init.fill(0)
	for i in 256:
		low_init[i] = -1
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
	g["table"] = table
	g["id"] = e["id"]
	if _rd == null:
		var ok: PackedByteArray = _nat.call("add", e["id"], nv, pos.to_byte_array(), nrm.to_byte_array(), tp.v_bone.to_byte_array(),
			tp.v_wgt.to_byte_array(), binds.to_byte_array(), bind_bone.to_byte_array(), tris.to_byte_array(), _order(tp, piece_of).to_byte_array())
		assert(ok.size() == 1, "TruthNative.add refused the entity")
	else:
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
		g["b_order"] = _buf(_order(tp, piece_of).to_byte_array())
		var box_bytes := PackedByteArray(); box_bytes.resize(((nv + 63) / 64) * 32)
		g["b_box"] = _buf(box_bytes)
		g["b_pose1"] = _buf(g["pose_data"].to_byte_array())
		g["b_pose2"] = _buf(g["pose_data"].to_byte_array())
		g["b_own"] = _buf(g["own"].to_byte_array())
		var tl_bytes := PackedByteArray(); tl_bytes.resize(((g["nt"] + 15) / 16 + 1) * 32)
		g["b_tl"] = _buf(tl_bytes)
		g["bufs"] = [b_pos, b_nrm, b_idx, b_wgt, b_bind, b_bb, g["b_pose"], g["b_piece"], b_sk, g["b_low"], b_tri, b_rules, g["b_res"], g["b_order"], g["b_box"],
			g["b_pose1"], g["b_pose2"], g["b_own"], g["b_tl"]]
		g["set_skin"] = _uset([b_pos, b_nrm, b_idx, b_wgt, b_bind, b_bb, g["b_pose"], g["b_piece"], b_sk, g["b_low"], g["b_pose1"], g["b_pose2"], g["b_own"]], _skin_shader)
		g["b_sk"] = b_sk
		g["b_tri"] = b_tri
		g["set_box"] = _uset([b_sk, g["b_order"], g["b_box"]], _box_shader)
		g["set_tri"] = _uset([b_sk, b_tri, g["b_tl"]], _tri_shader)
		g["set_in"] = _uset([b_sk, b_tri, b_rules, g["b_res"], b_sk, g["b_order"], g["b_box"], g["b_tl"]], _in_shader)
	_grabs[e["id"]] = []
	for si in g["skels"].size():
		var sk: Skeleton3D = g["skels"][si]
		var cb := _grab.bind(g, si)
		sk.skeleton_updated.connect(cb)
		_grabs[e["id"]].append(cb)
		_grab(g, si)
	_geos[e["id"]] = g


## The soup's vertices in lump order: part after part as in the soup (so a part's range holds the same vertices),
## and inside a part by mesh piece, then along a Morton curve of the rest pose, so 64 in a row sit together.
static func _order(tp: TruthParts, piece_of: PackedInt32Array) -> PackedInt32Array:
	var nv := tp.v_pos.size()
	var out := PackedInt32Array(); out.resize(nv)
	for id: int in tp.v_range:
		var r: Vector2i = tp.v_range[id]
		var lo := {}   # per mesh piece: pieces can have rest poses of very different sizes
		var hi := {}
		for i in r.y:
			var q := tp.v_pos[r.x + i]
			var pc := piece_of[tp.v_bone[(r.x + i) * 4]]
			lo[pc] = (lo[pc] as Vector3).min(q) if lo.has(pc) else q
			hi[pc] = (hi[pc] as Vector3).max(q) if hi.has(pc) else q
		var list := PackedInt64Array(); list.resize(r.y)
		for i in r.y:
			var v := r.x + i
			var pc := piece_of[tp.v_bone[v * 4]]
			var q: Vector3 = (tp.v_pos[v] - (lo[pc] as Vector3)) / ((hi[pc] as Vector3) - (lo[pc] as Vector3)).maxf(0.000001) * 1023.0
			var m := (TruthSkin._spread(int(q.y)) << 2) | (TruthSkin._spread(int(q.x)) << 1) | TruthSkin._spread(int(q.z))
			list[i] = (pc << 54) | (m << 24) | v
		list.sort()
		for i in r.y:
			out[r.x + i] = list[i] & 0xFFFFFF
	return out


## The triangle rows (x, y, z, part) with every part's run sorted by mesh piece, then along a Morton curve of the
## rest pose, so 16 in a row sit together (TRI_GLSL). A part's range holds the same triangles as before.
static func _tri_sorted(tp: TruthParts, piece_of: PackedInt32Array, tris: PackedInt32Array) -> PackedInt32Array:
	var out := tris.duplicate()
	for id: int in tp.t_range:
		var r: Vector2i = tp.t_range[id]
		var lo := {}
		var hi := {}
		var mid := PackedVector3Array(); mid.resize(r.y)
		var pcs := PackedInt32Array(); pcs.resize(r.y)
		for i in r.y:
			var o := (r.x + i) * 4
			var q := (tp.v_pos[tris[o]] + tp.v_pos[tris[o + 1]] + tp.v_pos[tris[o + 2]]) / 3.0
			var pc := piece_of[tp.v_bone[tris[o] * 4]]
			mid[i] = q; pcs[i] = pc
			lo[pc] = (lo[pc] as Vector3).min(q) if lo.has(pc) else q
			hi[pc] = (hi[pc] as Vector3).max(q) if hi.has(pc) else q
		var list := PackedInt64Array(); list.resize(r.y)
		for i in r.y:
			var pc := pcs[i]
			var q: Vector3 = (mid[i] - (lo[pc] as Vector3)) / ((hi[pc] as Vector3) - (lo[pc] as Vector3)).maxf(0.000001) * 1023.0
			var m := (TruthSkin._spread(int(q.y)) << 2) | (TruthSkin._spread(int(q.x)) << 1) | TruthSkin._spread(int(q.z))
			list[i] = (pc << 54) | (m << 24) | i
		list.sort()
		for i in r.y:
			var from := (r.x + (list[i] & 0xFFFFFF)) * 4
			for k in 4:
				out[(r.x + i) * 4 + k] = tris[from + k]
	return out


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
			c["words"] = _rule_words(gb["tp"], c["b"], c["b_not"]).to_byte_array()
			if _rd == null:
				return true
			c["b_rules"] = _buf(c["words"])
			c["set"] = _uset([g["b_sk"], gb["b_tri"], c["b_rules"], g["b_res"], gb["b_sk"], gb["b_order"], gb["b_box"], gb["b_tl"]], _in_shader)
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
	if _rd == null:
		_nat.call("remove", e["id"])
	for b in g["bufs"]:
		_rd.free_rid(b)
	_geos.erase(e["id"])


func free_all() -> void:
	for id in _geos.keys():
		remove_entity({"id": id})
	if _rd == null:
		return
	for rid in [_skin_pipe, _skin_shader, _in_pipe, _in_shader, _box_pipe, _box_shader, _tri_pipe, _tri_shader]:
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
		# motion: the pieces in the entity's own frame (without its scale, so distances stay world metres), now and
		# for the last two measured frames, next to the poses of those frames
		var np := tp.pieces.size()
		var node: Node3D = e["node"]
		var inv := Transform3D(node.global_transform.basis.orthonormalized(), node.global_position).inverse()
		var own: PackedFloat32Array = g["own"]
		var older := own.slice(0, np * 32)
		for pi in np:
			_put(own, pi * 16, inv * (tp.pieces[pi]["src"] as MeshInstance3D).global_transform)
		for i in older.size():
			own[np * 16 + i] = older[i]
		var hist: int = g["hist"]
		if _rd == null:
			g["low_bytes"] = _nat.call("skin", e["id"], hist, np, g["pose_data"].to_byte_array(), g["pose1"].to_byte_array(),
				g["pose2"].to_byte_array(), piece.to_byte_array(), own.to_byte_array())
			assert(g["low_bytes"].size() == 768 * 4, "TruthNative.skin refused the frame")
			g["pose2"] = g["pose1"]
			g["pose1"] = g["pose_data"].duplicate()
			g["hist"] = mini(2, hist + 1)
			g["hist_now"] = hist
			todo.append([e, g])
			continue
		_rd.buffer_update(g["b_own"], 0, own.size() * 4, own.to_byte_array())
		if hist >= 1:
			_rd.buffer_update(g["b_pose1"], 0, g["pose1"].size() * 4, g["pose1"].to_byte_array())
		if hist >= 2:
			_rd.buffer_update(g["b_pose2"], 0, g["pose2"].size() * 4, g["pose2"].to_byte_array())
		g["pose2"] = g["pose1"]
		g["pose1"] = g["pose_data"].duplicate()
		g["hist"] = mini(2, hist + 1)
		g["hist_now"] = hist
		_rd.buffer_update(g["b_piece"], 0, piece.size() * 4, piece.to_byte_array())
		_rd.buffer_update(g["b_pose"], 0, g["pose_data"].size() * 4, g["pose_data"].to_byte_array())
		_rd.buffer_update(g["b_low"], 0, g["low_init"].size(), g["low_init"])
		_rd.buffer_update(g["b_res"], 0, g["res_init"].size(), g["res_init"])
		var cl := _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(cl, _skin_pipe)
		_rd.compute_list_bind_uniform_set(cl, g["set_skin"], 0)
		var pc := PackedInt32Array([g["nv"], hist, np, 0]).to_byte_array()
		_rd.compute_list_set_push_constant(cl, pc, pc.size())
		_rd.compute_list_dispatch(cl, (g["nv"] + 63) / 64, 1, 1)
		_rd.compute_list_add_barrier(cl)
		_rd.compute_list_bind_compute_pipeline(cl, _box_pipe)
		_rd.compute_list_bind_uniform_set(cl, g["set_box"], 0)
		_rd.compute_list_set_push_constant(cl, pc, pc.size())
		_rd.compute_list_dispatch(cl, ((g["nv"] + 63) / 64 + 63) / 64, 1, 1)
		if g["nt"] > 0:
			_rd.compute_list_bind_compute_pipeline(cl, _tri_pipe)
			_rd.compute_list_bind_uniform_set(cl, g["set_tri"], 0)
			var pt := PackedInt32Array([g["nt"], 0, 0, 0]).to_byte_array()
			_rd.compute_list_set_push_constant(cl, pt, pt.size())
			_rd.compute_list_dispatch(cl, ((g["nt"] + 15) / 16 + 63) / 64, 1, 1)
		_rd.compute_list_add_barrier(cl)
		_rd.compute_list_bind_compute_pipeline(cl, _in_pipe)
		_rd.compute_list_bind_uniform_set(cl, g["set_in"], 0)
		for ri in g["rules"].size():
			_inside(cl, g["rules"][ri], ri, ri)
		_rd.compute_list_end()
		todo.append([e, g])
	for eg in todo:   # 2. rules against another entity, now that every entity is skinned for this frame
		var g: Dictionary = eg[1]
		if _rd == null:
			var res := PackedInt32Array()
			var table: PackedByteArray = g["table"].to_byte_array()
			for ri in g["rules"].size():
				res.append_array(_inside_native(g, g["id"], g["rules"][ri], table.slice(ri * RULE_WORDS * 4, (ri + 1) * RULE_WORDS * 4)))
			for c: Dictionary in g["cross"]:
				c["live"] = _cross_ready(g, c)
				res.append_array(_inside_native(g, c["b_id"], c, c["words"]) if c["live"] else PackedInt32Array([0, 0, 0, 0]))
			g["res_bytes"] = res.to_byte_array()
			continue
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
		var hist: int = g["hist_now"]
		var names: Array = []   # the name of each result slot; "" = a cross rule whose other entity is not there
		for r in g["rules"]:
			names.append(r["name"])
		for c in g["cross"]:
			names.append(c["name"] if c["live"] else "")
		if _rd == null:
			done.call(ent_name, _result(g, names, hist, g["low_bytes"], g["res_bytes"], floor_y))
		elif async:
			var got := {}
			var step := func(bytes: PackedByteArray, key: String) -> void:   # bind() appends its arguments
				got[key] = bytes
				if got.size() == 2:
					done.call(ent_name, _result(g, names, hist, got["low"], got["res"], floor_y))
			_rd.buffer_get_data_async(g["b_low"], step.bind("low"))
			_rd.buffer_get_data_async(g["b_res"], step.bind("res"))
			pending += 1
		else:
			done.call(ent_name, _result(g, names, hist, _rd.buffer_get_data(g["b_low"]), _rd.buffer_get_data(g["b_res"]), floor_y))
	return pending


## One rule on the CPU: [deepest << 8 | part, inside vertices, candidates, 0], over every A range.
func _inside_native(g: Dictionary, b_id: int, rule: Dictionary, words: PackedByteArray) -> PackedInt32Array:
	var out := PackedInt32Array([0, 0, 0, 0])
	for a: Vector2i in rule["a"]:
		var r: PackedInt32Array = (_nat.call("inside", g["id"], b_id, a.x, a.y, rule["reach"], MIN_DEPTH, words) as PackedByteArray).to_int32_array()
		assert(r.size() == 4, "TruthNative.inside refused the rule")
		if _u(r[0]) > _u(out[0]):
			out[0] = r[0]
		out[1] += r[1]
		out[2] += r[2]
		out[3] += r[3]
	return out


func _inside(cl: int, rule: Dictionary, table_row: int, slot: int) -> void:
	for a: Vector2i in rule["a"]:
		var pb := PackedInt32Array([a.x, a.y, table_row, slot]).to_byte_array()
		pb.append_array(PackedFloat32Array([rule["reach"], MIN_DEPTH, 1.0 if _exact else 0.0, 0.0]).to_byte_array())
		_rd.compute_list_set_push_constant(cl, pb, pb.size())
		_rd.compute_list_dispatch(cl, (a.y + 63) / 64, 1, 1)


static func _u(x: int) -> int:
	return x if x >= 0 else x + 4294967296


func _result(g: Dictionary, names: Array, hist: int, low_bytes: PackedByteArray, res_bytes: PackedByteArray, floor_y: float) -> Dictionary:
	var tp: TruthParts = g["tp"]
	var low := low_bytes.to_int32_array()
	var res := res_bytes.to_int32_array()
	var d := {"low_cm": {}, "inside_cm": {}, "inside_part": {}, "inside_verts": {}}
	if hist >= 1:
		d["step_cm"] = {}
	if hist >= 2:
		d["pop_cm"] = {}
	for p in tp.parts:
		var raw := low[p["id"]]
		if raw != -1:
			var y := (raw if raw >= 0 else raw + 4294967296) / 100000.0 - 1000.0
			d["low_cm"][p["name"]] = snappedf((y - floor_y) * 100.0, 0.01)
			if hist >= 1:
				d["step_cm"][p["name"]] = snappedf(_u(low[256 + p["id"]]) / 1000.0, 0.01)
			if hist >= 2:
				d["pop_cm"][p["name"]] = snappedf(_u(low[512 + p["id"]]) / 1000.0, 0.01)
	for ri in names.size():
		if names[ri] == "":
			continue
		var key := res[ri * 4] if res[ri * 4] >= 0 else res[ri * 4] + 4294967296
		d["inside_cm"][names[ri]] = snappedf((key >> 8) / 100.0, 0.01)
		d["inside_part"][names[ri]] = tp.part_name(key & 255) if (key >> 8) > 0 else ""
		d["inside_verts"][names[ri]] = res[ri * 4 + 1]
		if _counts:
			d["cand_%d" % ri] = res[ri * 4 + 2]
			d["full_%d" % ri] = res[ri * 4 + 3]
	return d
