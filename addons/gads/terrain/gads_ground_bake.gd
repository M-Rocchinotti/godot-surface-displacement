@tool
class_name GADSGroundBake
extends Resource
## The ground under a [GADSDisplacementField3D]: world height and field layer on a regular grid,
## captured once from above.
##
## [method bake] renders the meshes of a ground group into an orthographic top-down SubViewport of
## its own World3D (so nothing else in the scene is captured: no tunnel roofs, overhangs or
## props). Each surface writes its world height (16-bit fixed point over the bake's height range)
## and which field layer its material is. The image is stored as captured; the field's shaders
## (gads_ground.gdshaderinc) and [method sample] decode it, decide which texels are displaceable
## (covered, and no step to a neighbour higher than [member step_limit]) and interpolate. Save
## the result as a resource (.res) from the editor; a field without one bakes at runtime.

## One texel per cell, [constant Image.FORMAT_RGBAH]: R, G = height high and low byte / 255, B =
## layer code (field layer i + 1) / 8 (0 = ground that is none of the layers), A = 1 where a
## ground mesh covered the cell.
@export var data: Image
## World XZ of the corner of texel (0, 0).
@export var origin := Vector2.ZERO
## Texel size in metres.
@export var texel_size := 0.05
## The encoded heights span [height_min, height_min + height_range] (m).
@export var height_min := 0.0
@export var height_range := 1.0
## A texel whose neighbour's height differs by more than this (m) is at a step (a kerb), not on a
## height field: it is not displaceable.
@export var step_limit := 0.04
## The layer materials the codes refer to, in order (resource paths or names), for validation.
@export var layer_names := PackedStringArray()

static var _compatibility_noted := false

const CAPTURE_SHADER := preload("res://addons/gads/render/shaders/gads_ground_capture.gdshader")
const TILE_PX := 2048
## Default steepest slope (rise / run between neighbouring texels) that still counts as ground:
## 0.8 is 38.7 degrees, whatever the texel size.
const STEP_SLOPE := 0.8


func get_size() -> Vector2i:
	return Vector2i.ZERO if data == null else data.get_size()


func get_rect() -> Rect2:
	return Rect2(origin, Vector2(get_size()) * texel_size)


## The range the heights are encoded in (m): at least the ground's lowest and highest point.
func get_height_range() -> Vector2:
	return Vector2(height_min, height_min + height_range)


## Height (m), normal and field-layer weights at world [param xz], exactly as the field's shaders
## compute them (gads_ground.gdshaderinc): {"height": float, "normal": Vector3, "weights": Color}.
func sample(xz: Vector2) -> Dictionary:
	var s := _sample(xz, true)
	return {"height": s[4], "normal": Vector3(-s[5], 1.0, -s[6]).normalized(), "weights": Color(s[0], s[1], s[2], s[3])}


## Ground height (m) at world [param xz], see [method sample].
func sample_height(xz: Vector2) -> float:
	return _sample(xz, false)[4]


## Field-layer weights (r = layer 0 ...) at world [param xz], see [method sample].
func sample_weights(xz: Vector2) -> Color:
	var s := _sample(xz, false)
	return Color(s[0], s[1], s[2], s[3])


## Writes texel ([param x], [param y]) of [member data] as [method encode] makes it, keeping the
## sampling cache in step (an in-place edit of [member data] otherwise needs [method data_changed]).
func write(x: int, y: int, height: float, layer: int) -> void:
	var c := encode(height, layer)
	data.set_pixel(x, y, c)
	_cache_lock.lock()
	if _texels_of == data and not _texels.is_empty():
		var s := data.get_pixel(x, y) # as stored (half floats)
		var i := (y * data.get_width() + x) * 4
		_texels[i] = s.r
		_texels[i + 1] = s.g
		_texels[i + 2] = s.b
		_texels[i + 3] = s.a
	_cache_lock.unlock()


