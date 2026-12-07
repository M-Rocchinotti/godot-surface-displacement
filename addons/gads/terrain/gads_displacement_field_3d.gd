@tool
@icon("res://addons/gads/icons/gads_displacement_field_3d.svg")
class_name GADSDisplacementField3D
extends Node3D
## Real displaced ground geometry around the camera: a geometry clipmap whose vertices take their
## height from the ground's height maps, fading into the ground material's parallax occlusion
## mapping at its edge (7.7 m out with the default 3 rings of 96 quads at 4 cm).
##
## The field draws ON TOP of the original ground ("up only" relief plus [member lift]); the ground
## mesh and its collision stay. Its layers are the ground's own GADS materials
## (world-planar mapping, [code]height_center = 0[/code] so their parallax relief also sits
## above the surface). Where the ground under the field is not one of the layers, the field dives
## below it and the ground shows. Over no ground (past the edges of the ground meshes, in holes),
## over steps and under the ground it draws nothing, and next to a drop its vertices sink below the
## lower side, so it never hangs a sheet from an edge (see [method vertex_drop]).
##
## Ground height and layers come from [member ground_bake] (a top-down capture of the meshes in
## [member ground_group], see [GADSGroundBake]); without meshes in the group the ground is the
## plane at this node's height. Quality comes from [GADSManager] presets or the
## properties below.

signal baked

## The ground's GADS materials (world-planar), at most 4. Their textures and
## parameters are copied into the field; call [method sync_layers] after changing them at runtime.
@export var layers: Array[ShaderMaterial] = []:
	set(value):
		layers = value
		_layers_dirty = true
## Height and layers of the ground. Empty: baked at runtime from [member ground_group], or a flat
## plane at this node's height when the group has no meshes.
@export var ground_bake: GADSGroundBake:
	set(value):
		ground_bake = value
		_ground_dirty = true
		if value != null and _no_ground:
			_no_ground = false
			if _mesh_instance != null:
				_mesh_instance.visible = is_visible_in_tree() and not _baking
@export_group("Ground")
## Group of the ground meshes (their descendants count too) that the bake captures.
@export var ground_group := &"gads_ground"
## Size of a bake texel (m).
@export_range(0.01, 1.0, 0.005, "suffix:m") var bake_texel_size := 0.05
## Bake at runtime when [member ground_bake] is empty and the group has meshes.
@export var bake_on_ready := true
@export_group("Quality")
## Nested rings (clipmap levels); each doubles the vertex spacing.
@export_range(2, 6) var levels := 3:
	set(value):
		value = clampi(value, 2, 6)
		if value != levels:
			levels = value
			_mesh_dirty = true
## Quads per ring side (a multiple of 4).
@export_range(16, 512, 4) var resolution := 96:
	set(value):
		value = maxi(16, value - value % 4)
		if value != resolution:
			resolution = value
			_mesh_dirty = true
## Vertex spacing of the innermost ring (m).
@export_range(0.005, 0.2, 0.0005, "suffix:m") var base_spacing := 0.04:
	set(value):
		value = maxf(value, 0.001)
		if value != base_spacing:
			base_spacing = value
			_params_dirty = true
## Height above the ground, so the ground mesh never pokes through (m).
@export_range(0.0, 0.02, 0.0005, "suffix:m") var lift := 0.002:
	set(value):
		lift = value
		_params_dirty = true
## Width of the outer band in which the geometry fades into parallax mapping, as a fraction of
## the reach.
@export_range(0.05, 0.6, 0.01) var fade_band := 0.25:
	set(value):
		fade_band = value
		_params_dirty = true
## Draw the field into shadow maps (re-runs its vertex shader per cascade; off by default).
@export var cast_shadows := false:
	set(value):
		cast_shadows = value
		if _mesh_instance != null:
			_mesh_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if value else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
@export_group("")
## The camera to follow. Empty: the viewport's current camera (the editor camera in the editor).
@export var camera: Camera3D

const MAX_LAYERS := 4
## The height range of the transition between two layers' reliefs where they meet (normalised
## heights; the layered material's default layer blend width).
const BLEND_WIDTH := 0.1
## The field shader's per-layer surface-effect parameters (see _apply_layers).
const EFFECT_PARAMS := ["layer_fx_cover_color", "layer_fx_cover", "layer_fx_water", "layer_fx_cavity", "layer_fx_edge", "layer_fx_radius"]
const MAX_LEVELS := 8

static var _mesh_cache := {}

var _quality := GADSMaterials.Quality.POM_SELF_SHADOW
var _mesh_instance: MeshInstance3D
var _material: ShaderMaterial
var _layers_dirty := true
var _ground_dirty := true
var _mesh_dirty := true
## Per-channel layer-array cache (see _layer_array): {channel: {"src": Array[Texture2D], "tex": ...}}.
## Rebuilding a Texture2DArray is costly (decompress + mipmaps) and yields a new object every time,
## so re-applying unchanged layers would needlessly re-upload them and bump the parameters version.
var _layer_arrays := {}
# Per layer, the data get_surface_height() reads (see _query_layer); [] until first needed.
var _query_layers := []
var _params_dirty := true
## Per-texel control map bound by GADSTerrain3D (see [method set_control_map]); null = the field
## keeps the ground bake's layer codes.
var _control_map: Texture2D
var _control_rect := Vector4.ZERO
var _control_dirty := false
## Per-texel painted surface map bound by GADSTerrain3D (see [method set_surface_paint]); null = the
## field draws no painted colour or wetness (Stage 6).
var _surface_paint_map: Texture2D
var _surface_paint_rect := Vector4.ZERO
var _surface_paint_dirty := false
var _baking := false
var _no_ground := false # a runtime bake of existing ground meshes failed
var _ground_texture: ImageTexture
# layer height texture -> {"img": Image (FORMAT_RF, mip 0), "forget": Callable connected to its
# changed signal}, for get_surface_height(). Only the current layers' maps are kept (pruned in
# _apply_layers) and an entry goes when its texture reports a change (a reimport, set_image).
var _height_images := {}
var _flat_height := NAN
var _height_range := Vector2(-1.0, 1.0)
var _origin := Vector3.ZERO
var _params_version := 0
## Extra cameras' views, handed over by GADSManager (see [method set_views]).
var _main_layer := 0
var _view_config: Array[Dictionary] = []
var _view_levels := 2
var _views_dirty := false
## camera instance id -> {"camera", "mesh", "material", "levels", "synced", "version", "ground_serial"}
var _views := {}
## camera instance id -> {"bake", "texture", "lift", "serial"}: a view's own ground (see [method set_view_ground]).
var _view_grounds := {}
var _view_ground_serial := 0
## Whether the views' ground comes from [method set_view_ground] (a streaming GADSTerrain3D sets it):
## a view stays hidden until its own ground arrives instead of drawing the field's (the main
## camera's) ground window around a camera far from it.
var view_ground_streamed := false


