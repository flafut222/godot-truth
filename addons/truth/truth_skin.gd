extends RefCounted
## Geometry checks on the CPU: the ones a run without a RenderingDevice (--headless) can still do, and the ones
## about motion between two frames. Per entity, per part:
##   low_cm[part]    lowest vertex above the entity's origin plane (its feet level); negative = below. Same number as
##                   truth_geo.gd gives on the GPU, for parts that come within 10 cm of the plane; a part that stays
##                   higher reports a lower bound (it is at least that high).
##   step_cm[part]   how far its fastest vertex moved since the last measured frame
##   pop_cm[part]    how far its worst vertex is from where constant velocity would have put it
##                   (|p(t) - 2 p(t-1) + p(t-2)|): a teleport, a snapped pose, a clip that starts without a blend
## step and pop are measured in the entity's own frame (its node's position and rotation), so walking, turning and
## being carried do not count; they compare measured frames, so they mean "per frame" only with --truth-every=1.
## Values under 2 cm are upper bounds (the bound alone showed the part moved less than that).
## How it stays cheap in GDScript: a vertex is a weighted mean of its bones' transforms of one point, so a box around
## the points a bone carries bounds what any of them can do. Vertices are grouped by part and strongest bone, in
## small compact chunks; each frame every chunk gets a bound from its boxes, and only chunks whose bound could still
## change the answer are skinned vertex by vertex. Standing on a floor that is the soles; in a still pose nothing.

const TruthParts := preload("truth_parts.gd")

const CHUNK := 128           # vertices per chunk
const LOW_BAND := 0.10       # m above the origin plane: parts whose bound is higher are not skinned
const MOVE_BAND := 0.02      # m: step and pop bounds under this are reported as they are

var _ents := {}       # entity id -> {tp, skels, skel_off, poses, pal_bone, pal_piece, binds, grp_*, box_*, l1, l2, hist}
var _grabs := {}      # entity id -> [Callable] connected to skeleton_updated
var skinned := 0      # vertices skinned exactly so far (for the cost line)


func add_entity(e: Dictionary) -> void:
	var tp: TruthParts = e["parts"]
	var nv := tp.v_pos.size()
	if nv == 0:
		return
	var g := {"tp": tp, "skels": [], "skel_off": [], "hist": 0}
	var nbones := 0
	for sk in tp.skeletons:
		if sk != null and not g["skels"].has(sk):
			g["skels"].append(sk)
			g["skel_off"].append(nbones)
			nbones += (sk as Skeleton3D).get_bone_count()
	var poses: Array[Transform3D] = []
	poses.resize(maxi(1, nbones))
	g["poses"] = poses
	var pal_bone := PackedInt32Array()
	var pal_piece := PackedInt32Array()
	var binds: Array[Transform3D] = []
	for pe: Dictionary in tp.palette:
		var sk: Skeleton3D = tp.skeletons[pe["piece"]]
		pal_bone.append(-1 if pe["bone"] < 0 or sk == null else g["skel_off"][g["skels"].find(sk)] + pe["bone"])
		pal_piece.append(pe["piece"])
		binds.append(pe["bind"])
	g["pal_bone"] = pal_bone
	g["pal_piece"] = pal_piece
	g["binds"] = binds

	# vertices by (part, strongest bone), each list sorted along a Morton curve so the chunks are compact lumps
	var by_key := {}
	var lo_key := {}
	var hi_key := {}
	for v in nv:
		var o := v * 4
		var best := 0
		for k in range(1, 4):
			if tp.v_wgt[o + k] > tp.v_wgt[o + best]:
				best = k
		var key := (tp.v_part[v] << 20) | tp.v_bone[o + best]
		if not by_key.has(key):
			by_key[key] = PackedInt32Array()
			lo_key[key] = tp.v_pos[v]
			hi_key[key] = tp.v_pos[v]
		by_key[key].append(v)   # untyped: appends in place
		lo_key[key] = (lo_key[key] as Vector3).min(tp.v_pos[v])
		hi_key[key] = (hi_key[key] as Vector3).max(tp.v_pos[v])
	var keys := by_key.keys()
	keys.sort()
	var grp_part := PackedInt32Array()
	var grp_verts: Array[PackedInt32Array] = []
	var grp_box := PackedInt32Array()      # first box, box count per group
	var box_pal := PackedInt32Array()
	var box_c := PackedVector3Array()
	var box_e := PackedVector3Array()
	var part_groups := {}
	for key: int in keys:
		var list := PackedInt64Array()
		var origin: Vector3 = lo_key[key]
		var cell: Vector3 = ((hi_key[key] as Vector3) - origin).maxf(0.000001) / 1023.0
		for v: int in by_key[key]:
			var q := (tp.v_pos[v] - origin) / cell
			list.append((((_spread(int(q.y)) << 2) | (_spread(int(q.x)) << 1) | _spread(int(q.z))) << 24) | v)
		list.sort()
		for c0 in range(0, list.size(), CHUNK):
			var verts := PackedInt32Array()
			var lo := {}
			var hi := {}
			for i in range(c0, mini(c0 + CHUNK, list.size())):
				var v := list[i] & 0xFFFFFF
				verts.append(v)
				var q := tp.v_pos[v]
				for k in 4:
					if tp.v_wgt[v * 4 + k] > 0.0:
						var j := tp.v_bone[v * 4 + k]
						if lo.has(j):
							lo[j] = (lo[j] as Vector3).min(q)
							hi[j] = (hi[j] as Vector3).max(q)
						else:
							lo[j] = q
							hi[j] = q
			var gi := grp_part.size()
			grp_part.append(key >> 20)
			grp_verts.append(verts)
			grp_box.append(box_pal.size())
			grp_box.append(lo.size())
			for j: int in lo:
				var a: Vector3 = lo[j]
				var b: Vector3 = hi[j]
				box_pal.append(j)
				box_c.append((a + b) * 0.5)
				box_e.append((b - a) * 0.5)
			if not part_groups.has(key >> 20):
				part_groups[key >> 20] = PackedInt32Array()
			part_groups[key >> 20].append(gi)
	g["grp_part"] = grp_part
	g["grp_verts"] = grp_verts
	g["grp_box"] = grp_box
	g["box_pal"] = box_pal
	g["box_c"] = box_c
	g["box_e"] = box_e
	g["part_groups"] = part_groups
	_grabs[e["id"]] = []
	for si in g["skels"].size():
		var sk: Skeleton3D = g["skels"][si]
		var cb := _grab.bind(g, si)
		sk.skeleton_updated.connect(cb)
		_grabs[e["id"]].append(cb)
		_grab(g, si)
	_ents[e["id"]] = g