## Drops the sampling cache after [member data] was changed in place (not needed after
## [method write] or assigning a new image).
func data_changed() -> void:
	_cache_lock.lock()
	_texels = PackedFloat32Array()
	_texels_of = null
	_cache_lock.unlock()


# The sampling cache: data as 32-bit floats (RGBA a texel), decoded in bulk by the engine once
# instead of 16 get_pixel calls a sample (16 bytes a texel while queries run). Guarded, so samples
# may run on several threads (as reading the image was); everything else a sample uses is local.
# Not lock-free on purpose: copying the reference while another thread replaces it can take a freed
# array (GDScript has no atomic reference swap); the logic tests sample from worker threads.
var _texels := PackedFloat32Array()
var _texels_of: Image
var _cache_lock := Mutex.new()


## The float cache of [member data] (made on first use).
func _cached_texels() -> PackedFloat32Array:
	_cache_lock.lock()
	if _texels_of != data or _texels.is_empty():
		var img := data.duplicate() as Image
		img.convert(Image.FORMAT_RGBAF) # half -> float is exact (8 bits would truncate the codes)
		_texels = img.get_data().to_float32_array()
		_texels_of = data
	var out := _texels
	_cache_lock.unlock()
	return out


## At [param xz]: [weights r, g, b, a, height, and with [param slope] the gradient x, z]. The
## shaders' decode (gads_ground.gdshaderinc) from the float cache, in locals only (thread-safe;
## GDScript member and call overheads dominate here: gameplay samples it thousands of times a frame).
func _sample(xz: Vector2, slope: bool) -> PackedFloat64Array:
	var tx := _cached_texels()
	var sx := data.get_width()
	var sy := data.get_height()
	var t := (xz - origin) / texel_size - Vector2(0.5, 0.5)
	var i0x := floori(t.x)
	var i0y := floori(t.y)
	var f := t - Vector2(i0x, i0y)
	var hmin := height_min
	var hrange := height_range
	var sh := PackedFloat64Array()
	sh.resize(16)
	var sc := PackedInt32Array() # layer code + 16 where covered
	sc.resize(16)
	var covered_sum := 0.0
	var covered_count := 0
	var k := 0
	for dy in 4:
		var py := i0y + dy - 1
		var cy := clampi(py, 0, sy - 1)
		var row := cy * sx
		for dx in 4:
			var px := i0x + dx - 1
			var cx := clampi(px, 0, sx - 1)
			var i := (row + cx) * 4
			var hk := hmin + (roundf(tx[i] * 255.0) * 256.0 + roundf(tx[i + 1] * 255.0)) / 65535.0 * hrange
			sh[k] = hk
			if px == cx and py == cy and tx[i + 3] > 0.5:
				sc[k] = roundi(tx[i + 2] * 8.0) + 16
				covered_sum += hk
				covered_count += 1
			else:
				sc[k] = roundi(tx[i + 2] * 8.0)
			k += 1
	if covered_count > 0 and covered_count < 16:
		var fill := covered_sum / covered_count
		for j in 16:
			if sc[j] < 16:
				sh[j] = fill
	var lim := step_limit
	var w0 := _one_hot(sh, sc, 5, lim)
	var w1 := _one_hot(sh, sc, 6, lim)
	var w2 := _one_hot(sh, sc, 9, lim)
	var w3 := _one_hot(sh, sc, 10, lim)
	var g := Vector2.ZERO
	if slope:
		var inv := 2.0 * texel_size
		var g0 := Vector2(sh[6] - sh[4], sh[9] - sh[1]) / inv
		var g1 := Vector2(sh[7] - sh[5], sh[10] - sh[2]) / inv
		var g2 := Vector2(sh[10] - sh[8], sh[13] - sh[5]) / inv
		var g3 := Vector2(sh[11] - sh[9], sh[14] - sh[6]) / inv
		g = g0.lerp(g1, f.x).lerp(g2.lerp(g3, f.x), f.y)
	var w := w0.lerp(w1, f.x).lerp(w2.lerp(w3, f.x), f.y)
	return PackedFloat64Array([w.r, w.g, w.b, w.a, lerpf(lerpf(sh[5], sh[6], f.x), lerpf(sh[9], sh[10], f.x), f.y), g.x, g.y])


