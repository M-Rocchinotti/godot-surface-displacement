@tool
@icon("res://addons/gads/icons/gads_displacement_field_3d.svg")
class_name GADSDeformationField
extends Node3D
## Runtime deformation of the ground: footprints, tyre tracks, craters, ruts in snow, sand and mud.
## A depth map over a square window of the world (metres pressed down; negative = raised) that
## gameplay writes with [method stamp], [method stroke] and [method stamp_image] (or
## [GADSDeformer3D] nodes on feet and wheels), and that the GADS shaders read:
## [GADSDisplacementField3D] moves its geometry, world-planar materials and the tops of triplanar
## ones press their parallax relief down (by the depth under each pixel), UV-mapped ones as far as
## they face up. [method get_depth] gives the same depth to scripts (foot placement, physics).
##
## The window follows [member follow] (the player or camera) in whole texels; a mark keeps its
## place while it stays inside the window and is cleared once it leaves. Marks recover at
## [member recovery_rate] (snow filling in), computed in the shaders from each mark's time, so
## recovery costs nothing per frame. [method get_state] / [method set_state] and
## [method save_to] / [method load_from] keep deformation across sessions.
##
## One field drives the shader globals at a time: the first one that entered the tree (another one
## warns and stays inactive -- its marks are kept but not drawn) until it leaves the tree, when the
## next one takes over, or until [method make_active] hands them to another field.

enum Combine {
	DEEPEN, ## The deeper of what is there and the stamp (snow: stepping twice does not dig).
	ADD, ## Adds to what is there (digging, repeated impacts), clamped to max_depth.
	SET, ## Replaces what is there (a level patch, a repair).
}

## Side of the window (m).
@export_range(1.0, 2000.0, 0.5, "or_greater", "suffix:m") var size_m := 16.0:
	set(value):
		size_m = value
		_rebuild()
## Texels per side (texel = size_m / resolution: 3 cm at the defaults).
@export_range(64, 4096, 64) var resolution := 512:
	set(value):
		resolution = value
		_rebuild()
## The deepest deformation (m): stamps are clamped to it and the field's parallax slab reaches
## down to it.
@export_range(0.001, 10.0, 0.001, "or_greater", "suffix:m") var max_depth := 0.3
## Depth refilled per second (m/s); 0 = marks stay. Recovery counts from each mark's stamp time,
## so a rate set later applies to the time already passed too.
@export_range(0.0, 1.0, 0.0001, "or_greater", "suffix:m/s") var recovery_rate := 0.0
## The node the window centres on; empty = this node.
@export var follow: NodePath

## The window moves once the followed node is 1 / WINDOW_STEP of its side from where it last moved.
const WINDOW_STEP := 32

var _data := PackedFloat32Array() # per texel: depth when stamped, stamp time
var _image: Image
var _texture: ImageTexture
var _dirty := false
var _time := 0.0
var _cell := Vector2i(1 << 30, 1 << 30) # world texel of the window's corner


func _enter_tree() -> void:
	add_to_group(&"gads_deformation")
	_ensure_ready()
	_update_window()
	_upload()
	var current := find_active(get_tree())
	if current == null or current == self:
		_publish()
	else:
		push_warning("GADS: %s: another GADSDeformationField (%s) already drives the shader globals; this one stays inactive (its marks are not drawn) until that one leaves the tree or make_active() is called." % [name, current.name])


func _exit_tree() -> void:
	if not _owns_globals():
		return
	# Hand the globals to another field still in the tree, else clear the window.
	for node in get_tree().get_nodes_in_group(&"gads_deformation"):
		var f := node as GADSDeformationField
		if f != null and f != self and f.is_inside_tree() and f._texture != null:
			f.make_active()
			return
	if GADSGlobals.get_value(GADSGlobals.DEFORM_PARAMS) is Vector4:
		GADSGlobals.set_value(GADSGlobals.DEFORM_PARAMS, Vector4(0, 0, 1, 0))


func _process(delta: float) -> void:
	_time += delta
	_update_window()
	if _dirty:
		_upload()
	if _owns_globals():
		_publish()