func _enter_tree() -> void:
	add_to_group(&"gads_field")
	if _mesh_instance != null:
		_mesh_instance.visible = not _baking and not _no_ground
	else:
		_material = ShaderMaterial.new()
		_material.shader = _field_shader(_quality)
		_mesh_instance = MeshInstance3D.new()
		_mesh_instance.name = "FieldMesh"
		_mesh_instance.top_level = true
		# Moved in _process together with the field_origin uniform: with physics interpolation on,
		# an interpolated transform would lag the uniform by a tick and the relief would flicker at
		# every snap step.
		_mesh_instance.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
		_mesh_instance.material_override = _material
		_mesh_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if cast_shadows else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(_mesh_instance, false, Node.INTERNAL_MODE_BACK)


func _ready() -> void:
	set_process(true)
	if not Engine.is_editor_hint() and ground_bake == null and bake_on_ready:
		bake_ground()


func _exit_tree() -> void:
	remove_from_group(&"gads_field")
	# The mesh cache is shared by all fields; release it with the last one so nothing outlives
	# the scene (Godot reports resources still referenced at exit).
	if get_tree().get_nodes_in_group(&"gads_field").is_empty():
		_mesh_cache.clear()


func _notification(what: int) -> void:
	if what == NOTIFICATION_VISIBILITY_CHANGED and _mesh_instance != null:
		_mesh_instance.visible = is_visible_in_tree() and not _baking and not _no_ground


## Starts baking the ground from [member ground_group]; [signal baked] is emitted when done
## (await it). The field is hidden meanwhile. Needs a rendering device (not --headless).
func bake_ground() -> void:
	if _baking or not is_inside_tree():
		return
	var meshes := GADSGroundBake.collect_ground(get_tree(), ground_group)
	if meshes.is_empty():
		_ground_dirty = true
		baked.emit()
		return
	_baking = true
	_mesh_instance.visible = false
	_bake_and_apply(weakref(self), meshes, layers, bake_texel_size)


## The bake's await runs in a static function: a field freed during the bake (a scene change)
## must not be resumed.
static func _bake_and_apply(field_ref: WeakRef, meshes: Array[MeshInstance3D], bake_layers: Array, texel: float) -> void:
	var result := await GADSGroundBake.bake(meshes, bake_layers, texel)
	var field := field_ref.get_ref() as GADSDisplacementField3D
	if field != null:
		field._finish_bake(result)


func _finish_bake(result: GADSGroundBake) -> void:
	_baking = false
	ground_bake = result
	# Without the ground it would draw a flat sheet at the node's height across the real ground:
	# it stays off (the ground keeps its parallax) until a bake is assigned.
	_no_ground = result == null
	# Out of the tree the mesh instance is not drawn anyway; _enter_tree() shows it again.
	_mesh_instance.visible = not _no_ground and is_visible_in_tree()
	baked.emit()


## True while a runtime bake is running.
func is_baking() -> bool:
	return _baking


## Whether the field has ground to draw on: false while a runtime bake runs and after one failed
## (no ground meshes could be captured, the Compatibility renderer), when the field stays off.
func has_ground() -> bool:
	return not _baking and not _no_ground


## Copies the layer materials' textures and parameters into the field (automatic when [member
## layers] is assigned; call it after changing a layer material's parameters).
func sync_layers() -> void:
	_layers_dirty = true


## Binds a per-texel control map so the field selects and blends its layers per fragment, base-first,
## exactly as the layered chunk material does, so the near-camera relief shades like the ground right
## across a layer boundary (no visible seam). [param map]: an RGB weight texture, R/G/B = the three
## extra layers' (field layers 1, 2, 3) masks, sampled by world XZ. [param rect]: (origin.x,
## origin.z, 1/size.x, 1/size.z) in world metres (origin = the map's min corner). A null map (or
## rect.z <= 0) clears it and the field falls back to its ground bake's layer codes. GADSTerrain3D
## binds the same texture and rect here and on its chunks' material.
func set_control_map(map: Texture2D, rect: Vector4) -> void:
	var new_rect := rect if map != null else Vector4.ZERO
	if map == _control_map and new_rect == _control_rect:
		return
	_control_map = map
	_control_rect = new_rect
	_control_dirty = true
	if _material != null:
		_material.shader = _field_shader(_quality) # the control-map variant only while one is bound


## Binds a per-texel painted surface map (Stage 6) so the field tints its albedo and darkens / glosses
## where it is painted, the same map and convention the layered chunk material samples, so the
## near-camera relief matches the ground across a painted spot (no seam). [param map]: an RGBA texture,
## RGB a colour tint, A an extra wetness, sampled by world XZ. [param rect]: (origin.x, origin.z,
## 1/extent.x, 1/extent.z) in world metres. A null map (or rect.z <= 0) clears it. GADSTerrain3D binds
## the same texture and rect here and on its chunks' material.
func set_surface_paint(map: Texture2D, rect: Vector4) -> void:
	var new_rect := rect if map != null else Vector4.ZERO
	if map == _surface_paint_map and new_rect == _surface_paint_rect:
		return
	_surface_paint_map = map
	_surface_paint_rect = new_rect
	_surface_paint_dirty = true


## Quality variant of the field shader (flat, POM, POM with self-shadow), as the surfaces use.
func set_quality(quality: GADSMaterials.Quality) -> void:
	_quality = quality
	if _material != null:
		_material.shader = _field_shader(quality)


func get_quality() -> GADSMaterials.Quality:
	return _quality


## Half the side of the outermost ring (m): how far the geometry reaches from the camera. With
## [param lv] (rings; 0: [member levels]) for a grid of that many rings, as an extra camera's.
func get_reach(lv := 0) -> float:
	return resolution / 2.0 * pow(2.0, _lv(lv) - 1) * base_spacing