## The layer of cell [param c] of the 4 x 4 neighbourhood _sample read ([param sh] heights,
## [param sc] codes + 16 where covered), one-hot: where it and its four neighbours are covered, none
## is a step ([param lim]) away and its code is a field layer; else none.
static func _one_hot(sh: PackedFloat64Array, sc: PackedInt32Array, c: int, lim: float) -> Color:
	var code := sc[c]
	var out := Color(0, 0, 0, 0)
	if code < 17 or code > 20 or sc[c - 1] < 16 or sc[c + 1] < 16 or sc[c - 4] < 16 or sc[c + 4] < 16:
		return out
	var h := sh[c]
	if absf(sh[c - 1] - h) <= lim and absf(sh[c + 1] - h) <= lim and absf(sh[c - 4] - h) <= lim and absf(sh[c + 4] - h) <= lim:
		out[code - 17] = 1.0
	return out


## The 2 x 2 texels around world [param xz] (the footprint [method sample] interpolates), as the
## field's shaders read them (gads_ground_cell): {"height": their bilinear height (m, texels
## without ground as stored), "covered": all four are ground, "step": two neighbours among them
## differ by more than [member step_limit]}. The field draws nothing where a cell is not covered
## or steps.
func cell(xz: Vector2) -> Dictionary:
	var size := get_size()
	var t := (xz - origin) / texel_size - Vector2(0.5, 0.5)
	var i0 := Vector2i(floori(t.x), floori(t.y))
	var f := t - Vector2(i0)
	var h := PackedFloat64Array()
	h.resize(4)
	var covered := true
	for k in 4:
		var p := i0 + Vector2i(k % 2, k / 2)
		var pc := p.clamp(Vector2i.ZERO, size - Vector2i.ONE)
		var d := data.get_pixel(pc.x, pc.y)
		h[k] = height_min + (roundf(d.r * 255.0) * 256.0 + roundf(d.g * 255.0)) / 65535.0 * height_range
		covered = covered and p == pc and d.a > 0.5
	var step := absf(h[1] - h[0]) > step_limit or absf(h[3] - h[2]) > step_limit \
			or absf(h[2] - h[0]) > step_limit or absf(h[3] - h[1]) > step_limit
	return {"height": lerpf(lerpf(h[0], h[1], f.x), lerpf(h[2], h[3], f.x), f.y), "covered": covered, "step": step}


## A bake from arrays, e.g. procedural terrain (row-major, [param size].x values per row, row 0
## at [param origin_xz].y): [param heights] in metres, [param layers] the field layer of each
## cell (-1 = ground that is none of the layers, -2 = no ground).
static func from_arrays(size: Vector2i, heights: PackedFloat32Array, layers: PackedInt32Array, origin_xz: Vector2,
		texel: float, step_slope := STEP_SLOPE) -> GADSGroundBake:
	var result := GADSGroundBake.new()
	result.origin = origin_xz
	result.texel_size = texel
	result.step_limit = step_slope * texel
	if ClassDB.class_exists(&"GADSTerrainMesher"):
		var encoded: Dictionary = ClassDB.class_call_static(&"GADSTerrainMesher", &"encode_ground", heights, layers, size)
		result.data = encoded["data"]
		result.height_min = encoded["height_min"]
		result.height_range = encoded["height_range"]
		return result
	var lo := INF
	var hi := -INF
	for v in heights:
		lo = minf(lo, v)
		hi = maxf(hi, v)
	result.height_min = lo - 0.01
	result.height_range = maxf(hi - lo + 0.02, 0.01)
	result.data = Image.create(size.x, size.y, false, Image.FORMAT_RGBAH)
	for y in size.y:
		for x in size.x:
			var i := y * size.x + x
			if layers[i] <= -2:
				continue
			result.data.set_pixel(x, y, result.encode(heights[i], layers[i]))
	return result


