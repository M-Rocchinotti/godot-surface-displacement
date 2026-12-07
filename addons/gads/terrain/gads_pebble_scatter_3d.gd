@tool
@icon("res://addons/gads/icons/gads_pebble_scatter_3d.svg")
class_name GADSPebbleScatter3D
extends Node3D
## Loose pebbles around the camera on the ground of its parent [GADSDisplacementField3D]: real little
## stones with silhouettes, which break the "painted on" look of gravel at grazing angles.
##
## One GPUParticles3D whose particles are pebble slots in a window of cells that follows the
## camera (the pattern of Terrain3D's particle example, MIT); a particle shader places each pebble
## from a hash of its cell's world coordinates, on the ground plus the layer's relief, with density
## from the layer weights and a preference for the height map's valleys. Pebble meshes are
## generated here (noise-displaced icospheres, 80 triangles); pebbles cast no shadows.

## Fraction of the slots used (0-1); [GADSManager] presets set it.
@export_range(0.0, 1.0, 0.05) var density := 1.0:
	set(value):
		density = value
		_dirty = true
## Pebbles fade out (shrink) towards this distance from the camera (m).
@export_range(2.0, 30.0, 0.5, "suffix:m") var radius := 8.0:
	set(value):
		radius = value
		_dirty = true
## Pebble slots per cell (the maximum density: slots / cell_size^2 per square metre).
@export_range(1, 128) var per_cell := 24:
	set(value):
		per_cell = value
		_dirty = true
@export_range(0.25, 4.0, 0.25, "suffix:m") var cell_size := 1.0:
	set(value):
		cell_size = value
		_dirty = true
## Smallest and largest pebble (longest axis, m).
@export var size_range := Vector2(0.012, 0.035):
	set(value):
		size_range = value
		_dirty = true
## How strongly pebbles prefer the height map's valleys (0 = anywhere).
@export_range(0.0, 8.0, 0.25) var valley_bias := 1.0:
	set(value):
		valley_bias = value
		_dirty = true
## Density multiplier per field layer (x = layer 0 ...); default: pebbles on layer 0 only.
@export var layer_density := Vector4(1.0, 0.0, 0.0, 0.0):
	set(value):
		layer_density = value
		_dirty = true

const PROCESS_SHADER := preload("res://addons/gads/render/shaders/gads_pebble_process.gdshader")
const PEBBLE_SHADER := preload("res://addons/gads/render/shaders/gads_pebble.gdshader")
const COPIED_FROM_FIELD := ["ground_mode", "ground_data", "ground_rect", "ground_decode", "layer_count",
		"layer_height", "layer_a", "layer_b", "layer_c", "layer_e", "lift", "base_spacing"]
const COPIED_TO_PEBBLES := ["layer_albedo", "layer_orm", "layer_b", "layer_c", "layer_d", "layer_fx_cover_color", "layer_fx_cover", "layer_fx_water"]

var _particles: GPUParticles3D
var _process_material: ShaderMaterial
var _pebble_material: ShaderMaterial
var _dirty := true
## The field and parameter version last copied (see [method GADSDisplacementField3D.get_parameters_version]).
var _copied_field_id := 0
var _copied_version := -1
## The field's extra-camera views (see [method GADSDisplacementField3D.set_views]): camera instance
## id -> {"camera", "particles", "process", "version"}.
var _views := {}


func _enter_tree() -> void:
	add_to_group(&"gads_scatter")
	if _particles == null:
		_process_material = ShaderMaterial.new()
		_process_material.shader = PROCESS_SHADER
		_pebble_material = ShaderMaterial.new()
		_pebble_material.shader = PEBBLE_SHADER
		_particles = _make_particles("Pebbles", _process_material, make_pebble_mesh(1))


func _make_particles(node_name: String, process: ShaderMaterial, pebble_mesh: Mesh) -> GPUParticles3D:
	var particles := GPUParticles3D.new()
	particles.name = node_name
	particles.top_level = true
	# Moved in _process with the camera window: never physics-interpolated (see the field mesh).
	particles.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	particles.local_coords = false
	particles.explosiveness = 1.0
	particles.lifetime = 3600.0
	particles.interpolate = false
	particles.fract_delta = false
	# Process every frame (the default, 30 steps per second, would leave the new cells of a
	# moved window empty or showing their old pebbles for a frame or more).
	particles.fixed_fps = 0
	particles.process_material = process
	particles.draw_pass_1 = pebble_mesh
	particles.material_override = _pebble_material
	particles.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(particles, false, Node.INTERNAL_MODE_BACK)
	return particles