## The grid's snapping step (m): its origin moves in multiples of this, so every ring's vertices
## stay on the same world positions.
func get_snap(lv := 0) -> float:
	return pow(2.0, _lv(lv)) * base_spacing


## Where the relief fades out: (start, end) distance from the camera (m).
func get_fade_range(lv := 0) -> Vector2:
	var reach := get_reach(lv)
	var fade_end := reach - get_snap(lv) * 0.5 - base_spacing * pow(2.0, _lv(lv) - 1)
	return Vector2(fade_end - fade_band * reach, fade_end)


## Morph range (start, end) in metres of ring [param k]; see the shader header. The last ring
## does not morph.
func get_morph_range(k: int, lv := 0) -> Vector2:
	if k >= _lv(lv) - 1:
		return Vector2(1e9, 1e9 + 1.0)
	var spacing := base_spacing * pow(2.0, k)
	var outer := resolution / 2.0 * spacing
	var delta := get_snap(lv) * 0.5
	var end := outer - delta - spacing
	var start := end - 0.3 * outer
	if k > 0:
		start = maxf(start, sqrt(2.0) * (outer * 0.5 + delta) + spacing)
	return Vector2(minf(start, end - 1e-3), end)


## The snapped world origin of the lattice for camera position [param p].
func snapped_origin(p: Vector3, lv := 0) -> Vector3:
	var snap := get_snap(lv)
	return Vector3(floorf(p.x / snap + 0.5) * snap, 0.0, floorf(p.z / snap + 0.5) * snap)


func _lv(lv: int) -> int:
	return levels if lv <= 0 else lv


## The height (world y, m) of the relief this field draws at [param world_position]'s x and z,
## as close to the camera (no distance fade): the ground, plus its layers' relief (the height
## maps' full resolution, bilinear like the GPU), minus the runtime deformation; the ground alone
## where the field does not displace. NAN outside the ground data. For gameplay on the relief:
## feet, decals, projectiles, picking. The first call after the layers change reads their height
## maps into caches: make it on the main thread before querying from worker threads (the ground
## data's own sampling, [method GADSGroundBake.sample], is thread-safe).
func get_surface_height(world_position: Vector3) -> float:
	var deformation := GADSDeformationField.find_active(get_tree()) if is_inside_tree() else null
	return _surface_height(world_position, deformation)


## [method get_surface_height] with the deformation field resolved by the caller (once per query,
## not per sample: [method raycast_surface] takes hundreds).
func _surface_height(world_position: Vector3, deformation: GADSDeformationField) -> float:
	var xz := Vector2(world_position.x, world_position.z)
	if ground_bake == null or not ground_bake.get_rect().has_point(xz):
		return NAN
	var s := ground_bake._sample(xz, false)
	var w := Color(s[0], s[1], s[2], s[3])
	var ground: float = s[4]
	var count := mini(layers.size(), MAX_LAYERS)
	var sum := 0.0
	for i in MAX_LAYERS:
		if i >= count:
			w[i] = 0.0
		sum += w[i]
	var displaceable := smoothstep(0.35, 0.65, sum)
	if displaceable <= 0.0:
		return ground
	w = w / sum if sum > 1e-4 else Color(1, 0, 0, 0)
	# Blended by height, as the shader blends the layers (gads_field_layers).
	var relief := 0.0
	var h_acc := 0.0
	var acc := 0.0
	for i in count:
		if w[i] <= 0.001 or layers[i] == null:
			continue
		var layer := _query_layer(i)
		var hl := _cached_layer_h(layer, xz)
		acc += w[i]
		var t := height_blend(h_acc, hl, w[i] / acc, BLEND_WIDTH)
		relief = lerpf(relief, float(layer[9]) * hl, t)
		h_acc = lerpf(h_acc, hl, t)
	relief *= acc
	if deformation != null:
		relief -= deformation.get_depth(world_position)
	# Where the field dives (not displaceable) the ground's own surface shows.
	return lerpf(ground, ground + relief, displaceable)


## The surface normal of [method get_surface_height]'s relief at [param world_position] (central
## differences over [param step] metres; default a quarter of the finest layer texel, at least
## 1 mm). Vector3.ZERO outside the ground data.
func get_surface_normal(world_position: Vector3, step := -1.0) -> Vector3:
	if step <= 0.0:
		step = maxf(_finest_texel() * 0.25, 0.001)
	var hx0 := get_surface_height(world_position - Vector3(step, 0, 0))
	var hx1 := get_surface_height(world_position + Vector3(step, 0, 0))
	var hz0 := get_surface_height(world_position - Vector3(0, 0, step))
	var hz1 := get_surface_height(world_position + Vector3(0, 0, step))
	if is_nan(hx0) or is_nan(hx1) or is_nan(hz0) or is_nan(hz1):
		return Vector3.ZERO
	return Vector3(hx0 - hx1, 2.0 * step, hz0 - hz1).normalized()


## Where the segment [param from] - [param to] first meets the relief of
## [method get_surface_height]: {"position": Vector3, "normal": Vector3}, or {} when it does not
## (or leaves the ground data first). Marches in steps of half the finest layer texel (at most
## 2048 of them) and refines the crossing by bisection.
func raycast_surface(from: Vector3, to: Vector3) -> Dictionary:
	var length := from.distance_to(to)
	if length <= 0.0:
		return {}
	var steps := clampi(ceili(length / maxf(_finest_texel() * 0.5, 1e-4)), 1, 2048)
	var deformation := GADSDeformationField.find_active(get_tree()) if is_inside_tree() else null
	var above := func(p: Vector3) -> float:
		var hgt := _surface_height(p, deformation)
		return p.y - hgt if not is_nan(hgt) else NAN
	var t0 := 0.0
	var g0: float = above.call(from)
	for k in range(1, steps + 1):
		var t1 := float(k) / steps
		var g1: float = above.call(from.lerp(to, t1))
		if is_nan(g0) or is_nan(g1):
			t0 = t1
			g0 = g1
			continue
		if g0 > 0.0 and g1 <= 0.0:
			var lo := t0
			var hi := t1
			for i in 24:
				var mid := (lo + hi) * 0.5
				if float(above.call(from.lerp(to, mid))) > 0.0:
					lo = mid
				else:
					hi = mid
			var p := from.lerp(to, hi)
			return {"position": p, "normal": get_surface_normal(p)}
		t0 = t1
		g0 = g1
	return {}