## Makes this field the one the GADS shaders draw (it must be in the tree), taking the globals from
## whichever field had them.
func make_active() -> void:
	if not is_inside_tree():
		return
	_ensure_ready()
	_update_window()
	_upload()
	_publish()


## Whether this field drives the shader globals (see [method find_active]).
func is_active() -> bool:
	return _owns_globals()


## The deformation field whose marks the GADS shaders draw (the first one that entered the tree,
## or the one [method make_active] chose), or null.
static func find_active(tree: SceneTree) -> GADSDeformationField:
	# The last answer while it still holds (no group array a query): gameplay asks per sample.
	var last := _last_active.get_ref() as GADSDeformationField if _last_active != null else null
	if last != null and last.is_inside_tree() and last.get_tree() == tree and last._owns_globals():
		return last
	for node in tree.get_nodes_in_group(&"gads_deformation"):
		var f := node as GADSDeformationField
		if f._owns_globals():
			_last_active = weakref(f)
			return f
	return null


static var _last_active: WeakRef


## Metres per texel.
func get_texel_size() -> float:
	return size_m / resolution


## The window: Rect2 of world XZ it covers now.
func get_window_rect() -> Rect2:
	var t := get_texel_size()
	return Rect2(Vector2(_cell) * t, Vector2(size_m, size_m))


## The field's clock (s), the time marks are stamped with.
func get_time() -> float:
	return _time


## The texture the shaders read (r = depth when stamped, g = stamp time).
func get_texture() -> ImageTexture:
	return _texture


## Presses a round mark at [param world_position] (its XZ): [param depth] metres in the middle,
## smoothly to 0 at [param radius]; with [param rim] metres of ground pushed up around it (out to
## 1.5 x radius), as soil around a crater or snow around a step.
func stamp(world_position: Vector3, radius: float, depth: float, rim := 0.0, combine := Combine.DEEPEN) -> void:
	var reach := radius * (1.5 if rim != 0.0 else 1.0)
	_paint(Vector2(world_position.x, world_position.z), reach, combine, func(p: Vector2) -> float:
		var r := p.length() / maxf(radius, 1e-6)
		if r < 1.0:
			return depth * (1.0 - smoothstep(0.55, 1.0, r))
		if rim != 0.0 and r < 1.5:
			return -rim * sin((r - 1.0) / 0.5 * PI)
		return INF)


## Presses a track from [param from] to [param to]: [param width] wide, [param depth] deep in its
## middle, with rounded ends (tyre tracks, dragged objects).
func stroke(from: Vector3, to: Vector3, width: float, depth: float, combine := Combine.DEEPEN) -> void:
	var a := Vector2(from.x, from.z)
	var b := Vector2(to.x, to.z)
	var half := width * 0.5
	var center := (a + b) * 0.5
	_paint(center, (b - a).length() * 0.5 + half, combine, func(p: Vector2) -> float:
		var q := center + p
		var ab := b - a
		var t := clampf((q - a).dot(ab) / maxf(ab.length_squared(), 1e-12), 0.0, 1.0)
		var r := q.distance_to(a + ab * t) / maxf(half, 1e-6)
		# Softer walls than a round mark: ruts are pushed aside along their whole length.
		return depth * (1.0 - smoothstep(0.35, 1.0, r)) if r < 1.0 else INF)


## Presses the shape of [param image] (red channel: 1 = full [param depth], 0 = untouched) at
## [param world_position], [param size] metres wide and long, its top row pointing along the
## heading [param rotation] (radians from +Z towards +X): footprints, tyre treads.
func stamp_image(world_position: Vector3, image: Image, size: Vector2, rotation: float, depth: float, combine := Combine.DEEPEN) -> void:
	var img := image.duplicate() as Image
	if img.is_compressed():
		img.decompress()
	img.convert(Image.FORMAT_RF)
	var w := img.get_width()
	var h := img.get_height()
	var c := cos(rotation)
	var s := sin(rotation)
	_paint(Vector2(world_position.x, world_position.z), size.length() * 0.5, combine, func(p: Vector2) -> float:
		# Into the image's frame: x across, y along the heading (rotation 0 = +Z); the image's top
		# row is the front.
		var q := Vector2(c * p.x - s * p.y, s * p.x + c * p.y)
		var u := q.x / size.x + 0.5
		var v := 0.5 - q.y / size.y
		if u < 0.0 or v < 0.0 or u >= 1.0 or v >= 1.0:
			return INF
		var value := img.get_pixel(clampi(int(u * w), 0, w - 1), clampi(int(v * h), 0, h - 1)).r
		return depth * value if value > 0.0 else INF)


