extends Control
## Split screen: the gravel path in two viewports sharing one world. Left: the fly camera (hold the
## right mouse button to look, WASD/QE to move); right: a second camera walking down the path,
## registered with GADSManager.add_camera, so each half has the near-camera field and pebbles
## around its own camera. Keys: M toggles the right camera between its own near field and
## parallax only.
##     python tools/godot.py res://demo/split_screen.tscn

const Builder := preload("res://demo/scenes/demo_builder.gd")
const FlyCamera := preload("res://demo/fly_camera.gd")

var gads: GADSManager
var walker: Camera3D
var _time := 0.0
var _near_field := true
var _label: Label


func _ready() -> void:
	var box := HBoxContainer.new()
	box.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	box.add_theme_constant_override(&"separation", 4)
	add_child(box)
	var left := _pane(box)
	var right := _pane(box)
	var scene := Builder.build(0)
	var cam := scene.get_node("Camera") as Camera3D
	# Before the scene enters the tree (see demo_main.gd).
	cam.set_script(FlyCamera)
	left.add_child(scene)
	cam.current = true
	right.world_3d = left.find_world_3d()
	walker = Camera3D.new()
	walker.fov = 70.0
	walker.near = 0.03
	walker.far = 400.0
	right.add_child(walker)
	walker.current = true
	gads = scene.get_node("GADSManager") as GADSManager
	gads.preset = GADSSettings.Preset.ULTRA
	gads.add_camera(walker)
	_label = Label.new()
	_label.position = Vector2(12, 8)
	add_child(_label)
	_sync_label()


func _pane(box: HBoxContainer) -> SubViewport:
	var container := SubViewportContainer.new()
	container.stretch = true
	container.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	box.add_child(container)
	var vp := SubViewport.new()
	container.add_child(vp)
	return vp


func _process(delta: float) -> void:
	_time += delta
	var z := 20.0 - fmod(_time * 1.2, 40.0)
	var x := Builder.path_x(z)
	var ahead := z - 6.0
	walker.look_at_from_position(Vector3(x, Builder.terrain_height(x, z) + 1.7, z),
		Vector3(Builder.path_x(ahead), Builder.terrain_height(Builder.path_x(ahead), ahead), ahead))


func _unhandled_key_input(event: InputEvent) -> void:
	var key := event as InputEventKey
	if key != null and key.pressed and not key.echo and key.keycode == KEY_M:
		_near_field = not _near_field
		gads.add_camera(walker, _near_field)
		_sync_label()


func _sync_label() -> void:
	_label.text = "Split screen. Right camera: %s (M)" % ("own near field" if _near_field else "parallax only")