## How a field vertex at world [param xz] on [param bake] meets a drop (a kerb, a wall, a pit's
## rim), as the field's vertex shader computes it: Vector2(how far it sinks 0..1, the lowest ground
## around it in m). [param ground]: the bake's height there ([method GADSGroundBake.sample]);
## [param reach]: how far its triangles reach (its ring's spacing times 1 + morph). Fully sunk, the
## vertex sits [code]push_down[/code] below that lowest ground, not displaced.
static func vertex_drop(bake: GADSGroundBake, xz: Vector2, ground: float, reach: float) -> Vector2:
	var drop := 0.0
	var low := ground
	var rise := bake.step_limit / bake.texel_size
	for j in range(-1, 2):
		for i in range(-1, 2):
			if i == 0 and j == 0:
				continue
			var o := Vector2(i, j) * reach
			var around := bake.cell(xz + o)
			if around["covered"]:
				var allowed := rise * (absf(o.x) + absf(o.y)) + 0.25 * bake.step_limit
				drop = maxf(drop, smoothstep(allowed, allowed + bake.step_limit, absf(float(around["height"]) - ground)))
				low = minf(low, around["height"])
	return Vector2(drop, low)


## How far below the ground the field hides where it does not displace (m).
func _push_down() -> float:
	return maxf(0.05, 2.0 * _max_amp() + 0.02)


## The deepest layer relief (m).
func _max_amp() -> float:
	var max_amp := 0.0
	for layer in layers:
		if layer != null:
			max_amp = maxf(max_amp, float(_param(layer, "height_m")))
	return max_amp


func _finest_texel() -> float:
	var finest := INF
	for m: ShaderMaterial in layers:
		if m == null:
			continue
		var tex := GADSMaterials.get_texture(m, "height_texture")
		var size: Vector2 = _param(m, "texture_size_m")
		if tex != null:
			finest = minf(finest, size.x / tex.get_width())
	return finest if finest < INF else 0.01


## A layer material's relief (m) at world xz: height_m x its remapped height map there (mip 0,
## bilinear, repeating; world-planar mapping with its size, offset and rotation).
## The weight of the relief [param above] over [param below] (normalised heights) for its share
## [param m] of the weights: the higher relief wins in between, over a transition [param width]
## high (the shaders' gads_height_blend).
static func height_blend(below: float, above: float, m: float, width: float) -> float:
	if m <= 0.0:
		return 0.0
	if m >= 1.0:
		return 1.0
	return smoothstep(-width, width, above - below + (2.0 * m - 1.0) * (1.0 + width))


## A layer's normalised height (0..1 after its remap) at world [param xz], full resolution.
func _layer_h(m: ShaderMaterial, xz: Vector2) -> float:
	var depth := float(_param(m, "height_m"))
	return _layer_relief(m, xz) / depth if absf(depth) > 1e-9 else 0.0


## Drops the CPU copy of [param tex] (its texture changed, or it is no longer a layer's).
func _forget_height_image(tex: Texture2D) -> void:
	_query_layers.clear()
	var entry: Dictionary = _height_images.get(tex, {})
	_height_images.erase(tex)
	if not entry.is_empty() and is_instance_valid(tex) and tex.changed.is_connected(entry["forget"]):
		tex.changed.disconnect(entry["forget"])


func _layer_relief(m: ShaderMaterial, xz: Vector2) -> float:
	var tex := GADSMaterials.get_texture(m, "height_texture")
	if tex == null:
		return 0.0
	var img: Image = (_height_images.get(tex, {}) as Dictionary).get("img")
	if img == null:
		img = tex.get_image()
		if img == null:
			return 0.0
		img = img.duplicate()
		if img.is_compressed():
			img.decompress()
		img.clear_mipmaps()
		img.convert(Image.FORMAT_RF)
		var forget := _forget_height_image.bind(tex)
		tex.changed.connect(forget)
		_height_images[tex] = {"img": img, "forget": forget}
	var size: Vector2 = _param(m, "texture_size_m")
	var offset: Vector2 = _param(m, "planar_offset_m")
	var rot := deg_to_rad(float(_param(m, "planar_rotation_deg")))
	var q := xz - offset
	var uv := Vector2(cos(rot) * q.x - sin(rot) * q.y, sin(rot) * q.x + cos(rot) * q.y) / size
	var remap: Vector2 = _param(m, "height_remap")
	var h := GADSDisplacementField3D.sample_repeat(img, uv)
	var span := remap.y - remap.x
	span = span if absf(span) >= 1e-5 else 1e-5
	return float(_param(m, "height_m")) * clampf((h - remap.x) / span, 0.0, 1.0)


## Layer [param i]'s query data, gathered once (dropped when the layers are applied again or a height
## texture changes): [heights (PackedFloat32Array, mip 0), width, height, texture_size_m,
## planar_offset_m, cos and sin of the rotation, height_remap, remap span, height_m, the material].
func _query_layer(i: int) -> Array:
	if i < _query_layers.size() and not (_query_layers[i] as Array).is_empty() and (_query_layers[i] as Array)[10] == layers[i]:
		return _query_layers[i]
	if _query_layers.size() < MAX_LAYERS:
		_query_layers.resize(MAX_LAYERS)
		for k in MAX_LAYERS:
			if _query_layers[k] == null:
				_query_layers[k] = []
	var m: ShaderMaterial = layers[i]
	var tex := GADSMaterials.get_texture(m, "height_texture")
	var heights := PackedFloat32Array()
	var w := 0
	var h := 0
	if tex != null:
		_layer_relief(m, Vector2.ZERO) # reads (and watches) the CPU copy
		var img: Image = (_height_images.get(tex, {}) as Dictionary).get("img")
		if img != null:
			heights = img.get_data().to_float32_array()
			w = img.get_width()
			h = img.get_height()
	var rot := deg_to_rad(float(_param(m, "planar_rotation_deg")))
	var remap: Vector2 = _param(m, "height_remap")
	var span := remap.y - remap.x
	span = span if absf(span) >= 1e-5 else 1e-5
	var out := [heights, w, h, _param(m, "texture_size_m"), _param(m, "planar_offset_m"), cos(rot), sin(rot), remap, span,
		float(_param(m, "height_m")), m]
	_query_layers[i] = out
	return out


