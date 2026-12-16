extends RefCounted
## parts.json (the anatomical contract, machine-readable) applied to one entity: every triangle gets one part id.
## A part claims geometry by mesh label ("mesh": material name minus "<asset>_", else the node name) and/or by
## bone subtree ("bones": a vertex belongs to the subtree of its dominant bone; deeper subtrees win over
## shallower ones and over mesh labels). A surface whose own material is named like a part's "mesh" label is that
## part, also inside a mesh of several surfaces. "whole_mesh": true makes the label win over bones and materials
## (a fur shell, or a hidden collision proxy that only the geometry rules use). No parts.json: one part, id 1 "all".
## Materials (optional): "materials": [{id, name, class}] with ids 1..31, and "material_mask": an 8-bit PNG next to
## parts.json in the mesh's UVs whose texel value is the material id (0 = not classified). The ID pass samples it
## per pixel (nearest). A mesh whose surfaces each have their own 0-1 UV space and texture set gives a map instead,
## one mask per surface material (the glb's material names): "material_mask": {"body": "material_mask_body.png",
## "hero": "material_mask_hero.png"}; a surface the map doesn't name gets material id 0.
## A part with "material": <name> claims the triangles painted with that material (it wins over
## bones and mesh labels): how a tusk fused into a one-mesh head still becomes a part.
## Out: twin meshes with one surface per part (for the ID and coverage passes) and a vertex/triangle soup
## sorted by part (for the geometric checks in truth_geo.gd).

const MAX_PART_ID := 255
const MAX_MATERIAL_ID := 31

var asset := ""
var parts: Array = []            # [{id, name, class}] in parts.json order
var rules: Array = []            # parts.json "rules", untouched
var name_to_id := {}
var pieces: Array = []           # [{src: MeshInstance3D, twin: ArrayMesh, surf_part: PackedInt32Array, surf_cull: PackedInt32Array, surf_mask: [ImageTexture | null], pal0: int, skinned: bool}]
var unlabelled_tris := 0
var materials: Array = []        # [{id, name, class}] in parts.json order; empty = no material ids
var masks := {}                  # surface material name ("" = every surface) -> {tex: ImageTexture (R8, material id per texel), px, size}
var mask_file: Variant = ""      # the mask's path, or {surface material: path}; "" = none
var tris_total := 0

# Soup, vertices sorted by part id (0 = unlabelled first). Palette = one matrix per (piece, bind) or per rigid piece.
var v_pos := PackedVector3Array()
var v_nrm := PackedVector3Array()
var v_bone := PackedInt32Array()     # 4 palette indices per vertex
var v_wgt := PackedFloat32Array()    # 4 weights per vertex
var v_part := PackedInt32Array()
var tri := PackedInt32Array()        # 3 soup vertex ids per triangle, sorted by triangle part
var tri_part := PackedInt32Array()
var v_range := {}                    # part id -> Vector2i(first, count) in the soup
var t_range := {}                    # part id -> Vector2i(first, count) in triangles
var palette: Array = []              # [{piece: int, bone: int (-1 = rigid), bind: Transform3D}]
var skeletons: Array = []            # Skeleton3D per piece (or null)


static func norm_bone(s: String) -> String:
	var t := s.to_lower()
	if t.contains(":"):
		t = t.get_slice(":", t.get_slice_count(":") - 1)
	t = t.trim_prefix("mixamorig")
	var out := ""
	for ch in t:
		if (ch >= "a" and ch <= "z") or (ch >= "0" and ch <= "9"):
			out += ch
	return out


static func read_spec(path: String) -> Dictionary:
	if path == "" or not FileAccess.file_exists(path):
		return {}
	var j: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	assert(j is Dictionary and j.has("parts"), "parts.json needs a parts list: " + path)
	j["_dir"] = path.get_base_dir()
	return j