func _exit_tree() -> void:
	remove_from_group(&"gads_scatter")


## The window's cells per side for the current radius.
func get_window_cells() -> int:
	return 2 * ceili(radius / cell_size) + 1


## Particles in use (window cells^2 x per_cell).
func get_slot_count() -> int:
	var n := get_window_cells()
	return n * n * per_cell


func get_particles() -> GPUParticles3D:
	return _particles


func _process(_delta: float) -> void:
	var field := get_parent() as GADSDisplacementField3D
	if field == null or _particles == null:
		return
	# The pebbles lie on the field's ground: none while the field has none (a runtime bake running,
	# or a failed one), where they would sit on a flat sheet at the node's height.
	var shown := field.has_ground()
	if _particles.visible != shown:
		_particles.visible = shown
	var cam := field._find_camera()
	if cam == null:
		return
	if _dirty:
		_dirty = false
		_particles.amount = get_slot_count()
		_apply_window_params(_process_material)
		for v: Dictionary in _views.values():
			(v["particles"] as GPUParticles3D).amount = get_slot_count()
			_apply_window_params(v["process"])
	# Only when the field changed them: setting texture parameters rebuilds the materials' uniform
	# sets, which every frame would be wasted work.
	if field.get_instance_id() != _copied_field_id or field.get_parameters_version() != _copied_version:
		_copied_field_id = field.get_instance_id()
		_copied_version = field.get_parameters_version()
		var source := field.get_material()
		for param: String in COPIED_FROM_FIELD:
			_process_material.set_shader_parameter(param, source.get_shader_parameter(param))
		for param: String in COPIED_TO_PEBBLES:
			_pebble_material.set_shader_parameter(param, source.get_shader_parameter(param))
	if shown:
		_place(_particles, _process_material, cam.global_position)
	# Nothing to do with one camera (the field has no views).
	if not _views.is_empty() or field.get_main_layer() != 0 or _particles.layers != 1:
		_update_views(field)


func _apply_window_params(process: ShaderMaterial) -> void:
	process.set_shader_parameter("window_cells", get_window_cells())
	process.set_shader_parameter("per_cell", per_cell)
	process.set_shader_parameter("cell_size", cell_size)
	process.set_shader_parameter("radius", radius)
	process.set_shader_parameter("density", density)
	process.set_shader_parameter("size_range", size_range)
	process.set_shader_parameter("valley_bias", valley_bias)
	process.set_shader_parameter("layer_density", layer_density)


## Moves the window of [param particles] to camera position [param p].
func _place(particles: GPUParticles3D, process: ShaderMaterial, p: Vector3) -> void:
	var half := ceili(radius / cell_size)
	var first := Vector2(floorf(p.x / cell_size) - half, floorf(p.z / cell_size) - half)
	process.set_shader_parameter("window_cell", first)
	process.set_shader_parameter("camera_position", p)
	var extent := (half + 1) * cell_size
	particles.global_transform = Transform3D(Basis.IDENTITY, Vector3(p.x, 0.0, p.z))
	var range_y := Vector2(p.y - 50.0, 100.0)
	particles.visibility_aabb = AABB(Vector3(-extent, range_y.x, -extent), Vector3(2.0 * extent, range_y.y, 2.0 * extent))


## The cell window of [param cam]'s view (its first cell), or the main window's with null.
func get_window_cell(cam: Camera3D = null) -> Vector2:
	var process := _process_material
	if is_instance_valid(cam):
		var v: Dictionary = _views.get(cam.get_instance_id(), {})
		process = v.get("process")
	return process.get_shader_parameter("window_cell") if process != null else Vector2.INF


## The particles of [param cam]'s view (null: none).
func get_view_particles(cam: Camera3D) -> GPUParticles3D:
	var v: Dictionary = _views.get(cam.get_instance_id() if is_instance_valid(cam) else 0, {})
	return v.get("particles")