## [method _layer_h] from a [method _query_layer] entry: the same arithmetic, no lookups.
static func _cached_layer_h(layer: Array, xz: Vector2) -> float:
	var depth: float = layer[9]
	var w: int = layer[1]
	if absf(depth) <= 1e-9 or w == 0:
		return 0.0
	var size: Vector2 = layer[3]
	var q := xz - (layer[4] as Vector2)
	var c: float = layer[5]
	var s: float = layer[6]
	var uv := Vector2(c * q.x - s * q.y, s * q.x + c * q.y) / size
	var heights: PackedFloat32Array = layer[0]
	var hh: int = layer[2]
	var x := uv.x * w - 0.5
	var y := uv.y * hh - 0.5
	var x0 := floori(x)
	var y0 := floori(y)
	var fx := x - x0
	var fy := y - y0
	var xa := posmod(x0, w)
	var xb := posmod(x0 + 1, w)
	var ya := posmod(y0, hh) * w
	var yb := posmod(y0 + 1, hh) * w
	var hv := lerpf(lerpf(heights[ya + xa], heights[ya + xb], fx), lerpf(heights[yb + xa], heights[yb + xb], fx), fy)
	var remap: Vector2 = layer[7]
	return depth * clampf((hv - remap.x) / float(layer[8]), 0.0, 1.0) / depth


## Bilinear sample with repeat wrap of [param img]'s red channel at [param uv] (texel centres at
## (i + 0.5) / size), as the GPU samples mip 0.
static func sample_repeat(img: Image, uv: Vector2) -> float:
	var w := img.get_width()
	var hh := img.get_height()
	var x := uv.x * w - 0.5
	var y := uv.y * hh - 0.5
	var x0 := floori(x)
	var y0 := floori(y)
	var fx := x - x0
	var fy := y - y0
	var a := img.get_pixel(posmod(x0, w), posmod(y0, hh)).r
	var b := img.get_pixel(posmod(x0 + 1, w), posmod(y0, hh)).r
	var c := img.get_pixel(posmod(x0, w), posmod(y0 + 1, hh)).r
	var d := img.get_pixel(posmod(x0 + 1, w), posmod(y0 + 1, hh)).r
	return lerpf(lerpf(a, b, fx), lerpf(c, d, fx), fy)


func get_mesh_instance() -> MeshInstance3D:
	return _mesh_instance


## The field's own material. Parameters set on it directly reach the main camera's grid only: the
## extra cameras' views and the pebbles copy it when [method get_parameters_version] grows, so set
## them with [method set_material_parameter].
func get_material() -> ShaderMaterial:
	return _material


## Sets [param param] on the field's material, so the extra cameras' views and the pebbles take it
## too (a parameter the field computes itself, e.g. the layers' or the ground's, is set again by the
## field when those change).
func set_material_parameter(param: String, value: Variant) -> void:
	_set_param(param, value)


## Grows whenever the field changes a ground, layer or grid parameter of its material (not the
## camera and origin it updates every frame), so [GADSPebbleScatter3D] copies them only then.
func get_parameters_version() -> int:
	return _params_version


func _process(_delta: float) -> void:
	if _mesh_instance == null:
		return
	if _mesh_dirty:
		_mesh_dirty = false
		_mesh_instance.mesh = build_mesh(levels, resolution)
		_params_dirty = true
	if _layers_dirty:
		_layers_dirty = false
		_apply_layers()
		_params_dirty = true
	if _ground_dirty:
		_ground_dirty = false
		_apply_ground()
		_params_dirty = true
	if _control_dirty:
		_control_dirty = false
		_set_param("control_map", _control_map)
		_set_param("control_rect", _control_rect)
	if _surface_paint_dirty:
		_surface_paint_dirty = false
		_set_param("surface_paint_map", _surface_paint_map)
		_set_param("surface_paint_rect", _surface_paint_rect)
	if Engine.is_editor_hint() and Engine.get_process_frames() % 30 == 0:
		# Parameters may have been edited on the layer materials.
		_apply_layers()
	if ground_bake == null and global_position.y != _flat_height:
		# The flat ground follows the node.
		_ground_dirty = true
	var cam := _find_camera()
	if cam != null:
		var p := cam.global_position
		if _params_dirty:
			_params_dirty = false
			_apply_params()
		_origin = snapped_origin(p)
		_mesh_instance.global_transform = Transform3D(Basis.IDENTITY, _origin)
		_material.set_shader_parameter("field_origin", _origin)
		_material.set_shader_parameter("field_camera", p)
	# Nothing to do with one camera (no views were ever handed over).
	if _views_dirty or not _views.is_empty():
		_update_views()


## The camera the field follows: [member camera], else the viewport's (the editor's in the editor).
func get_camera() -> Camera3D:
	return _find_camera()


func _find_camera() -> Camera3D:
	if camera != null and is_instance_valid(camera):
		return camera
	if Engine.is_editor_hint():
		var editor := Engine.get_singleton(&"EditorInterface")
		if editor != null:
			var vp: SubViewport = editor.get_editor_viewport_3d(0)
			return vp.get_camera_3d() if vp != null else null
		return null
	return get_viewport().get_camera_3d() if get_viewport() != null else null


# --- Extra cameras ------------------------------------------------------------------------------

## Set by [GADSManager] (its extra cameras): [param main_layer] is the render layer of the field's
## own mesh while there are extra cameras (0: the default layer); each of [param views]
## ({"camera": Camera3D, "layer": int}) gets a copy of the field around that camera on that layer,
## of at most [param view_levels] rings. Empty [param views] removes the copies.
func set_views(main_layer: int, views: Array[Dictionary], view_levels := 2) -> void:
	_main_layer = main_layer
	_view_config = views
	_view_levels = view_levels
	_views_dirty = true


## Whether extra cameras have views of the field now.
func has_views() -> bool:
	return not _views.is_empty()


## The cameras that have a view of their own now. A camera freed without
## [method GADSManager.remove_camera] is left out (its view goes on the field's next frame).
func get_view_cameras() -> Array[Camera3D]:
	var out: Array[Camera3D] = []
	for v: Dictionary in _views.values():
		if is_instance_valid(v["camera"]):
			out.append(v["camera"])
	return out