## How far the ground is pressed down at [param world_position] (m, negative = raised), as the
## shaders see it (bilinear, recovery applied).
func get_depth(world_position: Vector3) -> float:
	_ensure_ready()
	var xz := Vector2(world_position.x, world_position.z)
	if not get_window_rect().has_point(xz):
		return 0.0
	var f := xz / get_texel_size() - Vector2(0.5, 0.5)
	var cell := f.floor()
	var t := f - cell
	var c := Vector2i(cell)
	var a := _effective(_index(c))
	var b := _effective(_index(c + Vector2i(1, 0)))
	var d := _effective(_index(c + Vector2i(0, 1)))
	var e := _effective(_index(c + Vector2i(1, 1)))
	return lerpf(lerpf(a, b, t.x), lerpf(d, e, t.x), t.y)


## Removes every mark.
func clear() -> void:
	_data.fill(0.0)
	_dirty = true


## Everything needed to restore the marks later: {"resolution", "size_m", "cell", "time", "data"}.
func get_state() -> Dictionary:
	return {"resolution": resolution, "size_m": size_m, "cell": _cell, "time": _time, "data": _data.duplicate()}


## Restores marks from [method get_state] (same resolution and size, and well-formed data; else
## nothing happens and false is returned).
func set_state(state: Dictionary) -> bool:
	if int(state.get("resolution", -1)) != resolution or not is_equal_approx(float(state.get("size_m", -1.0)), size_m):
		return false
	# A corrupt or foreign save: the data must be two floats a texel, the cell and time well typed.
	var data: Variant = state.get("data")
	if not data is PackedFloat32Array or (data as PackedFloat32Array).size() != resolution * resolution * 2 \
			or not state.get("cell") is Vector2i or not (state.get("time") is float or state.get("time") is int):
		return false
	_data = (data as PackedFloat32Array).duplicate()
	_cell = state["cell"]
	_time = float(state["time"])
	_dirty = true
	if is_inside_tree():
		_update_window()
		_upload()
	return true


func save_to(path: String) -> Error:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_var(get_state())
	return OK


func load_from(path: String) -> Error:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return FileAccess.get_open_error()
	var state: Variant = f.get_var()
	return OK if state is Dictionary and set_state(state) else ERR_INVALID_DATA


# --- Internals ---------------------------------------------------------------------------------

func _rebuild() -> void:
	var was_active := _owns_globals() # a new texture would otherwise drop the globals
	_data = PackedFloat32Array()
	_data.resize(resolution * resolution * 2)
	_image = Image.create_empty(resolution, resolution, false, Image.FORMAT_RGF)
	_texture = ImageTexture.create_from_image(_image)
	_cell = Vector2i(1 << 30, 1 << 30)
	_dirty = true
	if is_inside_tree():
		_update_window()
		_upload()
		if was_active or find_active(get_tree()) == null:
			_publish()


func _index(world_cell: Vector2i) -> int:
	return (posmod(world_cell.y, resolution) * resolution + posmod(world_cell.x, resolution)) * 2


func _effective(i: int) -> float:
	var depth := _data[i]
	var recovered := maxf(absf(depth) - recovery_rate * maxf(_time - _data[i + 1], 0.0), 0.0)
	return signf(depth) * recovered