## 10 bits spread to every third bit (Morton code).
static func _spread(x: int) -> int:
	x = (x | (x << 16)) & 0x030000FF
	x = (x | (x << 8)) & 0x0300F00F
	x = (x | (x << 4)) & 0x030C30C3
	return (x | (x << 2)) & 0x09249249


## Final bone poses (model space), valid only inside skeleton_updated: modifiers are rolled back afterwards.
func _grab(g: Dictionary, si: int) -> void:
	var sk: Skeleton3D = g["skels"][si]
	var poses: Array[Transform3D] = g["poses"]
	var o: int = g["skel_off"][si]
	for b in sk.get_bone_count():
		poses[o + b] = sk.get_bone_global_pose(b)


func remove_entity(e: Dictionary) -> void:
	if not _ents.has(e["id"]):
		return
	var g: Dictionary = _ents[e["id"]]
	for si in g["skels"].size():
		if is_instance_valid(g["skels"][si]) and g["skels"][si].skeleton_updated.is_connected(_grabs[e["id"]][si]):
			g["skels"][si].skeleton_updated.disconnect(_grabs[e["id"]][si])
	_grabs.erase(e["id"])
	_ents.erase(e["id"])


func free_all() -> void:
	for id in _ents.keys():
		remove_entity({"id": id})


## {low_cm, step_cm, pop_cm} of one entity for this frame; step and pop appear from its second and third frame.
func measure(e: Dictionary, low: bool, motion: bool) -> Dictionary:
	var d := {}
	if not _ents.has(e["id"]):
		return d
	var g: Dictionary = _ents[e["id"]]
	var tp: TruthParts = g["tp"]
	var node: Node3D = e["node"]
	var piece_xf: Array[Transform3D] = []
	for p: Dictionary in tp.pieces:
		piece_xf.append((p["src"] as MeshInstance3D).global_transform)
	var poses: Array[Transform3D] = g["poses"]
	var binds: Array[Transform3D] = g["binds"]
	var pal_bone: PackedInt32Array = g["pal_bone"]
	var pal_piece: PackedInt32Array = g["pal_piece"]
	var world: Array[Transform3D] = []
	world.resize(binds.size())
	for j in binds.size():
		var b := pal_bone[j]
		world[j] = piece_xf[pal_piece[j]] if b < 0 else piece_xf[pal_piece[j]] * (poses[b] * binds[j])
	if low:
		d["low_cm"] = _per_part(g, world, 0, node.global_position.y)
	if motion:
		# the entity's frame without its scale, so the distances stay in world metres
		var inv := Transform3D(node.global_transform.basis.orthonormalized(), node.global_position).inverse()
		var own: Array[Transform3D] = []
		own.resize(world.size())
		for j in world.size():
			own[j] = inv * world[j]
		var hist: int = g["hist"]
		if hist >= 1:
			var l1: Array[Transform3D] = g["l1"]
			var d1: Array[Transform3D] = []
			d1.resize(own.size())
			for j in own.size():
				var a := own[j]
				var b := l1[j]
				d1[j] = Transform3D(a.basis.x - b.basis.x, a.basis.y - b.basis.y, a.basis.z - b.basis.z, a.origin - b.origin)
			d["step_cm"] = _per_part(g, d1, 1, 0.0)
			if hist >= 2:
				var l2: Array[Transform3D] = g["l2"]
				var d2: Array[Transform3D] = []
				d2.resize(own.size())
				for j in own.size():
					var a := own[j]
					var b := l1[j]
					var c := l2[j]
					d2[j] = Transform3D(a.basis.x - 2.0 * b.basis.x + c.basis.x, a.basis.y - 2.0 * b.basis.y + c.basis.y,
						a.basis.z - 2.0 * b.basis.z + c.basis.z, a.origin - 2.0 * b.origin + c.origin)
				d["pop_cm"] = _per_part(g, d2, 1, 0.0)
			g["l2"] = l1
		g["l1"] = own
		g["hist"] = mini(2, hist + 1)
	return d