## A window of pebbles per view of the field, on the view's layer, from the view's material.
func _update_views(field: GADSDisplacementField3D) -> void:
	var main_layers := field.get_main_layer() if field.get_main_layer() != 0 else 1
	if _particles.layers != main_layers:
		_particles.layers = main_layers
	var cams := field.get_view_cameras()
	var wanted := {}
	for cam in cams:
		wanted[cam.get_instance_id()] = cam
	for id: int in _views.keys():
		if not wanted.has(id):
			(_views[id]["particles"] as Node).queue_free()
			_views.erase(id)
	for id: int in wanted:
		var cam: Camera3D = wanted[id]
		if not _views.has(id):
			var process := _process_material.duplicate() as ShaderMaterial
			var particles := _make_particles("PebblesView", process, _particles.draw_pass_1)
			particles.amount = _particles.amount
			_views[id] = {"camera": cam, "particles": particles, "process": process, "version": -1}
		var v: Dictionary = _views[id]
		var particles: GPUParticles3D = v["particles"]
		var process: ShaderMaterial = v["process"]
		var view_mesh := field.get_view_mesh_instance(cam)
		if particles.layers != view_mesh.layers:
			particles.layers = view_mesh.layers
		# Hidden with the view (e.g. until its streamed ground is there), and, as the main window,
		# while the field has no ground at all (a runtime bake running, or a failed one).
		var shown := view_mesh.visible and field.has_ground()
		if particles.visible != shown:
			particles.visible = shown
		var version := field.get_view_parameters_version(cam)
		if version != v["version"]:
			v["version"] = version
			var source := field.get_view_material(cam)
			for param: String in COPIED_FROM_FIELD:
				process.set_shader_parameter(param, source.get_shader_parameter(param))
		_place(particles, process, cam.global_position)


## A pebble: an icosphere subdivided [param subdivisions] times (1 = 80 triangles) with smooth
## low-frequency noise on the radius, unit size (radius about 0.5).
static func make_pebble_mesh(subdivisions: int, seed_value := 11) -> ArrayMesh:
	var t := (1.0 + sqrt(5.0)) / 2.0
	var verts := PackedVector3Array([
		Vector3(-1, t, 0), Vector3(1, t, 0), Vector3(-1, -t, 0), Vector3(1, -t, 0),
		Vector3(0, -1, t), Vector3(0, 1, t), Vector3(0, -1, -t), Vector3(0, 1, -t),
		Vector3(t, 0, -1), Vector3(t, 0, 1), Vector3(-t, 0, -1), Vector3(-t, 0, 1)])
	var faces := PackedInt32Array([0, 11, 5, 0, 5, 1, 0, 1, 7, 0, 7, 10, 0, 10, 11, 1, 5, 9, 5, 11, 4,
		11, 10, 2, 10, 7, 6, 7, 1, 8, 3, 9, 4, 3, 4, 2, 3, 2, 6, 3, 6, 8, 3, 8, 9, 4, 9, 5, 2, 4, 11,
		6, 2, 10, 8, 6, 7, 9, 8, 1])
	for i in verts.size():
		verts[i] = verts[i].normalized()
	for s in subdivisions:
		var mid := {}
		var next := PackedInt32Array()
		for f in range(0, faces.size(), 3):
			var m := []
			for e in 3:
				var a := faces[f + e]
				var b := faces[f + (e + 1) % 3]
				var key := Vector2i(mini(a, b), maxi(a, b))
				if not mid.has(key):
					mid[key] = verts.size()
					verts.append(((verts[a] + verts[b]) * 0.5).normalized())
				m.append(mid[key])
			next.append_array(PackedInt32Array([faces[f], m[0], m[2], faces[f + 1], m[1], m[0], faces[f + 2], m[2], m[1], m[0], m[1], m[2]]))
		faces = next
	var noise := FastNoiseLite.new()
	noise.seed = seed_value
	noise.frequency = 1.3
	for i in verts.size():
		verts[i] = verts[i] * 0.5 * (1.0 + 0.22 * noise.get_noise_3dv(verts[i] * 1.7))
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	# White vertex colours: the particle colour (the per-pebble tint) is multiplied with them.
	st.set_color(Color.WHITE)
	# Icosphere faces wind counter-clockwise from outside; Godot's front faces are clockwise.
	for f in range(0, faces.size(), 3):
		for e in [0, 2, 1]:
			st.add_vertex(verts[faces[f + e]])
	st.index()
	st.generate_normals()
	return st.commit()