## Moves the window to centre on the followed node, clearing the cells that left it.
func _update_window() -> void:
	var target := get_node_or_null(follow) as Node3D if not follow.is_empty() else null
	if target == null or not target.is_inside_tree():
		target = self # also while the followed node has yet to enter the tree (a later sibling)
	var center := target.global_position if target.is_inside_tree() else target.position
	var t := get_texel_size()
	var cell := Vector2i(floori(center.x / t) - resolution / 2, floori(center.z / t) - resolution / 2)
	if cell == _cell:
		return
	# The window moves in steps of WINDOW_STEP of its side, not per texel: each move uploads the
	# texture again (2 MB at 512^2), which per texel was nearly every frame while walking. The
	# addressing is toroidal, so marks stay put; the followed node stays within a step of the centre.
	var step := maxi(resolution / WINDOW_STEP, 1)
	if _cell.x != 1 << 30 and absi(cell.x - _cell.x) < step and absi(cell.y - _cell.y) < step:
		return
	var old := _cell
	_cell = cell
	if absi(cell.x - old.x) >= resolution or absi(cell.y - old.y) >= resolution:
		_data.fill(0.0)
	else:
		# Columns and rows of world cells that left the window: their texels now hold new cells.
		for x in range(old.x, cell.x) if cell.x > old.x else range(cell.x + resolution, old.x + resolution):
			for y in resolution:
				var i := _index(Vector2i(x, y))
				_data[i] = 0.0
				_data[i + 1] = 0.0
		for y in range(old.y, cell.y) if cell.y > old.y else range(cell.y + resolution, old.y + resolution):
			for x in resolution:
				var i := _index(Vector2i(x, y))
				_data[i] = 0.0
				_data[i + 1] = 0.0
	_dirty = true


## The buffers and the window, also before the node first enters the tree.
func _ensure_ready() -> void:
	if _data.size() != resolution * resolution * 2:
		_rebuild()
	if _cell == Vector2i(1 << 30, 1 << 30):
		_update_window()


## Applies profile(offset from centre) -> depth (INF = untouched) to the texels within reach.
func _paint(center: Vector2, reach: float, combine: Combine, profile: Callable) -> void:
	_ensure_ready()
	var t := get_texel_size()
	var window := get_window_rect()
	var lo := Vector2i(((center - Vector2(reach, reach)) / t).floor())
	var hi := Vector2i(((center + Vector2(reach, reach)) / t).ceil())
	for cy in range(lo.y, hi.y + 1):
		for cx in range(lo.x, hi.x + 1):
			var p := (Vector2(cx, cy) + Vector2(0.5, 0.5)) * t
			if not window.has_point(p):
				continue
			var depth: float = profile.call(p - center)
			if depth == INF:
				continue
			var i := _index(Vector2i(cx, cy))
			var current := _effective(i)
			var value := depth
			match combine:
				Combine.DEEPEN:
					value = maxf(current, depth) if depth >= 0.0 else (minf(current, depth) if current <= 0.0 else current)
				Combine.ADD:
					value = current + depth
			_data[i] = clampf(value, -max_depth, max_depth)
			_data[i + 1] = _time
	_dirty = true


func _upload() -> void:
	if _texture == null:
		return
	_image.set_data(resolution, resolution, false, Image.FORMAT_RGF, _data.to_byte_array())
	_texture.update(_image)
	_dirty = false


func _owns_globals() -> bool:
	var current: Variant = GADSGlobals.get_value(GADSGlobals.DEFORM)
	return current is Texture2D and current == _texture


func _publish() -> void:
	if _texture == null:
		return
	if not _owns_globals():
		GADSGlobals.set_value(GADSGlobals.DEFORM, _texture)
	var origin := get_window_rect().position
	# Only what changed (a global's set reaches every material using it).
	var params := Vector4(origin.x, origin.y, size_m, max_depth)
	if GADSGlobals.get_value(GADSGlobals.DEFORM_PARAMS) != params:
		GADSGlobals.set_value(GADSGlobals.DEFORM_PARAMS, params)
	var time := Vector4(_time, recovery_rate, 0, 0)
	if GADSGlobals.get_value(GADSGlobals.DEFORM_TIME) != time:
		GADSGlobals.set_value(GADSGlobals.DEFORM_TIME, time)