## mode 0: the lowest y under `maps` minus floor_y. mode 1: the longest vector `maps` gives. Per part, in cm.
func _per_part(g: Dictionary, maps: Array[Transform3D], mode: int, floor_y: float) -> Dictionary:
	var tp: TruthParts = g["tp"]
	var grp_box: PackedInt32Array = g["grp_box"]
	var box_pal: PackedInt32Array = g["box_pal"]
	var box_c: PackedVector3Array = g["box_c"]
	var box_e: PackedVector3Array = g["box_e"]
	var grp_verts: Array[PackedInt32Array] = g["grp_verts"]
	var ng := grp_verts.size()
	var bound := PackedFloat32Array()
	bound.resize(ng)
	var cols := PackedVector3Array()   # mode 1: how much each map stretches along x, y, z
	if mode == 1:
		for t in maps:
			cols.append(Vector3(t.basis.x.length(), t.basis.y.length(), t.basis.z.length()))
	for gi in ng:
		var first := grp_box[gi * 2]
		var worst := INF if mode == 0 else 0.0
		for bi in range(first, first + grp_box[gi * 2 + 1]):
			var j := box_pal[bi]
			var t := maps[j]
			if mode == 0:
				var row := Vector3(t.basis.x.y, t.basis.y.y, t.basis.z.y)
				var y := row.dot(box_c[bi]) + t.origin.y - row.abs().dot(box_e[bi])
				if y < worst:
					worst = y
			else:   # no point of the box can get farther than its centre plus the stretched half-size
				var l := (t * box_c[bi]).length() + cols[j].dot(box_e[bi])
				if l * l > worst:
					worst = l * l
		bound[gi] = worst
	var out := {}
	for p: Dictionary in tp.parts:
		if not g["part_groups"].has(p["id"]):
			continue
		var order: Array = []
		for gi: int in g["part_groups"][p["id"]]:
			order.append([bound[gi] if mode == 0 else -bound[gi], gi])
		order.sort()
		var best: float
		if mode == 0:
			best = order[0][0]
			if best - floor_y < LOW_BAND:
				best = INF
				for og in order:
					if og[0] >= best:
						break
					best = _exact(tp, grp_verts[og[1]], maps, 0, best)
			out[p["name"]] = snappedf((best - floor_y) * 100.0, 0.01)
		else:
			best = -order[0][0]
			if best > MOVE_BAND * MOVE_BAND:
				best = 0.0
				for og in order:
					if -og[0] <= best:
						break
					best = _exact(tp, grp_verts[og[1]], maps, 1, best)
			out[p["name"]] = snappedf(sqrt(best) * 100.0, 0.01)
	return out


## The same linear blend skinning as the GPU does, on a chunk's vertices: lowest y (mode 0) or longest vector squared.
func _exact(tp: TruthParts, verts: PackedInt32Array, maps: Array[Transform3D], mode: int, best: float) -> float:
	var pos := tp.v_pos
	var bone := tp.v_bone
	var wgt := tp.v_wgt
	skinned += verts.size()
	for v in verts:
		var o := v * 4
		var q := pos[v]
		var p := Vector3.ZERO
		for k in 4:
			var w := wgt[o + k]
			if w > 0.0:
				p += (maps[bone[o + k]] * q) * w
		if mode == 0:
			if p.y < best:
				best = p.y
		else:
			var l := p.length_squared()
			if l > best:
				best = l
	return best