## The mesh instance drawing [param cam]'s view (null: none).
func get_view_mesh_instance(cam: Camera3D) -> MeshInstance3D:
	var v: Dictionary = _views.get(cam.get_instance_id() if is_instance_valid(cam) else 0, {})
	return v.get("mesh")


## The material of [param cam]'s view: the field's own parameters, with the view's grid and ground.
func get_view_material(cam: Camera3D) -> ShaderMaterial:
	var v: Dictionary = _views.get(cam.get_instance_id() if is_instance_valid(cam) else 0, {})
	return v.get("material")


## Grows when the parameters of [param cam]'s view material change (as [method
## get_parameters_version] for the field's own); -1 without a view.
func get_view_parameters_version(cam: Camera3D) -> int:
	var v: Dictionary = _views.get(cam.get_instance_id() if is_instance_valid(cam) else 0, {})
	return v.get("version", -1)


## The rings of [param cam]'s view (0: none).
func get_view_levels(cam: Camera3D) -> int:
	var v: Dictionary = _views.get(cam.get_instance_id() if is_instance_valid(cam) else 0, {})
	return v.get("levels", 0)


## The render layer of the field's own mesh while there are views (0: none).
func get_main_layer() -> int:
	return _main_layer


## Gives [param cam]'s view its own ground ([param bake]; null: the field's [member ground_bake])
## and [param lift_m] (negative: the field's [member lift]). GADSTerrain3D streams a ground window
## around each extra camera this way.
func set_view_ground(cam: Camera3D, bake: GADSGroundBake, lift_m := -1.0) -> void:
	if not is_instance_valid(cam):
		return
	var id := cam.get_instance_id()
	if bake == null:
		_view_grounds.erase(id)
	else:
		var tex := ImageTexture.create_from_image(bake.data) if bake.data != null else null
		_view_ground_serial += 1
		_view_grounds[id] = {"bake": bake, "texture": tex, "lift": lift_m, "serial": _view_ground_serial}


## The ground [method set_view_ground] gave [param cam]'s view (null: none).
func get_view_ground(cam: Camera3D) -> GADSGroundBake:
	var g: Dictionary = _view_grounds.get(cam.get_instance_id() if is_instance_valid(cam) else 0, {})
	return g.get("bake")


func _update_views() -> void:
	_views_dirty = false
	var main_layers := _main_layer if _main_layer != 0 else 1
	if _mesh_instance.layers != main_layers:
		_mesh_instance.layers = main_layers
	var wanted := {}
	for cfg in _view_config:
		var cam = cfg.get("camera")
		if is_instance_valid(cam) and cam != _find_camera():
			wanted[(cam as Camera3D).get_instance_id()] = cfg
	for id: int in _views.keys():
		if not wanted.has(id):
			(_views[id]["mesh"] as Node).queue_free()
			_views.erase(id)
			_view_grounds.erase(id)
	for id: int in wanted:
		var cfg: Dictionary = wanted[id]
		var cam: Camera3D = cfg["camera"]
		if not _views.has(id):
			_views[id] = _make_view(cam)
		_update_view(_views[id], cfg)


func _make_view(cam: Camera3D) -> Dictionary:
	var mat := _material.duplicate() as ShaderMaterial
	var mi := MeshInstance3D.new()
	mi.name = "FieldView"
	mi.top_level = true
	mi.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF # as the main field mesh
	mi.material_override = mat
	add_child(mi, false, Node.INTERNAL_MODE_BACK)
	return {"camera": cam, "mesh": mi, "material": mat, "levels": 0, "synced": -1, "version": 0, "ground_serial": -1}


func _update_view(v: Dictionary, cfg: Dictionary) -> void:
	var mi: MeshInstance3D = v["mesh"]
	var mat: ShaderMaterial = v["material"]
	var lv := mini(levels, maxi(_view_levels, 2))
	if v["levels"] != lv or mi.mesh == null:
		v["levels"] = lv
		mi.mesh = build_mesh(lv, resolution)
		v["synced"] = -1
	var layer: int = cfg.get("layer", 1)
	if mi.layers != layer:
		mi.layers = layer
	# Copies cast shadows as the field does: Godot culls shadow casters by the rendering camera's
	# cull mask (directional and positional lights alike, measured in field_tests'
	# shadows_follow_the_camera_cull_mask), so a view's shadows fall only in its own camera's image.
	mi.cast_shadow = _mesh_instance.cast_shadow
	if mat.shader != _material.shader:
		mat.shader = _material.shader
	var ground: Dictionary = _view_grounds.get((v["camera"] as Camera3D).get_instance_id(), {})
	# A streamed ground: hidden until the view's own window is bound (its material starts with the
	# main camera's window, which does not cover this camera).
	mi.visible = _mesh_instance.visible and (not view_ground_streamed or ground.get("bake") != null)
	if v["synced"] != _params_version or v["ground_serial"] != ground.get("serial", 0):
		_sync_view(v, ground)
	var p := (v["camera"] as Camera3D).global_position
	var origin := snapped_origin(p, lv)
	mi.global_transform = Transform3D(Basis.IDENTITY, origin)
	mat.set_shader_parameter("field_origin", origin)
	mat.set_shader_parameter("field_camera", p)


## Copies the field's parameters into a view's material (only when they changed), then the view's
## own: its grid's morph and fade for its rings, its ground.
func _sync_view(v: Dictionary, ground: Dictionary) -> void:
	var mat: ShaderMaterial = v["material"]
	var lv: int = v["levels"]
	for u: Dictionary in _material.shader.get_shader_uniform_list():
		var param: String = u["name"]
		if param != "field_origin" and param != "field_camera":
			mat.set_shader_parameter(param, _material.get_shader_parameter(param))
	var morph: Array[Vector4] = []
	for k in MAX_LEVELS:
		var r := get_morph_range(k, lv) if k < lv else Vector2(1e9, 1e9 + 1.0)
		morph.append(Vector4(r.x, r.y, 0.0, 0.0))
	mat.set_shader_parameter("level_morph", morph)
	mat.set_shader_parameter("amp_fade", get_fade_range(lv))
	var height_range := _height_range
	var bake: GADSGroundBake = ground.get("bake")
	if bake != null and bake.data != null:
		mat.set_shader_parameter("ground_mode", 1)
		mat.set_shader_parameter("ground_data", ground["texture"])
		mat.set_shader_parameter("ground_rect", Vector4(bake.origin.x, bake.origin.y, bake.texel_size, 0.0))
		mat.set_shader_parameter("ground_decode", Vector4(bake.height_min, bake.height_range, bake.step_limit, 0.0))
		height_range = bake.get_height_range()
		if float(ground["lift"]) >= 0.0:
			mat.set_shader_parameter("lift", ground["lift"])
	var push := _push_down()
	var reach := get_reach(lv)
	(v["mesh"] as MeshInstance3D).custom_aabb = AABB(Vector3(-reach, height_range.x - push - 0.1, -reach),
			Vector3(2.0 * reach, height_range.y - height_range.x + push + _max_amp() + 0.2, 2.0 * reach))
	v["synced"] = _params_version
	v["ground_serial"] = ground.get("serial", 0)
	v["version"] = int(v["version"]) + 1


