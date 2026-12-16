extends Node3D
## Truth demo, primitives only: the critter plays idle, walk and tuck while the camera orbits and a pillar passes in
## front of it. Run the project: it captures 165 frames to user://truth_demo (or to `-- --truth=<dir>`) and quits.
## Then judge the rules in demo/parts.json:   python addons/truth/tools/check.py <dir>
## tuck swings the tail through the body on purpose, so the verdict ends with TRUTH FAIL critter.tail_not_in_body.
## Every frame is posed from its number, not from the clock: one machine and driver give the same bytes on each run.

const FPS := 30.0
const CLIPS := [["idle", 2.0], ["walk", 2.0], ["tuck", 1.5]]

var _ap: AnimationPlayer
var _cam: Camera3D
var _pillar: MeshInstance3D
var _frame := 0


func _ready() -> void:
	var critter: Node3D = preload("critter.tscn").instantiate()
	add_child(critter)
	_ap = critter.get_node("AnimationPlayer")
	Truth.register(critter, "critter", "res://addons/truth/demo/parts.json")
	var world := Node3D.new()   # everything else that can hide the critter: one entity, one part
	add_child(world)
	var ground := MeshInstance3D.new()
	ground.mesh = PlaneMesh.new()
	(ground.mesh as PlaneMesh).size = Vector2(20, 20)
	ground.material_override = _colour(Color(0.42, 0.5, 0.38))
	world.add_child(ground)
	_pillar = MeshInstance3D.new()
	_pillar.mesh = BoxMesh.new()
	(_pillar.mesh as BoxMesh).size = Vector3(0.14, 1.3, 0.14)
	_pillar.material_override = _colour(Color(0.3, 0.32, 0.4))
	world.add_child(_pillar)
	Truth.register(world, "world")
	_cam = Camera3D.new()
	_cam.fov = 40.0
	add_child(_cam)
	_cam.current = true
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.62, 0.74, 0.86)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.55, 0.55, 0.55)
	_cam.environment = env
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, -30, 0)
	sun.shadow_enabled = true
	add_child(sun)
	if not Truth.active:
		Truth.start({"dir": ProjectSettings.globalize_path("user://truth_demo"), "png": 5, "rgb": 5})


func _process(_dt: float) -> void:
	var t := _frame / FPS
	var clip := ""
	for c in CLIPS:
		if clip == "" and t < c[1]:
			clip = c[0]
		elif clip == "":
			t -= c[1]
	if clip == "":   # every clip shown, every frame captured
		Truth.stop()
		print("Truth demo: wrote ", Truth.out_dir, "  ->  python addons/truth/tools/check.py \"", Truth.out_dir, "\"")
		get_tree().quit(0)
		return
	_ap.play(clip)
	_ap.pause()
	_ap.seek(t, true)
	Truth.tag = "%s@%.3f" % [clip, t]
	var yaw := deg_to_rad(35.0 + _frame)
	_cam.look_at_from_position(Vector3(sin(yaw) * 3.2, 1.1, cos(yaw) * 3.2), Vector3(0, 0.45, 0))
	var a := deg_to_rad(_frame * 2.5)
	_pillar.position = Vector3(sin(a) * 1.1, 0.65, cos(a) * 1.1)
	_frame += 1


func _colour(c: Color) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	return m