## Mesh label per MeshInstance3D: first material's name, else the node name; the common "<asset>_" stem is dropped.
static func labels(meshes: Array) -> Dictionary:
	var out := {}
	for m: MeshInstance3D in meshes:
		var pn := String(m.name)
		var mat := m.get_active_material(0)
		if mat != null and mat.resource_name != "":
			pn = mat.resource_name
		out[m] = pn.to_lower()
	var stem := ""
	for m in out:
		var s0: String = out[m]
		var head := s0.get_slice("_", 0) + "_" if s0.contains("_") else ""
		stem = head if stem == "" else (stem if stem == head else "-")
	if stem != "" and stem != "-" and out.size() > 1:
		for m in out:
			out[m] = (out[m] as String).trim_prefix(stem)
	return out


func build(root: Node, spec: Dictionary, skip: Array = []) -> void:
	asset = spec.get("asset", String(root.name))
	rules = spec.get("rules", [])
	var mesh_part := {}      # label -> part id
	var whole := {}          # part ids with "whole_mesh": their mesh label wins over bones and materials
	var bone_parts: Array = []   # [[norm bone name, part id]]
	var rest_part := 0       # "rest": true = the part of every triangle no mesh label or bone claims
	var mat_id := {}         # material name -> id
	var mat_part := {}       # material id -> the part that claims its triangles
	for m: Dictionary in spec.get("materials", []):
		var mid := int(m["id"])
		assert(mid >= 1 and mid <= MAX_MATERIAL_ID and not mat_id.values().has(mid), "material ids are unique, 1..31: %s" % m)
		materials.append({"id": mid, "name": m["name"], "class": m.get("class", m["name"])})
		mat_id[m["name"]] = mid
	var mm: Variant = spec.get("material_mask", "")
	var mask_files: Dictionary = (mm as Dictionary).duplicate() if mm is Dictionary else ({} if String(mm) == "" else {"": mm})
	var mask_used := {}
	for key: String in mask_files:
		var path := String(spec["_dir"]).path_join(mask_files[key])
		var img := Image.new()
		var err := img.load_png_from_buffer(FileAccess.get_file_as_bytes(path))   # raw bytes: never through the importer
		assert(err == OK and not materials.is_empty(), "material_mask needs a readable PNG and a materials list: " + path)
		img.convert(Image.FORMAT_R8)
		masks[key] = {"tex": ImageTexture.create_from_image(img), "px": img.get_data(), "size": img.get_size()}
		mask_files[key] = path
	if not mask_files.is_empty():
		mask_file = mask_files[""] if mask_files.has("") else mask_files
	if spec.is_empty():
		parts = [{"id": 1, "name": "all", "class": "all"}]
	for p: Dictionary in spec.get("parts", []):
		var id := int(p["id"])
		assert(id >= 1 and id <= MAX_PART_ID and not name_to_id.values().has(id), "part ids are unique, 1..255: %s" % p)
		parts.append({"id": id, "name": p["name"], "class": p.get("class", "")})
		name_to_id[p["name"]] = id
		var ml: Variant = p.get("mesh", [])
		for label in (ml if ml is Array else [ml]):
			mesh_part[String(label).to_lower()] = id
		if p.get("whole_mesh", false):
			whole[id] = true
		for b in p.get("bones", []):
			bone_parts.append([norm_bone(b), id])
		if p.has("material"):
			assert(mat_id.has(p["material"]) and not masks.is_empty(), "part %s claims a material the mask doesn't have" % p["name"])
			mat_part[mat_id[p["material"]]] = id
		if p.get("rest", false):
			assert(rest_part == 0, "one rest part at most")
			rest_part = id
	if spec.is_empty():
		name_to_id["all"] = 1

	var meshes: Array = []
	if root is MeshInstance3D and (root as MeshInstance3D).mesh != null:
		meshes.append(root)
	for m in root.find_children("*", "MeshInstance3D", true, false):
		if (m as MeshInstance3D).mesh != null and not skip.any(func(n: Node) -> bool: return n == m or n.is_ancestor_of(m)):
			meshes.append(m)   # skip: entities registered inside this one (a bow in the hand) keep their own meshes
	var label_of := labels(meshes)

	# Soup in creation order first; _sort_soup then makes each part one contiguous range.
	var pend_part := PackedInt32Array()
	var pend_tri := PackedInt32Array()
	var pend_tri_part := PackedInt32Array()

	for pi in meshes.size():
		var m: MeshInstance3D = meshes[pi]
		var skel: Skeleton3D = m.get_node_or_null(m.skeleton) as Skeleton3D if m.skeleton != NodePath("") else null
		var skinned := skel != null and m.mesh.surface_get_arrays(0)[Mesh.ARRAY_BONES] != null
		var pal0 := palette.size()
		var bind_bone := PackedInt32Array()
		if skinned:
			var skin := m.skin
			var nb := skin.get_bind_count() if skin != null else skel.get_bone_count()
			for j in nb:
				var bone := j
				var bind := Transform3D()
				if skin != null:
					bone = skin.get_bind_bone(j)
					if bone < 0 or skin.get_bind_name(j) != &"":
						bone = skel.find_bone(skin.get_bind_name(j))
					bind = skin.get_bind_pose(j)
				else:
					bind = skel.get_bone_global_rest(j).affine_inverse()
				bind_bone.append(bone)
				palette.append({"piece": pi, "bone": bone, "bind": bind})
		else:
			palette.append({"piece": pi, "bone": -1, "bind": Transform3D()})
		skeletons.append(skel if skinned else null)

		# bone -> part for this skeleton: shallower subtree roots first, deeper ones override.
		var bone_to_part := PackedInt32Array()
		if skinned and not bone_parts.is_empty():
			bone_to_part.resize(skel.get_bone_count())
			bone_to_part.fill(0)
			var roots: Array = []
			for bp in bone_parts:
				for b in skel.get_bone_count():
					if norm_bone(skel.get_bone_name(b)) == bp[0]:
						var depth := 0
						var q := b
						while skel.get_bone_parent(q) >= 0:
							q = skel.get_bone_parent(q)
							depth += 1
						roots.append([depth, b, bp[1]])
			roots.sort()
			for r in roots:
				var stack: Array = [r[1]]
				while not stack.is_empty():
					var b: int = stack.pop_back()
					bone_to_part[b] = r[2]
					for c in skel.get_bone_children(b):
						stack.append(c)

		var base_part: int = 1 if spec.is_empty() else int(mesh_part.get(label_of[m], rest_part))
		var twin := ArrayMesh.new()
		var surf_part := PackedInt32Array()
		var surf_cull := PackedInt32Array()
		var surf_mask: Array = []
		for s in m.mesh.get_surface_count():
			if m.mesh is ArrayMesh and (m.mesh as ArrayMesh).surface_get_primitive_type(s) != Mesh.PRIMITIVE_TRIANGLES:
				continue
			var arr := m.mesh.surface_get_arrays(s)
			var vs: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
			var ns: Variant = arr[Mesh.ARRAY_NORMAL]
			var idx: Variant = arr[Mesh.ARRAY_INDEX]
			if idx == null:
				idx = PackedInt32Array(range(vs.size()))
			var bs: Variant = arr[Mesh.ARRAY_BONES]
			var ws: Variant = arr[Mesh.ARRAY_WEIGHTS]
			var per := 0 if bs == null else (bs as PackedInt32Array).size() / vs.size()   # 4 or 8 influences
			var mat := m.get_active_material(s)
			# a surface whose own material names a part ("fur", or "<asset>_fur") is that part, whatever its mesh is
			var surf_part0 := base_part
			if mat != null and not spec.is_empty():
				var sl := mat.resource_name.to_lower()
				surf_part0 = int(mesh_part.get(sl, mesh_part.get(sl.substr(sl.find("_") + 1), base_part)))
			var keep: bool = whole.has(surf_part0)
			var mat_name := "" if masks.has("") or mat == null else mat.resource_name
			var sm: Dictionary = masks.get(mat_name, {})   # this surface's mask: its UVs, its texture set
			mask_used[mat_name] = true
			var uvs: Variant = arr[Mesh.ARRAY_TEX_UV] if not sm.is_empty() else null
			var mask_px: PackedByteArray = sm.get("px", PackedByteArray())
			var mask_size: Vector2i = sm.get("size", Vector2i.ZERO)
			var cull := BaseMaterial3D.CULL_BACK
			if mat is BaseMaterial3D:
				cull = (mat as BaseMaterial3D).cull_mode
			# vertex -> part, and its record in the pending soup
			var vpart := PackedInt32Array()
			vpart.resize(vs.size())
			var v0 := pend_part.size()
			for v in vs.size():
				var part := surf_part0
				var o := v * per
				var b4 := [0, 0, 0, 0]
				var w4 := [1.0, 0.0, 0.0, 0.0]
				if skinned:
					# top 4 influences (8-weight meshes are cut to their 4 strongest, renormalised)
					var order: Array = []
					for k in per:
						order.append([-ws[o + k], bs[o + k]])
					if per > 4:
						order.sort()
					var sum := 0.0
					for k in 4:
						sum += -order[k][0]
					var best := 0
					for k in 4:
						b4[k] = order[k][1]
						w4[k] = -order[k][0] / sum if sum > 0.0 else (1.0 if k == 0 else 0.0)
						if w4[k] > w4[best]:
							best = k
					if not bone_to_part.is_empty() and not keep:
						var bp: int = bone_to_part[bind_bone[b4[best]]]
						if bp != 0:
							part = bp
					for k in 4:
						b4[k] += pal0
				else:
					b4[0] = pal0
				vpart[v] = part
				pend_part.append(part)
				v_pos.append(vs[v])
				v_nrm.append(ns[v] if ns != null else Vector3.UP)
				v_bone.append_array(b4)
				v_wgt.append_array(w4)
			# triangles painted with a claimed material (3 of 4 samples: centre and halfway to each corner) go to
			# that part, with their vertices
			var claim := PackedInt32Array()
			if uvs != null and not mat_part.is_empty() and not keep:
				claim.resize(idx.size() / 3)
				claim.fill(0)
				for t in range(0, idx.size() - 2, 3):
					var ua: Vector2 = uvs[idx[t]]
					var ub: Vector2 = uvs[idx[t + 1]]
					var uc: Vector2 = uvs[idx[t + 2]]
					var mid := (ua + ub + uc) / 3.0
					var votes := {}
					for q: Vector2 in [mid, (mid + ua) * 0.5, (mid + ub) * 0.5, (mid + uc) * 0.5]:
						var x := clampi(int(q.x * mask_size.x), 0, mask_size.x - 1)
						var y := clampi(int(q.y * mask_size.y), 0, mask_size.y - 1)
						var mv := mask_px[y * mask_size.x + x]
						votes[mv] = votes.get(mv, 0) + 1
					for mv in votes:
						if votes[mv] >= 3 and mat_part.has(mv):
							claim[t / 3] = mat_part[mv]
							for k in 3:
								vpart[idx[t + k]] = mat_part[mv]
								pend_part[v0 + idx[t + k]] = mat_part[mv]
			# triangle -> part by majority of its vertices
			var by_part := {}
			for t in range(0, idx.size() - 2, 3):
				var a: int = idx[t]
				var b: int = idx[t + 1]
				var c: int = idx[t + 2]
				var p := vpart[a]
				if vpart[b] == vpart[c]:
					p = vpart[b]
				if not claim.is_empty() and claim[t / 3] != 0:
					p = claim[t / 3]
				if not by_part.has(p):
					by_part[p] = PackedInt32Array()
				by_part[p].append_array([a, b, c])   # untyped on purpose: a cast would append to a copy
				pend_tri.append_array([v0 + a, v0 + b, v0 + c])
				pend_tri_part.append(p)
			var keys := by_part.keys()
			keys.sort()
			for p in keys:
				var sa := []
				sa.resize(Mesh.ARRAY_MAX)
				sa[Mesh.ARRAY_VERTEX] = vs
				sa[Mesh.ARRAY_INDEX] = by_part[p]
				if uvs != null:
					sa[Mesh.ARRAY_TEX_UV] = uvs
				if skinned:
					sa[Mesh.ARRAY_BONES] = bs
					sa[Mesh.ARRAY_WEIGHTS] = ws
				twin.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, sa, [], {},
					Mesh.ARRAY_FLAG_USE_8_BONE_WEIGHTS if per == 8 else 0)
				surf_part.append(p)
				surf_cull.append(cull)
				surf_mask.append(sm.get("tex"))
				var n := (by_part[p] as PackedInt32Array).size() / 3
				tris_total += n
				if p == 0:
					unlabelled_tris += n
		pieces.append({"src": m, "twin": twin, "surf_part": surf_part, "surf_cull": surf_cull, "surf_mask": surf_mask, "pal0": pal0, "skinned": skinned})

	for key in masks:
		if not mask_used.has(key) and not meshes.is_empty():
			push_error("TRUTH %s: material_mask names '%s', a surface material the mesh doesn't have (it has %s)" % [asset, key, mask_used.keys()])
	_sort_soup(pend_part, pend_tri, pend_tri_part)