func _field_shader(quality: GADSMaterials.Quality) -> Shader:
	var control := "_control" if _control_map != null and _control_rect.z > 0.0 else ""
	return load(GADSMaterials.VARIANT_DIR + "gads_field_%s%s.gdshader" % [GADSMaterials.QUALITY_NAMES[quality], control])


## Sets a material parameter only when its value changes: setting a texture parameter, even to
## the texture it already has, makes the renderer rebuild the material's uniform set.
func _set_param(param: String, value: Variant) -> void:
	if _material.get_shader_parameter(param) != value:
		_material.set_shader_parameter(param, value)
		_params_version += 1


func _apply_params() -> void:
	_set_param("base_spacing", base_spacing)
	_set_param("lift", lift)
	var morph: Array[Vector4] = []
	for k in MAX_LEVELS:
		var r := get_morph_range(k) if k < levels else Vector2(1e9, 1e9 + 1.0)
		morph.append(Vector4(r.x, r.y, 0.0, 0.0))
	_set_param("level_morph", morph)
	_set_param("amp_fade", get_fade_range())
	var push := _push_down()
	_set_param("push_down", push)
	var reach := get_reach()
	_mesh_instance.custom_aabb = AABB(Vector3(-reach, _height_range.x - push - 0.1, -reach),
			Vector3(2.0 * reach, _height_range.y - _height_range.x + push + _max_amp() + 0.2, 2.0 * reach))


## After [member ground_bake]'s data was rewritten in place (a terrain edit; same size and format):
## uploads it into the texture the field already draws, instead of a new texture and parameters
## (which every view and the pebbles would copy again).
func ground_data_changed() -> void:
	if ground_bake == null or ground_bake.data == null:
		return
	if _ground_texture != null and not _ground_dirty and _ground_texture.get_size() == Vector2(ground_bake.data.get_size()) \
			and _ground_texture.get_format() == ground_bake.data.get_format():
		_ground_texture.update(ground_bake.data)
	else:
		_ground_dirty = true


func _apply_ground() -> void:
	if ground_bake != null and ground_bake.data != null:
		_ground_texture = ImageTexture.create_from_image(ground_bake.data)
		_set_param("ground_mode", 1)
		_set_param("ground_data", _ground_texture)
		_set_param("ground_rect", Vector4(ground_bake.origin.x, ground_bake.origin.y, ground_bake.texel_size, 0.0))
		_set_param("ground_decode", Vector4(ground_bake.height_min, ground_bake.height_range, ground_bake.step_limit, 0.0))
		_height_range = ground_bake.get_height_range()
		_flat_height = NAN
	else:
		_ground_texture = null
		_set_param("ground_mode", 0)
		_set_param("ground_data", null)
		var y := global_position.y if is_inside_tree() else 0.0
		_set_param("ground_rect", Vector4(0.0, 0.0, 1.0, y))
		_height_range = Vector2(y, y)
		_flat_height = y


static func _param(material: ShaderMaterial, name: String) -> Variant:
	return GADSMaterials.get_param(material, name)