## A texel of [member data] for world height [param height] (clamped to the stored range) and
## field layer [param layer] (-1: not displaced).
func encode(height: float, layer: int) -> Color:
	var q := clampi(roundi((height - height_min) / height_range * 65535.0), 0, 65535)
	return Color((q >> 8) / 255.0, (q & 255) / 255.0, (layer + 1) / 8.0, 1.0)


## The MeshInstance3D nodes of [param group] in [param tree] (members and their descendants).
static func collect_ground(tree: SceneTree, group: StringName) -> Array[MeshInstance3D]:
	var out: Array[MeshInstance3D] = []
	for node in tree.get_nodes_in_group(group):
		if node is MeshInstance3D and not out.has(node):
			out.append(node)
		for child in node.find_children("*", "MeshInstance3D", true, false):
			if not out.has(child):
				out.append(child)
	return out


## Index of the field layer [param material] is (same resource), or -1.
static func layer_index(material: Material, layers: Array) -> int:
	for i in layers.size():
		if layers[i] != null and layers[i] == material:
			return i
	return -1


## The material that shades surface [param surface] of [param mi].
static func surface_material(mi: MeshInstance3D, surface: int) -> Material:
	if mi.material_override != null:
		return mi.material_override
	var m := mi.get_surface_override_material(surface)
	if m != null:
		return m
	return mi.mesh.surface_get_material(surface) if mi.mesh != null else null