## Stable counting sort of vertices and triangles by part, so each part is one contiguous range.
func _sort_soup(pend_part: PackedInt32Array, pend_tri: PackedInt32Array, pend_tri_part: PackedInt32Array) -> void:
	var nv := pend_part.size()
	var count := PackedInt32Array()
	count.resize(MAX_PART_ID + 2)
	count.fill(0)
	for v in nv:
		count[pend_part[v] + 1] += 1
	for p in MAX_PART_ID + 1:
		if count[p + 1] > 0:
			v_range[p] = Vector2i(count[p], count[p + 1])
		count[p + 1] += count[p]
	var new_id := PackedInt32Array()
	new_id.resize(nv)
	var pos := v_pos.duplicate()
	var nrm := v_nrm.duplicate()
	var bone := v_bone.duplicate()
	var wgt := v_wgt.duplicate()
	v_part.resize(nv)
	var cursor := count.duplicate()
	for v in nv:
		var d := cursor[pend_part[v]]
		cursor[pend_part[v]] += 1
		new_id[v] = d
		v_pos[d] = pos[v]
		v_nrm[d] = nrm[v]
		v_part[d] = pend_part[v]
		for k in 4:
			v_bone[d * 4 + k] = bone[v * 4 + k]
			v_wgt[d * 4 + k] = wgt[v * 4 + k]
	var nt := pend_tri_part.size()
	count.fill(0)
	for t in nt:
		count[pend_tri_part[t] + 1] += 1
	for p in MAX_PART_ID + 1:
		if count[p + 1] > 0:
			t_range[p] = Vector2i(count[p], count[p + 1])
		count[p + 1] += count[p]
	tri.resize(nt * 3)
	tri_part.resize(nt)
	cursor = count.duplicate()
	for t in nt:
		var d := cursor[pend_tri_part[t]]
		cursor[pend_tri_part[t]] += 1
		tri_part[d] = pend_tri_part[t]
		for k in 3:
			tri[d * 3 + k] = new_id[pend_tri[t * 3 + k]]


func part_name(id: int) -> String:
	for p in parts:
		if p["id"] == id:
			return p["name"]
	return "unlabelled" if id == 0 else "part%d" % id


func ids_of(names: Array) -> PackedInt32Array:
	var out := PackedInt32Array()
	for n in names:
		assert(name_to_id.has(n), "parts.json rule names an unknown part: %s" % n)
		out.append(name_to_id[n])
	return out