func _apply_layers() -> void:
	_query_layers.clear()
	var count := mini(layers.size(), MAX_LAYERS)
	var heights: Array[Texture2D] = []
	var albedos: Array[Texture2D] = []
	var normals: Array[Texture2D] = []
	var orms: Array[Texture2D] = []
	var a: Array[Vector4] = []
	var b: Array[Vector4] = []
	var c: Array[Vector4] = []
	var d: Array[Vector4] = []
	var e: Array[Vector4] = []
	var anim: Array[Vector4] = []
	var effects: Array = []
	for k in EFFECT_PARAMS.size():
		effects.append([] as Array[Vector4])
	for i in MAX_LAYERS:
		var m: ShaderMaterial = layers[i] if i < count else null
		if m == null:
			heights.append(null)
			albedos.append(null)
			normals.append(null)
			orms.append(null)
			a.append(Vector4(0, 0, 1, 1))
			b.append(Vector4(0.5, 0.5, 0, 0))
			c.append(Vector4(1, 0, 1, 1))
			d.append(Vector4(1, 1, 1, 0))
			e.append(Vector4(0.5, 1, 1, 0))
			anim.append(Vector4.ZERO)
			for fx in effects:
				fx.append(Vector4.ZERO)
			continue
		var height_tex: Texture2D = GADSMaterials.get_texture(m, "height_texture")
		heights.append(height_tex)
		albedos.append(GADSMaterials.get_texture(m, "albedo_texture"))
		normals.append(GADSMaterials.get_texture(m, "normal_texture"))
		orms.append(GADSMaterials.get_texture(m, "orm_texture"))
		var remap: Vector2 = _param(m, "height_remap")
		a.append(Vector4(_param(m, "height_m"), remap.x, remap.y, _param(m, "normal_strength")))
		var size: Vector2 = _param(m, "texture_size_m")
		var offset: Vector2 = _param(m, "planar_offset_m")
		b.append(Vector4(1.0 / size.x, 1.0 / size.y, offset.x, offset.y))
		var rot := deg_to_rad(float(_param(m, "planar_rotation_deg")))
		c.append(Vector4(cos(rot), sin(rot), _param(m, "ao_strength"), _param(m, "roughness_scale")))
		# The materials' colours are source_color uniforms, which Godot hands to the shader in
		# linear space; the field's arrays are plain vec4s, so they are converted here.
		var tint: Color = (_param(m, "albedo_tint") as Color).srgb_to_linear()
		d.append(Vector4(tint.r, tint.g, tint.b, _param(m, "metallic_scale")))
		var texel := size.x / float(height_tex.get_width()) if height_tex != null else size.x / 1024.0
		e.append(Vector4(_param(m, "specular"), _param(m, "pom_steps_scale"), _param(m, "self_shadow_strength"), -log(texel) / log(2.0)))
		var flow: Vector2 = _param(m, "flow_speed")
		anim.append(Vector4(flow.x, flow.y, _param(m, "pulse_amount"), _param(m, "pulse_rate")))
		var cover_color: Color = (_param(m, "cover_color") as Color).srgb_to_linear()
		var slope: Vector2 = _param(m, "cover_slope")
		var cavity_color: Color = (_param(m, "cavity_color") as Color).srgb_to_linear()
		var edge_color: Color = (_param(m, "edge_color") as Color).srgb_to_linear()
		effects[0].append(Vector4(cover_color.r, cover_color.g, cover_color.b, _param(m, "cover_roughness")))
		effects[1].append(Vector4(_param(m, "cover_amount"), slope.x, slope.y, _param(m, "cover_height_bias")))
		effects[2].append(Vector4(_param(m, "wetness"), _param(m, "puddle_level"), _param(m, "weather_response"), _param(m, "cover_sharpness")))
		effects[3].append(Vector4(cavity_color.r, cavity_color.g, cavity_color.b, _param(m, "cavity_amount")))
		effects[4].append(Vector4(edge_color.r, edge_color.g, edge_color.b, _param(m, "edge_amount")))
		effects[5].append(Vector4(_param(m, "cavity_radius"), 0, 0, 0))
	_set_param("layer_count", count)
	for tex: Texture2D in _height_images.keys():
		if not heights.has(tex):
			_forget_height_image(tex)
	# One array texture per channel (see GADSMaterials.build_layer_array): the shader samples all
	# layers through a single texture unit, staying within the Compatibility 16-unit limit. Height
	# is half float (FORMAT_RH); the others keep the sources' VRAM compression where they share one,
	# else are FORMAT_RGBA8. Each slice keeps the source's imported mip chain, so the array's smaller
	# levels match the per-material textures the field blends into (a plain regenerate flattened the
	# normal mips and brightened the field). One slice per layer in use (the shaders skip
	# i >= layer_count); the same sources as the terrain's layered material give the same arrays.
	heights = heights.slice(0, maxi(count, 1))
	albedos = albedos.slice(0, maxi(count, 1))
	normals = normals.slice(0, maxi(count, 1))
	orms = orms.slice(0, maxi(count, 1))
	_set_param("layer_height", _layer_array("height", heights, Image.FORMAT_RH, Color(0, 0, 0, 0)))
	_set_param("layer_albedo", _layer_array("albedo", albedos, Image.FORMAT_RGBA8, Color(1, 1, 1, 1)))
	_set_param("layer_normal", _layer_array("normal", normals, Image.FORMAT_RGBA8, Color(0.5, 0.5, 1, 1)))
	_set_param("layer_orm", _layer_array("orm", orms, Image.FORMAT_RGBA8, Color(1, 1, 1, 1)))
	_set_param("layer_a", a)
	_set_param("layer_b", b)
	_set_param("layer_c", c)
	_set_param("layer_d", d)
	_set_param("layer_e", e)
	_set_param("layer_anim", anim)
	for k in EFFECT_PARAMS.size():
		_set_param(EFFECT_PARAMS[k], effects[k])


## The layer array for [param channel], reusing the cached one while the source textures are
## unchanged (same references, compared by value) so re-applying identical layers neither rebuilds
## the array nor bumps the parameters version. A changed texture reference misses and rebuilds.
func _layer_array(channel: String, textures: Array[Texture2D], format: Image.Format, fill: Color) -> Texture2DArray:
	var cached: Dictionary = _layer_arrays.get(channel, {})
	if cached.get("src") == textures:
		return cached["tex"]
	var tex := GADSMaterials.build_layer_array(textures, format, fill)
	_layer_arrays[channel] = {"src": textures.duplicate(), "tex": tex}
	return tex


## The clipmap mesh: [param levels] rings of [param n] x [param n] quads (vertex positions in
## lattice units of the innermost spacing; the shader places them). Cached per (levels, n).
static func build_mesh(levels: int, n: int) -> ArrayMesh:
	var key := Vector2i(levels, n)
	if _mesh_cache.has(key):
		return _mesh_cache[key]
	var positions := PackedVector3Array()
	var lattice := PackedVector2Array()
	var info := PackedVector2Array()
	var indices := PackedInt32Array()
	var half := n / 2
	var hole := n / 4
	for k in levels:
		var step := 1 << k
		var ids := PackedInt32Array()
		ids.resize((n + 1) * (n + 1))
		ids.fill(-1)
		for j in range(-half, half + 1):
			for i in range(-half, half + 1):
				var ring := maxi(absi(i), absi(j))
				if k > 0 and ring < hole:
					continue
				var flag := 0.0
				if ring == half and k < levels - 1:
					flag = 1.0
				elif k > 0 and ring == hole:
					flag = 2.0
				ids[(j + half) * (n + 1) + i + half] = positions.size()
				# The shader places every vertex from its lattice coordinates (UV); the positions
				# stay at the origin, so the mesh is nothing but degenerate triangles to anything
				# that reads it on the CPU (a navigation mesh bake would otherwise take the flat
				# lattice for ground). The node sets a custom AABB for culling.
				positions.append(Vector3.ZERO)
				lattice.append(Vector2(i * step, j * step))
				info.append(Vector2(k, flag))
		for j in range(-half, half):
			for i in range(-half, half):
				if k > 0 and i >= -hole and i + 1 <= hole and j >= -hole and j + 1 <= hole:
					continue
				var a := ids[(j + half) * (n + 1) + i + half]
				var b := ids[(j + half) * (n + 1) + i + 1 + half]
				var c := ids[(j + 1 + half) * (n + 1) + i + 1 + half]
				var d := ids[(j + 1 + half) * (n + 1) + i + half]
				# Clockwise seen from above: front faces up in Godot.
				indices.append_array(PackedInt32Array([a, b, c, a, c, d]))
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = positions
	arrays[Mesh.ARRAY_TEX_UV] = lattice
	arrays[Mesh.ARRAY_TEX_UV2] = info
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	_mesh_cache[key] = mesh
	return mesh