## Captures [param meshes] from above into a new bake (coroutine: await it). Must run with a
## rendering device (not --headless). [param layers]: the field's layer materials.
## [param bounds]: the XZ rectangle to capture; empty = the meshes' bounds.
## [param step_slope]: a height change between neighbouring texels steeper than this (rise / run)
## is a step (a kerb), not ground to displace; see [member step_limit].
## It renders a few frames per 2048 x 2048 tile; nothing is processed per texel on the CPU.
static func bake(meshes: Array[MeshInstance3D], layers: Array, texel: float, bounds := Rect2(), step_slope := STEP_SLOPE) -> GADSGroundBake:
	# Mesh instances without a mesh would stretch the bounds to their origin for nothing.
	var drawn: Array[MeshInstance3D] = []
	for mi in meshes:
		if mi.mesh != null:
			drawn.append(mi)
	meshes = drawn
	if meshes.is_empty():
		push_warning("GADSGroundBake: nothing to bake (no ground meshes).")
		return null
	if DisplayServer.get_name() == "headless":
		push_warning("GADSGroundBake: baking needs a renderer (the ground stays flat); not available with --headless.")
		return null
	if RenderingServer.get_rendering_device() == null:
		# The Compatibility renderer passes the capture through an approximate sRGB round trip that
		# the 16-bit height code does not survive. A bake saved from the editor (Forward+ or
		# Mobile) or GADSGroundBake.from_arrays() works there. Expected, so a message, not a warning.
		if not _compatibility_noted:
			_compatibility_noted = true
			print("GADS: the Compatibility renderer cannot capture the ground; a GADSDisplacementField3D needs a ground bake saved from the editor (Bake Ground with Forward+ or Mobile) and stays off without one.")
		return null
	var tree := meshes[0].get_tree()
	var aabb := AABB()
	var first := true
	for mi in meshes:
		var box := mi.global_transform * mi.get_aabb()
		aabb = box if first else aabb.merge(box)
		first = false
	if bounds.has_area():
		aabb.position.x = bounds.position.x
		aabb.position.z = bounds.position.y
		aabb.size.x = bounds.size.x
		aabb.size.z = bounds.size.y
	var size := Vector2i(maxi(ceili(aabb.size.x / texel), 1), maxi(ceili(aabb.size.z / texel), 1))
	var h_min := aabb.position.y - 0.01
	var h_range := maxf(aabb.size.y + 0.02, 0.01)

	var vp := SubViewport.new()
	vp.own_world_3d = true
	vp.transparent_bg = true
	vp.use_hdr_2d = true
	vp.msaa_3d = Viewport.MSAA_DISABLED
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var we := WorldEnvironment.new()
	var env := Environment.new()
	env.background_mode = Environment.BG_CLEAR_COLOR
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	env.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	we.environment = env
	vp.add_child(we)
	var materials := []
	for i in 5:
		var m := ShaderMaterial.new()
		m.shader = CAPTURE_SHADER
		m.set_shader_parameter("height_min", h_min)
		m.set_shader_parameter("height_range", h_range)
		m.set_shader_parameter("layer_code", float(i) / 8.0)
		materials.append(m)
	for mi in meshes:
		if mi.mesh == null:
			continue
		var copy := MeshInstance3D.new()
		copy.mesh = mi.mesh
		copy.skeleton = NodePath()
		for s in mi.mesh.get_surface_count():
			copy.set_surface_override_material(s, materials[layer_index(surface_material(mi, s), layers) + 1])
		# Direct children of the SubViewport: their transform is their global transform.
		copy.transform = mi.global_transform
		vp.add_child(copy)
	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	cam.keep_aspect = Camera3D.KEEP_HEIGHT
	cam.near = 0.05
	cam.far = h_range + 2.0
	vp.add_child(cam)
	# In the editor the capture lives in the editor's own UI, outside the edited scene (nodes
	# added inside it or to the editor's root window trip up the inspector and undo history
	# later); in a running game, under the root. Deferred: a field that bakes in _ready() runs
	# while its ancestors are still adding children, and the root refuses new children then.
	var editor := Engine.get_singleton(&"EditorInterface") if Engine.is_editor_hint() else null
	var parent: Node = editor.get_base_control() if editor != null else tree.root
	parent.add_child.call_deferred(vp)

	var result := GADSGroundBake.new()
	result.texel_size = texel
	result.origin = Vector2(aabb.position.x, aabb.position.z)
	result.height_min = h_min
	result.height_range = h_range
	result.step_limit = step_slope * texel
	for layer in layers:
		result.layer_names.append(layer.resource_path if layer != null and not layer.resource_path.is_empty() else str(layer))
	result.data = Image.create(size.x, size.y, false, Image.FORMAT_RGBAH)
	for ty in range(0, size.y, TILE_PX):
		for tx in range(0, size.x, TILE_PX):
			var tile := Vector2i(mini(TILE_PX, size.x - tx), mini(TILE_PX, size.y - ty))
			vp.size = tile
			# Looking down -Y with -Z up: image right = +X, image down = +Z.
			var centre := Vector3(aabb.position.x + (tx + tile.x * 0.5) * texel, h_min + h_range + 1.0,
					aabb.position.z + (ty + tile.y * 0.5) * texel)
			cam.size = tile.y * texel
			# The only camera in the SubViewport is current by itself. (Setting `current` in the
			# editor registers it with the editor's camera preview, which later trips over the
			# freed camera.) A direct child of the SubViewport: its transform is its global one.
			cam.transform = Transform3D(Basis(Vector3(1, 0, 0), Vector3(0, 0, -1), Vector3(0, 1, 0)), centre)
			for i in 3:
				await tree.process_frame
			await RenderingServer.frame_post_draw
			var img := vp.get_texture().get_image()
			if img.get_format() != Image.FORMAT_RGBAH:
				img.convert(Image.FORMAT_RGBAH)
			result.data.blit_rect(img, Rect2i(Vector2i.ZERO, tile), Vector2i(tx, ty))
	vp.queue_free()
	return result
