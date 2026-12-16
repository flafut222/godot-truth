extends Node3D
## Demo rig made of primitives only: a body, a head, four legs and a tail, each its own MeshInstance3D (the node name
## is the part label parts.json refers to), and three clips built in code. It faces +Z and stands on y = 0.
##   idle   the tail wags, the head nods
##   walk   the legs step, never below the floor
##   tuck   the tail swings round and through the body: the deliberate bug the rule tail_not_in_body catches

func _init() -> void:
	name = "Critter"
	var body := _piece("body", CapsuleMesh.new(), Color(0.55, 0.38, 0.24), self)
	(body.mesh as CapsuleMesh).radius = 0.22
	(body.mesh as CapsuleMesh).height = 0.9
	body.transform = Transform3D(Basis(Vector3.RIGHT, PI / 2), Vector3(0, 0.5, 0))
	var head := _piece("head", SphereMesh.new(), Color(0.85, 0.7, 0.5), self)
	(head.mesh as SphereMesh).radius = 0.18
	(head.mesh as SphereMesh).height = 0.36
	head.position = Vector3(0, 0.66, 0.56)
	for leg in [["leg_fl", 0.15, 0.28], ["leg_fr", -0.15, 0.28], ["leg_hl", 0.15, -0.28], ["leg_hr", -0.15, -0.28]]:
		var m := _piece(leg[0], CylinderMesh.new(), Color(0.3, 0.22, 0.16), self)
		(m.mesh as CylinderMesh).top_radius = 0.06
		(m.mesh as CylinderMesh).bottom_radius = 0.07
		(m.mesh as CylinderMesh).height = 0.36
		m.position = Vector3(leg[1], 0.18, leg[2])
	var pivot := Node3D.new()
	pivot.name = "tail_pivot"
	pivot.position = Vector3(0, 0.55, -0.46)
	pivot.rotation.x = 0.5
	add_child(pivot)
	var tail := _piece("tail", CapsuleMesh.new(), Color(0.9, 0.3, 0.2), pivot)
	(tail.mesh as CapsuleMesh).radius = 0.04
	(tail.mesh as CapsuleMesh).height = 0.5
	tail.transform = Transform3D(Basis(Vector3.RIGHT, PI / 2), Vector3(0, 0, -0.27))

	var lib := AnimationLibrary.new()
	var idle := _clip(2.0, true)
	_track(idle, "tail_pivot:rotation", [[0.0, Vector3(0.5, -0.4, 0)], [1.0, Vector3(0.5, 0.4, 0)], [2.0, Vector3(0.5, -0.4, 0)]])
	_track(idle, "head:position", [[0.0, Vector3(0, 0.66, 0.56)], [1.0, Vector3(0, 0.62, 0.58)], [2.0, Vector3(0, 0.66, 0.56)]])
	lib.add_animation(&"idle", idle)
	var walk := _clip(1.0, true)
	for leg in [["leg_fl", 0.15, 0.28, 0.0], ["leg_hr", -0.15, -0.28, 0.0], ["leg_fr", -0.15, 0.28, 0.5], ["leg_hl", 0.15, -0.28, 0.5]]:
		var keys: Array = []
		for k in 5:   # lifted and forward for half the cycle, on the floor and back for the other half
			var ph := fposmod(k * 0.25 + leg[3], 1.0)
			keys.append([k * 0.25, Vector3(leg[1], 0.18 + 0.06 * maxf(0.0, sin(ph * TAU)), leg[2] + 0.06 * cos(ph * TAU))])
		_track(walk, leg[0] + ":position", keys)
	_track(walk, "tail_pivot:rotation", [[0.0, Vector3(0.5, -0.2, 0)], [0.5, Vector3(0.5, 0.2, 0)], [1.0, Vector3(0.5, -0.2, 0)]])
	lib.add_animation(&"walk", walk)
	var tuck := _clip(1.5, false)
	_track(tuck, "tail_pivot:rotation", [[0.0, Vector3(0.5, 0, 0)], [0.75, Vector3(0.0, 2.44, 0)], [1.5, Vector3(0.5, 0, 0)]])
	lib.add_animation(&"tuck", tuck)
	var ap := AnimationPlayer.new()
	ap.name = "AnimationPlayer"
	add_child(ap)
	ap.add_animation_library(&"", lib)


func _piece(label: String, mesh: PrimitiveMesh, colour: Color, parent: Node3D) -> MeshInstance3D:
	var m := MeshInstance3D.new()
	m.name = label
	m.mesh = mesh
	var mat := StandardMaterial3D.new()
	mat.albedo_color = colour
	m.material_override = mat
	parent.add_child(m)
	return m


func _clip(length: float, loop: bool) -> Animation:
	var a := Animation.new()
	a.length = length
	a.loop_mode = Animation.LOOP_LINEAR if loop else Animation.LOOP_NONE
	return a


func _track(a: Animation, path: String, keys: Array) -> void:
	var t := a.add_track(Animation.TYPE_VALUE)
	a.track_set_path(t, NodePath(path))
	for k in keys:
		a.track_insert_key(t, k[0], k[1])
